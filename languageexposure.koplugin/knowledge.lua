-- What reading teaches: every translated word you see on a page, and whether
-- you tapped it. One store across all books (a word learned in one book is
-- known in the next). It decides which words appear, how many, and when a
-- word is ready for the harder reverse card; the autopilot keeps its own
-- small state here too (state.auto), so what it learned survives restarts.
--
-- Per sense ("fr:word|translation"): seen (page views), days (distinct
-- learning days seen), ok_days (distinct days seen without a tap), last_ok,
-- taps, tap_days (distinct days tapped), last_tap, last_seen, books (md5 set).
-- A tap halves ok_days: one tap is weak evidence, so it doesn't wipe the word.
-- Recognition fades: a recognised word unseen for 21 days (doubling with each
-- good day past 4) counts as learning again until it's seen again.
local Core=require('exposure_core')
local Rule=require('recognition')
local K={};K.__index=K
K.RECOGNISED=Rule.RECOGNISED -- seen on 4 different days without needing a tap (recognition.lua)
K.MASTERED=8      -- fades out of reading to make room for newer words
K.MIN_SECONDS=3   -- a page flipped past faster than this was not read
K.LONG_SECONDS=600 -- longer than this still counts, but not as reading pace
local WINDOW=40   -- recent exposures per language, studied and unstudied apart
local MIN_RATE=20 -- exposures needed before a language's tap rate counts
local MIN_KIND=10 -- ... and before a studied/unstudied rate counts
local LOOKUPS=200
local PACE_PAGES=60

local function langOf(key) return type(key)=='string' and key:match('^(%a+):') or nil end
local function median(list)
    if #list==0 then return nil end
    local copy={};for i,v in ipairs(list) do copy[i]=v end
    table.sort(copy)
    local n=#copy
    return n%2==1 and copy[(n+1)/2] or (copy[n/2]+copy[n/2+1])/2
end

-- DELETE-BY 2027-01-31 plan-2 knowledge_v1_migrate: version-1 knowledge state is gone once every Kindle is on a version-2 update
-- Version 1 kept a single streak (reset by a tap) and one pooled tap window.
local function migrate(state)
    if type(state)~='table' or type(state.senses)~='table' then return nil end
    if state.version==2 then return state end
    if state.version~=1 then return nil end
    for _,s in pairs(state.senses) do
        if type(s)=='table' then
            s.ok_days=s.streak or 0;s.streak=nil
            if s.ok_days>0 then s.last_ok=s.last_seen end
            s.tap_days=(s.taps or 0)>0 and 1 or 0
        end
    end
    -- The old window didn't record languages; start the per-language ones fresh.
    state.recent={};state.version=2
    return state
end

function K.new(storage)
    if not storage then
        local JSON=require('json');local util=require('util');local ffi=require('ffi/util')
        local dir=require('datastorage'):getSettingsDir()..'/languageexposure';util.makePath(dir)
        local path=dir..'/knowledge.json'
        local File=require('safe_file')
        storage={read=function()
            local raw=File.read(path);if not raw then return end
            local ok,value=pcall(JSON.decode,raw)
            if ok and type(value)=='table' then return value end
            -- Unreadable: moved aside, never overwritten by a fresh empty record.
            File.quarantine(path)
        end,write=function(state) File.write(path,JSON.encode(state)) end}
    end
    local raw=storage.read()
    local was=type(raw)=='table' and raw.version or nil
    local state=migrate(raw) or {version=2,senses={}}
    for _,field in ipairs({'recent','pace','lookups','auto','dose','familiar','lke'}) do
        if type(state[field])~='table' then state[field]={} end
    end
    if type(state.pace.pages)~='table' then state.pace.pages={} end
    if type(state.pace.days)~='table' then state.pace.days={} end
    local k=setmetatable({storage=storage,state=state,dirty=was~=2},K)
    if k:prune() then k.dirty=true end
    return k
end
-- Words not met for a year and never recognised are forgotten (the file is
-- rewritten whole and summarised on page turns, so it must not grow forever).
K.FORGET_DAYS=365
function K:prune(now)
    now=now or os.time()
    local removed=false
    for key,s in pairs(self.state.senses) do
        if type(s)~='table' or (now-(tonumber(s.last_seen) or 0)>K.FORGET_DAYS*86400 and (tonumber(s.ok_days) or 0)<K.RECOGNISED) then
            self.state.senses[key]=nil;removed=true
        end
    end
    for key,d in pairs(self.state.dose or {}) do
        if type(d)~='table' or now-(tonumber(d.last) or 0)>K.FORGET_DAYS*86400 then self.state.dose[key]=nil;removed=true end
    end
    return removed
end

function K:get(key) return self.state.senses[key] end
-- Every change bumps the revision: the relay upload is skipped while it stands still.
function K:touch() self.dirty=true;self.revision=(self.revision or 0)+1 end
-- The autopilot's own state, saved with the knowledge.
function K:auto() return self.state.auto end

-- Recent enough that recognition still holds.
function K.fresh(s,now)
    local days=(s.ok_days or 0)
    return (now or os.time())-(s.last_ok or 0)<21*86400*2^(days-K.RECOGNISED)
end

-- Every change to the record is an EVENT (see K.apply): the methods below
-- build one and apply it through the single reducer, K.apply(state,event),
-- which is also what the multi-device sync replays (pulled state + pending
-- events, knowledge_journal.lua / knowledge_sync.lua). Reducers use the
-- event's own `day` (the learning day of `at`) and `at`: no time zone and no
-- clock inside them.
function K.validLemma(l) return type(l)=='string' and #l<=200 and l:match('^[a-z]+|[^|%c]+$')~=nil end

-- Calendar arithmetic on "YYYY-MM-DD" days, with no time zone or clock.
local function civilDays(y,m,d)
    if m<=2 then y=y-1 end
    local era=math.floor(y/400)
    local yoe=y-era*400
    local doy=math.floor((153*(m+(m>2 and -3 or 9))+2)/5)+d-1
    local doe=yoe*365+math.floor(yoe/4)-math.floor(yoe/100)+doy
    return era*146097+doe-719468
end
local function civilFromDays(z)
    z=z+719468
    local era=math.floor(z/146097)
    local doe=z-era*146097
    local yoe=math.floor((doe-math.floor(doe/1460)+math.floor(doe/36524)-math.floor(doe/146096))/365)
    local y=yoe+era*400
    local doy=doe-(365*yoe+math.floor(yoe/4)-math.floor(yoe/100))
    local mp=math.floor((5*doy+2)/153)
    local d=doy-math.floor((153*mp+2)/5)+1
    local m=mp+(mp<10 and 3 or -9)
    if m<=2 then y=y+1 end
    return y,m,d
