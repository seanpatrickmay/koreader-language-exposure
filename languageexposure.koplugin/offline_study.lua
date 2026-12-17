-- One atomic, fsynced document owns scheduling and the outgoing review journal.
-- Rendering mirrors are disposable; an answer is never acknowledged before save.
local Schedule=require('offline_schedule')
local Core=require('exposure_core')
local Plan=require('study_plan')
local W=require('watermark')
local DAY=86400
local function Study_isReverse(key) return type(key)=='string' and key:sub(-4)=='#rev' end
local function Study_isDue(...) return require('study_core').isDue(...) end
local O={};O.__index=O
local function clone(t) local r={};for k,v in pairs(t) do r[k]=type(v)=='table' and clone(v) or v end;return r end
function O.new(owner,storage)
    if not storage then
        local JSON=require('json');local util=require('util');local ffi=require('ffi/util')
        local dir=require('datastorage'):getSettingsDir()..'/languageexposure';util.makePath(dir)
        local path=dir..'/offline-study.json'
        local File=require('safe_file')
        storage={read=function()
            local raw=File.read(path);if not raw then return end
            local ok,value=pcall(JSON.decode,raw)
            if ok and type(value)=='table' then return value end
            error('unreadable')
        end,write=function(state) File.write(path,JSON.encode(state)) end,
        quarantine=function() return File.quarantine(path) end}
    end
    -- Plain data only (a JSON null from an older sync would otherwise be saved as a function).
    -- A damaged file (a full disk once cut one short) is moved aside and study starts
    -- again from the relay's copy at the next sync: never a reader that cannot open books.
    local ok,raw=pcall(storage.read)
    local state=ok and Core.plain(raw) or nil
    local valid=type(state)=='table' and state.version==1 and type(state.cards)=='table' and type(state.pending)=='table'
    local recovered
    if (not ok or (state~=nil and not valid)) then
        recovered=storage.quarantine and storage.quarantine() or true
        state=nil
    end
    state=state or {version=1,sequence=0,cards={},pending={},sessions={}}
    for key,c in pairs(state.cards) do
        if type(c)~='table' or type(c.schedule)~='table' or type(c.meta)~='table' then state.cards[key]=nil end
    end
    state.sessions=type(state.sessions)=='table' and state.sessions or {}
    return setmetatable({owner=owner,storage=storage,state=state,recovered=recovered},O)
end
function O:commit(state) self.storage.write(state);self.state=state;self:mirror() end
function O:mirror()
    local o=self.owner;o.review_cards=o.review_cards or {}
    for key,c in pairs(self.state.cards) do
        if type(c)~='table' or type(c.schedule)~='table' then goto continue end
        local r=Core.plain(c.meta) or {};r.schedule=Core.plain(c.schedule);r.due=c.schedule.due
        r.entry_id=c.entry_id;r.md5=c.md5;r.studied=(tonumber(c.schedule.reps) or 0)>0;r.ready=c.ready;r.anki_managed=true;r.offline=true
        r.leech=c.leech or nil;r.leech_until=c.leech_until
        o.review_cards[key]=r
        ::continue::
    end
    o:save()
end
function O:card(item)
    local c=self.state.cards[item.key];if c then return c end
    local entry,code=item.entry,item.language
    local old=(self.owner.review_cards or {})[item.key]
    local s=Schedule.initial()
    -- The book and entry the relay checks the word against, as a pair: a reverse
    -- card's are its forward card's; a saved word's are the ones it was saved with
    -- (its book may not be the one open). Otherwise this book's entry.
    local forward=Study_isReverse(item.key) and (self.state.cards[item.key:sub(1,-5)] or (self.owner.review_cards or {})[item.key:sub(1,-5)])
    local pair=forward and (forward.md5 and forward.entry_id and forward) or (old and old.md5 and old.entry_id and old)
    if pair then
        return {schedule=s,ready=old and old.ready or false,base_token=old and old.anki_managed and 'unbound' or 'new',
            meta=self:cardMeta(item,entry,code,old),md5=pair.md5,entry_id=pair.entry_id}
    end
    -- Preserve eligibility from the old reader, but do not invent review events.
    local entry_id=entry.id or old and old.entry_id
    if not entry_id then
        for _,candidate in ipairs((self.owner:activePacks()[code] or {}).entries or {}) do
            if Core.sense(candidate,code)==Core.sense(entry,code) then entry_id=candidate.id;break end
        end
    end
    return {schedule=s,ready=old and old.ready or false,base_token=old and old.anki_managed and 'unbound' or 'new',
        meta=self:cardMeta(item,entry,code,old),md5=old and old.md5 or self.owner.book_md5,entry_id=entry_id}
