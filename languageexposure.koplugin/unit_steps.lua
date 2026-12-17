-- The unit-step scheduler and grader (plan 5 section 2.4, 2.5, 2.7, 2.9): the Kindle's side of contract/steps/. Pure: no clock, no
-- storage, no UI. It is the same six rules as clients/local/steps.py (the gate's picker) and src/units.ts (the engine), and
-- it runs the same goldens (contract/steps/goldens.json, marks_goldens.json), so a change to a rule is a change to the spec,
-- both implementations and the vendored contract/VERSION.
--
--   next_step(content, item_state, langs, now, channel, fresh) -> step | {next_in=10800}
--   counted_items(body, hidden), check_available(body, hidden), check_scale(available), visible(unit, hiddenSet)
--   form_for(body, step_type), grade(body, response, step_type, nospace), grade_outcome(body, response, step_type, words)
--   answer_event(lang, item_body, response, step, mode, words) -> the fields of one journaled answer
--
-- Nothing here names a language: a language is whatever `langs` and the content list, a toggle is `enabled`, a home channel
-- is `home`, and how its words are written (spaces or not) is the registry's `tokenizer` (languages.lua).
local T=require('unit_text')
local U={}

U.VERSION=3            -- the scheduler version this file implements (contract/steps/goldens.json scheduler_version)
U.DELAY=8*3600         -- a retrieval step waits this long after the first presentation
U.WAIT=3*3600          -- "no step: next in 3 h"
U.FRESH=24*3600        -- rule 1: a channel serves the other channel's language while its view is under this old
U.MAX_ANSWERS=7        -- a step is up to 7 answers
U.PART=5               -- a check part
U.CHECK_SIZE,U.CHECK_PASS,U.PRETEST_PASS_PART=15,12,4
U.PRETEST_PASS=4       -- part 1 of a pretest continues at 4 of 5
U.OPEN_FRACTION=0.8
U.OPEN_AFTER=2*86400
-- The event kind of an answer by the type of the form it answered (a tile build is produced, a typed recall is recalled).
U.ANSWER_KIND={choice='checked',cloze='checked',use='checked',intro='checked',recall='recalled',typed='recalled',cell='recalled',tiles='produced'}
-- Which channels have a keyboard: a produce item the unit lists under `typed` can only be typed where there is one.
U.CAN_TYPE={gate=true,kindle=false}
local FORM_DROP={unit=true,lang=true,item=true,v=true,step=true,steps=true,forms=true,check=true}

-- ------------------------------------------------------------------------------------------------ text (Unicode)
local function cps(s)
    local out,i,n={},1,#s
    while i<=n do
        local b=s:byte(i)
        local cp,len
        if b<0x80 then cp,len=b,1
        elseif b>=0xC2 and b<0xE0 and i+1<=n then cp,len=((b%0x20)*0x40)+(s:byte(i+1)%0x40),2
        elseif b>=0xE0 and b<0xF0 and i+2<=n then cp,len=((b%0x10)*0x1000)+((s:byte(i+1)%0x40)*0x40)+(s:byte(i+2)%0x40),3
        elseif b>=0xF0 and b<0xF5 and i+3<=n then
            cp,len=((b%0x08)*0x40000)+((s:byte(i+1)%0x40)*0x1000)+((s:byte(i+2)%0x40)*0x40)+(s:byte(i+3)%0x40),4
        else cp,len=b,1 end
        out[#out+1]=cp;i=i+len
    end
    return out
end
local function char(cp)
    if cp<0x80 then return string.char(cp) end
    if cp<0x800 then return string.char(0xC0+math.floor(cp/0x40),0x80+cp%0x40) end
    if cp<0x10000 then return string.char(0xE0+math.floor(cp/0x1000),0x80+math.floor(cp/0x40)%0x40,0x80+cp%0x40) end
    return string.char(0xF0+math.floor(cp/0x40000),0x80+math.floor(cp/0x1000)%0x40,0x80+math.floor(cp/0x40)%0x40,0x80+cp%0x40)
end
local function encode(list)
    local parts={}
    for i,cp in ipairs(list) do parts[i]=char(cp) end
    return table.concat(parts)
end
-- Python's str.isspace for the characters that occur in answers.
local function isspace(cp)
    return cp==0x20 or (cp>=0x09 and cp<=0x0D) or (cp>=0x1C and cp<=0x1F) or cp==0x85 or cp==0xA0 or cp==0x1680
        or (cp>=0x2000 and cp<=0x200A) or cp==0x2028 or cp==0x2029 or cp==0x202F or cp==0x205F or cp==0x3000
end
local function combining(cp)
    return (cp>=0x300 and cp<=0x36F) or (cp>=0x1AB0 and cp<=0x1AFF) or (cp>=0x1DC0 and cp<=0x1DFF)
        or (cp>=0x20D0 and cp<=0x20FF) or (cp>=0xFE20 and cp<=0xFE2F)
end
-- A Latin letter (the base of a tone digit): ASCII letters, Latin-1 to Extended-B letters, Latin Extended Additional.
local function latin(cp)
    return (cp>=0x41 and cp<=0x5A) or (cp>=0x61 and cp<=0x7A) or (cp>=0xC0 and cp<=0x24F and cp~=0xD7 and cp~=0xF7)
        or (cp>=0x1E00 and cp<=0x1EFF)
end
local function fold(list)
    local out={}
    for _,cp in ipairs(list) do
        local f=T.FOLD[cp]
        if f then for _,c in ipairs(f) do out[#out+1]=c end else out[#out+1]=cp end
    end
    return out
end
local function nfd(list)
    local out={}
    for _,cp in ipairs(list) do
        local d=T.NFD[cp]
        if d then for _,c in ipairs(d) do out[#out+1]=c end else out[#out+1]=cp end
    end
    return out
end
local END_PUNCT={[0x2E]=true,[0x21]=true,[0x3F]=true,[0x2C]=true,[0x3B]=true,[0x3A]=true,[0x3002]=true,[0xFF01]=true,[0xFF1F]=true,[0xFF0C]=true}
local function trim(list)
    local a,b=1,#list
    while a<=b and isspace(list[a]) do a=a+1 end
    while b>=a and isspace(list[b]) do b=b-1 end
    local out={}
    for i=a,b do out[#out+1]=list[i] end
    return out
end
-- The comparison form of an answer: decomposed, case folded, trimmed, end punctuation off, runs of white space one space.
local function normcps(s)
    local list=trim(nfd(fold(cps(tostring(s)))))
    while #list>0 and END_PUNCT[list[#list]] do list[#list]=nil end
    local out,gap={},false
    for _,cp in ipairs(list) do
        if isspace(cp) then gap=true
        else
            if gap then out[#out+1]=0x20 end
            gap=false;out[#out+1]=cp
        end
    end
    return trim(out)
end
local function norm(s) return encode(normcps(s)) end
local function nospace(s)
    local out={}
    for _,cp in ipairs(normcps(s)) do if not isspace(cp) then out[#out+1]=cp end end
    return encode(out)
end
-- The letters of a word with every mark (accent, umlaut, tilde, tone) taken off.
local function unmarked(s)
    local out={}
    for _,cp in ipairs(normcps(s)) do if not combining(cp) then out[#out+1]=cp end end
    return encode(out)
end
local function canon(s) return encode(nfd(cps(tostring(s)))) end
U.norm,U.unmarked,U.canon=norm,unmarked,canon

-- ------------------------------------------------------------------------------------------------ the shared item rules
-- The language's words are written with spaces between them (registry `tokenizer` "space"; an unknown code is spaced).
function U.spaced(lang)
    local ok,L=pcall(require,'languages')
    local entry=ok and type(L)=='table' and L.by_code and L.by_code[lang or '']
    if not entry then return true end
    return entry.tokenizer==nil or entry.tokenizer=='space'
end

function U.form_for(body,step_type)
    local st=step_type=='retake' and 'check' or step_type
    local out={}
    for k,v in pairs(body or {}) do if not FORM_DROP[k] then out[k]=v end end
    local over=type(body)=='table' and type(body.forms)=='table' and body.forms[st]
    if type(over)=='table' then for k,v in pairs(over) do out[k]=v end end
    return out
end

local function listOf(v) return type(v)=='table' and v or {} end
local function nonEmpty(v) return type(v)=='table' and #v>0 end
local function setOf(list)
    local set={}
    for _,v in ipairs(listOf(list)) do set[type(v)=='table' and v.item or v]=true end
    return set
end

-- The items that count toward a unit (its check opens at 80% of them passed): the unit's items, else the items of its
-- non-check steps, minus the hidden ones, minus any check spare that is not also an item of a non-check step.
function U.counted_items(body,hidden)
    hidden=hidden or {}
    local hset=type(hidden)=='table' and (#hidden>0 and setOf(hidden) or hidden) or {}
    local in_steps,base={},{}
    for _,st in ipairs(listOf(body.steps)) do
        if st.type~='check' then for _,i in ipairs(listOf(st.items)) do in_steps[i]=true;base[#base+1]=i end end
    end
    if nonEmpty(body.items) then base=body.items end
    local spare=setOf(body.check and body.check.spare)
    local out,seen={},{}
    for _,i in ipairs(base) do
        if not seen[i] then
            seen[i]=true
            if not hset[i] and not (spare[i] and not in_steps[i]) then out[#out+1]=i end
        end
    end
    return out
end
local function unitItems(unit) return U.counted_items(unit.body) end

-- A check has 15 items and passes at 12; with fewer available both scale in the same proportion.
local function ceildiv(a,b) return -math.floor(-a/b) end
function U.check_scale(available)
    local size=available==nil and U.CHECK_SIZE or math.floor(available)
    size=math.max(1,math.min(U.CHECK_SIZE,size))
    return {size=size,pass=ceildiv(U.CHECK_PASS*size,U.CHECK_SIZE),part1_pass=ceildiv(U.PRETEST_PASS_PART*math.min(U.PART,size),U.PART)}
end

-- The check items a unit can show once the hidden ones are gone: its check steps' items and its spares, at most 15.
function U.check_available(body,hidden)
    local hset=type(hidden)=='table' and (#hidden>0 and setOf(hidden) or hidden) or {}
    local allowed,n={},0
    for _,st in ipairs(listOf(body.steps)) do
        if st.type=='check' then for _,i in ipairs(listOf(st.items)) do if not allowed[i] then allowed[i]=true end end end
    end
    for _,i in ipairs(listOf(body.check and body.check.spare)) do allowed[i]=true end
    for i in pairs(allowed) do if not hset[i] then n=n+1 end end
    return math.min(U.CHECK_SIZE,n)
end

local function copyStep(st)
    local c={};for k,v in pairs(st) do c[k]=v end;return c
end
-- The unit without its hidden items: a hidden item is dropped from every step; in a check part it is replaced by the next
-- unused item of `body.check.spare`, and the parts are re-chunked so each holds 5 in order (the last holds the rest).
function U.visible(unit,hidden)
    if not hidden or next(hidden)==nil then return unit end
    local steps=listOf(unit.body.steps)
    local used={}
    for _,st in ipairs(steps) do if st.type=='check' then for _,i in ipairs(listOf(st.items)) do used[i]=true end end end
    local spare={}
    for _,i in ipairs(listOf(unit.body.check and unit.body.check.spare)) do if not hidden[i] then spare[#spare+1]=i end end
    local out,check_items={},{}
    for _,st in ipairs(steps) do
        local items={}
        for _,i in ipairs(listOf(st.items)) do
            if not hidden[i] then items[#items+1]=i
            elseif st.type=='check' then
                local r
                for _,s in ipairs(spare) do if not used[s] then r=s;break end end
                if r then used[r]=true;items[#items+1]=r end
            end
        end
        if st.type=='check' then for _,i in ipairs(items) do check_items[#check_items+1]=i end end
        local c=copyStep(st);c.items=items;out[#out+1]=c
    end
    local parts={}
    for _,st in ipairs(out) do if st.type=='check' then parts[#parts+1]=st end end
    table.sort(parts,function(a,b) return (a.part or 0)<(b.part or 0) end)
    for n,st in ipairs(parts) do
        local lo=(n-1)*U.PART+1
        local hi=n<#parts and n*U.PART or #check_items
        local items={}
        for i=lo,hi do items[#items+1]=check_items[i] end
        st.items=items
    end
    local body={};for k,v in pairs(unit.body) do body[k]=v end
    body.steps=out
    if type(body.items)=='table' then
        local kept={};for _,i in ipairs(body.items) do if not hidden[i] then kept[#kept+1]=i end end
        body.items=kept
    end
    local u={};for k,v in pairs(unit) do u[k]=v end
    u.body=body
    return u
end

-- ------------------------------------------------------------------------------------------------ the scheduler (spec)
local function touch(s) return math.max(s.last_step_at or 0,s.last_later_at or 0) end

-- The step's items that still need it (rule 5: the passed and the known are skipped; produce needs a produce pass, and on a
-- channel with no keyboard a `typed` item needs only a delayed pass: nothing there can produce it, so the unit must not wait).
-- Introduce needs only "unpresented": an item known before its unit reached it (from reading) is still shown once, or the
-- check, which waits for every counted item to be presented, would never open and the unit would stall for good.
local function left(step,state,channel)
    local out={}
    local typed={}
    if not U.CAN_TYPE[channel] and U.CAN_TYPE[channel]~=nil then typed=setOf(step.typed) end
    for _,i in ipairs(listOf(step.items)) do
        local s=state.items[i] or {}
        if step.type=='introduce' then
            if s.first_presented_at==nil then out[#out+1]=i end
        elseif step.produce and not typed[i] then
            if not (s.known_produce or (s.produce_passes or 0)>0) then out[#out+1]=i end
        elseif not (s.known or (s.delayed_passes or 0)>0) then out[#out+1]=i end
    end
    return out
end

U.step_left=left

local function sub(list,from)
    local out={}
    for i=from,#list do out[#out+1]=list[i] end
    return out
end
local function first(list,n)
    local out={}
    for i=1,math.min(n,#list) do out[i]=list[i] end
    return out
end
local function out_step(lang,unit,step,items,via,check,pretest)
    return {lang=lang,unit=unit.id,step=step.id,type=step.type,items=first(items,U.MAX_ANSWERS),produce=step.produce and true or false,
        via=via,check=check,pretest=pretest and true or false}
end
local function check_step(unit,part)
    for _,s in ipairs(listOf(unit.body.steps)) do if s.type=='check' and s.part==part then return s end end
end

-- The check step to show for a live attempt and the items it still needs: (step, items) or nil (contract 17, spec "Resume of a check
-- attempt"). With the attempt's own answered item ids (`items`: the distinct items it answered, first-answered order) the part is the first
-- check part holding an item not answered yet and not in an earlier part, and the step lists that part's unanswered items (at most 5), so a
-- hidden item, a spare or a shrunk part never moves the resume point onto answered items or past unanswered ones. An attempt with no `items`
-- (an older engine or device state) resumes as before: part answered/5+1, items from answered%5.
local function resume_check(unit,attempt,PART)
    if type(attempt.items)=='table' then
        local parts={}
        for _,st in ipairs(listOf(unit.body.steps)) do if st.type=='check' then parts[#parts+1]=st end end
        table.sort(parts,function(a,b) return (a.part or 0)<(b.part or 0) end)
        local done,earlier={},{}
        for _,i in ipairs(attempt.items) do done[i]=true end
        for _,st in ipairs(parts) do
            local left,seen={},{}
            for _,i in ipairs(listOf(st.items)) do
                if not seen[i] then
                    seen[i]=true
                    if not done[i] and not earlier[i] then left[#left+1]=i end
                end
            end
            if #left>0 then return st,first(left,PART) end
            for _,i in ipairs(listOf(st.items)) do earlier[i]=true end
        end
        return nil
    end
    local answered=attempt.answered or 0
    local cs=check_step(unit,math.min(math.floor(answered/PART)+1,3))
    if cs then return cs,sub(cs.items,answered%PART+1) end
end

local function unit_step(lang,unit,state,now,channel)
    local steps=listOf(unit.body.steps)
    local items,uid=state.items,unit.id
    local mine,normal={},{}
    for _,a in ipairs(listOf(state.attempts)) do if a.unit==uid and a.channel==channel then mine[#mine+1]=a end end
    local pre
    for _,a in ipairs(mine) do if a.pretest then pre=a;break end end
    local PART=U.PART
    if pre and not pre.complete and (pre.answered or 0)>=PART and (pre.part1_passes or 0)>=U.PRETEST_PASS then
        local cs,left=resume_check(unit,pre,PART)
        if cs then return out_step(lang,unit,cs,left,'check',pre.check,true) end
    end
    if pre and not pre.complete and (pre.answered or 0)<PART then
        local cs,left=resume_check(unit,pre,PART)
        if cs then return out_step(lang,unit,cs,left,'check',pre.check,true) end
    end
    local started=false
    for _,i in ipairs(unitItems(unit)) do if (items[i] or {}).first_presented_at~=nil then started=true;break end end
    if not pre and not started and state.pretest_ok and state.pretest_ok[uid] and check_step(unit,1) then
        local cs=check_step(unit,1)
        return out_step(lang,unit,cs,first(cs.items,PART),'check',uid..'#pre-'..channel,true)
    end
    -- rule 4: retrieval before introduction; rule 5 skips what is passed or known
    for _,st in ipairs(steps) do
        if st.type~='introduce' and st.type~='check' then
            local l=left(st,state,channel)
            if #l>0 then
                local ready=true
                for _,i in ipairs(l) do
                    local p=(items[i] or {}).first_presented_at
                    if p==nil or now-p<U.DELAY then ready=false;break end
                end
                if ready then return out_step(lang,unit,st,l,'step') end
            end
        end
    end
    for _,st in ipairs(steps) do
        if st.type=='introduce' then
            local l=left(st,state,channel)
            if #l>0 then return out_step(lang,unit,st,l,'introduce') end
        end
    end
    -- the check: open when every item is presented and 80% have a delayed pass, or 2 days after the last presentation
    local ids=unitItems(unit)
    local all,latest=#ids>0,nil
    for _,i in ipairs(ids) do
        local p=(items[i] or {}).first_presented_at
        if p==nil then all=false;break end
        if latest==nil or p>latest then latest=p end
    end
    if all then
        local passed=0
        for _,i in ipairs(ids) do
            local s=items[i] or {}
            if (s.delayed_passes or 0)>0 or s.known then passed=passed+1 end
        end
        if passed>=U.OPEN_FRACTION*#ids or now-latest>=U.OPEN_AFTER then
            for _,a in ipairs(mine) do if not a.pretest then normal[#normal+1]=a end end
            local live
            for k=#normal,1,-1 do if not normal[k].complete then live=normal[k];break end end
            if live then
                local cs,left=resume_check(unit,live,PART)
                if cs then return out_step(lang,unit,cs,left,'check',live.check) end
            end
            local failed
            for k=#normal,1,-1 do if normal[k].complete and not normal[k].passed then failed=normal[k];break end end
            if failed and nonEmpty(failed.missed) and now-(failed.first_at or 0)>=U.DELAY then
                local rem=failed.missed
                if type(failed.retake_done)=='table' then
                    local done=setOf(failed.retake_done)
                    rem={};for _,i in ipairs(failed.missed) do if not done[i] then rem[#rem+1]=i end end
                end
                if #rem>0 then
                    return {lang=lang,unit=uid,step=uid..'.retake',type='retake',items=first(rem,U.MAX_ANSWERS),produce=false,via='retake',
                        check=nil,pretest=false}
                end
            end
            if not failed then
                local cs=check_step(unit,1)
                if cs then return out_step(lang,unit,cs,first(cs.items,PART),'check',uid..'#'..channel..'-'..(#normal+1)) end
            end
        end
    end
    return nil
end

local function pretest_offered(units,idx,state)
    if idx>1 then return (state.done or {})[units[idx-1].id]=='pretest' end
    for _,s in pairs(state.items or {}) do
        if s.first_presented_at~=nil or (s.delayed_passes or 0)>0 or s.known then return true end
    end
    return false
end

-- The next step for `channel`, or {next_in=10800}. `content`: lang -> {units={{id,seq,body}}, hidden}; `item_state`: lang -> the
-- engine's /v1/units/state; `langs`: [{code,enabled,home}] in registry order; `fresh`: channel -> whether this channel's view of
-- that channel is under 24 h old.
function U.next_step(content,item_state,langs,now,channel,fresh)
    fresh=fresh or {}
    local order={}
    for i,l in ipairs(langs or {}) do
        if l.enabled~=false then                                    -- a toggle: a disabled language is never offered
            local home=l.home or 'gate'
            if home==channel or fresh[home] then                   -- rule 1: affinity and the 24 h freshness
                order[#order+1]={touch(item_state[l.code] or {}),i,l.code}
            end
        end
    end
    table.sort(order,function(a,b) if a[1]~=b[1] then return a[1]<b[1] end return a[2]<b[2] end)   -- rule 2: oldest touch first
    for _,o in ipairs(order) do
        local code=o[3]
        local state=item_state[code]
        local units={}
        for _,u in ipairs(listOf((content[code] or {}).units)) do units[#units+1]=u end
        table.sort(units,function(a,b) return a.seq<b.seq end)
        if state and state.current then
            local idx
            for n,u in ipairs(units) do if u.id==state.current then idx=n;break end end
            if idx then
                local hidden=setOf((content[code] or {}).hidden)
                local cur=U.visible(units[idx],hidden)
                local ok={};for k,v in pairs(state) do ok[k]=v end
                ok.items=state.items or {}
                ok.pretest_ok={[cur.id]=pretest_offered(units,idx,state)}
                local step=unit_step(code,cur,ok,now,channel)
                if step then return step end
            end
        end
    end
    return {next_in=U.WAIT}                                          -- rule 6
end

-- ------------------------------------------------------------------------------------------------ grading (spec: Grading)
local function answers_of(form)
    local out={}
    if nonEmpty(form.answers) then for _,a in ipairs(form.answers) do out[#out+1]=a end
    elseif form.answer~=nil then out[1]=form.answer end
    for _,a in ipairs(listOf(form.accept)) do out[#out+1]=a end
    return out
end
local function key_of(ns) return ns and nospace or norm end

-- Rule-graded against the form the step showed. A tile build is a list of tiles compared as a sequence with the item's `orders`
-- (never by splitting text on spaces); anything else is compared to `answer`, `answers` and `accept` after NFD, case, trimming
-- and end punctuation, with marks compared exactly.
function U.grade(body,response,step_type,ns)
    local form=U.form_for(body,step_type or 'check')
    if type(response)=='table' then
        local got={}
        for i,t in ipairs(response) do got[i]=canon(t) end
        if nonEmpty(form.orders) then
            for _,o in ipairs(form.orders) do
                if #o==#got then
                    local same=true
                    for i,t in ipairs(o) do if canon(t)~=got[i] then same=false;break end end
                    if same then return true end
                end
            end
            return false
        end
        response=table.concat(response,' ')
    end
    local n=key_of(ns)
    local want=n(response)
    for _,a in ipairs(answers_of(form)) do if n(a)==want then return true end end
    return false
end

-- A tone digit 1-5 straight after a Latin letter is a mark only where the accepted form writes its tones as digits (ni3hao3).
local function tone_digits(s)
    local t=normcps(s)
    for i,cp in ipairs(t) do if cp>=0x31 and cp<=0x35 and i>1 and latin(t[i-1]) then return true end end
    return false
end
-- A word as {letter, marks} pairs: the combining marks after a letter and, when `digits`, a tone digit 1-5 right after a Latin
-- letter belong to that letter. The neutral tone 5 is no mark. Any other digit (danke5) is an ordinary character.
local function marked(s,digits)
    local out={}
    for _,cp in ipairs(normcps(s)) do
        if #out>0 and (combining(cp) or (digits and cp>=0x31 and cp<=0x35 and latin(out[#out][1]))) then
            if cp~=0x35 then out[#out][2][#out[#out][2]+1]=cp end
        else out[#out+1]={cp,{}} end
    end
    return out
end
local function mark_key(m) return table.concat(m,',') end
local function mark_diffs(response,answer)
    local d=tone_digits(answer)
    local r,a=marked(response,d),marked(answer,d)
    local n=0
    for i=1,math.min(#r,#a) do if mark_key(r[i][2])~=mark_key(a[i][2]) then n=n+1 end end
    return n
end

-- How `response` relates to the accepted form `answer` when only their marks differ: "missing" (at every letter the response's marks
-- are none or a subset of the answer's), "wrong" (some letter has a mark the answer does not), nil (the letters differ, or identical).
function U.marks_relation(response,answer,ns)
    if ns then response,answer=nospace(response),nospace(answer) end
    local d=tone_digits(answer)
    local r,a=marked(response,d),marked(answer,d)
    if #r~=#a then return nil end
    local same=true
    for i=1,#r do
        if r[i][1]~=a[i][1] then return nil end
        if mark_key(r[i][2])~=mark_key(a[i][2]) then same=false end
    end
    if same then return norm(response)~=norm(answer) and 'missing' or nil end    -- a neutral-tone 5 only: nothing is wrong
    for i=1,#r do
        local have={};for _,c in ipairs(a[i][2]) do have[c]=true end
        for _,c in ipairs(r[i][2]) do if not have[c] then return 'wrong' end end
    end
    return 'missing'
end

-- (outcome, correction): `grade` plus the one marks rule for a typed answer. A missing mark passes with the right form shown, unless
-- the unmarked form is another catalogued word (`words`, a set of unmarked forms), which makes it partial; a wrong mark is partial
-- with the right form shown, never a full pass. Choices and tile builds are exact.
function U.grade_outcome(body,response,step_type,words)
    words=words or {}
    local lang=tostring(body.item or ''):match('^([^:]*):')
    local ns=not U.spaced(lang)
    if U.grade(body,response,step_type,ns) then return 'pass',nil end
    local form=U.form_for(body,step_type or 'check')
    if (form.type~='recall' and form.type~='cell' and form.type~='cloze') or (form.options and form.type=='cloze') then return 'fail',nil end
    if type(response)=='table' then return 'fail',nil end
    local rel={}
    for _,a in ipairs(answers_of(form)) do
        local r=U.marks_relation(response,a,ns)
        if r then rel[#rel+1]={r,a} end
    end
    if #rel==0 then return 'fail',nil end
    local missing
    for _,x in ipairs(rel) do if x[1]=='missing' then missing=x[2];break end end
    if not missing then
        local best,bd
        local rr=ns and nospace(response) or response
        for _,x in ipairs(rel) do
            local d=mark_diffs(rr,ns and nospace(x[2]) or x[2])
            if bd==nil or d<bd then best,bd=x[2],d end
        end
        return 'partial',tostring(best)
    end
    local bare=unmarked(ns and nospace(response) or response)
    return words[bare] and 'partial' or 'pass',tostring(missing)
end

-- ------------------------------------------------------------------------------------------------ answers as events
-- The fields of one journaled answer (the journal op `unit_step`, see units_store.lua): an introduce step records a presentation
-- (its immediate choice is a learning step only), any other step a rule-graded answer whose kind follows how it was answered
-- (`mode` choice | tiles, as the Kindle showed it). `v` is the bank item's version.
function U.answer_event(lang,item_body,v,response,step,mode,words)
    local ctx={unit=step.unit,via=step.via,step=step.step,v=v}
    if step.check then ctx.check=step.check end
    local e={lang=lang,item=item_body.item,assist='none',context=ctx}
    if step.via=='introduce' then e.kind='exposed';return e end
    local st=step.type or 'check'
    local outcome,correction=U.grade_outcome(item_body,response,st,words)
    local form=U.form_for(item_body,st)
    e.kind=({tiles='produced',choice='checked'})[mode or '']
        or U.ANSWER_KIND[form.type] or 'checked'
    e.outcome=outcome;e.grader='rule'
    return e,correction
end

return U