end
function K.dayMinus(day,n)
    local y,m,d=tostring(day):match('^(%d+)-(%d+)-(%d+)$')
    if not y then return day end
    return string.format('%04d-%02d-%02d',civilFromDays(civilDays(tonumber(y),tonumber(m),tonumber(d))-n))
end

local function ensure(state)
    for _,f in ipairs({'senses','recent','lookups','dose','familiar'}) do if type(state[f])~='table' then state[f]={} end end
    if type(state.pace)~='table' then state.pace={} end
    if type(state.pace.pages)~='table' then state.pace.pages={} end
    if type(state.pace.days)~='table' then state.pace.days={} end
end
local function doseOf(state,key)
    if type(state.dose)~='table' then state.dose={} end
    local d=state.dose[key]
    if type(d)~='table' then d={offers=0,engine=0};state.dose[key]=d end
    d.offers=tonumber(d.offers) or 0;d.engine=tonumber(d.engine) or 0
    return d
end
local function setOf(list)
    local set={}
    for _,v in ipairs(type(list)=='table' and list or {}) do set[v]=true end
    return set
end

local OPS={}
-- page: shown (list of keys), tapped (list), md5?, seconds, studied (list),
-- lemmas ({key=lemma}), engine (bool). A page flipped past faster than
-- MIN_SECONDS, with no tap, was not read.
function OPS.page(state,e,opts)
    local shown=type(e.shown)=='table' and e.shown or {}
    local tapped,studied=setOf(e.tapped),setOf(e.studied)
    local lemmas=type(e.lemmas)=='table' and e.lemmas or {}
    if (tonumber(e.seconds) or 0)<K.MIN_SECONDS and not next(tapped) then return false end
    local now,today,md5=e.at,e.day,e.md5
    -- Plan 2 (reducer split). opts.replay: the overlay of a base apply, the PER-KEY part only (the fields LKE holds: seen, the rule,
    -- the last times, tap_days, lemma; times only ever move forward, so a row met twice changes nothing) and only for the keys
    -- opts.keep admits. The totals part (recent windows, dose, device-only counters) runs once, at K:event, and is never replayed.
    -- opts.device: run by this device's K:event (not the relay's replay of the Mac reader's rows, which keeps the shared parity fixture)
    local replay=opts and opts.replay
    local keep=opts and opts.keep
    local counted,changed={},false
    for _,key in ipairs(shown) do
        if not counted[key] and (not keep or keep(key)) then
            counted[key]=true
            local s=state.senses[key] or {seen=0,days=0,ok_days=0,taps=0,tap_days=0}
            if opts and opts.device then
                -- the dose keeps its own running totals (seeded from the record the first time), so the record's seen/taps
                -- can come from LKE without moving what the experiments measure
                local d=doseOf(state,key)
                if d.seen==nil then d.seen=tonumber(s.seen) or 0;d.taps=tonumber(s.taps) or 0 end
                d.seen=d.seen+1;if tapped[key] then d.taps=(d.taps or 0)+1 end
                d.last=now
            end
            s.seen=s.seen+1
            if not replay and s.last_day~=today then s.days=s.days+1 end
            -- The recognition rule is recognition.lua (shared fixture with the engine); the counters around it stay here.
            if tapped[key] then
                if not replay then s.taps=s.taps+1 end
                s.last_tap=replay and math.max(s.last_tap or 0,now) or now
                if Rule.applyToSense(s,{kind='tapped',day=today,at=now}) then s.tap_days=(s.tap_days or 0)+1 end
            else
                s.last_ok=replay and math.max(s.last_ok or 0,now) or now
                Rule.applyToSense(s,{kind='shown',day=today,at=now})
            end
            if not replay then s.last_day=today end
            s.last_seen=replay and math.max(s.last_seen or 0,now) or now
            if not replay and md5 then s.books=s.books or {};s.books[md5]=true end
            if K.validLemma(lemmas[key]) then s.lemma=lemmas[key] end
            state.senses[key]=s
            if not replay then
                if e.engine then local d=doseOf(state,key);d.engine=d.engine+1;d.last=now end
                local lang=langOf(key)
                if lang then
                    local r=state.recent[lang] or {studied={},unstudied={}}
                    r.studied=r.studied or {};r.unstudied=r.unstudied or {}
                    state.recent[lang]=r
                    local list=studied[key] and r.studied or r.unstudied
                    list[#list+1]=tapped[key] and 1 or 0
                    while #list>WINDOW do table.remove(list,1) end
                end
            end
            changed=true
        end
    end
    return changed
end
-- the language books: the word was shown with English help. Counted once a day.
function OPS.helped(state,e,opts)
    if type(e.key)~='string' then return false end
    local replay=opts and opts.replay
    if opts and opts.keep and not opts.keep(e.key) then return false end
    local s=state.senses[e.key] or {seen=0,days=0,ok_days=0,taps=0,tap_days=0}
    if not replay and s.last_help_day~=e.day then s.help_days=(s.help_days or 0)+1;s.last_help_day=e.day end
    s.last_seen=replay and math.max(s.last_seen or 0,e.at) or e.at
    if not replay and e.md5 then s.books=s.books or {};s.books[e.md5]=true end
    state.senses[e.key]=s
    return true
end
-- A surprise check: a miss starts the word over (a tap would, and more: its
-- untapped days go back to zero).
function OPS.check(state,e,opts)
    local replay=opts and opts.replay
    if opts and opts.keep and not opts.keep(e.key) then return false end
    local s=state.senses[e.key]
    if not s then return false end
    if not replay then s.checks=(s.checks or 0)+1 end
    s.last_check=replay and math.max(s.last_check or 0,e.at) or e.at
    if e.ok then if not replay then s.checks_ok=(s.checks_ok or 0)+1 end
    else Rule.applyToSense(s,{kind='check_fail',day=e.day,at=e.at});s.last_tap=replay and math.max(s.last_tap or 0,e.at) or e.at end
    return true
end
-- A dictionary look-up (newest last), with the learning days it was looked up
-- on (up to 7): on two different days it is worth a card.
function OPS.lookup(state,e)
    local word=e.word
    if type(word)~='string' or not word:match('^[A-Za-z]+$') then return false end
    word=word:lower()
    local list=state.lookups
    local days={}
    for i=#list,1,-1 do
        if list[i].word==word and list[i].lang==e.lang then
            if type(list[i].days)=='table' then days=list[i].days end
            table.remove(list,i)
        end
    end
    local seen=false
    for _,d in ipairs(days) do if d==e.day then seen=true end end
    if not seen then days[#days+1]=e.day end
    while #days>7 do table.remove(days,1) end
    list[#list+1]={word=word,lang=e.lang,md5=e.md5,at=e.at,days=days}
    while #list>LOOKUPS do table.remove(list,1) end
    return true
end
-- A vocabulary-test answer (plan 1 K3): one row per word, {lang, test, word, english, band, fake, yes, fa}. The test itself is gone (plan 5
-- section 8: the unit pretest does its job), but rows already journaled on a device still replay and reach the engine, so the op stays:
-- evidence for the engine only, the reducer changes nothing.
function OPS.vocab(state,e)
    return type(e.lang)=='string' and type(e.word)=='string' and type(e.yes)=='boolean'
end
-- The record of one sense as of the first start of a build that journals it (plan 1 K4): evidence for nothing, a SEED for
-- the engine's recognition rule, which then runs only on the rows after it (so a word with 3 good days needs one more).
function OPS.legacy(state,e) return type(e.key)=='string' and type(e.lang)=='string' end
-- Offered in English to recall (the experiments' dose).
function OPS.offered(state,e)
    if type(e.key)~='string' then return false end
    local d=doseOf(state,e.key)
    d.offers=d.offers+1;d.last=e.at
    if e.engine then d.engine=d.engine+1 end
    return true
end
-- How long a page was read, how many words it had and whether it showed
-- translations: the reading pace the autopilot compares against.
function OPS.pace(state,e)
    local seconds=tonumber(e.seconds) or 0
    if seconds<K.MIN_SECONDS then return false end
    local pace=state.pace
    pace.days[e.day]=(pace.days[e.day] or 0)+1
    -- Two weeks of daily page counts is enough.
    local oldest=K.dayMinus(e.day,14)
    for day in pairs(pace.days) do if day<oldest then pace.days[day]=nil end end
    if seconds<=K.LONG_SECONDS then
        pace.pages[#pace.pages+1]={at=e.at,sec=seconds,words=tonumber(e.words) or 0,shown=(tonumber(e.overlays) or 0)>0,
            taps=(tonumber(e.taps) or 0)>0 or nil}
        while #pace.pages>PACE_PAGES do table.remove(pace.pages,1) end
    end
    return true
end
-- "I know this": state.familiar[lang][key] = when it was marked, or removed.
-- (key is the sense without its language: "word|translation".)
function OPS.familiar(state,e)
    if type(e.lang)~='string' or type(e.key)~='string' then return false end
    local set=state.familiar[e.lang]
    if type(set)~='table' then set={};state.familiar[e.lang]=set end
    if e.on then set[e.key]=e.at else set[e.key]=nil end
    return true
end

-- Kept so a journal that already holds an adjust row (an older build's catch-up) still replays: events the relay refused for good (update 45 and before sent a page with no tap as
-- `tapped:{}`, which the relay read as "not a list") are gone from the journal, so the record and the
-- relay's replay of it drifted apart. The Kindle sends the difference as one `adjust` per word: counters
-- as signed deltas, last_* times and days as "at least", lemma, books. Deltas (not absolute values)
-- so another device's events for the same word still add up. d={seen,taps,days,ok_days,tap_days},
-- last={last_ok,last_tap,last_seen}, days={last_day,last_ok_day,last_tap_day}, lemma, books (list of md5).
K.ADJUST_COUNTERS={'seen','taps','days','ok_days','tap_days'}
K.ADJUST_TIMES={'last_ok','last_tap','last_seen'}
K.ADJUST_DAYS={'last_day','last_ok_day','last_tap_day'}
function OPS.adjust(state,e)
    if type(e.key)~='string' then return false end
    local s=state.senses[e.key] or {seen=0,days=0,ok_days=0,taps=0,tap_days=0}
    local d=type(e.d)=='table' and e.d or {}
    for _,f in ipairs(K.ADJUST_COUNTERS) do
        local n=tonumber(d[f])
        if n and n==math.floor(n) then s[f]=math.max(0,(tonumber(s[f]) or 0)+n) end
    end
    local last=type(e.last)=='table' and e.last or {}
    for _,f in ipairs(K.ADJUST_TIMES) do
        local t=tonumber(last[f])
        if t and t>(tonumber(s[f]) or 0) then s[f]=t end
    end
    local days=type(e.days)=='table' and e.days or {}
    for _,f in ipairs(K.ADJUST_DAYS) do
        local v=days[f]
        if type(v)=='string' and v:match('^%d%d%d%d%-%d%d%-%d%d$') and v>(type(s[f])=='string' and s[f] or '') then s[f]=v end
    end
    if K.validLemma(e.lemma) then s.lemma=e.lemma end
    if type(e.books)=='table' then
        for _,md5 in ipairs(e.books) do
            if type(md5)=='string' and #md5<=64 then s.books=s.books or {};s.books[md5]=true end
        end
    end
    state.senses[e.key]=s
    return true
end

-- unit_step: one answer or presentation of a unit step, or a Later (units_store.lua). It changes nothing in the known-words record;
-- it is an event so that it rides the same never-lose, never-duplicate journal to the relay and the engine (the relay stores the
-- row as it is; the engine's journal translator turns it into evidence). Only a well-formed row is accepted.
K.UNIT_KINDS={exposed=true,checked=true,recalled=true,produced=true,later=true}
function OPS.unit_step(state,e)
    if type(e.lang)~='string' or #e.lang>16 or not K.UNIT_KINDS[e.kind] then return false end
    if e.kind=='later' then return type(e.unit)=='string' end
    return type(e.item)=='string' and #e.item<=300 and type(e.context)=='table'
end

-- unit_flag: "this looks wrong" on a unit item (units_store.lua S:flag): {lang, item, note?, context={unit, via, step?, v}}. Like unit_step it
-- changes nothing in the known-words record and only rides the journal (the engine turns it into a content_flags row).
function OPS.unit_flag(state,e)
    if type(e.lang)~='string' or #e.lang>16 or type(e.item)~='string' or #e.item>300 or e.kind~=nil or e.outcome~=nil then return false end
    local c=e.context
    if type(c)~='table' or type(c.unit)~='string' or type(c.via)~='string' or type(c.v)~='number' or c.v%1~=0 then return false end
    return e.note==nil or type(e.note)=='string'
end

-- Apply one event to a knowledge state (a plain table). Returns whether it
-- changed anything. No clock, no time zone, no storage: the same function
-- builds the record on the Kindle, replays the relay's merged state here
-- and is ported to TypeScript (relay/src/knowledge_replay.ts).
K.OPS=OPS
function K.apply(state,event,opts)
    if type(state)~='table' or type(event)~='table' then return false end
    local op=OPS[event.op]
    if not op then return false end
    ensure(state)
    return op(state,event,opts)==true
end
-- `events`: a list, or a function(emit) that calls emit(event) for each (the journal streams a segment at a time).
function K.replay(state,events,opts)
    if type(events)=='function' then
        events(function(e) pcall(K.apply,state,e,opts) end)
        return state
    end
    for _,e in ipairs(events or {}) do pcall(K.apply,state,e,opts) end
    return state
end

-- Build, apply and journal one event from a method below. `at` is the time
-- of the change; `day` its learning day. The journal (if attached) numbers
-- the event and keeps it until the relay has it; a journal failure never
-- loses the change itself.
function K:event(op,at,fields)
    local e=fields or {}
    e.op=op;e.at=at;e.day=Core.learningDay(at)
    if not K.apply(self.state,e,{device=true}) then return false end
    self:touch()
    if self.journal then self:journalEvent(e) end
    return true
end

-- A journal that cannot take a row (a full disk, a meta that cannot be written) does not lose it: the row waits here, oldest
-- first, and goes in before the next event and at every flush. (The journal itself keeps a row in the open segment when only
-- its roll to the next one failed, so this queue is for a journal that cannot write at all.) A row that never gets in is also
-- covered by the shadow comparison, which journals `adjust` events for what the relay's record lacks.
K.BACKLOG_MAX=5000
function K:drainJournal()
    local j,queue=self.journal,self.journal_backlog
    if not j or not queue then return true end
    while #queue>0 do
        local ok,err=pcall(j.append,j,queue[1])
        if not ok then self.journal_error=tostring(err);self.journal_errors=(self.journal_errors or 0)+1;return false end
        table.remove(queue,1)
    end
    return true
end
function K:journalEvent(e)
    self.journal_backlog=self.journal_backlog or {}
    local queue=self.journal_backlog
    queue[#queue+1]=e
    if #queue>K.BACKLOG_MAX then table.remove(queue,1);self.journal_dropped=(self.journal_dropped or 0)+1 end
    return self:drainJournal()
end

-- A page was on screen: `shown` is a list of card keys drawn on it, `tapped`
-- a set of keys the reader tapped while it was up, `studied` a set of keys
-- that have a studied card (their taps are tracked apart from new words).
-- lemmas (optional): {[key]="english base|french base"} from the pack entries:
-- every form of a word ("sighed", "sighs", "soupirer") then counts for the others.
function K:page(shown,tapped,md5,seconds,now,studied,lemmas,engine)
    now=now or os.time()
    tapped=tapped or {};studied=studied or {};lemmas=lemmas or {}
    if (seconds or 0)<K.MIN_SECONDS and not next(tapped) then return end
    local tapped_list,studied_list,lemma_map,in_shown={},{},{},{}
    for _,key in ipairs(shown) do in_shown[key]=true end
    for key,on in pairs(tapped) do if on then tapped_list[#tapped_list+1]=key end end
    table.sort(tapped_list)
    for key,on in pairs(studied) do if on and in_shown[key] then studied_list[#studied_list+1]=key end end
    table.sort(studied_list)
    for key in pairs(in_shown) do if K.validLemma(lemmas[key]) then lemma_map[key]=lemmas[key] end end
    -- An empty list is left out: JSON writes an empty Lua table as {} and the relay refused a page whose
    -- `tapped` was not a list (every page with no tap, update 45 and before).
    local fields={shown=shown,tapped=next(tapped_list) and tapped_list or nil,md5=md5,seconds=seconds or 0,
        studied=next(studied_list) and studied_list or nil,
        lemmas=next(lemma_map) and lemma_map or nil,engine=engine and true or false}
    for _,part in ipairs(K.splitPage(fields)) do self:event('page',now,part) end
end

-- The relay keeps a row up to 64 KB (relay/src/journal_validate.ts MAX_ROW_BYTES). A page whose row would pass K.MAX_ROW_BYTES (a
-- very long page, a big lemma map) goes out as several rows, each with its share of the shown keys, so every key still counts
-- once: the reducer treats the keys of a page independently. `tapped`, `studied` and `lemmas` follow their keys. A page read for
-- less than MIN_SECONDS counts only because it has a tap, so a part without a tap carries MIN_SECONDS (it is the same page).
K.MAX_ROW_BYTES=60000
local function encodedSize(row)
    local okj,json=pcall(require,'json')
    local ok,text=pcall(function() return json.encode(row) end)
    return okj and ok and #text or 0
end
function K.splitPage(fields,limit)
    limit=limit or K.MAX_ROW_BYTES
    -- (an id, at, day and op are added to the row: 120 bytes)
    if encodedSize(fields)+120<=limit then return {fields} end
    local out={}
    local function part(keys,first)
        local inKeys={};for _,k in ipairs(keys) do inKeys[k]=true end
        local row={shown=keys,md5=fields.md5,seconds=fields.seconds,engine=fields.engine}
        for _,f in ipairs({'tapped','studied'}) do
            local list={}
            -- (a tapped key that is not on the page changes nothing but still makes a short page count: it stays with the first part)
            for _,k in ipairs(fields[f] or {}) do if inKeys[k] or (first and f=='tapped') then list[#list+1]=k end end
            row[f]=next(list) and list or nil
        end
        local lemmas
        for k,l in pairs(fields.lemmas or {}) do if inKeys[k] then lemmas=lemmas or {};lemmas[k]=l end end
        row.lemmas=lemmas
        if (tonumber(fields.seconds) or 0)<K.MIN_SECONDS and fields.tapped and not row.tapped then row.seconds=K.MIN_SECONDS end
        return row
    end
    local function emit(keys,first)
        local row=part(keys,first)
        if #keys<=1 or encodedSize(row)+120<=limit then out[#out+1]=row;return end
        local mid=math.floor(#keys/2)
        local a,b={},{}
        for i,k in ipairs(keys) do if i<=mid then a[#a+1]=k else b[#b+1]=k end end
        emit(a,first);emit(b,false)
    end
    emit(fields.shown,true)
    return out
end

-- What the experiments need to know about each word between its card
-- reviews (experiments.lua): how often it was offered in English to recall
-- (on screen long enough to read), and how many of its reads and offers were
-- on our own reading engine. Running totals: every card answer carries them
-- (K:dose), so the reviews' differences give what happened in between.
function K:doseOf(key) return doseOf(self.state,key) end
function K:offered(key,now,engine)
    self:event('offered',now or os.time(),{key=key,engine=engine and true or false})
end
-- {seen=, taps=, offers=, engine=}: numbers only (never nil: sent to the relay).
function K:dose(key)
    local s=self.state.senses[key] or {}
    local d=type(self.state.dose)=='table' and self.state.dose[key]
    if type(d)~='table' then d={} end
    -- the dose's own running totals (plan 2: the record's seen/taps may come from LKE); an older record's come from the sense
    return {seen=tonumber(d.seen) or tonumber(s.seen) or 0,taps=tonumber(d.taps) or tonumber(s.taps) or 0,
        offers=tonumber(d.offers) or 0,engine=tonumber(d.engine) or 0}
end

-- A reverse book (a book written in the language being learned): the word was shown with English help
-- (source_book.lua today). Counted once a day; the help fades after a few days. The row carries the key's own
-- language, whatever it is: the engine records an exposure with help, never a recognition.
function K:helped(key,md5,now)
    self:event('helped',now or os.time(),{key=key,md5=md5,lang=langOf(key)})
end

-- A surprise check: asked about a word the record counts as learned, the
-- reader said whether they really knew it. A miss starts the word over (as a
-- tap would, and more: its untapped days go back to zero).
K.CHECK_AGAIN_DAYS=14
function K:check(key,ok,now)
    if not self.state.senses[key] then return end
    self:event('check',now or os.time(),{key=key,ok=ok and true or false})
end
-- "I know this" marked or taken back (lang, and the sense without it).
-- Journaled at the action (plan 1 K6), with why: 'user' (manual mark) or 'tapped' (the autopilot took it back
-- after taps); never from a diff of the lists.
function K:markKnown(lang,key,on,now,why)
    return self:event('familiar',now or os.time(),{lang=lang,key=key,on=on and true or false,why=why})
end
-- The word to check next: one the record counts as on its way or learned
-- (read untapped on 2+ days), seen in the last 60 days, not checked in two
-- weeks; the most-trusted first (that is where a wrong count costs most).
-- langs: set of language codes allowed.
function K:checkable(langs,now)
    now=now or os.time()
    local best,best_s
    for key,s in pairs(self.state.senses) do
        local lang=langOf(key)
        if lang and langs[lang] and (s.ok_days or 0)>=2 and now-(s.last_seen or 0)<60*86400
            and now-(s.last_check or 0)>=K.CHECK_AGAIN_DAYS*86400 and not (key:match('^%a+:([^|]*)') or ' '):find(' ',1,true) then
            if not best or (s.ok_days>best_s.ok_days) or (s.ok_days==best_s.ok_days and (s.last_check or 0)<(best_s.last_check or 0))
                or (s.ok_days==best_s.ok_days and (s.last_check or 0)==(best_s.last_check or 0) and key<best) then
                best,best_s=key,s
            end
        end
    end
    return best
end

-- How long a page was read, how many words it had and whether it showed
-- translations: the reading pace the autopilot compares against.
function K:pageTime(seconds,words,overlays,now,taps)
    if (seconds or 0)<K.MIN_SECONDS then return end
    self:event('pace',now or os.time(),{seconds=seconds,words=words or 0,overlays=overlays or 0,taps=taps or 0})
end

-- words_per_page and sec_per_page: medians of recent pages; pages_per_day:
-- average over the days read in the last week. baseline/translated: median
-- seconds on English-only pages vs. the last 20 pages with translations.
function K:pace(now)
    now=now or os.time()
    local pages=self.state.pace.pages
    -- baseline/translated: seconds a word (short pages, chapter ends and title
    -- pages, no longer pass for fast reading), on pages read straight through:
    -- time in a word card is looking up, not reading.
    local words,secs,plain,shown={},{},{},{}
    for _,p in ipairs(pages) do
        if (p.words or 0)>0 then words[#words+1]=p.words end
        secs[#secs+1]=p.sec
        if (p.words or 0)>=20 and not p.taps then
            local per=p.sec/p.words
            if p.shown then shown[#shown+1]=per else plain[#plain+1]=per end
        end
    end
    while #shown>20 do table.remove(shown,1) end
    local total,active=0,0
    local today=Core.learningDay(now)
    for i=0,6 do
        local n=self.state.pace.days[Core.dayBefore(today,i)]
        if n then total=total+n;active=active+1 end
    end
    return {words_per_page=median(words),sec_per_page=median(secs),
        pages_per_day=active>0 and math.floor(total/active*10+0.5)/10 or nil,
        baseline=#plain>=5 and median(plain) or nil,translated=#shown>=10 and median(shown) or nil}
end

-- A word looked up in the dictionary (not in the book's prepared words).
-- A dictionary look-up (newest last). The learning days it was looked up on
-- are kept (up to 7): looked up on two different days, it is worth a card.
-- `shown` (plan 1 K2): what the dictionary showed, so the engine can name the TARGET-language item that was looked up:
-- {target=<the translation shown>, lemma=<English base form>, gloss=, pos=}. A row without `target` (older builds) is
-- evidence of nothing but the English word. The same for every language: `lang` is whatever language the card was for.
function K:lookup(word,lang,md5,now,shown)
    if type(word)~='string' or not word:match('^[A-Za-z]+$') then return end
    local fields={word=word,lang=lang,md5=md5}
    if type(shown)=='table' then
        for _,f in ipairs({'target','lemma','gloss','pos'}) do
            local v=shown[f]
            if type(v)=='string' and v~='' and #v<=200 then fields[f]=v end
        end
    end
    self:event('lookup',now or os.time(),fields)
end
-- One `legacy` row per sense in the record, once (a flag in state.auto, saved with the record; a crash between the rows
-- and the flag only repeats them, and the engine keeps the newest row per word). Returns how many rows it wrote.
-- {op='legacy', lang, key, ok_days, last_ok_day, last_tap_day, mastered, seen, lemma, last_seen, last_tap, tap_days,
-- last_check, help_days}: the engine's rule starts from these, and seen/lemma keep exposure totals for words not read since.
function K:legacySeed(now)
    now=now or os.time()
    if not self.journal then return 0 end
    self.state.auto=type(self.state.auto)=='table' and self.state.auto or {}
    if self.state.auto.legacy_journal then return 0 end
    local keys={}
    for key,s in pairs(self.state.senses) do if type(s)=='table' and langOf(key) then keys[#keys+1]=key end end
    table.sort(keys)
    local n=0
    for _,key in ipairs(keys) do
        local s=self.state.senses[key]
        local ok_m,mastered=pcall(self.mastered,self,key,now,s.lemma)
        local fields={lang=langOf(key),key=key,ok_days=s.ok_days or 0,last_ok_day=s.last_ok_day,last_tap_day=s.last_tap_day,
            mastered=ok_m and mastered==true or nil,seen=s.seen,lemma=K.validLemma(s.lemma) and s.lemma or nil,
            last_seen=s.last_seen,last_tap=s.last_tap,tap_days=s.tap_days,last_check=s.last_check,help_days=s.help_days}
        if self:event('legacy',now,fields) then n=n+1 end
    end
    self.state.auto.legacy_journal={at=now,rows=n}
    self:touch()
    return n
end
-- Distinct learning days this word was looked up on, in this language.
function K:lookupDays(word,lang)
    if type(word)~='string' then return 0 end
    word=word:lower()
    for _,item in ipairs(self.state.lookups) do
        if item.word==word and item.lang==lang then return type(item.days)=='table' and #item.days or 1 end
    end
    return 0
end
function K:lookups(n)
    local list,out=self.state.lookups,{}
    for i=math.max(1,#list-(n or LOOKUPS)+1),#list do out[#out+1]=list[i] end
    return out
end

-- The other forms of a word: senses of the same language sharing its base
-- form (s.lemma, or `lemma` from the entry for a form not met yet).
function K:siblings(key,lemma)
    local s=self.state.senses[key]
    lemma=K.validLemma(lemma) and lemma or (s and s.lemma)
    if not lemma then return {} end
    local cache=self.lemma_cache
    if not cache or cache.revision~=(self.revision or 0) then
        cache={revision=self.revision or 0,by={}};self.lemma_cache=cache
        for k2,s2 in pairs(self.state.senses) do
            if s2.lemma then
                local g=(langOf(k2) or '')..':'..s2.lemma
                cache.by[g]=cache.by[g] or {};local list=cache.by[g];list[#list+1]=k2
            end
        end
    end
    local out={}
    for _,k2 in ipairs(cache.by[(langOf(key) or '')..':'..lemma] or {}) do if k2~=key then out[#out+1]=k2 end end
    return out
end
-- Good days of a word across its forms (fresh ones only), with this form's own.
function K:lemmaOk(key,now,lemma)
    local s=self.state.senses[key]
    local n=(s and K.fresh(s,now)) and (s.ok_days or 0) or 0
    for _,k2 in ipairs(self:siblings(key,lemma)) do
        local s2=self.state.senses[k2]
        if K.fresh(s2,now) then n=n+(s2.ok_days or 0) end
    end
    return n
end
function K:recognised(key,now,lemma)
    local s=self.state.senses[key]
    if s~=nil and (s.ok_days or 0)>=K.RECOGNISED and K.fresh(s,now) then return true end
    if s and s.last_tap and (now or os.time())-s.last_tap<7*86400 then return false end   -- this form needed a look lately
    return self:lemmaOk(key,now,lemma)>=K.RECOGNISED
end
-- On the way to recognised: read without a tap on at least one day in the
-- last 30, and not tapped in the last week. (Recognition needs the same word
-- on four different days; most words come back days or weeks later, long after
-- the 2.6 days a single untapped day stays "fresh".)
K.LEARNING_DAYS=30
local function learningOne(s,now)
    return s~=nil and (tonumber(s.ok_days) or 0)>=1 and now-(tonumber(s.last_ok) or tonumber(s.last_seen) or 0)<K.LEARNING_DAYS*86400
        and not (s.last_tap and now-s.last_tap<7*86400)
end
function K:learning(key,now,lemma)
    now=now or os.time()
    local s=self.state.senses[key]
    if learningOne(s,now) then return true end
    if s and s.last_tap and now-s.last_tap<7*86400 then return false end
    for _,k2 in ipairs(self:siblings(key,lemma)) do if learningOne(self.state.senses[k2],now) then return true end end
    return false
end
function K:mastered(key,now,lemma)
    local s=self.state.senses[key]
    if s~=nil and (s.ok_days or 0)>=K.MASTERED and K.fresh(s,now) then return true end
    if s and s.last_tap and (now or os.time())-s.last_tap<7*86400 then return false end
    return self:lemmaOk(key,now,lemma)>=K.MASTERED
end

local function rate(list,min)
    if #list<min then return nil end
    local n=0;for _,v in ipairs(list) do n=n+v end
    return n/#list
end
-- Share of recent exposures that needed a tap; nil until there is enough
-- data. lang: one language (all languages pooled when nil); kind: 'studied'
-- or 'unstudied' words only.
function K:tapRate(lang,kind)
    local all={}
    for code,r in pairs(self.state.recent) do
        if not lang or code==lang then
            if kind then
                if lang then return rate(r[kind] or {},MIN_KIND) end
                for _,v in ipairs(r[kind] or {}) do all[#all+1]=v end
            else
                for _,k in ipairs({'studied','unstudied'}) do for _,v in ipairs(r[k] or {}) do all[#all+1]=v end end
            end
        end
    end
    return rate(all,kind and MIN_KIND or MIN_RATE)
end

-- Words seen, recognised and mastered, and the tap rate: for one language,
-- or every language together (with the number of books) when lang is nil.
-- (Cached until the record changes or the hour turns: it scans every word,
-- and the page-turn checks for phrases and sentences ask for it each time.)
function K:summary(lang,now)
    now=now or os.time()
    local cache=self.summary_cache
    local hour=math.floor(now/3600)
    if not cache or cache.revision~=(self.revision or 0) or cache.hour~=hour then
        cache={revision=self.revision or 0,hour=hour,by={}};self.summary_cache=cache
    end
    local slot=lang or '*'
    if not cache.by[slot] then cache.by[slot]=self:summaryNow(lang,now) end
    local out={};for k,v in pairs(cache.by[slot]) do out[k]=v end
    return out
end
function K:summaryNow(lang,now)
    local n,recognised,mastered,exposures,books,checks,checks_ok=0,0,0,0,{},0,0
    for key,s in pairs(self.state.senses) do
        if not lang or langOf(key)==lang then
            n=n+1;exposures=exposures+(s.seen or 0)
            checks=checks+(s.checks or 0);checks_ok=checks_ok+(s.checks_ok or 0)
            if (s.ok_days or 0)>=K.RECOGNISED and K.fresh(s,now) then recognised=recognised+1 end
            if (s.ok_days or 0)>=K.MASTERED and K.fresh(s,now) then mastered=mastered+1 end
            for md5 in pairs(s.books or {}) do books[md5]=true end
        end
    end
    local b=0;for _ in pairs(books) do b=b+1 end
    return {seen=n,recognised=recognised,mastered=mastered,books=b,exposures=exposures,tap_rate=self:tapRate(lang),
        studied_tap_rate=self:tapRate(lang,'studied'),checks=checks,checks_ok=checks_ok}
end
-- Words recognised in a language, device-only keys left out (a phrase or sentence card has no subject in LKE, so the engine's count
-- never holds it): the number the cutover gate compares with the relay's count over the base (relay/src/prepare/adapt.ts summaryFromSenses).
function K:recognisedWords(lang,now)
    local KB=require('knowledge_base')
    now=now or os.time()
    local n=0
    for key,s in pairs(self.state.senses) do
        if langOf(key)==lang and not KB.localKey(key) and (s.ok_days or 0)>=K.RECOGNISED and K.fresh(s,now) then n=n+1 end
    end
    return n
end
function K:summaries(now)
    local out={}
    for _,code in ipairs(Core.languages) do out[code]=self:summary(code,now) end
    return out
end

-- ===== the base (plan 2 §2.4) =====
-- The fields only this device holds: they come from the old cache, never from LKE and never from a replay.
K.DEVICE_FIELDS={'taps','days','last_day','books','checks','checks_ok','help_days','last_help_day'}

-- K:applyBase(held,opts): the cache := LKE's facts (the base) + the keys LKE has no subject for + this device's own journal rows the
-- base does not hold yet (the overlay).
--   held   a checked base copy (knowledge_base.lua: {as_of,through,cols,rows}); `through` is already the per-client maximum (G2)
--   opts   {journal=, now=, offset= (a fixed UTC offset, tests)}; the journal defaults to the attached one
-- 1. A sense per row (KB.sensesFromRow), then the device-only counters of the same key from the old cache.
-- 2. Local keys (phrases, malformed keys: KB.localKey) are kept whole from the old cache (G6).
-- 3. Overlay: each retained journal row, in order, replays its per-key part for the keys where
--    row.seq > max(through[client], seqs[key][client]) (a per-key watermark: W.after with the row's own `seqs`, G3). Rows of another
--    client id (a reinstall) use that client's own marks. The totals part (recent windows, dose, pace, lookups, auto) is never replayed.
-- 4. state.familiar := the rows' marks (mark = 1), the overlay's `familiar` rows (latest by (at, seq) per key, never older than the
--    base's mark_at) and the old cache's marks on local keys.
-- Refused (nothing changes): a base with no rows while the cache holds words LKE could have (an engine that has not folded yet), or
-- one that does not hold rows the journal let go of without the engine's word (J:baseHold). K:baseRefusal says which, before anything
-- is stored.
-- Returns {senses=, dropped= (non-local keys the cache had and the new one does not), overlay= (rows replayed), marks=} or nil, why.
function K:baseRefusal(held,opts)
    opts=opts or {}
    local KB=require('knowledge_base')
    if type(held)~='table' or type(held.rows)~='table' then return true,'no base' end
    local oldKeys=0
    for key in pairs(self.state.senses) do if not KB.localKey(key) then oldKeys=oldKeys+1 end end
    if #held.rows==0 and oldKeys>0 then return true,'empty base' end
    local journal=opts.journal or self.journal
    if journal and journal.baseHold then
        local hold=journal:baseHold(held.through,opts.now)
        if hold then return true,'behind_trim' end
    end
    return nil
end
function K:applyBase(held,opts)
    opts=opts or {}
    local KB=require('knowledge_base');local W=require('watermark')
    if type(held)~='table' or type(held.rows)~='table' or type(held.cols)~='table' then return nil,'no base' end
    local now=opts.now or os.time()
    local state=self.state
    local old,oldFamiliar=state.senses,state.familiar
    local refused,rwhy=self:baseRefusal(held,{now=now,journal=opts.journal})
    if refused then return nil,rwhy end
    -- 0. the dose keeps its own totals from here on (seeded from the cache that is about to be replaced)
    for key,s in pairs(old) do
        if type(s)=='table' and not KB.localKey(key) then
            local d=doseOf(state,key)
            if d.seen==nil then d.seen=tonumber(s.seen) or 0;d.taps=tonumber(s.taps) or 0;d.last=d.last or tonumber(s.last_seen) or now end
        end
    end
    -- 1. the base
    local new,seqs,baseMark,marks={},{},{},{}
    local through=type(held.through)=='table' and held.through or {}
    for _,arr in ipairs(held.rows) do
        local row=KB.rowOf(held.cols,arr)
        local subject=row.subject
        if type(subject)=='string' and subject:sub(1,7)=='kindle:' then
            local key=subject:sub(8)
            if not KB.localKey(key) then
                local sense=KB.sensesFromRow(row,{offset=opts.offset})
                if sense then new[key]=sense end
                if type(row.seqs)=='table' then seqs[key]=row.seqs end
                local lang,mk,at=KB.markOf(row)
                if lang then marks[lang]=marks[lang] or {};marks[lang][mk]=at end
                if row.mark~=nil then baseMark[key]=tonumber(row.mark_at) or 0 end
            end
        end
    end
    -- 3. the overlay
    local journal=opts.journal or self.journal
    local scratch={senses=new}
    local famRows,replayed={},0
    if journal then
        journal:eachRetained(function(e)
            local c,sq=W.split(e.id)
            -- a held row (an older build's row that took a fresh seq because the relay may hold it under its original id) counts
            -- under the id it had: if the engine has folded that id, the base already holds the row and it is not replayed twice
            if journal.isHeld and journal:isHeld(e.id) then
                local hc,hs=W.split(tostring(journal.meta.hold[e.id].orig))
                if hc and hs then c,sq=hc,hs end
            end
            if c and sq and (e.op=='page' or e.op=='helped' or e.op=='check' or e.op=='familiar') then
                local floor=tonumber(through[c]) or 0
                local function keep(key)
                    if KB.localKey(key) then return false end
                    local f=floor
                    local sk=seqs[key]
                    local ks=type(sk)=='table' and tonumber(sk[c]) or nil
                    if ks and ks>f then f=ks end
                    return sq>f
                end
                if e.op=='familiar' then
                    if type(e.lang)=='string' and type(e.key)=='string' and keep(e.lang..':'..e.key) then
                        famRows[#famRows+1]={e=e,c=c,sq=sq,sk=e.lang..':'..e.key}
                    end
                else
                    local ok,did=pcall(K.apply,scratch,e,{replay=true,keep=keep})
                    if ok and did then replayed=replayed+1 end
                end
            end
        end)
    end
    -- the device-only counters, and 2. the local keys
    for key,sense in pairs(new) do
        local o=old[key]
        if type(o)=='table' then for _,f in ipairs(K.DEVICE_FIELDS) do sense[f]=o[f] end end
    end
    for key,o in pairs(old) do if type(o)=='table' and KB.localKey(key) then new[key]=o end end
    local dropped=0
    for key in pairs(old) do if new[key]==nil then dropped=dropped+1 end end
    -- 4. the marks
    local familiar=marks
    for lang,set in pairs(type(oldFamiliar)=='table' and oldFamiliar or {}) do
        if type(set)=='table' then
            for key,at in pairs(set) do
                if KB.localKey(lang..':'..key) then K.apply({familiar=familiar},{op='familiar',lang=lang,key=key,on=true,at=at}) end
            end
        end
    end
    table.sort(famRows,function(a,b)
        if a.e.at~=b.e.at then return (tonumber(a.e.at) or 0)<(tonumber(b.e.at) or 0) end
        if a.c~=b.c then return a.c<b.c end
        return a.sq<b.sq
    end)
    local famState={familiar=familiar}
    local famKeys={}
    for _,x in ipairs(famRows) do famKeys[x.sk]=true end
    for _,x in ipairs(famRows) do
        local floor=baseMark[x.sk]
        if floor==nil or (tonumber(x.e.at) or 0)>=floor then K.apply(famState,x.e) end
    end
    state.senses=new;state.familiar=familiar
    state.base={as_of=held.as_of,etag=held.etag,at=now}
    if journal and journal.baseApplied then journal:baseApplied(held.through) end
    self:prune(now)
    self:touch()
    local n=0;for _ in pairs(state.senses) do n=n+1 end
    return {senses=n,dropped=dropped,overlay=replayed,marks_overlay=#famRows,overlay_marked=famKeys,base_marks=baseMark}
end
-- The marks a build before plan 2 kept in its settings (`lists`: {lang={sense=true}}) are adopted into the record once, without
-- journal rows (the journal already has the live marks, plan 1 M7, and the first base compares them: K:migrateMarks). The pacing
-- state of the autopilot (state.auto.familiar) tells when the mark was made. Returns how many were adopted.
function K:adoptMarks(lists,now)
    local state=self.state
    state.auto=type(state.auto)=='table' and state.auto or {}
    if state.auto.marks_adopted then return 0 end
    now=now or os.time()
    local n=0
    for lang,set in pairs(type(lists)=='table' and lists or {}) do
        if type(lang)=='string' and type(set)=='table' then
            for sense,on in pairs(set) do
                local have=type(state.familiar[lang])=='table' and state.familiar[lang][sense]
                if on and type(sense)=='string' and not have then
                    local auto=type(state.auto.familiar)=='table' and state.auto.familiar[lang..':'..sense]
                    K.apply(state,{op='familiar',lang=lang,key=sense,on=true,at=type(auto)=='table' and tonumber(auto.at) or now})
                    n=n+1
                end
            end
        end
    end
    state.auto.marks_adopted=true
    self:touch()
    return n
end
-- The first base after the update: the device's own list wins ONCE, so no word moves at cutover. `before` is the marks as the
-- reader held them before the apply ({lang={sense=true}}), `res` the result of K:applyBase. For every difference with no overlay
-- `familiar` row (the journal already says what it says), the device's value is journaled with why='migrate' at
-- max(now, mark_at + 1), so it is the newest word on the subject. Afterwards state.auto.marks_migrated is set. Returns the rows made.
function K:migrateMarks(before,res,now)
    local state=self.state
    state.auto=type(state.auto)=='table' and state.auto or {}
    if state.auto.marks_migrated then return 0 end
    now=now or os.time()
    res=type(res)=='table' and res or {}
    local marked,baseAt=res.overlay_marked or {},res.base_marks or {}
    local n=0
    local function journal(lang,sense,on)
        local sk=lang..':'..sense
        if marked[sk] then return end
        local at=math.max(now,(tonumber(baseAt[sk]) or 0)+1)
        if self:markKnown(lang,sense,on,at,'migrate') then n=n+1 end
    end
    local after=state.familiar
    local langs={}
    for lang in pairs(type(before)=='table' and before or {}) do langs[lang]=true end
    for lang in pairs(after) do langs[lang]=true end
    local list={}
    for lang in pairs(langs) do list[#list+1]=lang end
    table.sort(list)
    for _,lang in ipairs(list) do
        local was,is=type(before)=='table' and type(before[lang])=='table' and before[lang] or {},type(after[lang])=='table' and after[lang] or {}
        local diff={}
        for sense,on in pairs(was) do if on and not is[sense] then diff[#diff+1]={sense,true} end end
        for sense,on in pairs(is) do if on and not was[sense] then diff[#diff+1]={sense,false} end end
        table.sort(diff,function(a,b) return a[1]<b[1] end)
        for _,d in ipairs(diff) do journal(lang,d[1],d[2]) end
    end
    state.auto.marks_migrated={at=now,n=n}
    self:touch()
    return n
end
-- A base that was saved but whose cache never was (a crash between the two): the next start applies it again. `base` is a
-- knowledge_base.lua store; returns the applied result, or nil when the cache is already built from it.
function K:ensureBase(base,opts)
    local held=base and base.held
    if not held then return nil end
    local have=type(self.state.base)=='table' and tonumber(self.state.base.as_of) or nil
    if have and have>=held.as_of then return nil end
    return self:applyBase(held,opts)
end

-- Attach the event journal (knowledge_journal.lua): every mutation is kept in it
-- until the relay has the event.
function K:attachJournal(journal) self.journal=journal end

function K:flush()
    if self.journal then self:drainJournal();self.journal:flush() end
    if not self.dirty then return true end
    local ok=pcall(self.storage.write,self.state)
    if ok then self.dirty=false end
    return ok
end

return K
