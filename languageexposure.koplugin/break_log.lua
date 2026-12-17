-- What happened to each chapter break, so a quiet Kindle can be told apart from a broken one. A ring of the last 200 entries at
-- settings/languageexposure/unit_breaks.json, sent with the check-in (checkin.lua `breaks`):
--   {at, o, ...}  o = armed (why: chapter | turns | reading) | shown (lang, unit, step, type, items, reviews, due, debt) | off (mode)
--                     | empty (due) | waits | lost (why) | error (why) | no_language
-- Kept apart from the adaptation log (adapt_log.lua) so a day of breaks never pushes the autopilot's decisions out of its ring.
-- Callers use pcall(require,'break_log') and pcall around note, so this module stays optional.
local L={MAX=200}
local storage,state

local function default_storage()
    local JSON=require('json');local util=require('util')
    local dir=require('datastorage'):getSettingsDir()..'/languageexposure';util.makePath(dir)
    local path=dir..'/unit_breaks.json'
    return {read=function()
        local f=io.open(path,'rb');if not f then return nil end
        local raw=f:read('*a');f:close()
        local ok,value=pcall(JSON.decode,raw);return ok and value or nil
    end,write=function(s) require('safe_file').write(path,JSON.encode(s)) end}
end

--- Use another store (tests): {read=function() return state end, write=function(state) end}.
function L.use(store) storage,state=store,nil end

local function load()
    if state then return state end
    if not storage then
        local ok,s=pcall(default_storage)
        storage=ok and s or {read=function() end,write=function() end}
    end
    local ok,raw=pcall(storage.read)
    state=(ok and type(raw)=='table' and type(raw.entries)=='table') and raw or {version=1,entries={}}
    return state
end

--- Append one entry: outcome `o`, fields from `info` (strings cut to 160 characters), at `now`.
function L.note(o,info,now)
    if type(o)~='string' or o=='' then return false end
    local e={at=now or os.time(),o=o}
    for k,v in pairs(info or {}) do
        if type(v)=='string' then e[k]=v:sub(1,160) elseif type(v)=='number' or type(v)=='boolean' then e[k]=v end
    end
    local s=load()
    s.entries[#s.entries+1]=e
    while #s.entries>L.MAX do table.remove(s.entries,1) end
    pcall(storage.write,s)
    return true
end

--- The newest n entries, newest first.
function L.recent(n)
    local entries,out=load().entries,{}
    for i=#entries,math.max(1,#entries-(n or 40)+1),-1 do out[#out+1]=entries[i] end
    return out
end

return L
