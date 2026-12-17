-- What the autopilot changed, and why, in plain words. Every automatic
-- decision (words per page, phrases and sentences, review target, session
-- size, …) records one entry; the Learn tab
-- and the check-in read them back. Nobody has to set anything by hand, but
-- anyone can see what was set and the reason.
--
-- Ring of the last 100 entries at settings/languageexposure/adapt_log.json:
--   {key, value, why, at}
-- Keys (by convention): density:<lang>, levels:<lang>, new_words, weights,
-- familiar:<lang>, retention, new_cards, session_cap, look_ahead,
-- chapter_offer, reverse, leech:<card>, params.
-- Callers use pcall(require,'adapt_log') so this module stays optional.
local Log={MAX=100}
local LANGS={}
for code,entry in pairs(require('languages').by_code) do LANGS[code]=entry.label end
local LABELS={
    density='words per page',levels='phrases & sentences',familiar='known words',
    new_words='New words while reading',weights='Language mix',retention='Review target',
    new_cards='New cards a day',session_cap='Session size',look_ahead='Chapters prepared ahead',
    chapter_offer='Chapter study',reverse='Say-it cards',leech='Hard word',params='Memory model',
    reading_reviews='Reading as review',break_lost='Chapter break',recall='Recall in the book',
}

local storage,state

local function default_storage()
    local JSON=require('json');local util=require('util');local ffi=require('ffi/util')
    local dir=require('datastorage'):getSettingsDir()..'/languageexposure';util.makePath(dir)
    local path=dir..'/adapt_log.json'
    return {read=function()
        local f=io.open(path,'rb');if not f then return nil end
        local raw=f:read('*a');f:close()
        local ok,value=pcall(JSON.decode,raw);return ok and value or nil
    end,write=function(s) require('safe_file').write(path,JSON.encode(s)) end}
end

--- Use another store (tests): {read=function() return state end, write=function(state) end}.
function Log.use(store) storage,state=store,nil end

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

local function same(a,b)
    if type(a)~=type(b) then return false end
    if type(a)~='table' then return a==b end
    for k,v in pairs(a) do if not same(v,b[k]) then return false end end
    for k in pairs(b) do if a[k]==nil then return false end end
    return true
end

--- The newest entry for key: {value, why, at} or nil.
function Log.latest(key)
    local entries=load().entries
    for i=#entries,1,-1 do
        local e=entries[i]
        if e.key==key then return {value=e.value,why=e.why,at=e.at} end
    end
end

--- Append one decision. Unchanged value and reason add nothing. Returns true when recorded.
function Log.record(key,value,why,now)
    if type(key)~='string' or key=='' then return false end
    why=type(why)=='string' and why:sub(1,240) or nil
    local last=Log.latest(key)
    if last and same(last.value,value) and last.why==why then return false end
    local s=load()
    s.entries[#s.entries+1]={key=key,value=value,why=why,at=now or os.time()}
    while #s.entries>Log.MAX do table.remove(s.entries,1) end
    pcall(storage.write,s)
    return true
end

--- The newest n entries, newest first.
function Log.recent(n)
    local entries,out=load().entries,{}
    for i=#entries,math.max(1,#entries-(n or 20)+1),-1 do out[#out+1]=entries[i] end
    return out
end

--- "density:fr" → "target-language words per page"; unknown keys read as themselves.
function Log.label(key)
    local base,arg=key:match('^([%w_]+):(.+)$')
    base=base or key
    local label=LABELS[base] or base:gsub('_',' ')
    if arg and LANGS[arg] then return LANGS[arg]..' '..label end
    if arg then return label..' ('..arg..')' end
    return label:sub(1,1):upper()..label:sub(2)
end

--- A short value for display: 0.9 → "90%" for retention, tables as "a, b".
function Log.format(key,value)
    if key=='retention' and type(value)=='number' then return math.floor(value*100+.5)..'%' end
    if type(value)=='boolean' then return value and 'on' or 'off' end
    if type(value)=='table' then
        local parts={}
        for k,v in pairs(value) do parts[#parts+1]=(type(k)=='string' and (LANGS[k] or k)..' ' or '')..tostring(v) end
        table.sort(parts)
        return table.concat(parts,', ')
    end
    return value==nil and '—' or tostring(value)
end

--- One sentence for an entry: its reason, else "Label: value".
function Log.sentence(e)
    if e.why and e.why~='' then return (e.why:gsub('^%l',string.upper)) end
    return Log.label(e.key)..': '..Log.format(e.key,e.value)
end

--- "today", "yesterday", "3 days ago".
function Log.age(at,now)
    local days=math.floor(((now or os.time())-(at or 0))/86400)
    if days<=0 then return 'today' elseif days==1 then return 'yesterday' end
    return days..' days ago'
end

--- Sentences for the newest entry per key, newest first (at most n).
function Log.explain(n,with_age,now)
    local entries,seen,out=load().entries,{},{}
    for i=#entries,1,-1 do
        local e=entries[i]
        if not seen[e.key] then
            seen[e.key]=true
            out[#out+1]=Log.sentence(e)..(with_age and (' ('..Log.age(e.at,now)..')') or '')
            if n and #out>=n then break end
        end
    end
    return out
end

return Log
