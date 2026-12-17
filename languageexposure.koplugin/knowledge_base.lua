-- The base (plan 2 §2.4): the last copy of LKE's per-subject facts this device fetched (GET /v1/knowledge/base, the
-- relay's proxy of GET /v1/subjects?prefix=kindle:). This file holds three pure things and one small store:
--   KB.COLS            the 22 columns of a subject row, in the order of the endpoint (plan 2 §2.2)
--   KB.sensesFromRow   a row -> the sense table the views read (the same function as the relay's sensesFromSubjects; both run
--                      contract/fixtures/subject_senses.json, so the two presentations cannot drift)
--   KB.localKey        keys the translator gives no subject (phrases, malformed keys): they stay device-only
--   KB.new(storage)    knowledge-base.json: {v=1,etag,as_of,through,fetched_at,cols,rows}; :accept(resp) keeps the newer copy only
-- No language is named here: the language alternation of a key is the registry's (languages.lua).
local W=require('watermark')
local Languages=require('languages')
local KB={}
KB.VERSION=1
KB.COLS={'subject','item','tag','level','ok_days','last_ok_day','last_tap_day','fired','shown','last_shown','last_tap','tap_days',
    'last_check','miss_at','mark','mark_at','mark_why','last_lookup','answer','answer_at','answer_band','seqs'}
local REQUIRED={'subject','ok_days','last_ok_day','last_tap_day','shown','last_shown','last_tap','tap_days','last_check','tag','mark','mark_at','seqs'}

-- JSON null arrives as a sentinel (userdata or function) in some decoders: it is the rule's nil.
local function nul(v) local t=type(v);if t=='number' or t=='string' or t=='boolean' or t=='table' then return v end return nil end
local function num(v) v=nul(v);if type(v)=='number' and v==v and v~=math.huge and v~=-math.huge then return v end return nil end

-- Days since 1970-01-01 of a civil date (no time zone, no clock).
function KB.civilDays(y,m,d)
    if m<=2 then y=y-1 end
    local era=math.floor(y/400)
    local yoe=y-era*400
    local doy=math.floor((153*(m+(m>2 and -3 or 9))+2)/5)+d-1
    local doe=yoe*365+math.floor(yoe/4)-math.floor(yoe/100)+doy
    return era*146097+doe-719468
end
-- The end of a learning day: 04:00 local the next day (Core.learningDay starts a day at 04:00). With a fixed UTC offset in
-- seconds (local = UTC + offset), pure; without one, the device's own zone, so a daylight-saving change is right.
function KB.dayEnd(day,offset)
    local y,m,d=tostring(day):match('^(%d%d%d%d)-(%d%d)-(%d%d)$')
    if not y then return nil end
    y,m,d=tonumber(y),tonumber(m),tonumber(d)
    if offset then return (KB.civilDays(y,m,d)+1)*86400+4*3600-offset end
    return os.time({year=y,month=m,day=d+1,hour=4})
end

-- The language alternation of a sense key is the registry's.
local function langSet()
    local set={};for _,code in ipairs(Languages.order) do set[code]=true end
    return set
end
-- A sense key the translator gives a subject (`<lang>:<english>|<target>`, registry language, 1-200 chars a side, no control
-- characters or bars, no space in the English part: a phrase or sentence card is device-only). A `#rev` suffix is not part of it.
function KB.localKey(key)
    if type(key)~='string' then return true end
    local k=key:gsub('#rev$','')
    local lang,english,target=k:match('^(%a+):([^|]*)|([^|]*)$')
    if not lang or not langSet()[lang] then return true end
    for _,part in ipairs({english,target}) do
        if #part<1 or #part>200 or part:find('[%z\1-\31\127]') then return true end
    end
    if english:find(' ',1,true) then return true end
    return false
end

local function validLemma(l) return type(l)=='string' and #l<=200 and l:match('^[a-z]+|[^|%c]+$')~=nil end