end
function O:cardMeta(item,entry,code,old)
    return {language=code,word=entry.word,phrase=entry.phrase,gloss=entry.gloss,text=entry[code].text,reading=Core.reading(entry,code) or '',
        note=entry[code].note or '',chapter_index=type(item.chapter_index)=='number' and item.chapter_index or nil,reverse=item.reverse or nil,
        -- A dictionary word carries its own vocabulary to the relay.
        source=(entry.dictionary or old and old.source=='dictionary') and 'dictionary' or nil,
        gender=entry[code].gender or old and old.gender or nil,sentence=entry.sentence or old and old.sentence or nil}
end
-- The parameters answers are scheduled with: personal weights from the relay
-- (when valid) and the adaptive retention. nil = the defaults at 0.9.
function O:params(state)
    state=state or self.state
    local p={}
    local w=state.params and state.params.w
    if w and Schedule.valid({w=w}) then p.w=w end
    local r=state.retention
    if type(r)=='number' and r~=Plan.DEFAULT_RETENTION and Schedule.valid({retention=r}) then p.retention=r end
    return next(p) and p or nil
end
-- This Kindle's random 32-hex client id (study answers and knowledge events share it).
function O.deviceId(state)
    local device=state.device
    if not device then
        local f=assert(io.open('/dev/urandom','rb'));device=f:read(16);f:close()
        device=device:gsub('.',function(c) return string.format('%02x',c:byte()) end);state.device=device
    end
    return device
end
function O:clientId()
    local had=self.state.device
    local id=O.deviceId(self.state)
    if not had then pcall(self.storage.write,self.state) end
    return id
