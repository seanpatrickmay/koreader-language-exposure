-- The one recognition rule (plan 1 §2.4): a word seen untapped on RECOGNISED distinct learning days counts as
-- recognised. A LITERAL port of the engine's `src/model/recognition.ts` (`step`, `run`), which is itself a
-- literal port of this reducer's old inline code. knowledge.lua's OPS.page / OPS.check call it, and plan 2's
-- overlay will. Both languages run the same cases (`contract/fixtures/recognition.json`, copied to
-- kindle/test_support/contract/ until `contract/tools/check_vendor.py --sync` can vendor it), so the rule cannot
-- drift. Pure: no clock, no storage, and no language: a sense key is just a key.
--
--   state  {ok_days=0, last_ok_day=nil, last_tap_day=nil, fired_at=nil, seed_fired=false}   (nil is the fixture's null)
--   input  {kind='shown'|'tapped'|'check_fail', day=, at=}
--          'shown'      the word was on a page and not tapped
--          'tapped'     it was tapped
--          'check_fail' a surprise check was missed
--          (helped, a passed check and "I know this" are not inputs)
local R={}

-- K.RECOGNISED (knowledge.lua): untapped days that make a word recognised.
R.RECOGNISED=4

function R.fresh() return {ok_days=0,last_ok_day=nil,last_tap_day=nil,fired_at=nil,seed_fired=false} end

local function copy(s)
    return {ok_days=s.ok_days,last_ok_day=s.last_ok_day,last_tap_day=s.last_tap_day,fired_at=s.fired_at,seed_fired=s.seed_fired}
end

function R.step(s,i)
    local n=copy(s)
    if i.kind=='shown' then
        if n.last_ok_day~=i.day and n.last_tap_day~=i.day then n.ok_days=n.ok_days+1;n.last_ok_day=i.day end
    elseif i.kind=='tapped' then
        if n.last_tap_day~=i.day then n.ok_days=math.floor(n.ok_days/2);n.last_tap_day=i.day end
    else
        n.ok_days=0;n.last_tap_day=i.day
    end
    if n.ok_days>=R.RECOGNISED and n.fired_at==nil and not n.seed_fired then n.fired_at=i.at end
    return n
end

-- Runs `inputs` (already in (at, client, seq, position) order) from `from`.
function R.run(from,inputs)
    local s=from
    for _,i in ipairs(inputs) do s=R.step(s,i) end
    return s
end

-- The sense table the reducer keeps (ok_days, last_ok_day, last_tap_day on the sense itself) as a rule state.
-- The device does not use fired_at (K.recognised reads ok_days), so a sense is always `seed_fired`.
function R.ofSense(s)
    return {ok_days=tonumber(s.ok_days) or 0,last_ok_day=s.last_ok_day,last_tap_day=s.last_tap_day,fired_at=nil,seed_fired=true}
end
-- Write a rule state back onto the sense.
function R.toSense(s,n)
    s.ok_days=n.ok_days;s.last_ok_day=n.last_ok_day;s.last_tap_day=n.last_tap_day
end
-- Apply one input to a sense in place. Returns true when the input started a new tap day.
function R.applyToSense(s,input)
    local before=s.last_tap_day
    R.toSense(s,R.step(R.ofSense(s),input))
    return s.last_tap_day~=before
end

return R
