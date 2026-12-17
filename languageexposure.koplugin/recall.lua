-- Recall in the book. A word whose card is due stays in English on the page,
-- in a box: trying to remember the target language before seeing it does far more
-- than seeing it again. A tap asks for the target language, shows it, and the reader
-- says whether they knew it: a real review (source "recall"), like a card's.
-- At most one a page; a word offered and not tapped goes back to showing its
-- the language for the rest of the day (reading still reviews it then).
local Core=require('exposure_core')
local Experiments=require('experiments')
local R={}
R.PER_PAGE=1

function R.enabled(options) return type(options)=='table' and options.recall~=false end

-- A card that can be answered now: on this Kindle's own schedule (offline),
-- studied, due. (Cards only known from before, or from Anki, wait for a sync.)
function R.due(card,now)
    return type(card)=='table' and card.offline==true and (card.ready==true or (card.ready==nil and (card.step or 0)>0))
        and type(card.due)=='number' and card.due<=now
end

-- The language to recall a candidate in, or nil. offered: {[key]={day=,page=}}:
-- a word offered on another page today is not offered again (the same page,
-- redrawn, keeps it).
function R.choose(candidate,active,cards,familiar,offered,now,page)
    if candidate.phrase or (candidate.entry and candidate.entry.kind) then return end
    local today=Core.learningDay(now)
    for _,code in ipairs(active) do
        local entry=candidate.available[code]
        if entry then
            local sense=Core.sense(entry,code)
            local key=code..':'..sense
            local o=offered[key]
            -- Half the words, by a fixed hash: the other half is the comparison (experiments.lua).
            if Experiments.arm('recall',key)==1 and R.due(cards[key],now) and not ((familiar or {})[code] or {})[sense]
                and not (o and o.day==today and o.page~=page) then
                return code,entry,key
            end
        end
    end
end

-- The mark: a box around the English word (the word itself stays as
-- printed), so it can't be read past. The dashed line under it was easy to
-- miss (update 36). 3 px, dark grey; its sides stand PAD px out into the
-- spaces either side, so it frames the word without touching its letters;
-- top and bottom stay inside the line, off the lines above and below.
R.LINE,R.PAD=3,3
function R.paint(bb,dx,dy,box,color)
    local t=R.LINE
    local W,H=bb.getWidth and bb:getWidth() or math.huge,bb:getHeight()
    local x0,y0=math.max(dx-R.PAD,0),math.max(dy,0)
    local x1,y1=math.min(dx+box.w+R.PAD,W),math.min(dy+box.h,H)
    local w,h=x1-x0,y1-y0
    if box.w<2 or w<2*t or h<2*t then return end
    bb:paintRect(x0,y0,w,t,color)
    bb:paintRect(x0,y1-t,w,t,color)
    bb:paintRect(x0,y0+t,t,h-2*t,color)
    bb:paintRect(x1-t,y0+t,t,h-2*t,color)
end

function R.offer(offered,key,now,page)
    offered[key]={day=Core.learningDay(now),page=page}
end

-- Grade 3 (knew it) or 1 (didn't) on the word's card. Returns the card or nil, error.
function R.answer(offline,key,language,knew,now,response_ms,entry)
    local held=type(offline)=='table' and offline.state and offline.state.cards and offline.state.cards[key]
    if not held or held.rebind then return nil,'this word waits for the next sync' end
    local ok,card=pcall(offline.grade,offline,{key=key,language=language,entry=entry},knew and 3 or 1,now,nil,
        {source='recall',response_ms=response_ms})
    if not ok then return nil,card end
    return card
end

-- The card: the English word and its gloss; "Show <language>" reveals the answer
-- in the same card, then "I didn’t" / "I knew it" records it. (Question,
-- answers, their order and what they record are as before: only the look is
-- the shared card. Both answers look alike, so neither is suggested.)
function R.card(owner,hit)
    local UIManager=require('ui/uimanager')
    local View=require('study_view')
    local entry,code=hit.entry,hit.language
    local key=code..':'..Core.sense(entry,code)
    local started=require('anki_study').clock()
    local card
    local function close() if card then local c=card;card=nil;UIManager:close(c) end end
    local function record(knew)
        close()
        local ms=require('anki_study').clock()-started
        local result,err=R.answer(owner:getOfflineStudy(),key,code,knew,os.time(),ms>0 and math.floor(ms) or nil,entry)
        if not result then owner:message('That answer could not be saved: '..tostring(err));return end
        owner:clearPage();UIManager:setDirty(owner.ui,'ui')
    end
    local t=entry[code] or {}
    local label=Core.labels[code] or code
    local question=label..' for “'..tostring(entry.word)..'”?'
    local gloss=(entry.gloss and entry.gloss~='') and ('('..entry.gloss..')') or nil
    local placement=View.away and View.away(hit.box) or 'bottom'
    local reveal
    local function front()
        return {id='recall',prompt=question,prompt_note=gloss,placement=placement,compact=true,
            buttons={{{text='Not now',tall=true,callback=close},{text='Show '..label,tall=true,callback=function() reveal() end}}}}
    end
    local function back()
        return {id='recall_answer',prompt=question,prompt_note=gloss,term=t.text or '',
            reading=(Core.reading(entry,code) and Core.reading(entry,code)~='') and Core.reading(entry,code) or nil,
            note=(t.note and t.note~='') and t.note or nil,placement=placement,compact=true,
            buttons={{{text='I didn’t',tall=true,callback=function() record(false) end},
                {text='I knew it',tall=true,callback=function() record(true) end}}}}
    end
    -- One size for both, so the answers appear where the first buttons were.
    local h=View.fit and View.fit{front(),back()} or nil
    local function put(spec)
        spec.min_h=h;spec.close=function() card=nil end
        if card and card.update then card:update(spec) else close();card=View.show(spec) end
    end
    reveal=function() put(back()) end
    put(front())
    return card
end

return R