end
-- One answer applied to `state` (no write). extra: {source=, response_ms=}.
function O:apply(state,item,grade,now,extra)
    local card=clone(state.cards[item.key] or self:card(item))
    assert(Schedule.clockValid(now),'Device clock is not set')
    local params=self:params(state)
    local before=clone(card.schedule)
    local next_state=Schedule.next(card.schedule,grade,now,params)
    state.sequence=state.sequence+1
    local device=O.deviceId(state)
    local event={id=device..':'..state.sequence,key=item.key,md5=card.md5,entry_id=card.entry_id,
        language=card.meta.language,grade=grade,at=now,before=before,after=next_state,base_token=card.base_token}
    if card.meta.source=='dictionary' then
        local m=card.meta
        event.vocab={source='dictionary',word=m.word,gloss=m.gloss,text=m.text,
            reading=(m.reading or m.pinyin or '')~='' and (m.reading or m.pinyin) or nil,note=m.note~='' and m.note or nil,gender=m.gender,sentence=m.sentence}
    end
    if params and params.w and state.params and state.params.version then event.params_version=state.params.version end
    if params and params.retention then event.retention=params.retention end
    extra=extra or {}
    -- (A page read makes no answer any more: 'reading' is not a source.)
    if extra.source=='card' or extra.source=='recall' then event.source=extra.source end
    -- The experiment arms of this word, so the relay and engine need not recompute them (plan 4 K1).
    do
        local okE,E=pcall(require,'experiments')
        if okE and E and E.arm then
            event.arms={recall=E.arm('recall',item.key),boost=E.arm('boost',item.key)}
        end
    end
    if type(extra.response_ms)=='number' and extra.response_ms>=0 then event.response_ms=math.floor(extra.response_ms) end
    -- For the experiments (experiments.lua, tools/experiments.py): exp=2 marks
    -- answers from update 36 on (recall boxed, answer times scored); book is
    -- what reading gave the word so far (running totals, knowledge.lua K:dose).
    event.exp=2
    local k=self.owner and self.owner.knowledge
    if k and k.dose then
        local ok_d,dose=pcall(k.dose,k,Study_isReverse(item.key) and item.key:sub(1,-5) or item.key)
        if ok_d and type(dose)=='table' then event.book=dose end
    end
    state.pending[#state.pending+1]=event
    -- A small local tally for "reviewed today", the streak and the workload
    -- target (60 days kept), by learning day (from 04:00).
    state.daily=state.daily or {}
    local day=Plan.day(now);state.daily[day]=(state.daily[day] or 0)+1
    -- Answers on words overdue by more than a day: catching up, not the usual pace.
    if (before.reps or 0)>0 and type(before.due)=='number' and now-before.due>DAY then
        state.backlog_daily=state.backlog_daily or {};state.backlog_daily[day]=(state.backlog_daily[day] or 0)+1
    end
    local keep=Plan.day(now-60*DAY)
    for _,t in ipairs({state.daily,state.backlog_daily or {}}) do
        for d in pairs(t) do if d<keep then t[d]=nil end end
    end
    card.schedule=next_state;card.last_grade=grade;card.ready=Schedule.passed(grade,next_state)
    -- Leech: missed four or more times. A week off card review; the book shows
    -- it first instead, where context helps.
    if grade==1 and before.phase=='review' and (next_state.lapses or 0)>=Plan.LEECH_LAPSES then
        card.leech=true;card.leech_until=now+Plan.LEECH_REST
        Plan.log('leech:'..item.key,next_state.lapses,'“'..tostring(card.meta.word)..'” was missed '..next_state.lapses
            ..' times: a week off review cards, shown first in the book instead',now)
    end
    state.cards[item.key]=card
    return card,event
end
-- mutate(state,card), if given, updates the same document (the study session)
-- so an answer and its session progress are saved in one write.
function O:grade(item,grade,now,mutate,extra)
    now=now or os.time()
    local state=clone(self.state)
    local card=self:apply(state,item,grade,now,extra)
    if mutate then mutate(state,card) end
    self:commit(state);return card
end
-- Cards that are due for review now, counted as every screen counts them
-- (Study.isDue: not resting, not known or kept in English, an active language).
-- older (optional): only words due at least that many seconds ago (overdue).
function O:dueCards(state,now,older)
    local o=self.owner or {};local options=o.options or {}
    local active={};for _,code in ipairs(Core.activeLanguages(options)) do active[code]=true end
    local n=0
    for key,c in pairs(state.cards or {}) do
        local s,m=c.schedule or {},c.meta or {}
        local card={language=m.language,word=m.word,phrase=m.phrase,text=m.text,due=(tonumber(s.due) or 0)+(older or 0),
            studied=(tonumber(s.reps) or 0)>0,leech_until=c.leech_until}
        if active[m.language] and Study_isDue(card,options,o.familiar,now,key) then n=n+1 end
    end
    return n
end
-- The day's study plan. Updates `state` (due history, weekly retention); logs every change with its reason. Returns the plan.
function O:plan(now,state)
    now=now or os.time()
    local own=state==nil
    state=state or clone(self.state)
    local day=Plan.day(now)
    local due=self:dueCards(state,now)
    state.due_log=state.due_log or {}
    state.due_log[day]=math.max(state.due_log[day] or 0,due)
    local keep=Plan.day(now-30*DAY)
    for d in pairs(state.due_log) do if d<keep then state.due_log[d]=nil end end
    local target=Plan.workload(state.daily,now,state.backlog_daily)
    local overdue=self:dueCards(state,now,DAY)
    -- Weekly retention step, once there is a week of history.
    state.retention=state.retention or Plan.DEFAULT_RETENTION
    if not state.retention_at then state.retention_at=now
    elseif now-state.retention_at>=7*DAY then
        local due_sum,due_days,reviews=0,0,0
        for i=0,6 do
            local d=Core.dayBefore(Plan.day(now),i)
            if state.due_log[d] then due_sum=due_sum+state.due_log[d];due_days=due_days+1 end
            reviews=reviews+((state.daily or {})[d] or 0)
        end
        local r,why=Plan.retention(state.retention,due_days>0 and due_sum/due_days or 0,target,overdue,reviews/7)
        if r~=state.retention then
            Plan.log('retention',r,string.format('Aiming for %d%% recall (was %d%%): %s.',math.floor(r*100+.5),
                math.floor(state.retention*100+.5),why or 'weekly adjustment'),now)
            state.retention=r
        end
        state.retention_at=now
    end
    local plan={due=due,overdue=overdue,target=target,retention=state.retention}
    if own then self:commit(state) end
    return plan
end
function O:today(now)
    return ((self.state.daily or {})[Plan.day(now or os.time())]) or 0
end
-- Consecutive days with reviews, ending today (or yesterday, if not yet today).
function O:streak(now)
    now=now or os.time()
    local daily=self.state.daily or {}
    local d=Plan.day(now)
    if not daily[d] then d=Core.dayBefore(d,1) end
    local n=0
    while daily[d] do n=n+1;d=Core.dayBefore(d,1) end
    return n
end
-- Answers the relay held (wrong clock, conflict) go last, so they can never
-- starve newer answers out of the 200-answer window.
-- A card's answers stay in order: if any of them is held, all of that card's
-- answers move to the end together.
function O:request()
    local held=self.state.held or {}
    local stuck={}
    for _,e in ipairs(self.state.pending) do if held[e.id] then stuck[e.key]=true end end
    local first,last={},{}
    for _,e in ipairs(self.state.pending) do
        if stuck[e.key] then last[#last+1]=e else first[#first+1]=e end
    end
    local events={};self.last_sent={}
    for _,list in ipairs({first,last}) do
        for _,e in ipairs(list) do if #events<200 then events[#events+1]=clone(e);self.last_sent[e.id]=true end end
    end
    return {action='offline',version=1,events=events}
end
-- The user's way out of a held answer the relay can never take (a relay-side
-- change, a wrong clock): drop that word's queued answers. The word is marked
-- to take the relay's history at the next Sync (or start fresh if the relay never
-- had it). Returns the number of answers discarded.
-- DELETE-BY 2026-12-31 plan-4 study_v1_fallback: held answers exist only on the v1 path; the held UI goes with it.
function O:discardHeld()
    local held=self.state.held or {}
    local state=clone(self.state);local stuck,keep,n={},{},0
    for _,e in ipairs(state.pending) do if held[e.id] then stuck[e.key]=true end end
    for _,e in ipairs(state.pending) do
        if stuck[e.key] then n=n+1 else keep[#keep+1]=e end
    end
    if n==0 then return 0 end
    state.pending=keep;state.held=nil;state.sync_issue=nil
    for key in pairs(stuck) do if state.cards[key] then state.cards[key].rebind=true end end
    self:commit(state);return n
end
function O:heldCount()
    local n=0;for _,e in ipairs(self.state.pending) do if (self.state.held or {})[e.id] then n=n+1 end end
    return n
end
local function same(a,b)
    if type(a)=='number' and type(b)=='number' then return math.abs(a-b)<=1e-9*math.max(1,math.abs(a)) end
    if type(a)~='table' or type(b)~='table' then return a==b end
    for k,v in pairs(a) do if not same(v,b[k]) then return false end end
    for k in pairs(b) do if a[k]==nil then return false end end
    return true
end
function O:receiveLegacy(response)
    assert(response.version==1 and type(response.acked)=='table' and type(response.cards)=='table')
    local state=clone(self.state);local ack={};for _,id in ipairs(response.acked) do ack[id]=true end
    -- Answers the relay accepted but replayed onto a different history (another device
    -- answered the same card): done with them; the returned card below is the truth.
    if type(response.rebased)=='table' then
        for _,id in ipairs(response.rebased) do if type(id)=='string' then ack[id]=true end end
    end
    local pending,dirty,held={},{},{}
    for _,id in ipairs(type(response.held)=='table' and response.held or {}) do held[id]=true end
    for _,e in ipairs(state.pending) do
        if not ack[e.id] then
            pending[#pending+1]=e
            if not dirty[e.key] then dirty[e.key]=e end  -- the card's oldest unsent answer
        end
    end
    state.pending=pending
    -- Remember which answers the relay is holding; forget any that were acknowledged.
    -- Answers outside the last 200-answer window keep their earlier flag.
    local still,before,sent={},state.held or {},self.last_sent
    for _,e in ipairs(pending) do
        if held[e.id] or (before[e.id] and sent and not sent[e.id]) then still[e.id]=true end
    end
    state.held=next(still) and still or nil
    -- The user can study while the network worker is running. Never overwrite a
    -- newer local answer with the older network snapshot.
    for key,c in pairs(response.cards) do
        if not dirty[key] then
            -- The relay keeps the schedule; a leech's rest and the last grade are
            -- this Kindle's own and must survive the replacement.
            local old,new=state.cards[key],Core.plain(c)
            if type(old)=='table' and type(new)=='table' then
                new.leech=old.leech;new.leech_until=old.leech_until;new.last_grade=old.last_grade
            end
            state.cards[key]=new
        elseif c.base_token and same(dirty[key].before,c.schedule) then
            -- The relay now holds exactly the schedule our next answer was built on,
            -- so its token is the right base for every answer still queued.
            for _,e in ipairs(pending) do if e.key==key then e.base_token=c.base_token end end
            if state.cards[key] then state.cards[key].base_token=c.base_token end
        end
    end
    -- A discarded word the relay never knew starts fresh on this Kindle.
    for key,card in pairs(state.cards) do
        if card.rebind and not dirty[key] and response.cards[key]==nil then
            state.cards[key]=nil
            if self.owner.review_cards then self.owner.review_cards[key]=nil end
        end
    end
    state.sync_issue=type(response.issue)=='string' and response.issue or nil
    -- Personal weights fitted to this reader's answers (tools/optimize_fsrs.py).
    local p=response.params
    if type(p)=='table' and type(p.version)=='number' and Schedule.valid({w=p.w})
        and (not state.params or state.params.version~=p.version) then
        state.params={version=p.version,w=clone(p.w)}
        Plan.log('params',p.version,'Your memory model is now fitted to your own answers (version '..p.version..').',os.time())
    end
    -- Reviews and new cards answered today on any device count toward the budget and streak.
    local t=response.today
    if type(t)=='table' and type(t.day)=='string' and t.day==Plan.day(os.time()) then
        local reviews=tonumber(t.reviews)
        state.daily=state.daily or {}
        if reviews and reviews>(state.daily[t.day] or 0) then state.daily[t.day]=math.floor(reviews) end
    end
    pcall(self.plan,self,os.time(),state)
    self:commit(state)
end
-- ===== Study protocol v2 (plan 4) =====
-- Facts go up in bodies of at most 200 (up to 25 bodies a sync); the response says how far the
-- relay folded each client (`through`). Pending facts are dropped by `through`, never by `acked`:
-- a lost response or an answer given mid-sync keeps its fact, and is replayed over the server's
-- card (current params) until the relay has it.
O.MAX_BODIES=25
O.BODY=200
O.REPROBE=6*3600
local function plainFact(e)
    local f=clone(e);f.before=nil;f.after=nil;f.base_token=nil;return f
end
-- DELETE-BY 2026-12-31 plan-4 study_v1_fallback: until the p4 relay is live, a 400 on version 2
-- sets relay_v2=false and one v1 body (before/after/base_token, held) is sent; re-probed every 6 h.
function O:v2Mode(now)
    local v=self.state.relay_v2
    if v==false then
        return (tonumber(self.state.relay_v2_retry) or 0)<=(now or os.time())
    end
    return true
end
-- A queue written when a page read still made an answer can hold `source='reading'` ones. A v2 relay refuses that
-- source, and nothing makes one any more, so they are dropped here and the queue drains. (v1 relays still take them.)
function O:dropReading()
    local n=0
    for _,e in ipairs(self.state.pending) do if e.source=='reading' then n=n+1 end end
    if n==0 then return 0 end
    local state=clone(self.state)
    local keep={}
    for _,e in ipairs(state.pending) do if e.source~='reading' then keep[#keep+1]=e end end
    state.pending=keep
    self:commit(state)
    return n
end
function O:requests(now)
    if not self:v2Mode(now) then return {self:request()} end
    self:dropReading()
    local pending=self.state.pending
    local bodies={};local i=1
    repeat
        local events={}
        for _=1,O.BODY do
            local e=pending[i];if not e then break end
            events[#events+1]=self.state.relay_v2==true and plainFact(e) or clone(e);i=i+1
        end
        bodies[#bodies+1]={action='offline',version=2,events=events,cards=#bodies==0 and 'all' or 'touched'}
    until i>#pending or #bodies>=O.MAX_BODIES
    return bodies
end
-- The relay refused version 2 (400): remember, and try again in six hours.
function O:noteV2Rejected(now)
    local state=clone(self.state);state.relay_v2=false;state.relay_v2_retry=(now or os.time())+O.REPROBE
    self:commit(state)
end
function O:receive(response,now)
    if type(response)=='table' and type(response.through)=='table' and type(response.cards)=='table' then
        return self:receiveV2(response,now)
    end
    -- DELETE-BY 2026-12-31 plan-4 study_v1_fallback
    self:receiveLegacy(response)
end
function O:receiveV2(response,now)
    now=now or os.time()
    local state=clone(self.state)
    state.relay_v2=true;state.relay_v2_retry=nil
    state.held=nil
    local through=W.advance(state.study_through,response.through)
    state.study_through=through
    -- A fact the relay refused on its own (a bad source or time: `rejected`) will never be taken: it is not kept and resent
    -- for ever. A 400 means a structural problem only, never one bad fact.
    local refused={}
    for _,x in ipairs(type(response.rejected)=='table' and response.rejected or {}) do
        local id=type(x)=='table' and x.id or x
        if type(id)=='string' then refused[id]=true end
    end
    local pending={}
    for _,e in ipairs(state.pending) do
        local c,seq=W.split(e.id)
        if refused[e.id] then state.rejected_facts=(tonumber(state.rejected_facts) or 0)+1
        elseif not (c and seq and through[c] and seq<=through[c]) then pending[#pending+1]=e end
    end
    state.pending=pending
    -- Personal weights first: the overlay below uses them.
    local p=response.params
    if type(p)=='table' and type(p.version)=='number' and Schedule.valid({w=p.w})
        and (not state.params or state.params.version~=p.version) then
        state.params={version=p.version,w=clone(p.w)}
        Plan.log('params',p.version,'Your memory model is now fitted to your own answers (version '..p.version..').',now)
    end
    local params=self:params(state)
    -- Each server card, then this Kindle's own facts the relay has not folded, in order.
    local byKey={}
    for _,e in ipairs(pending) do byKey[e.key]=byKey[e.key] or {};table.insert(byKey[e.key],e) end
    for key,c in pairs(response.cards) do
        local old,new=state.cards[key],Core.plain(c)
        if type(new)=='table' and type(new.schedule)=='table' then
            if type(old)=='table' then new.leech=old.leech;new.leech_until=old.leech_until;new.last_grade=old.last_grade end
            for _,e in ipairs(byKey[key] or {}) do
                local ok,next_state=pcall(Schedule.next,new.schedule,e.grade,e.at,params)
                if ok then new.schedule=next_state;new.last_grade=e.grade;new.ready=Schedule.passed(e.grade,next_state) end
            end
            state.cards[key]=new
        end
    end
    state.sync_issue=nil
    local t=response.today
    if type(t)=='table' and type(t.day)=='string' and t.day==Plan.day(now) then
        local reviews=tonumber(t.reviews)
        state.daily=state.daily or {}
        if reviews and reviews>(state.daily[t.day] or 0) then state.daily[t.day]=math.floor(reviews) end
    end
    pcall(self.plan,self,now,state)
    self:commit(state)
end
return O
