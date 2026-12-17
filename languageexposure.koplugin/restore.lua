-- Restoring a book's settings (its KOReader sidecar: position, highlights,
-- language choices) from a backup kept by the relay.
--
-- The Mac places a restore order (tools/restore_backup.py). At sync the child
-- process downloads the ordered version and checks its SHA-256 (exchange);
-- the reader then applies it (run):
--   * the current sidecar is kept first as <sidecar>.before-restore;
--   * a book that is not open is rewritten directly;
--   * the open book is closed (KOReader saves it), rewritten, then reopened,
--     so its own on-close save cannot overwrite the restored file;
--   * the written file is read back and compared before the relay is told it
--     was applied; if anything fails the previous file is put back.
-- Acknowledgements wait in restores/state.json until the next sync sends them.
local R={}
R.MAX=4*1024*1024
local BOOK_EXT={epub=true,pdf=true,mobi=true,azw3=true,azw=true,kfx=true,txt=true,fb2=true,djvu=true,
    cbz=true,html=true,htm=true,docx=true,rtf=true,prc=true}

--- A sidecar is plain Lua returning a table. Text only, no globals, no bytecode.
function R.parse(data)
    if type(data)~='string' or #data==0 or #data>R.MAX or data:byte(1)==27 then return nil end
    local fn=loadstring(data,'=restore')
    if not fn then return nil end
    setfenv(fn,{})
    local ok,t=pcall(fn)
    if ok and type(t)=='table' and next(t)~=nil then return t end
end

local function safePath(p)
    return type(p)=='string' and p:sub(1,1)=='/' and #p<1024 and not p:find('/%.%.?/') and not p:find('%z')
end
R.safePath=safePath

function R.validOrder(o)
    return type(o)=='table' and type(o.id)=='string' and o.id:match('^[%w%-]+$') and #o.id<=64
        and type(o.md5)=='string' and o.md5:match('^%x+$') and #o.md5==32
        and type(o.version)=='string' and (o.version:match('^%d%d%d%d%-%d%d%-%d%d$')
            or o.version:match('^%d%d%d%d%-%d%d%-%d%dT%d%d%-%d%d%-%d%dZ$'))
        and type(o.sha256)=='string' and o.sha256:match('^%x+$') and #o.sha256==64
        and type(o.size)=='number' and o.size>0 and o.size<=R.MAX
        and (o.status==nil or o.status=='pending') and true or false
end

--- "2026-11-05 17:33 UTC" for a version name.
function R.when(version)
    return (tostring(version):gsub('T(%d%d)%-(%d%d)%-%d%dZ$',' %1:%2 UTC'))
end

-- State: acks waiting to be sent, and recently handled order ids (never reapplied).
function R.loadState(env,root)
    local s=env.decode(env.read(root..'/restores/state.json',256*1024)) or {}
    if type(s.acks)~='table' then s.acks={} end
    if type(s.done)~='table' then s.done={} end
    return s
end
function R.saveState(env,root,s)
    while #s.done>50 do table.remove(s.done,1) end
    env.mkdir(root..'/restores')
    env.write(root..'/restores/state.json',env.encode(s))
end
function R.known(s,id)
    for _,d in ipairs(s.done) do if d==id then return true end end
    for _,a in ipairs(s.acks) do if a.id==id then return true end end
    return false
end
function R.stagedPath(root,order) return root..'/restores/'..order.id..'.lua' end

