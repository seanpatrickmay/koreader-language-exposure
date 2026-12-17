-- Where a translation sits in the English word's slot, and the sizes it may
-- shrink to. Pure: the page is never reflowed, so the translation must fit the
-- English word's box; these rules decide size and position inside it.
local P={}
-- The book's size first, then a little smaller (as sentences do,
-- sentence_layout.lua); below 85% the word stays English.
P.SCALES={1,0.92,0.85}

local function set(list) local s={};for _,c in ipairs(list) do s[c]=true end;return s end
-- Punctuation that hugs the word before it: , . ; : ! ? ) ’ ” … dashes, CJK closings.
local CLOSING=set{',','.',';',':','!','?',')',']','}','\'','"','-','\226\128\153','\226\128\157','\226\128\166',
    '\226\128\148','\226\128\147','\194\187','\226\128\186',
    '\239\188\140','\227\128\130','\227\128\129','\239\188\155','\239\188\154','\239\188\129','\239\188\159',
    '\239\188\137','\227\128\141','\227\128\143','\227\128\139'}
-- Punctuation that hugs the word after it: ( [ “ ‘ « and straight quotes.
local OPENING=set{'(','[','{','\'','"','\226\128\156','\226\128\152','\194\171','\226\128\185',
    '\239\188\136','\227\128\140','\227\128\142','\227\128\138'}
local CHAR='[%z\1-\127\194-\244][\128-\191]*'

-- The text right after the English word (", and they") starts with closing punctuation.
function P.closingAfter(text)
    local c=type(text)=='string' and text:match('^'..CHAR)
    return c and CLOSING[c]==true or false
end
-- The text right before the English word ("said “") ends with opening punctuation.
function P.openingBefore(text)
    local c=type(text)=='string' and text:match(CHAR..'$')
    return c and OPENING[c]==true or false
end
-- `a` (the previous word's last box) is on the same screen line as `b`, before it.
function P.sameLine(a,b)
    if type(a)~='table' or type(b)~='table' or not (a.x and a.y and a.w and a.h) then return false end
    return math.abs((a.y+a.h/2)-(b.y+b.h/2))<math.min(a.h,b.h)/2 and a.x+a.w<=b.x+2
end

-- x of the translation in a slot `slot_w` wide. m: {w=, ink_l=, ink_r=}
-- (ink relative to m's left edge, optional). place: {line_start=, opening=, closing=}.
-- Line start (or an opening quote before): flush left, never a gap where a
-- line begins. Closing punctuation after: flush right, against it. Otherwise
-- centred, so the slack reads as slightly wider word spaces on both sides.
-- No place: flush left (the old rule).
function P.offset(slot_w,m,place)
    local slack=slot_w-m.w
    local x
    if slack<0 then x=math.floor(slack/2)
    elseif not place or place.line_start or place.opening then x=0
    elseif place.closing then x=slack
    else x=math.floor(slack/2) end
    -- Ink (accents, overhangs) stays inside the slot.
    if m.ink_l and m.ink_r then
        x=math.max(math.min(x,slot_w-1-m.ink_r),-m.ink_l)
    end
    return x
end

-- The English word's ink that overhangs its box (a y's serif, an f's hook):
-- per row, a run of ink that continues from the box's edge column outward,
-- at most `max` px, stopping at the first blank pixel, so punctuation set
-- apart from the word is kept. ink(x,y) with x relative to the box (may be
-- negative or >= w). Returns {{x=,y=,w=}} runs to blank.
function P.overhangs(ink,w,h,max)
    max=max or 4
    local runs={}
    for y=0,h-1 do
        if ink(w-1,y) then
            local n=0
            while n<max and ink(w+n,y) do n=n+1 end
            if n>0 then runs[#runs+1]={x=w,y=y,w=n} end
        end
        if ink(0,y) then
            local n=0
            while n<max and ink(-1-n,y) do n=n+1 end
            if n>0 then runs[#runs+1]={x=-n,y=y,w=n} end
        end
    end
    return runs
end

-- The first scale at which try(scale) returns a result: result, extra, scale.
function P.ladder(try,scales)
    for _,scale in ipairs(scales or P.SCALES) do
        local a,b=try(scale)
        if a then return a,b,scale end
    end
end

return P
