-- The one card every popup uses while reading and studying (word cards,
-- recall, quick checks, the word test, chapter study, sync): white, a black
-- 2 px rounded border, black ✕ top-right where leaving is allowed, pill
-- buttons (primary filled black, secondary outlined, quiet text only), serif
-- for the foreign word and sans for everything else. No light-grey text.
--
-- spec (all optional):
--   id          what the card is ('front', 'back', 'offer', …; for tests and drivers)
--   title       small header label (left), beside the ✕
--   progress    {done,total}: a thin bar under the header; bar=fraction|-1 likewise
--   subtitle    a small line under the header (a chapter label)
--   prompt      a question above the term ("the language for “harbor”?"); prompt_note under it
--   term        the foreign word, large serif; reading = its pronunciation under it
--   context     the book's sentence (serif)
--   headline    a large sans line (a result)
--   meaning, note, status   the meaning, a smaller note, a small status line
--   hint        the smallest line ("Hold for options")
--   buttons     rows of {text,subtext,callback,enabled,style='primary'|nil|'quiet',tall,hidden}
--               (hidden keeps the space, so a row can appear later without moving the others)
--   placement   'bottom' | 'top' | 'center'
--   compact     tighter type and padding (the word card)
--   min_h       at least this tall, buttons pinned to the bottom (fixed study cards)
--   locked      no ✕ and nothing closes it but its buttons (required study)
--   modal       only the ✕ or a button closes it (taps outside are ignored)
--   tap_close   a tap anywhere closes it
--   hold        called when the card is held
--   close       called after the card is dismissed (✕, outside tap, swipe down)
local Blitbuffer=require('ffi/blitbuffer')
local Device=require('device')
local Font=require('ui/font')
local Geom=require('ui/geometry')
local GestureRange=require('ui/gesturerange')
local UI=require('ui/uimanager')
local InputContainer=require('ui/widget/container/inputcontainer')
local FrameContainer=require('ui/widget/container/framecontainer')
local CenterContainer=require('ui/widget/container/centercontainer')
local LeftContainer=require('ui/widget/container/leftcontainer')
local VGroup=require('ui/widget/verticalgroup')
local HGroup=require('ui/widget/horizontalgroup')
local VSpan=require('ui/widget/verticalspan')
local HSpan=require('ui/widget/horizontalspan')
local TextBox=require('ui/widget/textboxwidget')
local TextWidget=require('ui/widget/textwidget')
local Widget=require('ui/widget/widget')
local Screen=Device.screen
local BLACK,WHITE=Blitbuffer.COLOR_BLACK,Blitbuffer.COLOR_WHITE
-- Secondary text is dark grey (0x44), never the light grey e-ink loses.
local INK=Blitbuffer.Color8 and Blitbuffer.Color8(0x44) or Blitbuffer.COLOR_DARK_GRAY
local TRACK=Blitbuffer.COLOR_LIGHT_GRAY
local function px(v) return Screen:scaleBySize(v) end
local function face(name,size)
    local ok,f=pcall(Font.getFace,Font,name,size)
    if ok and f then return f end
    return Font:getFace('cfont',size)
end
local SERIF='SourceSerif4-Regular.ttf'
local SANS='cfont'

-- A thin progress line: a light track with the done part in black.
local Bar=Widget:extend{width=0,height=0,fraction=0}
function Bar:getSize() return Geom:new{w=self.width,h=self.height} end
function Bar:paintTo(bb,x,y)
    self.dimen=Geom:new{x=x,y=y,w=self.width,h=self.height}
    bb:paintRect(x,y+math.floor(self.height/2)-1,self.width,math.max(1,math.floor(self.height/3)),TRACK)
    local f=tonumber(self.fraction) or 0
    if f>0 then bb:paintRect(x,y,math.floor(self.width*math.min(1,f)+.5),self.height,BLACK) end
end

local Card=InputContainer:extend{}
function Card:init()
    self.dimen=Geom:new{x=0,y=0,w=Screen:getWidth(),h=Screen:getHeight()}
    self.ges_events={
        Tap={GestureRange:new{ges='tap',range=self.dimen}},
        Hold={GestureRange:new{ges='hold',range=self.dimen}},
        Swipe={GestureRange:new{ges='swipe',range=self.dimen}},
        Pan={GestureRange:new{ges='pan',range=self.dimen}},
    }
    self:build()
