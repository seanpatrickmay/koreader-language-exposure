-- SPDX-License-Identifier: AGPL-3.0-or-later
-- Optional sync with a self-hosted relay. Connectivity and network work stay in a child process.
local JSON=require("json")
local util=require("util")
local DataStorage=require("datastorage")
local ffiutil=require("ffi/util")
local UIManager=require("ui/uimanager")
local Core=require("exposure_core")
-- ssl.https on a Kindle/e-reader; curl on macOS, where a forked child must not use the network itself.
local SafeHttps=require("safe_https")
local Client={};Client.__index=Client
Client.CONFIG_FILE="languageexposure-relay.json"
local function compat()
    local ok,c=pcall(require,"personal_compat")
    return ok and type(c)=="table" and c or nil
end
local function read(path,limit)
    local f=io.open(path,"rb");if not f then return end
    local size=f:seek("end");f:seek("set",0)
    if not size or size>limit then f:close();return end
    local data=f:read("*a");f:close();return data
end
local function decode(raw)
    local ok,value=pcall(JSON.decode,raw or "")
    if ok and type(value)=="table" then return value end
end
local function write(path,data,durable)
    -- Checked and atomic (safe_file.lua): a full disk never leaves a short file.
    require("safe_file").write(path,data,durable and true or false)
end
-- Optional update-version header (only populated when personal_compat is installed).
function Client.installedUpdate(data_dir)
    local C=compat()
    if C and C.installedUpdate then return C.installedUpdate(data_dir or DataStorage:getDataDir(),read,decode) end
end
function Client.new(owner)
    local self=setmetatable({owner=owner},Client)
    local base=DataStorage:getSettingsDir()
    self.root=base.."/languageexposure";util.makePath(self.root.."/packs")
    -- Public relay config: settings/languageexposure-relay.json ({ "url": "https://...", "token": "..." }).
    local c=decode(read(base.."/"..Client.CONFIG_FILE,16384))
    if c then
        c.relay=true
    else
        local C=compat()
        if C and C.relayConfig then c=C.relayConfig(base,read,decode) end
    end
    if c and type(c.token)=="string" and #c.token>=32 and type(c.url)=="string" then
        if c.url:match("^https://[%w%.%-]+:8769$") then self.config=c
        elseif c.relay==true and c.url:match("^https://[%w%.%-]+$") then self.config=c end
    end
    return self
end
-- Public relays use KOReader's CA bundle; legacy local companion setups may pin a certificate via personal_compat.
function Client.cafile(config)
    if config.relay then return "data/ca-bundle.crt" end
    local C=compat()
    if C and C.cafile then return C.cafile(DataStorage:getSettingsDir()) end
    return "data/ca-bundle.crt"
end
-- Plain-language message when an HTTP request fails (distinguish token refusal and rate limiting from Wi-Fi).
function Client.failMessage(code,fallback)
    if code==401 or code==403 then
        return "Sync token was refused ("..tostring(code).."). Re-pair this device."
    end
    if code==429 then
        return "Sync service is busy (429). Try again shortly."
    end
    return fallback or ("Sync service unavailable ("..tostring(code).."). Check Wi-Fi.")
end
function Client:status()
    return self.message or (self.config and "Connected to your sync service. Prepared words work offline."
        or "Sync is not set up yet.")
end
function Client:isRunning() return self.pid~=nil or self.spawn~=nil end
-- Whether an automatic sync would run now (checked every minute, cheaply).
function Client:autoDue()
    if self.closed or not self.config or self:isRunning() then return false end
    return not self.next_auto or os.time()>=self.next_auto
end
-- Sync at the next chance, whatever the hour (waking up, the sleep-time sync).
function Client:dueNow() self.next_auto=nil end
-- Use KOReader's cached radio/connection state on the UI thread. Actual network
-- checks remain in the child; automatic sync never enables Wi-Fi or blocks taps.
function Client:isKnownOffline()
    local net=require('ui/network/manager')
    return (net.getWifiState and net:getWifiState()==false)
        or (net.getConnectionState and net:getConnectionState()==false) or false
