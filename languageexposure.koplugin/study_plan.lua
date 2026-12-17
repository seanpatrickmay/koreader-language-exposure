-- Study autopilot: the rules that size review to the reader instead of asking
-- them to. Pure functions over the offline study state; offline_study.lua
-- applies them. Every value it changes is written to the adaptation log
-- (adapt_log.lua) with a reason.
local Schedule=require('offline_schedule')
local P={}
local DAY=86400
local floor,min,max=math.floor,math.min,math.max
P.MIN_RETENTION,P.MAX_RETENTION,P.DEFAULT_RETENTION=0.85,0.92,0.9
P.COLD_WORKLOAD=50

-- A learning day starts at 04:00 local time, so late-night reading and study
-- still count towards the day it belongs to.
function P.day(now) return os.date('%Y-%m-%d',(now or os.time())-4*3600) end

local function clamp(x,lo,hi) return min(hi,max(lo,x)) end
P.clamp=clamp

-- The adaptation log is optional (written by the explainability workstream).
-- Only a changed value is recorded.
function P.log(key,value,why,now)
    local ok,Log=pcall(require,'adapt_log')
    if not ok or type(Log)~='table' or type(Log.record)~='function' then return end
    if type(Log.latest)=='function' then
        local okl,latest=pcall(Log.latest,key)
        if okl and type(latest)=='table' and latest.value==value then return end
    end
    pcall(Log.record,key,value,why,now or os.time())
end

-- Chapter study mode: an explicit override ('off'|'require'), else Auto (offer
-- when there is something worth studying). Settings from before the autopilot
-- (anki_required / study_enabled=false) are honoured until migrated.
function P.mode(options)
    options=options or {}
    local o=(options.overrides or {}).chapter_study
    if o=='off' or o=='require' then return o end
    if options.anki_required then return 'require' end
    if options.study_enabled==false then return 'off' end
    return 'auto'
end

-- Daily workload target: 1.2 × the median reviews on days you studied in the
-- last two weeks, at least 10. With no history yet: 50.
-- backlog (optional): answers per day on words overdue by more than a day,
-- left out: clearing a backlog after a break is not the usual pace (it once
-- tripled the new words for the following week).
function P.workload(daily,now,backlog)
    local list={}
    local today=P.day(now)
    for i=0,13 do
        local d=require('exposure_core').dayBefore(today,i)
        local n=(daily or {})[d]
        if type(n)=='number' then n=n-(tonumber((backlog or {})[d]) or 0) end
        if type(n)=='number' and n>0 then list[#list+1]=n end
    end
    if #list==0 then return P.COLD_WORKLOAD end
    table.sort(list)
    local m=#list%2==1 and list[(#list+1)/2] or (list[#list/2]+list[#list/2+1])/2
    return max(10,floor(1.2*m+.5))
end

-- Weekly retention step. Too many reviews due for your usual pace: aim a
-- little lower (longer intervals). Nothing waiting and plenty of room: a
-- little higher. Always within 0.85–0.92.
function P.retention(current,due_avg,target,backlog,reviews_avg)
    current=current or P.DEFAULT_RETENTION
    local r,why=current,nil
    if due_avg>target then r,why=current-0.01,string.format('about %d reviews a day were due, above your usual %d',floor(due_avg+.5),target)
    elseif (backlog or 0)<5 and due_avg<target/2 and reviews_avg<target/2 then r,why=current+0.01,'reviews are well under your usual pace'
    end
    r=floor(clamp(r,P.MIN_RETENTION,P.MAX_RETENTION)*100+.5)/100
    return r,why
end

-- The one interruption at a break (plan 5 section 2.9): the unit card, built by the shared scheduler (unit_break.lua). It replaces required
-- study, the chapter study offer, the monthly word test and the quick check. `off` shows nothing at a break (the card is still in
-- Learn); `require` and `auto` show it (require makes it required). The kinds to try, in order: one.
function P.interruptions(mode,boundary)
    if not boundary or mode=='off' then return {} end
    return {'unit'}
end

-- Leech: a word missed four or more times rests from card review for a week
-- (it is shown in the book with top priority instead).
P.LEECH_LAPSES,P.LEECH_REST=4,7*DAY

return P