end
function Card:pill(button,width)
    local style=button.style or 'outline'
    local quiet=style=='quiet'
    local enabled=button.enabled~=false and button.callback~=nil
    local h=(button.subtext or button.tall) and px(66) or quiet and px(46) or px(54)
    if button.hidden then return VSpan:new{width=h} end
    -- Disabled: a dark-grey outline and dark-grey text (readable on e-ink).
    local fg=style=='primary' and WHITE or (enabled and BLACK or INK)
    -- `wrap`: a long label (an English sentence) wraps over lines and the pill grows to hold it, instead of being cut.
    local label
    if button.wrap then
        local box=TextBox:new{text=button.text,width=width-px(28),face=face(SANS,quiet and 18 or 19),alignment='center',
            bold=style=='primary',fgcolor=fg,padding=0}
        h=math.max(h,box:getSize().h+px(24))
        label=VGroup:new{align='center',box}
    else
        label=VGroup:new{align='center',
            TextWidget:new{text=button.text,face=face(SANS,quiet and 18 or 19),bold=style=='primary',
                fgcolor=fg,max_width=width-px(16)}}
    end
    if button.subtext then
        label[2]=TextWidget:new{text=button.subtext,face=face(SANS,15),
            fgcolor=style=='primary' and WHITE or (enabled and BLACK or INK),max_width=width-px(16)}
    end
    local frame=FrameContainer:new{width=width,height=h,radius=math.floor(px(54)/2),padding=0,
        bordersize=quiet and 0 or px(2),
        color=enabled and BLACK or INK,
        background=style=='primary' and (enabled and BLACK or INK) or WHITE,
        CenterContainer:new{dimen=Geom:new{w=width-px(4),h=h-px(4)},label}}
    if enabled then self.hits[#self.hits+1]={widget=frame,button=button} end
    return frame
end
function Card:build()
    local spec=self.spec
    local compact=spec.compact
    local margin=px(14)
    local width=Screen:getWidth()-margin*2
    local pad=compact and px(22) or px(26)
    local border=px(2)
    local inner=width-pad*2-border*2
    self.covers_fullscreen=nil
    self.hits={}
    local body=VGroup:new{align='center'}
    local function add(w) body[#body+1]=w end
    local function space(h) add(VSpan:new{width=px(h)}) end
    local function text(value,f,color,bold)
        if not value or value=='' then return end
        add(TextBox:new{text=value,width=inner,alignment='center',face=f,fgcolor=color,bold=bold,padding=0})
    end
    -- The ✕ sits in the top-right corner (painted over the card, see paintTo);
    -- a header row only when there is a label beside it.
    self.has_close=not spec.locked
    local cw=px(44)
    if spec.title and spec.title~='' then
        add(LeftContainer:new{dimen=Geom:new{w=inner,h=cw},
            TextWidget:new{text=spec.title,face=face(SANS,16),bold=true,fgcolor=BLACK,max_width=inner-cw-px(8)}})
    elseif self.has_close and not compact then
        space(30)
    else
        space(compact and 4 or 8)
    end
    local fraction=nil
    if spec.progress and (tonumber(spec.progress.total) or 0)>0 then fraction=spec.progress.done/spec.progress.total
    elseif spec.bar then fraction=spec.bar end
    if fraction then
        space(2)
        self.bar=Bar:new{width=inner,height=px(4),fraction=fraction}
        add(self.bar)
    end
    if spec.subtitle and spec.subtitle~='' then space(10);text(spec.subtitle,face(SANS,15),INK) end
    if spec.prompt then
        space(compact and 6 or 14)
        -- (Keep the first line clear of the ✕ when there is no header row.)
        text(spec.prompt,face(SANS,compact and 21 or 23),BLACK)
        if spec.prompt_note then space(4);text(spec.prompt_note,face(SANS,17),INK) end
    end
    if spec.term then
        space(compact and (spec.prompt and 10 or 0) or 16)
        text(spec.term,face(SERIF,spec.term_size or (compact and 34 or 46)),BLACK)
        if spec.reading then space(compact and 0 or 2);text(spec.reading,face(SANS,compact and 18 or 21),INK) end
        if spec.context then space(10);text(spec.context,face(SERIF,19),INK) end
        space(compact and 6 or 14)
    elseif not spec.prompt then space(compact and 4 or 10) end
    if spec.headline then text(spec.headline,face(SANS,26),BLACK,true);space(8) end
    text(spec.meaning,face(SANS,compact and 19 or (spec.term and 22 or 21)),BLACK)
    if spec.note and spec.note~='' then space(compact and 2 or 6);text(spec.note,face(SANS,compact and 15 or 16),INK) end
    local status,hint=spec.status~='' and spec.status or nil,spec.hint~='' and spec.hint or nil
    -- (A compact card puts its status and hint on one line.)
    if compact and status and hint then status,hint=status..'  ·  '..hint,nil end
    if status then space(compact and 6 or 10);text(status,face(SANS,compact and 14 or 15),INK) end
    if hint then space(compact and 6 or 12);text(hint,face(SANS,14),INK) end
    -- Actions: each row shares the width; quiet rows sit tighter.
    local actions=VGroup:new{align='center'}
    local gap=px(10)
    local rows=0
    for _,row in ipairs(spec.buttons or {}) do
        local n=#row
        if n>0 then
            local w=math.floor((inner-gap*(n-1))/n)
            local line=HGroup:new{align='center'}
            for i,button in ipairs(row) do
                if i>1 then line[#line+1]=HSpan:new{width=gap} end
                line[#line+1]=self:pill(button,w)
            end
            if rows>0 then actions[#actions+1]=VSpan:new{width=row[1].style=='quiet' and px(4) or px(10)} end
            actions[#actions+1]=line;rows=rows+1
        end
    end
    local top_pad,bottom_pad=compact and px(12) or px(10),compact and px(14) or px(18)
    local filler=px(compact and 12 or 18)
    if spec.min_h and rows>0 then
        local fixed=body:getSize().h+actions:getSize().h+top_pad+bottom_pad+2*border
        filler=math.max(filler,spec.min_h-fixed)
    end
    local all=VGroup:new{align='center',body}
    if rows>0 then all[2]=VSpan:new{width=filler};all[3]=actions else all[2]=VSpan:new{width=px(compact and 0 or 6)} end
    self.card=FrameContainer:new{width=width,radius=px(18),bordersize=border,padding=pad,padding_top=top_pad,
        padding_bottom=bottom_pad,background=WHITE,color=BLACK,all}
    local size=self.card:getSize()
    local placement=spec.placement or 'bottom'
    local y=placement=='top' and margin or placement=='center' and math.floor((Screen:getHeight()-size.h)/2)
        or Screen:getHeight()-size.h-margin
    self.region=Geom:new{x=margin,y=math.max(0,y),w=size.w,h=size.h}
    if self.has_close then
        local cx=self.region.x+self.region.w-pad-cw+px(12)
        local cy=self.region.y+(spec.title and spec.title~='' and top_pad or px(6))
        self.close_region=Geom:new{x=cx-px(8),y=cy-px(6),w=cw+px(14),h=cw+px(12)}
        self.close_at={x=cx,y=cy,w=cw}
        self.close_glyph=self.close_glyph or TextWidget:new{text='✕',face=face(SANS,compact and 18 or 20),fgcolor=BLACK}
    else self.close_region=nil end
end
-- Its natural height, for cards that must keep one size through a flow.
function Card:height() return self.card:getSize().h end
function Card:paintTo(bb,x,y)
    self.card:paintTo(bb,self.region.x,self.region.y)
    if self.close_region then
        local g=self.close_glyph;local s=g:getSize()
        g:paintTo(bb,self.close_at.x+math.floor((self.close_at.w-s.w)/2),self.close_at.y+math.floor((self.close_at.w-s.h)/2))
    end
end
function Card:dirty() return self.region end
function Card:dismiss()
    if self.spec.locked then return true end
    UI:close(self,'ui',self:dirty())
    if self.spec.close then self.spec.close() end
    return true
end
function Card:onTap(_,ges)
    local pos=ges and ges.pos
    if not pos then return true end
    for _,hit in ipairs(self.hits) do
        if hit.widget.dimen and pos:intersectWith(hit.widget.dimen) then
            hit.button.callback();return true
        end
    end
    if self.close_region and pos:intersectWith(self.close_region) then return self:dismiss() end
    if self.spec.tap_close then return self:dismiss() end
    if not pos:intersectWith(self.region) and not self.spec.modal then return self:dismiss() end
    return true
end
function Card:onHold(_,ges)
    local pos=ges and ges.pos
    if self.spec.hold and (not pos or pos:intersectWith(self.region)) then self.spec.hold() end
    return true
end
function Card:onSwipe(_,ges)
    -- Swipe the sheet down to put it away, like the menu.
    if ges and ges.direction=='south' and not self.spec.locked and not self.spec.modal then return self:dismiss() end
    return true
end
function Card:onPan() return true end
function Card:onClose() return self:dismiss() end
function Card:onCloseWidget() UI:setDirty(nil,'ui',self:dirty()) end
-- Replace the content in place (a reveal, the next card, sync progress).
function Card:update(spec)
    local old=self:dirty()
    if spec.close==nil then spec.close=self.spec.close end  -- keep the dismiss hook
    self.spec=spec;self:build()
    local new=self:dirty()
    local region=old:combine(new)
    -- A smaller or moved card uncovers page pixels: repaint what is beneath too.
    if new.h<old.h or new.y~=old.y or new.w<old.w then UI:setDirty('all','ui',region)
    else UI:setDirty(self,'ui',region) end
end

local V={}
function V.show(spec)
    local card=Card:new{spec=spec}
    card.buttons=spec.buttons
    UI:show(card,'ui',card:dirty())
    return card
end
-- The height a spec's card would have (nothing is shown).
function V.height(spec)
    local card=Card:new{spec=spec}
    local h=card:height()
    pcall(function() card.card:free() end)
    return h
end
-- The tallest of several specs: give each min_h of it and they share one size.
function V.fit(specs)
    local h=0
    for _,s in ipairs(specs) do local ok,v=pcall(V.height,s);if ok and v then h=math.max(h,v) end end
    return h>0 and h or nil
end
-- Above or below a word on the page: the side away from it.
function V.away(box)
    local height=Screen and Screen.getHeight and Screen:getHeight()
    if box and box.y and height and box.y>height*.5 then return 'top' end
    return 'bottom'
end
V.Card=Card
return V
