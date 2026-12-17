-- The Kindle's whole book list for the relay, and the books it still lacks, sent a few at a time.
--
-- Each full sync (in its child process, after everything the reader needs) lists every book file in the Books
-- folders (partial MD5, the identity the relay, positions and packs use), POSTs the list to /v1/shelf, and the relay
-- answers with the books it has no file for. At most PER_SYNC of them are uploaded per sync, and none is started
-- late in a sync, so a Kindle that reaches Wi-Fi once in a couple of weeks catches up over its next syncs and reading
-- never waits on it. A cut-off upload stores nothing on the relay and is simply asked for again. A book the relay
-- refuses for good (a second copy of a book it has, too large, bad file) is remembered and not offered again.
-- Never runs off a Kindle: KOReader for macOS mirrors the relay's books instead (tools/mac_library_sync.py).
-- State (settings/languageexposure/shelf.json): {cache={[path]={size,mtime,md5}}, refused={[md5]=code}}.
local JSON=require('json')
local S={}
S.EXT={epub=true,txt=true,pdf=true,mobi=true,azw3=true,fb2=true,cbz=true,djvu=true}
S.MAX_UPLOAD=30*1024*1024
S.MAX_BOOKS=2000
S.PER_SYNC=2
S.START_BEFORE=100        -- seconds into the sync: later than this no upload starts
S.DEPTH=3
local REFUSED={[400]=true,[403]=true,[409]=true,[413]=true}

-- Book files under `dirs`, newest first, at most MAX_BOOKS: {md5,name,ext,size,path}. The MD5 of a file is
-- worked out once (until its size or time changes). env: {list(dir)->names, attributes(path)->{mode,size,modification}, md5(path)}.
function S.scan(dirs,state,env)
    state.cache=type(state.cache)=='table' and state.cache or {}
    local seen,found,done={},{},{}
    local function walk(dir,depth)
        if done[dir] then return end
        done[dir]=true
        for _,name in ipairs(env.list(dir) or {}) do
            if name:sub(1,1)~='.' then
                local path=dir..'/'..name
                local a=env.attributes(path)
                if type(a)=='table' then
                    if a.mode=='directory' then
                        if depth<S.DEPTH and not name:match('%.sdr$') then walk(path,depth+1) end
                    elseif a.mode=='file' and (tonumber(a.size) or 0)>0 then
                        local ext=(name:match('%.(%w+)$') or ''):lower()
                        if S.EXT[ext] then
                            local c=state.cache[path]
                            if not (type(c)=='table' and c.size==a.size and c.mtime==a.modification and type(c.md5)=='string') then
                                local ok,md5=pcall(env.md5,path)
                                c=ok and type(md5)=='string' and md5:match('^%x+$') and #md5==32
                                    and {size=a.size,mtime=a.modification,md5=md5} or nil
                            end
                            if c then
                                seen[path]=c
                                found[#found+1]={md5=c.md5,name=name,ext=ext,size=a.size,path=path,mtime=a.modification or 0}
                            end
                        end
                    end
                end
            end
        end
    end
    for _,dir in ipairs(dirs or {}) do if type(dir)=='string' and dir~='' then walk(dir,1) end end
    state.cache=seen
    table.sort(found,function(a,b) if a.mtime~=b.mtime then return a.mtime>b.mtime end return a.path<b.path end)
    local out,have={},{}
    for _,b in ipairs(found) do
        if not have[b.md5] and #out<S.MAX_BOOKS then have[b.md5]=true;out[#out+1]=b end
    end
    return out
end

-- Which of the relay's missing books to send now, in its order: held here, not refused before, small enough.
function S.pick(missing,books,state)
    local here={}
    for _,b in ipairs(books) do here[b.md5]=b end
    local out={}
    for _,m in ipairs(type(missing)=='table' and missing or {}) do
        local b=type(m)=='table' and here[m.md5]
        if b and not (state.refused or {})[b.md5] and b.size<=S.MAX_UPLOAD then out[#out+1]=b end
    end
    return out
end

-- One pass. env: scan's, plus dirs, load()->state, save(state), read(path,limit), now(), started (time the sync began),
-- http(method,route,body,content_type,limit,transfer), status() (last HTTP status), progress(stage,detail).
-- Returns {listed=,missing=,uploaded=}. Never raises for a relay or file problem.
function S.run(env)
    local state=env.load() or {}
    if type(state)~='table' then state={} end
    state.refused=type(state.refused)=='table' and state.refused or {}
    local out={listed=0,missing=0,uploaded=0}
    local books=S.scan(env.dirs,state,env)
    out.listed=#books
    env.save(state)
    local list={}
    for i,b in ipairs(books) do list[i]={md5=b.md5,name=b.name,ext=b.ext,size=b.size} end
    env.progress('shelf','Sending your book list…')
    local answer=env.http('POST','/v1/shelf',JSON.encode({books=list}),nil,512*1024)
    if type(answer)~='table' or type(answer.missing)~='table' then return out end
    out.missing=#answer.missing
    for _,b in ipairs(S.pick(answer.missing,books,state)) do
        if out.uploaded>=S.PER_SYNC or env.now()-env.started>S.START_BEFORE then break end
        local data=env.read(b.path,S.MAX_UPLOAD)
        if not data or #data~=b.size then
            -- Changed or unreadable since the scan: looked at again next sync.
        else
            env.progress('shelf','Sending "'..b.name..'" to your library…')
            local ok=env.http('PUT','/v1/books/'..b.md5..'.'..b.ext,data,'application/octet-stream',nil,'upload')
            if ok then out.uploaded=out.uploaded+1
            elseif REFUSED[env.status() or 0] then state.refused[b.md5]=env.status()
            else break end      -- Wi-Fi or relay trouble: the rest waits for the next sync
        end
    end
    env.save(state)
    return out
end

return S
