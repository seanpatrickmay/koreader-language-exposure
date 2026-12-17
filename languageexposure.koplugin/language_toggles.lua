-- Which languages are on (plan 2 §2.8): one global set, kept by LKE (GET /v1/languages, PUT /v1/languages/<code> {enabled, at}).
-- This is the Kindle's stored copy of it, the only "is it on" answer Core.activeLanguages reads. A language with no row is on.
-- A toggle made here applies at once and is queued (`pending`); the next sync sends it, and the relay's answer (the rows with
-- the higher `at` win, so two devices that toggle different languages never conflict) replaces what was queued. The copy is
-- kept offline. Nothing here decides what is kept: evidence for a language that is off is still recorded.
local T={}
T.__index=T
T.FILE='languages.json'

local function validCode(code)
    local ok,Languages=pcall(require,'languages')
    return ok and type(code)=='string' and Languages.by_code[code]~=nil
end

-- storage: {read()->table|nil, write(table)}. nil: languages.json beside knowledge.json.
function T.new(storage)
    if not storage then
        local JSON=require('json')
        local dir=require('datastorage'):getSettingsDir()..'/languageexposure'
        pcall(function() require('util').makePath(dir) end)
        local path=dir..'/'..T.FILE
        local File=require('safe_file')
        storage={read=function()
            local raw=File.read(path);if not raw then return nil end
            local ok,value=pcall(JSON.decode,raw)
            if ok and type(value)=='table' then return value end
            File.quarantine(path)
        end,write=function(doc) File.write(path,JSON.encode(doc)) end}
    end
    local doc=storage.read()
    if type(doc)~='table' then doc={} end
    doc.rows=type(doc.rows)=='table' and doc.rows or {}
    doc.pending=type(doc.pending)=='table' and doc.pending or {}
    return setmetatable({storage=storage,doc=doc},T)
end

function T:save() return pcall(self.storage.write,self.doc) end
-- On or off now: a toggle not yet sent counts (it applies at once), then the relay's row, then the default (on).
function T:enabled(code)
    local p=self.doc.pending[code]
    if type(p)=='table' and type(p.enabled)=='boolean' then return p.enabled end
    local r=self.doc.rows[code]
    if type(r)=='table' and type(r.enabled)=='boolean' then return r.enabled end
    return true
end
-- A toggle: applied at once, queued for the next sync. Returns true when it changed anything.
function T:set(code,on,now)
    if not validCode(code) or type(on)~='boolean' then return false end
    if self:enabled(code)==on then return false end
    self.doc.pending[code]={enabled=on,at=math.floor(tonumber(now) or os.time())}
    self:save()
    return true
end
-- The queue, oldest first: {{code,enabled,at}}.
function T:queued()
    local out={}
    for code,p in pairs(self.doc.pending) do
        if validCode(code) and type(p)=='table' and type(p.enabled)=='boolean' then out[#out+1]={code=code,enabled=p.enabled,at=tonumber(p.at) or 0} end
    end
    table.sort(out,function(a,b) if a.at~=b.at then return a.at<b.at end return a.code<b.code end)
    return out
end
-- The relay took toggle `code` at `at`: it leaves the queue unless a newer toggle replaced it.
-- `row` is the one the relay answered with ({enabled,at}): the engine's row once this toggle was written, so it is the row kept,
-- whatever its `at`. It may be another device's newer one, and its `at` may be LOWER than the Kindle's own: the relay does not take
-- a device clock more than 5 minutes ahead (it writes its own time), and a Kindle that kept its own ahead-of-time `at` would refuse
-- every later row of the engine older than it (T:accept), showing a language on or off that the engine has since switched.
function T:sent(code,at,row)
    local p=self.doc.pending[code]
    if type(p)=='table' and tonumber(p.at)==tonumber(at) then
        local mine={enabled=p.enabled,at=p.at}
        if type(row)=='table' and type(row.enabled)=='boolean' and tonumber(row.at) then mine={enabled=row.enabled,at=tonumber(row.at)} end
        self.doc.rows[code]={enabled=mine.enabled,at=mine.at,label=(self.doc.rows[code] or {}).label}
        self.doc.pending[code]=nil
        self:save()
        return true
    end
    return false
end
-- LKE's answer: {as_of, languages=[{code,label,enabled,at}]}. A row is kept only when its `at` is not older than the one held;
-- a queued toggle older than the row is dropped (another device toggled after it). Unknown codes are ignored.
function T:accept(resp)
    if type(resp)~='table' or type(resp.languages)~='table' then return false end
    local changed=false
    for _,r in ipairs(resp.languages) do
        if type(r)=='table' and validCode(r.code) and type(r.enabled)=='boolean' then
            local at=tonumber(r.at) or 0
            local held=self.doc.rows[r.code]
            if not held or at>=(tonumber(held.at) or 0) then
                self.doc.rows[r.code]={enabled=r.enabled,at=at,label=type(r.label)=='string' and r.label or nil}
                changed=true
            end
            local p=self.doc.pending[r.code]
            if type(p)=='table' and (tonumber(p.at) or 0)<=at then self.doc.pending[r.code]=nil;changed=true end
        end
    end
    if tonumber(resp.as_of) then self.doc.as_of=tonumber(resp.as_of) end
    if changed then self:save() end
    return changed
end

return T