--- Note the outcome (sent at the next sync) and drop the staged copy.
function R.record(env,root,order,ok,message)
    local s=R.loadState(env,root)
    s.acks[#s.acks+1]={id=order.id,md5=order.md5,status=ok and 'applied' or 'failed',
        sha256=ok and order.sha256 or nil,message=message}
    s.done[#s.done+1]=order.id
    R.saveState(env,root,s)
    env.remove(R.stagedPath(root,order))
end

--- Child process, during sync: send outcomes, then fetch and verify new orders.
-- http(method,route,body,content_type,limit,transfer,total,raw) as in companion_client.
function R.exchange(http,root,env)
    env.mkdir(root..'/restores')
    local s=R.loadState(env,root)
    if #s.acks>0 then
        local res=http('POST','/v1/restores/ack',env.encode({acks=s.acks}))
        if type(res)=='table' and type(res.results)=='table' then
            local kept={}
            for _,a in ipairs(s.acks) do if res.results[a.id]==nil then kept[#kept+1]=a end end
            s.acks=kept
            R.saveState(env,root,s)
        end
    end
    local listed=http('GET','/v1/restores')  -- older relays: nil, nothing to do
    local staged={}
    for _,o in ipairs(type(listed)=='table' and type(listed.restores)=='table' and listed.restores or {}) do
        if R.validOrder(o) and not R.known(s,o.id) then
            local data=http('GET','/v1/backups/'..o.md5..'/'..o.version,nil,nil,o.size+1,nil,nil,true)
            if type(data)=='string' and #data==o.size and env.sha256(data)==o.sha256 and R.parse(data) then
                env.write(R.stagedPath(root,o),data)
                staged[#staged+1]=o
            end
        end
    end
    return staged
end

--- Find the book on this Kindle: the path in the backup, then reading history and library folders.
function R.locate(env,order)
    local seen={}
    local list={order.doc}
    for _,p in ipairs(env.candidates()) do list[#list+1]=p end
    for _,p in ipairs(list) do
        if safePath(p) and not seen[p] then
            seen[p]=true
            if env.exists(p) and env.md5(p)==order.md5 then return p end
        end
    end
end

--- Write `data` as the sidecar of `doc`, keeping the current one as .before-restore.
function R.install(env,doc,data,order)
    local where=env.sidecarFor(doc)
    if not where or not safePath(where.target) then return false,'Could not find where this book keeps its settings.' end
    local previous
    if where.existing then
        local why
        previous,why=env.read(where.existing,R.MAX)
        -- A sidecar that cannot be read (too big, a read error) cannot be kept either: writing over it would lose it for good.
        if not previous and env.exists(where.existing) then
            if why=='too big' then return false,'The current settings are too big to keep a copy of, so nothing was changed.' end
            return false,'Could not read the current settings to keep a copy, so nothing was changed.'
        end
        if previous then
            env.write(where.existing..'.before-restore',previous)
            if env.read(where.existing..'.before-restore',R.MAX)~=previous then
                return false,'Could not keep a copy of the current settings, so nothing was changed.'
            end
            -- And a dated copy: a second restore must not replace the first one's safety copy.
            pcall(env.write,where.existing..'.before-restore-'..os.date('%Y%m%d-%H%M%S'),previous)
        end
    end
    local function undo(message)
        if previous then pcall(env.write,where.existing,previous) end
        if where.existing~=where.target then pcall(env.remove,where.target) end
        return false,message
    end
    env.mkdir((where.target:match('^(.*)/[^/]+$')))
    local ok=pcall(env.write,where.target,data)
    if not ok then return undo('Could not write the restored settings.') end
    local back=env.read(where.target,R.MAX)
    if not back or env.sha256(back)~=order.sha256 then return undo('The restored settings did not read back correctly.') end
    if env.loadsFrom and env.loadsFrom(doc)~=where.target then return undo('KOReader would not read the restored settings.') end
    return true
end

--- Apply staged orders for books that are not open; hand back the open book's order.
function R.apply(env,root,orders,open_md5)
    local outcome={lines={}}
    for _,order in ipairs(orders or {}) do
        local title=order.title or 'a book'
        local data=env.read(R.stagedPath(root,order),R.MAX)
        if not data or env.sha256(data)~=order.sha256 or not R.parse(data) then
            R.record(env,root,order,false,'The downloaded backup was damaged on the Kindle.')
            outcome.lines[#outcome.lines+1]='Could not restore '..title..'.'
        elseif order.md5==open_md5 then
            outcome.open,outcome.open_data=order,data
        else
            local doc=R.locate(env,order)
            local ok,message
            if doc then ok,message=R.install(env,doc,data,order)
            else ok,message=false,'This book is not on the Kindle.' end
            R.record(env,root,order,ok,message)
            outcome.lines[#outcome.lines+1]=ok and ('Restored '..title..' to '..R.when(order.version)..'.')
                or ('Could not restore '..title..': '..message)
        end
    end
    return outcome
end

-- Plain file helpers (also used by the sync child).
-- The folders searched for a book to restore (paths.lua): on a Kindle Books, KOReader's
-- home folder and Amazon's documents, in that order (a missing home folder ends the list
-- there, as it always has); elsewhere the books folder.
function R.roots()
    local Paths=require('paths')
    local books=Paths.books()
    return {books[1],books[2],Paths.kindleDocuments()}
end
function R.fileEnv()
    local ok_json,JSON=pcall(require,'json')
    local ok_util,util=pcall(require,'util')
    local env={}
    function env.read(path,limit)
        local f=io.open(path,'rb');if not f then return nil end
        local size=f:seek('end');f:seek('set',0)
        if not size then f:close();return nil end
        if size>(limit or R.MAX) then f:close();return nil,'too big' end
        local data=f:read('*a');f:close();return data
    end
    function env.write(path,data)
        require('safe_file').write(path,data)
    end
    function env.remove(path) os.remove(path) end
    function env.exists(path) local f=io.open(path,'rb');if f then f:close();return true end;return false end
    function env.mkdir(path) if ok_util and util.makePath then util.makePath(path) end end
    function env.decode(raw) if not raw or not ok_json then return nil end
        local ok,v=pcall(JSON.decode,raw);return ok and type(v)=='table' and v or nil end
    function env.encode(v) return JSON.encode(v) end
    function env.sha256(data) return require('ffi/sha2').sha256(data) end
    return env
end

-- KOReader specifics: book identity, where sidecars live, which file it would load.
function R.koreaderEnv()
    local env=R.fileEnv()
    local util=require('util')
    local DocSettings=require('docsettings')
    local lfs=require('libs/libkoreader-lfs')
    function env.md5(path) return util.partialMD5(path) end
    function env.sidecarFor(doc)
        local location=G_reader_settings and G_reader_settings:readSetting('document_metadata_folder','doc') or 'doc'
        return {target=DocSettings:getSidecarDir(doc,location)..'/'..DocSettings.getSidecarFilename(doc),
            existing=DocSettings:findSidecarFile(doc,true)}
    end
    function env.loadsFrom(doc) local ds=DocSettings:open(doc);return ds.source_candidate end
    function env.candidates()
        local out={}
        local ok,hist=pcall(function() return require('readhistory').hist end)
        if ok and type(hist)=='table' then
            for _,h in ipairs(hist) do if type(h.file)=='string' then out[#out+1]=h.file end end
        end
        local budget=4000
        local function walk(dir,depth)
            if depth>4 or budget<=0 then return end
            pcall(function()
                for name in lfs.dir(dir) do
                    if name~='.' and name~='..' and name:sub(1,1)~='.' then
                        budget=budget-1
                        local path=dir..'/'..name
                        local mode=lfs.attributes(path,'mode')
                        if mode=='directory' and not name:match('%.sdr$') then walk(path,depth+1)
                        elseif mode=='file' and BOOK_EXT[(name:match('%.([^.]+)$') or ''):lower()] then out[#out+1]=path end
                    end
                end
            end)
        end
        local walked={}
        for _,dir in ipairs(R.roots()) do
            if type(dir)=='string' and not walked[dir] then walked[dir]=true;walk(dir,0) end
        end
        return out
    end
    return env
end

--- Reader side, after a sync staged orders: apply them and say what happened.
function R.run(owner,root,orders)
    local UIManager=require('ui/uimanager')
    local InfoMessage=require('ui/widget/infomessage')
    local env=R.koreaderEnv()
    local outcome=R.apply(env,root,orders,owner.book_md5)
    local lines=outcome.lines
    local function notify()
        if #lines>0 then UIManager:show(InfoMessage:new{text=table.concat(lines,'\n'),timeout=8}) end
    end
    local ui=owner.ui
    local order,data=outcome.open,outcome.open_data
    if order and ui and ui.reloadDocument and not owner.closed then
        local title=order.title or 'this book'
        -- Close (KOReader saves the current state, which becomes .before-restore),
        -- write the backup, then reopen it.
        ui:reloadDocument(function(file)
            local ok,installed,message=pcall(R.install,env,file,data,order)
            if not ok then installed,message=false,'Could not apply the restore.' end
            pcall(R.record,env,root,order,installed,message)   -- (never fatal while the book reopens)
            lines[#lines+1]=installed and ('Restored '..title..' to '..R.when(order.version)..'.')
                or ('Could not restore '..title..': '..message)
        end)
        UIManager:scheduleIn(2,notify)
    else
        notify()  -- the open book's order (if the reader can't reload) stays staged for the next sync
    end
end

return R