end
-- The Wi-Fi radio switched off (KOReader's state): nothing can sync until it is
-- switched on again, which only happens with the Kindle awake.
function Client:isWifiOff()
    local net=require('ui/network/manager')
    return (net.getWifiState and net:getWifiState()==false) or false
end
function Client:summary()
    if self:isRunning() then return 'Syncing in the background…' end
    if not self.config then return 'Sync is not configured.' end
    if self:isKnownOffline() then return 'Offline · changes saved on Kindle.' end
    if self.state and self.state.stage=='error' then return 'Sync needs attention · changes saved on Kindle.' end
    if self.last_synced then return 'Synced · '..os.date('%H:%M',self.last_synced) end
    return 'Automatic sync · when connected to Wi-Fi.'
end
function Client:onNetworkAvailable()
    if self.closed then return end
    self.next_auto=nil;self.auto_failures=0
    self.owner:checkpoint(false)
end
-- Automatic sync while reading: once an hour (plus on waking and after
-- sleeping, see main.lua). Each sync wakes the Wi-Fi radio, the biggest
-- battery cost after the light.
Client.AUTO_INTERVAL=3600
-- A checkpoint answer can carry every known word back (restoring them after a
-- lost settings file): up to 20,000 a language.
local CHECKPOINT_LIMIT=2*1024*1024
Client.WORKER_LIMIT=420
function Client:setState(state)
    self.state=state;self.message=state.detail
    if state.stage=='done' then
        self.last_synced=os.time();self.auto_failures=0;self.next_auto=os.time()+Client.AUTO_INTERVAL
    elseif state.stage=='error' then
        self.auto_failures=math.min((self.auto_failures or 0)+1,5)
        self.next_auto=os.time()+math.min(900,60*2^(self.auto_failures-1))
    elseif state.stage=='stopped' then
        self.next_auto=os.time()+300
    end
    if self.panel then self.panel:update(state) end
end
function Client:showProgress()
    if not self.panel then self.panel=require("sync_progress").new(self) end
    self.panel:show(self.state or {detail=self:status()})
end
function Client:killWorker()
    if self.spawn then UIManager:unschedule(self.spawn);self.spawn=nil end
    if self.poll then UIManager:unschedule(self.poll);self.poll=nil end
    if self.pid then
        local pid=self.pid;self.pid=nil;ffiutil.terminateSubProcess(pid)
        local tries=0
        local function reap()
            tries=tries+1
            if not ffiutil.isSubProcessDone(pid) and tries<5 then UIManager:scheduleIn(1,reap) end
        end
        UIManager:scheduleIn(.5,reap)
    end
end
function Client:stop()
    self:killWorker()
    self:setState{stage="stopped",detail="Sync stopped on Kindle. Prepared words remain available. Any preparation already started online can finish there."}
end
function Client:cancel()
    self.closed=true;self:killWorker()
    if self.panel then self.panel:close() end
end
-- The reader's learner profile (Exposure:learnerProfile), or nil on a plugin
-- that does not have one yet. Never raises.
function Client.profile(owner)
    if type(owner)~="table" or type(owner.learnerProfile)~="function" then return nil end
    local ok,profile=pcall(owner.learnerProfile,owner)
    return ok and type(profile)=="table" and profile or nil
end
-- A copy of the snapshot carrying pace and per-language levels when known.
function Client.withProfile(snapshot,profile)
    if not profile or (type(profile.pace)~="table" and type(profile.levels)~="table") then return snapshot end
    local copy={};for k,v in pairs(snapshot) do copy[k]=v end
    if type(profile.pace)=="table" then copy.pace=profile.pace end
    if type(profile.levels)=="table" then copy.levels=profile.levels end
    return copy
end
function Client:checkpoint(snapshot,manual)
    if self.closed then return end
    local md5=self.owner.book_md5
    if not self.config or type(md5)~="string" or not md5:match("^[a-f0-9]+$") or #md5~=32 then
        self:setState{stage="error",detail=self.config and "Could not identify this book." or "Sync is not set up yet."}
        if manual then self:showProgress() end
        return
    end
    if self:isRunning() then if manual then self:showProgress() end;return end
    if not manual then
        if self:isKnownOffline() then
            self:setState{stage='offline',detail='Offline · changes saved on Kindle. Sync resumes automatically when connected to Wi-Fi.'}
            return
        end
        -- (Closing the book always sends the session.)
        if self.next_auto and os.time()<self.next_auto and not self.closing then return end
    end
    -- The learner profile (words known, kept in English, looked up; pace;
    -- per-language density and levels) steers what the relay prepares.
    local profile=Client.profile(self.owner)
    snapshot=Client.withProfile(snapshot,profile)
    local request={md5=md5,snapshot=snapshot,prepare=snapshot.language~="off"}
    local result_path=self.root.."/"..md5.."-response.json"
    local progress_path=self.root.."/"..md5.."-sync-progress.json"
    local config,bookpath=self.config,self.owner.ui.document.file
    local study_requests=self.owner:getOfflineStudy():requests()
    -- Books sent over Wi-Fi land in the Books folder (never re-sent once delivered).
    local library_dir,library_state_path
    if self.config and self.config.relay then
        local ok_lfs,lfs=pcall(require,"libs/libkoreader-lfs")
        -- (Kindle only: on the Mac, tools/mac_library_sync.py keeps the books folder a copy of the Kindle's.)
        local Paths=require("paths")
        for _,dir in ipairs(Paths.isKindle() and Paths.books() or {}) do
            if ok_lfs and type(dir)=="string" and lfs.attributes(dir,"mode")=="directory" then library_dir=dir;break end
        end
        library_state_path=self.root.."/library.json"
    end
    -- The Kindle's book list goes to the relay (shelf.lua); the Mac's folder is a copy of the relay's books, never reported.
    local shelf_dirs,shelf_state_path
    if self.config and self.config.relay and require("paths").isKindle() then
        local dirs={}
        for _,dir in ipairs(require("paths").books()) do if type(dir)=="string" and dir~="" then dirs[#dirs+1]=dir end end
        if #dirs>0 then shelf_dirs=dirs;shelf_state_path=self.root.."/shelf.json" end
    end
    -- Sleep-screen paintings (sleep_art_list.lua arrives signed with updates;
    -- each file is kept only if its SHA-256 matches).
    local art_dir,art_list
    if self.config and self.config.relay then
        local ok_dir,dir=pcall(function() return require("datastorage"):getDataDir() end)
        local ok_list,list=pcall(require,"sleep_art_list")
        if ok_dir and type(dir)=="string" and ok_list and type(list)=="table" then art_dir=dir.."/sleep-art";art_list=list end
    end
    -- Health report and a backup of this book's settings, at most every 30 minutes.
    local checkin_body,sidecar_path
    if self.config and self.config.relay and (manual or os.time()-(self.last_checkin or 0)>1800) then
        local ok,body=pcall(function()
            local Checkin=require("checkin")
            return JSON.encode(Checkin.report(Checkin.koreaderEnv(),self.owner))
        end)
        if ok then checkin_body=body;self.last_checkin=os.time() end
        local ds=self.owner.ui and self.owner.ui.doc_settings
        if ds and ds.doc_sidecar_dir and ds.sidecar_filename then sidecar_path=ds.doc_sidecar_dir.."/"..ds.sidecar_filename end
    end
    -- Known-word events (a relay that lacks the routes is remembered for a few hours).
    local knowledge_plan
    if self.config and self.config.relay and self.owner.knowledge then
        local ok_p,plan=pcall(function() return require('knowledge_sync').plan(self.owner.knowledge,os.time(),self.owner.toggles and self.owner.toggles:queued() or nil) end)
        knowledge_plan=ok_p and plan or nil
    end
    -- The unit course (units_store.lua): content and state of each language, fetched in the same sync (a relay or engine without
    -- the routes answers 404 and this stays out of the way).
    local units_plan
    if self.config and self.config.relay and self.owner.unitsPlan then
        local ok_u,plan=pcall(self.owner.unitsPlan,self.owner)
        units_plan=ok_u and plan or nil
    end
    local pending_ack=self.owner.options.pending_reading_ack or self.owner.options.pending_goodreads_ack
    local ok_update,installed_update=pcall(Client.installedUpdate)
    if not ok_update then installed_update=nil end
    local update_header=(installed_update and compat() and compat().UPDATE_HEADER) or nil
    self:setState{stage="connecting",detail="Connecting…"}
    local function spawn()
        self.spawn=nil;os.remove(result_path);os.remove(progress_path)
        self.pid=ffiutil.runInSubProcess(function()
            local last_stage,last_time=nil,0
            local function progress(stage,detail,completed,total,unit)
                local now=os.time()
                if stage==last_stage and now==last_time then return end
                last_stage,last_time=stage,now
                write(progress_path,JSON.encode{stage=stage,detail=detail,
                    completed=completed,total=total,unit=unit},false)
            end
            local function fail(message) error({sync_message=message}) end
            local sync_started=os.time()
            local function work()
                write(self.root.."/"..md5.."-checkpoint.json",JSON.encode(request),true)
                progress("connecting","Checking Wi-Fi…")
                if not require("ui/network/manager"):isConnected() then
                    fail("Offline · progress saved on Kindle. Connect to Wi-Fi, then retry.")
                end
                local https=SafeHttps
                local ltn12=require("ltn12")
                require("socketutil"):set_timeout(5,15)
                local last_code,last_headers
                local function http(method,route,body,content_type,limit,transfer,total,raw,extra_headers)
                    local parts,size,sent={},0,0
                    last_code,last_headers=nil,nil
                    local headers={Authorization="Bearer "..config.token,["Content-Type"]=content_type or "application/json",
                        ["Content-Length"]=tostring(body and #body or 0)}
                    if update_header and installed_update then headers[update_header]=installed_update end
                    for name,value in pairs(extra_headers or {}) do headers[name]=value end
                    local started=os.time()
                    local source=body and ltn12.source.string(body)
                    local result,code,response_headers=https.request({url=config.url..route,method=method,
                        verify="peer",cafile=Client.cafile(config),
                        protocol="tlsv1_2",redirect=false,
                        headers=headers,
                        source=source and function()
                            if os.time()-started>((raw or transfer) and 300 or 30) then return nil,"Transfer timed out" end
                            local chunk,err=source()
                            if chunk then sent=sent+#chunk
                                if transfer=="upload" then progress("upload","Uploading this book once…",sent,#body,"bytes") end
                            end
                            return chunk,err
                        end or nil,
                        sink=function(chunk,err)
                            if os.time()-started>((raw or transfer) and 300 or 30) then return nil,"Transfer timed out" end
                            if err then return nil,err end
                            if chunk then
                                size=size+#chunk
                                if size>(limit or 65536) then return nil,"Response too large" end
                                parts[#parts+1]=chunk
                                if transfer=="download" then progress("download","Downloading prepared words…",size,total,"bytes") end
                            end
                            return 1
                        end},{connect=5,timeout=(raw or transfer) and 300 or 30,max_bytes=(limit or 65536)+1})
                    last_code=tonumber(code);last_headers=type(response_headers)=='table' and response_headers or nil
                    if not result or (code~=200 and code~=201) then
                        return nil,"Sync service unavailable ("..tostring(code).."). Check Wi-Fi."
                    end
                    if raw then return table.concat(parts) end
                    return decode(table.concat(parts)),"The sync service returned an unreadable response."
                end
                -- The health report goes first: a sync cut short (sleep, Wi-Fi) still
                -- says which update is installed. Best effort.
                if checkin_body then
                    progress("connecting","Connecting…")
                    http('POST','/v1/checkin',checkin_body,nil,4096)
                end
                local acked=false
                if pending_ack then
                    progress("ack","Confirming the saved Hardcover position…")
                    local ack=http("POST","/v1/ack",JSON.encode({md5=md5,
                        command_id=pending_ack.command_id,snapshot=pending_ack.snapshot}))
                    acked=ack and ack.acknowledged or false
                end
                progress("checkpoint","Saving your reading position…")
                local result,err=http("POST","/v1/checkpoint",JSON.encode(request),nil,CHECKPOINT_LIMIT)
                if not result then fail(Client.failMessage(last_code,err)) end
                if not result.registered and not require("paths").isKindle() then
                    -- A book only this Mac has: the relay's list is the Kindle's, so nothing is registered from here.
                    result.not_on_kindle=true
                elseif not result.registered then
                    local ext=bookpath:lower():match("%.(epub)$") or bookpath:lower():match("%.(txt)$")
                    if not ext then fail("Automatic preparation currently accepts EPUB and TXT.") end
                    progress("upload","Reading this book for its first upload…")
                    local data=read(bookpath,30*1024*1024)
                    if not data then fail("Book is too large for automatic preparation (30 MB limit).") end
                    local uploaded,uploaderr=http("PUT","/v1/books/"..md5.."."..ext,data,"application/octet-stream",nil,"upload")
                    if uploaded then
                        result,err=http("POST","/v1/checkpoint",JSON.encode(request),nil,CHECKPOINT_LIMIT)
                        if not result then fail(Client.failMessage(last_code,err)) end
                    elseif last_code==409 then
                        -- Another file of a book the relay already has (one book, one file): the
                        -- relay's copy arrives in Books with this sync; the rest of the sync goes on.
                        result.duplicate=true
                    else fail(Client.failMessage(last_code,uploaderr)) end
                end
                progress('study','Saving offline reviews…')
                -- Plan 4: up to 25 bodies of 200 answers, in order; the first failure stops (what was
                -- folded is applied, the rest stays queued). A 400 to version 2 = a relay from before
                -- plan 4: one version-1 body instead (DELETE-BY 2026-12-31 plan-4 study_v1_fallback marks it).
                local study,study_err
                local studies={}
                for _,body in ipairs(study_requests) do
                    study,study_err=http('POST','/v1/study/anki',JSON.encode(body),nil,8*1024*1024)
                    if not study and body.version==2 and last_code==400 then
                        result.study_v2_rejected=true
                        local legacy=self.owner:getOfflineStudy():request()
                        study,study_err=http('POST','/v1/study/anki',JSON.encode(legacy),nil,8*1024*1024)
                    end
                    if not study then break end
                    study_err=nil
                    studies[#studies+1]=study
                    if result.study_v2_rejected then break end
                end
                result.offline_studies=studies
                result.offline_study=studies[#studies]
                if #studies>0 then study=studies[#studies] end
                if knowledge_plan then
                    -- Known words as events, then the base (knowledge_sync.lua): a relay without the routes answers 404 and
                    -- this stays out of the way.
                    progress('knowledge','Syncing known words…')
                    local ok_x,kr=pcall(require('knowledge_sync').exchange,http,function() return last_code end,
                        knowledge_plan,{json=JSON,etag=function() return last_headers and (last_headers.etag or last_headers.ETag) or nil end,
                        read=function(path) return read(path,20*1024*1024) end,
                        write=function(path,data) write(path,data,false) end},self.root..'/knowledge-base-response.json')
                    if ok_x and type(kr)=='table' then result.knowledge_events=kr end
                end
                if units_plan then
                    progress('units','Syncing the course…')
                    local units_root=self.root
                    local ok_s,ur=pcall(require('units_store').exchange,http,function() return last_code end,units_plan,
                        {write=function(path,data) write(path,data,false) end,tmp=function(name) return require('units_store').tmp_path(units_root,name) end,remove=function(path) os.remove(path) end})
                    if ok_s and type(ur)=='table' then
                        result.units=ur
                        -- the journal's `through` seen before the state was fetched (knowledge_sync.lua), for the local log's pruning
                        result.units_through=result.knowledge_events and result.knowledge_events.through or nil
                    end
                end
                if library_dir then
                    local listed=http('GET','/v1/library',nil,nil,512*1024)
                    local delivered=decode(read(library_state_path,256*1024)) or {}
                    local changed=false
                    for _,book in ipairs(listed and type(listed.books)=="table" and listed.books or {}) do
                        local sha,name,size=book.sha256,book.name,book.size
                        if type(sha)=="string" and sha:match("^%x+$") and #sha==64 and not delivered[sha]
                            and type(name)=="string" and not name:find("[/\\]") and name:sub(1,1)~="."
                            and type(size)=="number" and size>0 and size<=60*1024*1024 then
                            local target=library_dir.."/"..name
                            local exists=io.open(target,"rb")
                            if exists then exists:close();delivered[sha]=name;changed=true
                            else
                                progress("library","Receiving "..name.."…",0,size,"bytes")
                                local data=http('GET','/v1/library/'..sha,nil,nil,size+1,"download",size,true)
                                if data and #data==size and require("ffi/sha2").sha256(data)==sha then
                                    if pcall(write,target,data,true) then
                                        delivered[sha]=name;changed=true
                                        result.books_received=(result.books_received or 0)+1
                                    else
                                        result.library_write_failed=true
                                        break
                                    end
                                end
                            end
                        end
                    end
                    if changed then pcall(write,library_state_path,JSON.encode(delivered),true) end
                end
                if art_dir then
                    local lfs=require("libs/libkoreader-lfs")
                    if lfs.attributes(art_dir,"mode")~="directory" then lfs.mkdir(art_dir) end
                    local listed,fetched={},0
                    for _,a in ipairs(art_list) do
                        if type(a)=="table" and type(a.file)=="string" and a.file:match("^[%w_%-]+%.jpg$")
                            and type(a.sha256)=="string" and a.sha256:match("^%x+$") and #a.sha256==64
                            and type(a.size)=="number" and a.size>0 and a.size<=8*1024*1024 then
                            listed[a.file]=true
                            local target=art_dir.."/"..a.file
                            -- A few per sync, so the first sync with paintings stays short.
                            if fetched<4 and lfs.attributes(target,"size")~=a.size then
                                progress("art","Receiving sleep-screen art…",fetched,4,"files")
                                local data=http('GET','/v1/updates/files/'..a.sha256,nil,nil,a.size+1,nil,nil,true)
                                if data and #data==a.size and require("ffi/sha2").sha256(data)==a.sha256 then
                                    if pcall(write,target,data,true) then fetched=fetched+1 else break end
                                end
                            end
                        end
                    end
                    -- Paintings no longer in the list are removed.
                    for name in lfs.dir(art_dir) do
                        if name:match("%.jpg$") and not listed[name] then os.remove(art_dir.."/"..name) end
                    end
                end
                if sidecar_path then
                    local data=read(sidecar_path,4*1024*1024)
                    if data then http('PUT','/v1/backup/sidecar/'..md5,data,'text/plain',4096) end
                end
                -- Restores ordered from the Mac (after the backup above, so the
                -- current state is saved first). Applied by the reader, not here.
                if config.relay then
                    local Restore=require("restore")
                    local ok,staged=pcall(Restore.exchange,http,self.root,Restore.fileEnv())
                    if ok and #staged>0 then result.restores=staged end
                end
                if study and not study_err then result.study_issue=type(study.issue)=='string' and study.issue or nil else result.study_issue=study_err end
                local languages=Core.activeLanguages(snapshot)
                if #languages>0 then
                    local sizes,versions={},nil
                    local deadline=os.time()+80
                    repeat
                        local check=http("GET","/v1/status/"..md5.."/"..snapshot.language)
                        if not check then break end -- Older servers still support packs.
                        local status=type(check.learning)=="table" and check.learning or {}
                        if type(check.pack_versions)=="table" then versions=check.pack_versions end
                        if type(check.pack_sizes)=="table" then sizes=check.pack_sizes
                        elseif type(check.pack_bytes)=="number" then sizes[snapshot.language]=check.pack_bytes end
                        result.learning=status
                        result.offline=type(check.offline)=="table" and check.offline or nil
                        if status.status~="queued" and status.status~="preparing" then break end
                        -- The whole book is ready offline: nothing to wait for with the radio on
                        -- (a refresh of the reading window arrives with the next sync).
                        -- (Every active language: one just turned on still needs its window.)
                        local whole=result.offline and result.offline.status=="ready" and type(result.offline.languages)=="table"
                        if whole then
                            local covered={};for _,code in ipairs(result.offline.languages) do covered[code]=true end
                            for _,code in ipairs(languages) do if not covered[code] then whole=false end end
                        end
                        if whole then break end
                        local p=type(status.progress)=="table" and status.progress or {}
                        local label=Core.labels[status.preparing_language] or "nearby words"
                        progress("prepare","Progress saved. Preparing "..label.."…",p.completed,p.total)
                        ffiutil.usleep(2000000) -- Child only; the reader remains interactive.
                    until os.time()>=deadline
                    result.pack_entries=0;result.missing_languages={}
                    -- Each pack is downloaded only when the relay's copy changed since the
                    -- one on the Kindle (older relays send no versions: always download).
                    local versions_path=self.root.."/packs/"..md5.."-versions.json"
                    local held=decode(read(versions_path,65536)) or {}
                    local relay_versions=type(versions)=="table" and versions or {}
                    -- (And whole: a file of another size than the one written is fetched again.)
                    local function current(name)
                        local v=relay_versions[name]
                        if type(v)~="string" or held[name]~=v then return false end
                        local f=io.open(self.root.."/packs/"..md5.."-"..name..".json","rb")
                        if not f then return false end
                        local size=f:seek("end");f:close()
                        return held[name.."#bytes"]==nil or held[name.."#bytes"]==size
                    end
                    local function saved(name,bytes)
                        held[name]=type(relay_versions[name])=="string" and relay_versions[name] or nil
                        held[name.."#bytes"]=bytes
                        result.pack_received=true
                    end
                    for _,code in ipairs(languages) do
                        local pack_bytes=type(sizes[code])=="number" and sizes[code] or nil
                        if pack_bytes and current(code) then
                            result.pack_kept=(result.pack_kept or 0)+1
                        else
                            progress("download_"..code,"Downloading "..Core.labels[code].." words…",0,pack_bytes,"bytes")
                            local pack=http("GET","/v1/packs/"..md5.."/"..code,nil,nil,32*1024*1024,"download",pack_bytes)
                            if pack and Core.validate(pack,md5) then
                                local has_language=false
                                for _,entry in ipairs(pack.entries) do if entry[code] then has_language=true;break end end
                                if has_language then
                                    local body=JSON.encode(pack)
                                    write(self.root.."/packs/"..md5.."-"..code..".json",body,true)
                                    saved(code,#body);result.pack_entries=result.pack_entries+#pack.entries
                                else pack=nil end
                            else pack=nil end
                            if not pack then
                                result.pack_unavailable=true
                                result.missing_languages[#result.missing_languages+1]=Core.labels[code]
                            end
                        end
                        -- Phrases and sentences (higher levels): downloaded whenever prepared,
                        -- so the autopilot can turn them on offline; never block the words.
                        for _,part in ipairs({"phrases","sentences"}) do
                            local name=code.."-"..part
                            if type(sizes[name])=="number" and not current(name) then
                                local extra=http("GET","/v1/packs/"..md5.."/"..name,nil,nil,32*1024*1024)
                                if extra and Core.validate(extra,md5) then
                                    local body=JSON.encode(extra)
                                    write(self.root.."/packs/"..md5.."-"..name..".json",body,true)
                                    saved(name,#body)
                                end
                            end
                        end
                    end
                    pcall(write,versions_path,JSON.encode(held),false)
                end
                -- The Kindle's book list, and the books the relay still lacks (a few per sync, last, so the reader's own
                -- answers above are never waiting on it). The shelf is best effort: nothing in it fails the sync.
                if shelf_dirs then
                    local ok_shelf,shelf=pcall(function()
                        local lfs=require("libs/libkoreader-lfs")
                        return require("shelf").run{dirs=shelf_dirs,started=sync_started,now=os.time,
                            load=function() return decode(read(shelf_state_path,2*1024*1024)) end,
                            save=function(state) pcall(write,shelf_state_path,JSON.encode(state),false) end,
                            list=function(dir)
                                local names={}
                                local ok_dir,iter,dir_obj=pcall(lfs.dir,dir)
                                if not ok_dir then return names end
                                for name in iter,dir_obj do if name~="." and name~=".." then names[#names+1]=name end end
                                return names
                            end,
                            attributes=function(path) return lfs.attributes(path) end,
                            md5=function(path) return util.partialMD5(path) end,
                            read=read,http=http,status=function() return last_code end,progress=progress}
                    end)
                    if ok_shelf and type(shelf)=="table" then result.shelf=shelf end
                end
                result.acked=acked;return result
            end
            local ok,result=pcall(work)
            local message=not ok and type(result)=="table" and result.sync_message
                or "Sync could not finish. Your book remains available offline."
            write(result_path,JSON.encode(ok and {ok=true,result=result} or {ok=false,message=message}),true)
        end)
        if not self.pid then
            self.pid=nil
            self:setState{stage="error",detail="Could not start sync. Reading remains available; retry when ready."}
            return
        end
        local started=os.time()
        local last_progress
        self.poll=function()
            if self.closed or not self.pid then return end
            local raw_progress=read(progress_path,16384)
            if raw_progress and raw_progress~=last_progress then
                last_progress=raw_progress
                local value=decode(raw_progress)
                if value and type(value.detail)=="string" and not self.closing then self:setState(value) end
            end
            if ffiutil.isSubProcessDone(self.pid) then
                self.pid=nil;self.poll=nil
                local response=decode(read(result_path,8*1024*1024))
                if self.closing then return end
                if response and response.ok and type(response.result)=="table" then
                    local result=response.result
                    local learning=type(result.learning)=="table" and result.learning or {}
                    local detail="Reading progress saved."
                    if result.pack_received and result.pack_entries>0 then detail=detail.."\n"..tostring(result.pack_entries).." prepared translations available offline." end
                    if result.shelf and (result.shelf.uploaded or 0)>0 then detail=detail.."\n"..result.shelf.uploaded..(result.shelf.uploaded==1 and " book" or " books").." sent to your library." end
                    if result.books_received then detail=detail.."\n"..result.books_received..(result.books_received==1 and " book" or " books").." received in Books." end
                    if result.library_write_failed then detail=detail.."\nCould not save a new book to Books (is the Kindle full?)." end
                    if result.duplicate then detail=detail.."\nThis file is a second copy of a book already in your library. Open the library's copy in Books to keep your place and prepared words." end
                    if learning.status=="queued" or learning.status=="preparing" then
                        detail=detail.."\nStill preparing nearby words. Keep reading and sync again shortly."
                    elseif learning.status=="needs_attention" then
                        detail=detail.."\n"..(type(learning.message)=="string" and learning.message or "Translation preparation needs attention.")
                    end
                    local whole=require("offline_book").syncLine(result.offline)
                    if whole then detail=detail.."\n"..whole end
                    if result.pack_unavailable then detail=detail.."\nNo new pack for "..table.concat(result.missing_languages or {},", ").."; existing offline words were kept." end
                    if result.offline_study then detail=detail..'\nOffline reviews saved.' end
                    if result.study_issue then detail=detail..'\nStudy sync needs attention; answers remain on Kindle. '..result.study_issue end
                    -- Answers the relay holds are safe on the Kindle and need a decision,
                    -- not a retry: the sync itself worked (an error retried every 15 minutes).
                    self:setState{stage='done',detail=detail}
                    local applied,apply_err=pcall(function()
                        if result.acked then
                            self.owner.options.pending_reading_ack=nil
                            self.owner.options.pending_goodreads_ack=nil
                            self.owner:save()
                        end
                        if type(result.offline)=="table" then result.offline=require("exposure_core").plain(result.offline) end
                        if type(result.offline)=="table" then self.owner.options.offline_state=result.offline;self.owner:persist() end
                        if result.pack_received then
                            self.owner:loadPack();self.owner:clearPage();UIManager:setDirty(self.owner.ui.dialog,"ui")
                        end
                        if result.study_v2_rejected then self.owner:getOfflineStudy():noteV2Rejected() end
                        for _,study_response in ipairs(result.offline_studies or {}) do
                            self.owner:getOfflineStudy():receive(study_response)
                        end
                        if result.knowledge_events and self.owner.receiveKnowledgeSync then
                            self.owner:receiveKnowledgeSync(result.knowledge_events)
                        end
                        if result.units and self.owner.receiveUnitsSync then
                            self.owner:receiveUnitsSync(result.units,result.units_through)
                        end
                        self.owner:receiveProgress(result,snapshot)
                    end)
                    if not applied then
                        pcall(function() require("logger").warn("languageexposure: apply sync failed:",tostring(apply_err)) end)
                        self:setState{stage="error",detail="Sync downloaded successfully, but the reader could not apply it. Close and reopen the book."}
                    end
                    if type(result.restores)=="table" and #result.restores>0 then
                        local owner,root=self.owner,self.root
                        UIManager:nextTick(function() pcall(require("restore").run,owner,root,result.restores) end)
                    end
                else
                    self:setState{stage="error",detail=response and response.message or "Sync ended without a readable result. Reading remains available; retry when ready."}
                end
            -- (Above every limit the worker sets itself: a book upload or a pack download
            -- may take minutes on slow Wi-Fi; killing it discarded the relay's answers.)
            elseif os.time()-started>=Client.WORKER_LIMIT then
                self:killWorker()
                if not self.closing then self:setState{stage="error",detail="Sync timed out. Keep reading offline, or check Wi-Fi before retrying."} end
            else UIManager:scheduleIn(1,self.poll) end
        end
        UIManager:scheduleIn(.5,self.poll)
    end
    if self.closing then spawn() else
        self.spawn=spawn
        if manual then self:showProgress() end
        UIManager:scheduleIn(.1,spawn) -- Paint the panel before any disk or network work.
    end
end
function Client:finish(snapshot)
    self:cancel();self.closed=false;self.closing=true;self:checkpoint(snapshot,false)
end
return Client
