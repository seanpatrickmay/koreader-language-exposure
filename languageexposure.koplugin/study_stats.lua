-- Small, pure study statistics shared by the Learn tab chart and the Home
-- widget. Inputs are plain tables, so Home can read them from disk without a
-- book open.
local M={}
-- The learning day (from 04:00), as the reviews are counted (study_plan.lua).
local function day(t) return os.date('%Y-%m-%d',t-4*3600) end

-- Reviews per day, oldest first, ending today.
function M.history(daily,days,now)
    daily=daily or {};now=now or os.time()
    local out={}
    local today=day(now)
    for i=days-1,0,-1 do out[#out+1]=daily[require('exposure_core').dayBefore(today,i)] or 0 end
    return out
end

-- Consecutive days with reviews, ending today (or yesterday, if not yet today).
function M.streak(daily,now)
    daily=daily or {};now=now or os.time()
    local Core=require('exposure_core')
    local d=day(now)
    if not daily[d] then d=Core.dayBefore(d,1) end
    local n=0
    while daily[d] do n=n+1;d=Core.dayBefore(d,1) end
    return n
end

-- cards: the review mirror (language:word|text → {language,word,text,due,ready}).
-- options (optional): a book's options, to honour its languages and exclusions.
function M.summary(cards,familiar,daily,now,options)
    now=now or os.time();cards=cards or {};familiar=familiar or {}
    local active={}
    for _,code in ipairs(require('exposure_core').activeLanguages(options or {})) do active[code]=true end
    local Study=require('study_core')
    local due,learned=0,0
    -- Learned: words marked known, plus recalled cards not also marked known
    -- (each word once; a reverse card is the same word).
    for key,card in pairs(cards) do
        if active[card.language] then
            if Study.isDue(card,options or {},familiar,now,key) then due=due+1 end
            local sense=type(card.word)=='string' and type(card.text)=='string' and ((card.phrase or card.word)..'|'..card.text)
            if card.ready and not Study.isReverse(key) and not (sense and (familiar[card.language] or {})[sense]) then learned=learned+1 end
        end
    end
    for _,senses in pairs(familiar) do
        if type(senses)=='table' then for _,on in pairs(senses) do if on then learned=learned+1 end end end
    end
    local history=M.history(daily,14,now)
    local fortnight=0;for _,n in ipairs(history) do fortnight=fortnight+n end
    return {due=due,learned=learned,today=history[#history],streak=M.streak(daily,now),
        history=history,fortnight=fortnight}
end

-- The languages Home counts, as Learn counts them: the last book opened (its
-- saved options, so kept-in-English words match too); else nil. The languages are the global set (language_toggles.lua).
-- read(file) returns a book's saved options.
function M.lastBookOptions(lastfile,read)
    if type(lastfile)=='string' and read then
        local ok,options=pcall(read,lastfile)
        if ok and type(options)=='table' then return options end
    end
    return nil
end

-- Reads the saved study data directly (Home has no book or plugin instance).
function M.fromDisk(now)
    local DataStorage=require('datastorage')
    local dir=DataStorage:getSettingsDir()
    local Core=require('exposure_core')
    if not Core.toggles then pcall(function() Core.setToggles(require('language_toggles').new()) end) end
    local ok,settings=pcall(function() return require('luasettings'):open(dir..'/languageexposure.lua') end)
    local cards=ok and settings:readSetting('review_cards') or {}
    local familiar=ok and settings:readSetting('familiar') or {}
    local daily={}
    local f=io.open(dir..'/languageexposure/offline-study.json','rb')
    if f then
        local raw=f:read('*a');f:close()
        local good,state=pcall(require('json').decode,raw)
        if good and type(state)=='table' then daily=state.daily or {} end
    end
    local G=rawget(_G,'G_reader_settings')
    local lastfile=G and G:readSetting('lastfile')
    local options=M.lastBookOptions(lastfile,function(file)
        if not require('libs/libkoreader-lfs').attributes(file,'mode') then return nil end
        return require('docsettings'):open(file):readSetting('languageexposure')
    end)
    return M.summary(cards,familiar,daily,now,options)
end

-- A row of bars (oldest → today), painted directly. Today is solid; other days
-- dark grey; empty days a short light hairline so the timeline still reads.
function M.chart(values,opts)
    local Blitbuffer=require('ffi/blitbuffer')
    local Geom=require('ui/geometry')
    local Widget=require('ui/widget/widget')
    local Screen=require('device').screen
    local function px(v) return Screen:scaleBySize(v) end
    opts=opts or {}
    local bar_w,gap,height=px(opts.bar or 8),px(opts.gap or 3),px(opts.height or 34)
    local width=#values*bar_w+math.max(0,#values-1)*gap
    local max=1;for _,v in ipairs(values) do if v>max then max=v end end
    local chart=Widget:new{dimen=Geom:new{w=width,h=height}}
    function chart:paintTo(bb,x,y)
        self.dimen.x,self.dimen.y=x,y
        for i,v in ipairs(values) do
            local bx=x+(i-1)*(bar_w+gap)
            if v>0 then
                local h=math.max(px(3),math.floor(height*v/max+.5))
                bb:paintRect(bx,y+height-h,bar_w,h,i==#values and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_DARK_GRAY)
            else
                bb:paintRect(bx,y+height-px(2),bar_w,px(2),Blitbuffer.COLOR_LIGHT_GRAY)
            end
        end
    end
    return chart,width
end
return M
