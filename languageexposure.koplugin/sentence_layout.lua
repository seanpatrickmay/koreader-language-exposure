-- Laying a translated sentence into the line boxes of the English sentence it
-- replaces. Pure: widths come from a measure(text) function, so the host
-- tests run without fonts. Nothing reflows: the translation must fit the same
-- line rectangles, or the sentence stays English.
local Languages=require('languages')
local L={}
-- Book type size first, then smaller; below 80% a sentence stays English.
L.SCALES={1,0.92,0.85,0.8}
L.MAX_LINES=8

local ENDINGS={'\227\128\130','\239\188\129','\239\188\159','\226\128\166','.','!','?'} -- 。！？… . ! ?
-- The English closing punctuation (and closing quote) stays on the page right
-- after the replaced words, so the translation's own is dropped.
function L.displayText(text)
    text=(text or ''):gsub('^%s+',''):gsub('%s+$','')
    local changed=true
    while changed do
        changed=false
        for _,e in ipairs(ENDINGS) do
            local rest=text:sub(1,-#e-1)
            if text:sub(-#e)==e and rest:find('[%w\128-\255]') then text=rest:gsub('%s+$','');changed=true end
        end
    end
    return text
end

-- One rectangle per screen line, top to bottom: CREngine may split a line
-- into segments (inline styles); segments on the same line are merged.
function L.lines(boxes)
    local sorted={}
    for _,b in ipairs(boxes or {}) do
        if type(b)=='table' and b.w and b.h and b.w>0 and b.h>0 then sorted[#sorted+1]={x=b.x,y=b.y,w=b.w,h=b.h} end
    end
    table.sort(sorted,function(a,b) if a.y~=b.y then return a.y<b.y end return a.x<b.x end)
    local lines={}
    for _,b in ipairs(sorted) do
        local last=lines[#lines]
        if last and math.abs((b.y+b.h/2)-(last.y+last.h/2))<math.min(b.h,last.h)/2 then
            local right=math.max(last.x+last.w,b.x+b.w)
            last.x=math.min(last.x,b.x);last.w=right-last.x
            local bottom=math.max(last.y+last.h,b.y+b.h)
            last.y=math.min(last.y,b.y);last.h=bottom-last.y
        else lines[#lines+1]=b end
    end
    return lines
end

-- Closing punctuation never starts a line.
local CLOSING={['\239\188\140']=1,['\227\128\130']=1,['\227\128\129']=1,['\239\188\155']=1,['\239\188\154']=1,
    ['\239\188\129']=1,['\239\188\159']=1,['\239\188\137']=1,['\227\128\141']=1,['\227\128\143']=1,['\227\128\139']=1,
    [',']=1,['.']=1,[';']=1,[':']=1,['!']=1,['?']=1,[')']=1}
-- A language whose registry tokenizer is not "space" (dict-longest: no spaces between words) wraps between
-- characters.
local function perCharacter(language)
    local reg=Languages.by_code[language]
    return reg~=nil and reg.tokenizer~='space'
end
-- Units that may wrap: words, or single characters for a language without spaces (Latin runs
-- such as names and numbers stay whole).
function L.tokens(text,language)
    local tokens={}
    if not perCharacter(language) then
        for t in text:gmatch('%S+') do tokens[#tokens+1]=t end
        return tokens
    end
    for ch in text:gmatch('[%z\1-\127\194-\244][\128-\191]*') do
        local prev=tokens[#tokens]
        if ch:match('^%s$') then
            -- spaces only separate Latin runs
            if prev and prev:match('[%w]$') then tokens[#tokens+1]='' end
        elseif CLOSING[ch] and prev and prev~='' then tokens[#tokens]=prev..ch
        elseif ch:match('^[%w\'%-]$') and prev and prev~='' and prev:match('[%w\'%-]$') then tokens[#tokens]=prev..ch
        else
            if prev=='' then tokens[#tokens]=ch else tokens[#tokens+1]=ch end
        end
    end
    if tokens[#tokens]=='' then tokens[#tokens]=nil end
    return tokens
end

-- Greedy fill. target(r, used_before) may stop a line early to balance lines.
local function fill(tokens,widths,rects,sep,balance)
    local total=0
    for i,w in ipairs(widths) do total=total+w+(i>1 and sep or 0) end
    local capacity=0
    for _,r in ipairs(rects) do capacity=capacity+r.w end
    local lines,i,done,share=({}),1,0,0
    for r,rect in ipairs(rects) do
        share=share+rect.w
        local line={rect=r,tokens={},widths={},used=0}
        while i<=#tokens do
            local add=(#line.tokens>0 and sep or 0)+widths[i]
            if line.used+add>rect.w-2 then break end
            -- Balanced: stop once this line has its share of the sentence.
            if balance and r<#rects and #line.tokens>0 and done+line.used+add/2>total*share/capacity then break end
            line.tokens[#line.tokens+1]=tokens[i];line.widths[#line.widths+1]=widths[i]
            line.used=line.used+add;i=i+1
        end
        -- Only the first box (a sentence starting at the end of a line) may stay empty.
        if #line.tokens==0 and i<=#tokens and r>1 then return nil end
        done=done+line.used+(#line.tokens>0 and sep or 0)
        lines[#lines+1]=line
        if i>#tokens then break end
    end
    if i<=#tokens then return nil end
    return lines
end

-- Fit `text` into the English sentence's line rectangles. Returns
-- {{rect=index, pieces={{text=, x=, w=}}}} with x relative to the rectangle,
-- or nil when it cannot fit.
function L.layout(text,rects,measure,language)
    if #rects==0 or #rects>L.MAX_LINES then return nil end
    local tokens=L.tokens(L.displayText(text),language)
    if #tokens==0 then return nil end
    local widths,sum={},0
    for i,t in ipairs(tokens) do widths[i]=measure(t);sum=sum+widths[i] end
    local sep=perCharacter(language) and 0 or measure(' ')
    local lines=fill(tokens,widths,rects,sep,true) or fill(tokens,widths,rects,sep,false)
    if not lines then return nil end
    -- Justified like the book; a line that would gape keeps natural spacing
    -- and starts where the English started (like a word overlay), so any
    -- slack reads as space before the next English text.
    local cap=perCharacter(language) and (sum/#tokens)*0.5 or sep*2.5
    for _,line in ipairs(lines) do
        local rect=rects[line.rect]
        local n,slack=#line.tokens,rect.w-line.used
        local gap,x=sep,0
        if n>1 and slack>0 and slack/(n-1)<=cap then gap=sep+slack/(n-1) end
        line.pieces={}
        for j,t in ipairs(line.tokens) do
            line.pieces[j]={text=t,x=math.floor(x+0.5),w=line.widths[j]}
            x=x+line.widths[j]+gap
        end
        line.tokens,line.widths=nil,nil
        line.y,line.h=rect.y,rect.h
    end
    return lines
end

return L
