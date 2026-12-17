-- Deterministic FSRS-6 scheduling for the dedicated Kindle vocabulary deck.
-- Memory model: FSRS-6, default parameters unless `params` (personal weights
-- from tools/optimize_fsrs.py, via the relay) are given. Steps: the familiar
-- 1m / 5.5m / 10m learning steps; a review interval is the time until recall
-- falls to the desired retention (0.9 by default: exactly the stability in
-- whole days); no fuzz. The same model as relay/src/schedule.ts and
-- tools/fsrs_reference.py, checked against the parity fixture to a tolerance (1e-9), not bit for bit. An old SM-2 schedule (ease,
-- no stability) converts on its next answer.
local S={version=2}
local W={0.212,1.2931,2.3065,8.2956,6.4133,0.8334,3.0194,0.001,1.8722,0.1666,0.796,
    1.4835,0.0614,0.2629,1.6483,0.6014,1.8729,0.5425,0.0912,0.0658,0.1542}
S.DEFAULT_W=W
local DAY=86400
-- Personal parameters: {w={21 numbers}, retention=0.85..0.92}; anything else
-- (nil, malformed) means the defaults, which every relay can verify.
function S.valid(params)
    if params==nil then return true end
    if type(params)~='table' then return false end
    if params.w~=nil then
        if type(params.w)~='table' or #params.w~=21 then return false end
        for i=1,21 do local x=params.w[i];if type(x)~='number' or x~=x or x<0 or x>100 then return false end end
        if params.w[21]<0.05 or params.w[21]>1 then return false end
    end
    local r=params.retention
    return r==nil or (type(r)=='number' and r>=0.8 and r<=0.95)
end
local function weights(params) return params and params.w or W end
local function curve(params)
    local decay=-weights(params)[21];return decay,0.9^(1/decay)-1
end
local floor,exp,min,max=math.floor,math.exp,math.min,math.max
function S.initial() return {phase='new',step=0,stability=0,difficulty=0,interval=0,due=0,reps=0,lapses=0,last_review=0} end
local function r4(x) return floor(x*10000+.5)/10000 end
local function clampD(d) return min(10,max(1,d)) end
local function d0(W,g) return W[5]-exp(W[6]*(g-1))+1 end
local function fromLegacy(s)
    local out={phase=s.phase,step=s.step,stability=0,difficulty=0,interval=s.interval,due=s.due,
        reps=s.reps,lapses=s.lapses,last_review=s.last_review}
    if s.phase=='review' or s.phase=='relearning' then
        out.stability=r4(max(1,s.interval));out.difficulty=r4(clampD(5+(2.5-s.ease)*10/3))
    end
    return out
end
function S.memory(stability,difficulty,g,elapsed,params)
    local W=weights(params);local function w(i) return W[i+1] end
    local DECAY,FACTOR=curve(params)
    local s,d
    if stability==0 then s,d=w(g-1),clampD(d0(W,g))
    else
        d=clampD(w(7)*d0(W,4)+(1-w(7))*(difficulty+(10-difficulty)*(-w(6)*(g-3))/9))
        if elapsed<1 then
            local inc=exp(w(17)*(g-3+w(18)))*stability^(-w(19))
            s=stability*(g>=2 and max(inc,1) or inc)
        else
            local r=(1+FACTOR*elapsed/stability)^DECAY
            if g==1 then
                s=min(w(11)*difficulty^(-w(12))*((stability+1)^w(13)-1)*exp((1-r)*w(14)),stability/exp(w(17)*w(18)))
            else
                s=stability*(1+exp(w(8))*(11-difficulty)*stability^(-w(9))*(exp((1-r)*w(10))-1)
                    *(g==2 and w(15) or 1)*(g==4 and w(16) or 1))
            end
        end
        s=max(s,.001)
    end
    return max(r4(s),.001),r4(d)
end
-- Days until recall falls to the desired retention: the stability itself at 0.9.
function S.interval(stability,params)
    local r=params and params.retention or 0.9
    local days=stability
    if r~=0.9 then local decay,factor=curve(params);days=stability/factor*(r^(1/decay)-1) end
    return min(36500,max(1,floor(days+.5)))
end
function S.next(previous,grade,now,params)
    assert(grade==1 or grade==2 or grade==3 or grade==4)
    previous=previous or S.initial()
    local s
    if type(previous.stability)=='number' then s={};for k,v in pairs(previous) do s[k]=v end
    else assert(type(previous.ease)=='number','Invalid schedule');s=fromLegacy(previous) end
    assert(now>=s.last_review,'Device clock moved backwards')
    assert(S.valid(params),'Invalid parameters')
    s.stability,s.difficulty=S.memory(s.stability,s.difficulty,grade,floor((now-s.last_review)/DAY),params)
    local delay
    local function graduate()
        s.phase='review';s.step=0;s.interval=S.interval(s.stability,params);delay=s.interval*DAY
    end
    if s.phase=='new' or s.phase=='learning' then
        if grade==4 then graduate()
        elseif grade==1 then s.phase='learning';s.step=1;delay=60
        elseif grade==2 then s.phase='learning';s.step=max(1,s.step);delay=s.step==1 and 330 or 600
        elseif s.step<2 then s.phase='learning';s.step=2;delay=600
        else graduate() end
    elseif s.phase=='relearning' then
        if grade==1 then delay=600 elseif grade==2 then delay=900 else graduate() end
    else
        assert(s.phase=='review','Invalid schedule')
        if grade==1 then s.phase='relearning';s.step=1;s.lapses=s.lapses+1;delay=600 else graduate() end
    end
    s.due=now+delay;s.last_review=now;s.reps=s.reps+1
    return s
end
-- Predicted chance of recall at `now` (0 before the first answer).
function S.retrievability(s,now,params)
    if not s then return 0 end
    local DECAY,FACTOR=curve(S.valid(params) and params or nil)
    local stability=type(s.stability)=='number' and s.stability or (s.phase=='review' and max(1,s.interval or 1) or 0)
    if stability==0 or (s.last_review or 0)==0 then return 0 end
    return (1+FACTOR*max(0,floor((now-s.last_review)/DAY))/stability)^DECAY
end
-- Recalled for study purposes: Good/Easy, or Hard on a review card (Anki
-- treats that as a pass with a shorter interval). Hard while learning is not.
function S.passed(grade,after) return grade>=3 or (grade==2 and after and after.phase=='review') or false end
-- An unset clock (for example after the battery fully drains) must not create
-- answers that the relay can never accept.
S.EARLIEST=1600000000
function S.clockValid(now) return type(now)=='number' and now>=S.EARLIEST end
function S.label(seconds)
    -- (each unit is chosen from the rounded count, so 59.9 minutes reads "1h", never "60m", and 23.9 hours "1d", never "24h")
    local minutes=math.max(1,math.floor(seconds/60+.5))
    if minutes<60 then return minutes..'m' end
    local hours=math.floor(seconds/3600+.5)
    if hours<24 then return hours..'h' end
    return math.floor(seconds/86400+.5)..'d'
end
return S