-- A row (named fields, as KB.rowOf makes it) -> the sense the views read, or nil when the row holds no reading evidence
-- (a mark-only or answer-only subject). `last_ok` is the end of `last_ok_day`; a word with days but no day is never fresh.
-- `seen` is `shown`, `lemma` is `tag`. opts.offset: a fixed UTC offset in seconds (tests, the shared fixture).
function KB.sensesFromRow(row,opts)
    if type(row)~='table' then return nil end
    local offset=opts and opts.offset
    local shown,ok_days=num(row.shown) or 0,num(row.ok_days) or 0
    local last_shown,last_tap,last_check=num(row.last_shown),num(row.last_tap),num(row.last_check)
    if shown<=0 and ok_days<=0 and not last_shown and not last_tap and not last_check then return nil end
    local ok_day,tap_day=nul(row.last_ok_day),nul(row.last_tap_day)
    local s={seen=shown,ok_days=ok_days,tap_days=num(row.tap_days) or 0,days=0,taps=0}
    if type(ok_day)=='string' then s.last_ok_day=ok_day;s.last_ok=KB.dayEnd(ok_day,offset) end
    if type(tap_day)=='string' then s.last_tap_day=tap_day end
    s.last_seen=last_shown;s.last_tap=last_tap;s.last_check=last_check
    local tag=nul(row.tag)
    if validLemma(tag) then s.lemma=tag end
    return s
end

-- The row array of the endpoint -> a table by column name.
function KB.rowOf(cols,arr)
    local row={}
    for i,name in ipairs(cols) do row[name]=nul(arr[i]) end
    return row
end

-- The marked keys of a row: {lang, key without language, at} when mark = 1, else nil (0 and NULL are not marked).
function KB.markOf(row)
    if num(row.mark)~=1 then return nil end
    local subject=nul(row.subject)
    if type(subject)~='string' then return nil end
    local lang,key=subject:match('^kindle:(%a+):(.+)$')
    if not lang then return nil end
    return lang,key,num(row.mark_at) or 0
end

-- A response of GET /v1/knowledge/base, checked. Returns {v,as_of,through,cols,rows} or nil. Extra columns are ignored, a
-- missing required one refuses the response (a column cannot be guessed).
function KB.check(resp)
    if type(resp)~='table' or resp.v~=KB.VERSION then return nil,'version' end
    local as_of=num(resp.as_of)
    if not as_of or type(resp.through)~='table' or type(resp.cols)~='table' or type(resp.rows)~='table' then return nil,'shape' end
    local have={};for _,c in ipairs(resp.cols) do have[c]=true end
    for _,c in ipairs(REQUIRED) do if not have[c] then return nil,'column '..c end end
    return {v=KB.VERSION,as_of=as_of,through=resp.through,cols=resp.cols,rows=resp.rows}
end

local Base={};Base.__index=Base
-- storage: {read()->table|nil, write(table)}; nil: knowledge-base.json beside knowledge.json.
function KB.new(storage)
    if not storage then
        local JSON=require('json');local util=require('util')
        local dir=require('datastorage'):getSettingsDir()..'/languageexposure';util.makePath(dir)
        local path=dir..'/knowledge-base.json'
        local File=require('safe_file')
        storage={read=function()
            local raw=File.read(path);if not raw then return end
            local ok,value=pcall(JSON.decode,raw)
            if ok and type(value)=='table' then return value end
            File.quarantine(path)
        end,write=function(held) File.write(path,JSON.encode(held)) end}
    end
    local held=storage.read()
    if held~=nil then
        local r=KB.check(held)
        if r then
            r.etag=type(held.etag)=='string' and held.etag or nil;r.fetched_at=num(held.fetched_at)
            r.through=W.advance({},r.through)
            held=r
        else held=nil end
    end
    return setmetatable({storage=storage,held=held},Base)
end
-- Take a response in: an older `as_of` than the held one is ignored (G2), and `through` is the per-client maximum of the two
-- (W.advance), so a reordered or repeated response never moves it back. meta={etag=,now=}. Returns the held copy, or nil and why.
function Base:accept(resp,meta)
    local r,why=KB.check(resp)
    if not r then return nil,why end
    local held=self.held
    if held and r.as_of<held.as_of then return nil,'stale' end
    r.through=W.advance(held and held.through,r.through)
    r.etag=meta and meta.etag or nil;r.fetched_at=meta and meta.now or os.time()
    self.held=r
    return r
end
function Base:save() return pcall(self.storage.write,self.held) end
function Base:through() return self.held and self.held.through or {} end
-- Each row as a table by column name (a generator: for row in base:each() do ... end).
function Base:each()
    local held=self.held
    local i=0
    return function()
        if not held then return nil end
        i=i+1
        local arr=held.rows[i]
        if arr==nil then return nil end
        return KB.rowOf(held.cols,arr)
    end
end

return KB
