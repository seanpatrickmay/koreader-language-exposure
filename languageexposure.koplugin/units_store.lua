-- The Kindle's unit course on the device (plan 5 section 2.9): the last synced content and state of each language, this device's
-- own steps on top of them, and the next step from the shared scheduler (unit_steps.lua). Everything here works OFFLINE: the
-- state shown and used is always the last synced state MERGED with the steps recorded since, so a Kindle with Wi-Fi off for weeks
-- keeps going and keeps an honest overview.
--
-- Files (settings/languageexposure/), each saved with safe_file:
--   units-content-<lang>.json  GET /v1/units/content as received (units, items, hidden, version)
--   units-state-<lang>.json    {fetched_at, state}: GET /v1/units/state as received
--   units-meta.json            {off={lang=true}, kindle={lang=true}, synced_at}: the one toggle per language, the languages a book
--                              on this Kindle has active (their home channel is the Kindle), the time of the last state sync
--   units-local.json           {events={...}}: this device's own steps not yet seen in a synced state (a derived view; the
--                              journal row is the durable record)
--
-- Evidence: a step answer is a journal row of op `unit_step` {lang, item, kind, outcome, grader='rule', assist='none',
-- context={unit, via, step, check, v}} written through knowledge.lua K:event, so it is in the never-lose, never-duplicate journal
-- before it is acknowledged on screen. `kind` 'later' (a touch for the scheduler's rule 2) carries no item.
--
-- The merge is a union (spec: item state): the earliest presentation wins, passes accumulate, and an event already in the synced
-- state is counted once (it is skipped when the state's own record of that item is as recent, and an attempt is the larger of the
-- two). A local event is dropped only when the journal's `through` says the engine folded its row AND the synced state shows the
-- Kindle's later answers, so progress never vanishes if the engine has not learned the op yet.
local U=require('unit_steps')
local S={}
S.__index=S
S.MAX_EVENTS=2500
S.KINDLE_APP='^kindle'
local TEACH={teach=true,introduce=true}
local ANSWER={checked=true,recalled=true,produced=true}

local function copy(v)
    if type(v)~='table' then return v end
    local out={};for k,x in pairs(v) do out[k]=copy(x) end
    return out
end
local function listOf(v) return type(v)=='table' and v or {} end

function S.defaultEnv()
    local JSON=require('json')
    local F=require('safe_file')
    return {json=JSON,
        read=function(path) return F.read(path,32*1024*1024) end,
        write=function(path,data) F.write(path,data,true) end,
        now=os.time}
end

-- ------------------------------------------------------------------------------------------------ the files
function S.open(dir,env)
    env=env or S.defaultEnv()
    local self=setmetatable({dir=dir,env=env,cache={},states={}},S)
    local meta=self:readJson(dir..'/units-meta.json')
    self.meta=type(meta)=='table' and meta or {}
    self.meta.off=type(self.meta.off)=='table' and self.meta.off or {}
    self.meta.kindle=type(self.meta.kindle)=='table' and self.meta.kindle or {}
    local loc=self:readJson(dir..'/units-local.json')
    self.events=type(loc)=='table' and type(loc.events)=='table' and loc.events or {}
    return self
end
function S:readJson(path)
    local raw=self.env.read(path)
    if not raw then return nil end
    local ok,v=pcall(self.env.json.decode,raw)
    if ok and type(v)=='table' then return S.strip(v) end
end
-- KOReader's JSON reads null as a function; the relay leaves nulls out, and anything that slips through means nothing here.
function S.strip(v)
    if type(v)~='table' then return v end
    for k,x in pairs(v) do
        if type(x)=='function' then v[k]=nil elseif type(x)=='table' then S.strip(x) end
    end
    return v
end
function S:writeJson(path,value) self.env.write(path,self.env.json.encode(value)) end
function S:saveMeta() self:writeJson(self.dir..'/units-meta.json',self.meta) end
function S:saveLocal() self:writeJson(self.dir..'/units-local.json',{v=1,events=self.events}) end

function S:content(lang)
    local c=self.cache[lang]
    if c==nil then
        local doc=self:readJson(self.dir..'/units-content-'..lang..'.json')
        if doc and type(doc.units)=='table' then
            local index={}
            for _,it in ipairs(listOf(doc.items)) do if type(it)=='table' and it.item then index[it.item]=it end end
            local hidden={}
            for _,h in ipairs(listOf(doc.hidden)) do hidden[type(h)=='table' and h.item or h]=true end
            c={doc=doc,index=index,hidden=hidden,units=doc.units}
            table.sort(c.units,function(a,b) return (a.seq or 0)<(b.seq or 0) end)
        else c=false end
        self.cache[lang]=c
    end
    return c or nil
end
function S:syncedState(lang)
    local w=self:readJson(self.dir..'/units-state-'..lang..'.json')
    if w and type(w.state)=='table' then return w.state,tonumber(w.fetched_at) end
end

-- On unless switched off locally (`meta.off`) or globally in LKE's toggles (Core.toggles / languages.json).
function S:isEnabled(lang)
    if self.meta.off[lang] then return false end
    local ok,Core=pcall(require,'exposure_core')
    if ok and type(Core)=='table' and Core.toggles then return Core.enabled(lang) end
    return true
end
-- The languages that have content on this device, in the registry's order, as the scheduler's `langs`: enabled unless switched off
-- (the one per-language setting), home 'kindle' when a book on this Kindle has it active, else 'gate'.
function S:langs(order)
    local out={}
    for _,code in ipairs(order) do
        if self:content(code) then
            out[#out+1]={code=code,enabled=self:isEnabled(code),home=self.meta.kindle[code] and 'kindle' or 'gate'}
        end
    end
    return out
end
function S:setEnabled(lang,on)
    self.meta.off[lang]=(not on) or nil
    self:saveMeta()
end
-- The languages the open book has active: their home is this Kindle. Remembered (a union) so another book's languages stay.
function S:noteActive(codes)
    local changed=false
    for _,code in ipairs(codes or {}) do
        if not self.meta.kindle[code] then self.meta.kindle[code]=true;changed=true end
    end
    if changed then self:saveMeta() end
end

-- ------------------------------------------------------------------------------------------------ the merge
local function parseCheck(label)
    local unit,rest=tostring(label):match('^([^#]+)#(.+)$')
    if not unit then return nil end
    if rest:sub(1,4)=='pre-' and #rest>4 then return unit,rest:sub(5),true end
    local channel=rest:match('^(.+)-%d+$')
    if channel then return unit,channel,false end
end
local function unitOf(units,id)
    for _,u in ipairs(units) do if u.id==id then return u end end
end

-- The attempt a set of check answers makes (the engine's rule, src/queries/units.ts): the latest answer of an item stands.
local function attemptOf(label,list,scale)
    local unit,channel,pretest=parseCheck(label)
    local latest,order,passedAt={},{},nil
    local npass=0
    for _,e in ipairs(list) do
        if latest[e.item]==nil then order[#order+1]=e.item end
        local was=latest[e.item]
        latest[e.item]=e
        if was and was.outcome=='pass' then npass=npass-1 end
        if e.outcome=='pass' then npass=npass+1 end
        if passedAt==nil and npass>=scale.pass then passedAt=e.at end
    end
    local part1=0
    for i=1,math.min(U.PART,#order) do if latest[order[i]].outcome=='pass' then part1=part1+1 end end
    local missed={}
    for _,i in ipairs(order) do if latest[i].outcome~='pass' then missed[#missed+1]=i end end
    table.sort(missed)
    return {check=label,unit=unit,channel=channel,pretest=pretest,first_at=list[1].at,last_at=list[#list].at,answered=#order,passes=npass,
        complete=#order>=scale.size,part1_passes=part1,passed=passedAt~=nil and (not pretest or part1>=scale.part1_pass),
        passed_at=passedAt,counts=true,missed=missed,items=order}
end

-- The synced `state` of a language plus this device's own `events` (oldest first), in the shape of GET /v1/units/state.
-- `content` is S:content(lang) (nil: nothing can be placed in a unit, the state is returned as it is).
function S.merge(content,state,events)
    local st=state and copy(state) or {items={},attempts={},done={}}
    st.items=type(st.items)=='table' and st.items or {}
    st.attempts=type(st.attempts)=='table' and st.attempts or {}
    st.done=type(st.done)=='table' and st.done or {}
    local list={}
    for i,e in ipairs(events) do list[i]=e end
    table.sort(list,function(a,b) if a.at~=b.at then return a.at<b.at end return tostring(a.id)<tostring(b.id) end)
    local local_checks,order,touched={},{},{}
    local retakes={}
    local synced_later=tonumber(st.last_later_at) or 0
    for _,e in ipairs(list) do
        if e.kind=='later' then
            if e.at>synced_later then st.last_later_at=math.max(st.last_later_at or 0,e.at);st.later_count=(st.later_count or 0)+1 end
        elseif e.item then
            if e.step then st.last_step_at=math.max(st.last_step_at or 0,e.at) end
            local it=st.items[e.item]
            if not it then it={unit=e.unit,delayed_passes=0,produce_passes=0,known=false,known_produce=false};st.items[e.item]=it end
            it.delayed_passes=it.delayed_passes or 0;it.produce_passes=it.produce_passes or 0
            if e.kind=='exposed' then
                if TEACH[e.via] and (it.first_presented_at==nil or e.at<it.first_presented_at) then it.first_presented_at=e.at end
            elseif ANSWER[e.kind] and not TEACH[e.via] then
                if e.check then
                    local l=local_checks[e.check]
                    if not l then l={};local_checks[e.check]=l;order[#order+1]=e.check end
                    l[#l+1]=e
                end
                if e.via=='retake' then
                    local r=retakes[e.unit] or {};retakes[e.unit]=r;r[#r+1]=e
                end
                local p=it.first_presented_at
                if e.outcome=='pass' and p~=nil and e.at>=p+U.DELAY and e.at>(it.last_pass_at or 0) then
                    it.delayed_passes=it.delayed_passes+1;it.last_pass_at=e.at
                    if e.kind~='checked' then it.produce_passes=it.produce_passes+1 end
                end
            end
            touched[e.unit or '']=true
        end
    end
    if not content then return st end
    local units=content.units
    -- attempts: the synced attempt plus the local answers made after it (union by answer: a local answer at or before the synced
    -- attempt's last answer is already in it; a later one is new, or the retry of an item the synced attempt missed)
    for _,label in ipairs(order) do
        local uid=parseCheck(label)
        local u=uid and unitOf(units,uid)
        if u then
            local scale=U.check_scale(U.check_available(u.body,content.hidden))
            local at
            for n,a in ipairs(st.attempts) do if a.check==label then at=n;break end end
            if not at then st.attempts[#st.attempts+1]=attemptOf(label,local_checks[label],scale)
            else st.attempts[at]=S.extend(st.attempts[at],local_checks[label],scale) end
        end
    end
    -- done: a passing attempt (a pretest's only where its first part passed), else the retake of the missed items
    for _,u in ipairs(units) do
        if st.done[u.id]==nil then
            local win
            for _,a in ipairs(st.attempts) do
                if a.unit==u.id and a.counts~=false and a.passed and (not win or (a.passed_at or 0)<(win.passed_at or 0)) then win=a end
            end
            if win then st.done[u.id]=win.pretest and 'pretest' or 'check'
            elseif retakes[u.id] then
                local f
                for _,a in ipairs(st.attempts) do
                    if a.unit==u.id and a.counts~=false and not a.pretest and a.complete and not a.passed then f=a end
                end
                if f then
                    local missed={};for _,i in ipairs(listOf(f.missed)) do missed[i]=true end
                    local n=0;for _ in pairs(missed) do n=n+1 end
                    local from=(f.first_at or 0)+U.DELAY
                    local latest,count,passes={},0,0
                    for _,e in ipairs(retakes[u.id]) do if missed[e.item] and e.at>=from then latest[e.item]=e end end
                    for _,e in pairs(latest) do count=count+1;if e.outcome=='pass' then passes=passes+1 end end
                    if count>=n and n>0 then st.done[u.id]=passes>=math.ceil(U.OPEN_FRACTION*n) and 'retake' or 'weak'
                    elseif count>0 then
                        local rd={};for i in pairs(latest) do rd[#rd+1]=i end
                        table.sort(rd);f.retake_done=rd
                    end
                end
            end
        end
    end
    -- current: the first unit in course order that is not done
    if #units>0 then
        st.current=nil
        for _,u in ipairs(units) do if st.done[u.id]==nil then st.current=u.id;break end end
    end
    return st
end

-- A synced attempt (a summary: answered, passes, missed) extended by this device's later answers to the same check.
function S.extend(a,list,scale)
    local out=copy(a)
    local floor=tonumber(a.last_at) or tonumber(a.first_at) or 0
    local missed={};for _,i in ipairs(listOf(a.missed)) do missed[i]=true end
    local latest,order={},{}
    for _,e in ipairs(list) do
        if e.at>floor then
            if latest[e.item]==nil then order[#order+1]=e.item end
            latest[e.item]=e
        end
    end
    if #order==0 then return out end
    local answered,passes,part1=tonumber(a.answered) or 0,tonumber(a.passes) or 0,tonumber(a.part1_passes) or 0
    -- Contract 17: the attempt's answered item ids (the resume rule reads these); an attempt synced without them stays without.
    local ids,have=nil,{}
    if type(a.items)=='table' then ids={};for k,i in ipairs(a.items) do ids[k]=i;have[i]=true end end
    local last=floor
    for _,i in ipairs(order) do
        local e=latest[i]
        if e.at>last then last=e.at end
        if ids and not have[i] then have[i]=true;ids[#ids+1]=i end
        if missed[i] then
            if e.outcome=='pass' then passes=passes+1;missed[i]=nil end
        else
            if answered<U.PART and e.outcome=='pass' then part1=part1+1 end
            answered=answered+1
            if e.outcome=='pass' then passes=passes+1 else missed[i]=true end
        end
    end
    answered=math.min(answered,scale.size);passes=math.min(passes,answered)
    local list2={};for i in pairs(missed) do list2[#list2+1]=i end
    table.sort(list2)
    out.answered,out.passes,out.part1_passes,out.missed,out.last_at=answered,passes,part1,list2,last
    if ids then out.items=ids end
    out.complete=answered>=scale.size
    if not out.passed and passes>=scale.pass and (not out.pretest or part1>=scale.part1_pass) then
        out.passed=true;out.passed_at=last
    end
    return out
end

local function kindleLast(state)
    local last=0
    for app,at in pairs(listOf(state and state.last_at_by_app)) do
        if tostring(app):match(S.KINDLE_APP) and type(at)=='number' and at>last then last=at end
    end
    return last
end

-- The merged state of one language: the last synced state plus this device's own steps.
function S:state(lang)
    local content=self:content(lang)
    if not content then return nil end
    local synced,fetched=self:syncedState(lang)
    local mine={}
    for _,e in ipairs(self.events) do if e.lang==lang then mine[#mine+1]=e end end
    local merged=S.merge(content,synced,mine)
    return merged,fetched,#mine
end

-- The next step for the Kindle (rules 1-6): over every language's merged state. `fresh.gate`: the last state sync is under 24 h old.
function S:nextStep(order,now)
    local content,states={},{}
    local langs=self:langs(order)
    for _,l in ipairs(langs) do
        local c=self:content(l.code)
        content[l.code]={units=c.units,hidden=c.hidden}
        states[l.code]=self:state(l.code)
    end
    local fresh={kindle=true,gate=self.meta.synced_at~=nil and now-self.meta.synced_at<U.FRESH}
    return U.next_step(content,states,langs,now,'kindle',fresh)
end

-- The step's items with their bank bodies and versions (items the content does not have are left out).
function S:stepItems(lang,step)
    local c=self:content(lang)
    local out={}
    for _,id in ipairs(step.items) do
        local it=c and c.index[id]
        if it then out[#out+1]={item=id,v=it.v,body=it.body or {}} end
    end
    return out
end

-- ------------------------------------------------------------------------------------------------ recording
local function local_event(fields,now)
    local c=fields.context or {}
    return {at=now,lang=fields.lang,item=fields.item,kind=fields.kind,outcome=fields.outcome,unit=c.unit or fields.unit,via=c.via,
        step=c.step,check=c.check,v=c.v}
end
-- This client's journal rows the engine has certainly taken (seq <= the `through` of the last sync): the only ones the log may drop.
function S:confirmed(e)
    local c,n=tostring(e.id):match('^(%x+):(%d+)$')
    return c~=nil and c==self.meta.client and type(self.meta.through)=='number' and tonumber(n)<=self.meta.through
end
-- Room for one more event: when the log is full only confirmed events go; if none can, nothing more is recorded (a step that is
-- not kept would never reach the overview, and one that is journaled but unkept would be a silent loss).
function S:room()
    if #self.events<S.MAX_EVENTS then return true end
    local keep={}
    for _,e in ipairs(self.events) do if not self:confirmed(e) then keep[#keep+1]=e end end
    self.events=keep;self:saveLocal()
    return #self.events<S.MAX_EVENTS
end
function S:keep(e)
    local have=false
    for i=#self.events,1,-1 do if self.events[i]==e then have=true;break end end
    if not have then self.events[#self.events+1]=e end   -- (a retry after a failed save of the log keeps the event once)
    if self.reach and e.lang then self.reach[e.lang]=nil end
    self:saveLocal()
end
-- Journal first (nothing is acknowledged that the never-lose journal did not take), then the local log. false when it could not.
-- `aid`: the screen's answer id. The journaled fields table is remembered by it: K:event answers true for a row it only parked in
-- memory (no id yet), so the retry of a screen whose row was taken never journals it again, whatever the id says.
function S:record(k,fields,now,e,aid,outcome,correction)
    if not k or not self:room() then return false end
    local ok,took=pcall(k.event,k,'unit_step',now,fields)
    if not ok or took~=true then return false end
    local pend={fields=fields,event=e,outcome=outcome,correction=correction}
    if aid~=nil then self.unkept=self.unkept or {};self.unkept[aid]=pend end
    e.id=fields.id
    if not pcall(self.keep,self,e) then return false end
    if aid~=nil then self.unkept[aid]=nil end
    return true
end
function S:keepOnce(aid)
    local pend=self.unkept[aid]
    local e=pend.event;e.id=pend.fields.id
    return pcall(self.keep,self,e)
end

-- One answer (or presentation) of a step item. Graded on the device against the pack's key, journaled (k: knowledge.lua), then kept
-- in the local log. Returns outcome, correction (nil for a presentation); nil, 'not recorded' when the step could not be recorded.
-- `words`: the marks rule's "another word"; `aid`: the id of the screen that asked. An answer id is recorded once: the same id again
-- (a double tap, a retried screen) returns the FIRST outcome and journals nothing, so a pass is never counted twice and what the
-- screen says is what the journal holds, even if the retry tapped another option.
function S:answer(k,lang,step,item,response,now,mode,words,aid)
    if aid~=nil then
        local seen=self.answered and self.answered[aid]
        if seen and seen.kept then return seen.outcome,seen.correction end
        local pend=self.unkept and self.unkept[aid]
        if pend then
            if not self:keepOnce(aid) then return nil,'not recorded' end
            self.unkept[aid]=nil
            self.answered=self.answered or {};self.answered[aid]={outcome=pend.outcome,correction=pend.correction,kept=true}
            return pend.outcome,pend.correction
        end
    end
    local body,v=item.body,item.v
    body.item=body.item or body.id or item.item
    local fields,correction=U.answer_event(lang,body,v,response,step,mode,words)
    fields.item=item.item
    local e=local_event(fields,now);e.aid=aid
    if not self:record(k,fields,now,e,aid,fields.outcome,correction) then return nil,'not recorded' end
    if aid~=nil then
        self.answered=self.answered or {}
        self.answered[aid]={outcome=fields.outcome,correction=correction,kept=true}
    end
    return fields.outcome,correction
end
-- Later: no penalty, a touch for the scheduler's rule 2.
function S:later(k,lang,unit,now,aid)
    if aid~=nil and self.answered and self.answered[aid] and self.answered[aid].kept then return true end
    local pend=aid~=nil and self.unkept and self.unkept[aid]
    if pend then
        if not self:keepOnce(aid) then return false end
        self.unkept[aid]=nil;self.answered=self.answered or {};self.answered[aid]={kept=true}
        return true
    end
    local fields={lang=lang,kind='later',unit=unit,assist='none',context={unit=unit,via='later'}}
    if not self:record(k,fields,now,{at=now,lang=lang,kind='later',unit=unit,aid=aid},aid) then return false end
    if aid~=nil then self.answered=self.answered or {};self.answered[aid]={kept=true} end
    return true
end

-- "This looks wrong": a journal row of op `unit_flag` {lang, item, note?, context={unit, via, step, v}} (no kind, no outcome; the
-- engine turns it into a content_flags row, the same as the gate's flag). It rides the same never-lose journal and is taken at most
-- once per `aid` (the flag's own id: a double tap, or a retry after a failed save, is one row). It changes no state here, so it
-- leaves no local event: only the journal holds it. true when it is in the journal.
function S:flag(k,lang,item,step,now,aid,note)
    if not k or type(item)~='table' or type(item.item)~='string' then return false end
    if aid~=nil then
        local seen=self.flagged and self.flagged[aid]
        if seen then return true end
    end
    local ctx={unit=step and step.unit,via=step and step.via,step=step and step.step,v=item.v}
    local fields={lang=lang,item=item.item,context=ctx}
    if type(note)=='string' and note~='' then fields.note=note:sub(1,200) end
    local ok,took=pcall(k.event,k,'unit_flag',now,fields)
    if not ok or took~=true then return false end
    if aid~=nil then self.flagged=self.flagged or {};self.flagged[aid]=true end
    return true
end

-- Whether this Kindle serves a language's reviews and steps now (plan 5 section 2.4 rule 1): a language with no course here keeps
-- its old cards on the Kindle; otherwise it must be switched on, and a language whose home is the gate is served only while the
-- last state sync is under 24 h old.
function S:serves(lang,now)
    local content=self:content(lang)
    if not content then return true end
    if not self:isEnabled(lang) then return false end
    if self.meta.kindle[lang] then return true end
    return self.meta.synced_at~=nil and now-self.meta.synced_at<U.FRESH
end

-- The words the course has reached for a language (plan 5 section 8, autopilot.lua A.newSlots): the forms of the items of the current unit
-- and every earlier one, normalised (U.norm), each also without a leading article. nil when the language has no course on this device
-- (nothing is known about it); an empty set when its first unit has no word yet. Cached for a minute (the weave asks every page).
S.REACH_TTL=60
function S:reached(lang,now)
    now=now or self.env.now()
    local c=self.reach and self.reach[lang]
    if c and now-c.at<S.REACH_TTL then return c.set end
    local content=self:content(lang)
    local set
    if content then
        local state=self:state(lang)
        local upto=math.huge
        if state and state.current then
            for _,u in ipairs(content.units) do if u.id==state.current then upto=u.seq or 0 end end
        end
        set={}
        local ok,Study=pcall(require,'study_core')
        for _,u in ipairs(content.units) do
            if (u.seq or 0)<=upto then
                for _,id in ipairs(U.counted_items(u.body,content.hidden)) do
                    local it=content.index[id]
                    local b=it and it.body
                    if type(b)=='table' and type(b.form)=='string' and b.form~='' then
                        set[U.norm(b.form)]=true
                        if ok then set[U.norm(Study.articleKey(b.form,lang))]=true end
                    end
                end
            end
        end
    end
    self.reach=self.reach or {};self.reach[lang]={at=now,set=set}
    return set
end

-- ------------------------------------------------------------------------------------------------ sync
-- The worker's side: for each language fetch content (If-None-Match by the saved version) and state. http as in companion_client.lua
-- (returns the raw text with raw=true); writes raw files to `tmp(<name>)` for the parent. A relay or engine that lacks the routes
-- (404), a transient failure or a 304 changes nothing.
function S.exchange(http,status,plan,env)
    local r={langs={}}
    local written={}
    local function put(name,raw) local path=env.tmp(name);env.write(path,raw);written[#written+1]=path;return path end
    local function unsupported()  -- nothing of this fetch is used: the files it wrote go too
        for _,path in ipairs(written) do if env.remove then pcall(env.remove,path) end end
        return {langs={},unsupported=true}
    end
    for _,lang in ipairs(plan.langs or {}) do
        local one={}
        r.langs[lang]=one
        local version=plan.versions and plan.versions[lang]
        local raw=http('GET','/v1/units/content?lang='..lang,nil,nil,16*1024*1024,nil,nil,true,
            version and {['If-None-Match']='"'..version..'"'} or nil)
        local code=status()
        if code==304 then one.content='unchanged'
        elseif code==404 then return unsupported()
        elseif type(raw)=='string' then one.content_path=put('content-'..lang,raw)
        else one.error='content' end
        local sraw=http('GET','/v1/units/state?lang='..lang,nil,nil,4*1024*1024,nil,nil,true)
        if status()==404 then return unsupported() end
        if type(sraw)=='string' then one.state_path=put('state-'..lang,sraw)
        else one.error=one.error or 'state' end
    end
    return r
end

-- The name of a download's temporary file: never the name of a saved file (the saved copies live in the same folder).
function S.tmp_path(dir,name) return dir..'/units-tmp-'..name..'.json' end

-- The parent's side: the files the worker fetched, checked and saved. `through`: the journal's `through` for this client seen
-- BEFORE the state was fetched (nil: unknown, nothing is dropped), `client` this journal's client id. Returns {changed={lang=true}, refused={lang=why}}.
function S:receive(answer,now,through,client,remove)
    local out={changed={},refused={}}
    if type(answer)~='table' or answer.unsupported then return out end
    local JSON=self.env.json
    local any=false
    for lang,one in pairs(listOf(answer.langs)) do
        if one.content_path then
            local raw=self.env.read(one.content_path)
            if remove then remove(one.content_path) end
            local ok,doc=pcall(JSON.decode,raw or '')
            local sched=ok and type(doc)=='table' and tonumber(doc.scheduler_version or doc.scheduler)
            if not ok or type(doc)~='table' or type(doc.units)~='table' or doc.lang~=lang then out.refused[lang]='unreadable'
            elseif sched and sched~=U.VERSION then out.refused[lang]='scheduler '..sched  -- a scheduler this build does not know: keep the old content
            else
                self.env.write(self.dir..'/units-content-'..lang..'.json',raw)
                self.cache[lang]=nil;if self.reach then self.reach[lang]=nil end;out.changed[lang]=true
            end
        end
        if one.state_path then
            local raw=self.env.read(one.state_path)
            if remove then remove(one.state_path) end
            local ok,doc=pcall(JSON.decode,raw or '')
            if ok and type(doc)=='table' and doc.lang==lang and type(doc.items)=='table' then
                self:writeJson(self.dir..'/units-state-'..lang..'.json',{fetched_at=now,state=doc})
                if self.reach then self.reach[lang]=nil end
                any=true
                self:prune(lang,S.strip(doc),through,client)
            else out.refused[lang]=out.refused[lang] or 'unreadable' end
        end
    end
    if type(through)=='number' and client and (self.meta.client~=client or through>(self.meta.through or -1)) then
        self.meta.client=client;self.meta.through=through;self:saveMeta()
    end
    if any then self.meta.synced_at=now;self:saveMeta() end
    return out
end

-- Drop the local steps the synced state certainly holds (see the header): the engine folded the row (seq <= through) and the state
-- shows Kindle activity at or after the step.
function S:prune(lang,state,through,client)
    if type(through)~='number' then return end
    local last=kindleLast(state)
    local keep,dropped={},0
    for _,e in ipairs(self.events) do
        local c,n=tostring(e.id):match('^(%x+):(%d+)$')
        local seq=c==client and tonumber(n) or nil
        if e.lang==lang and seq and seq<=through and e.at<=last then dropped=dropped+1 else keep[#keep+1]=e end
    end
    if dropped>0 then self.events=keep;self:saveLocal() end
end

return S
