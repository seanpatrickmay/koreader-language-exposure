-- Sentence exposure: a whole short sentence of the book shown in the target
-- language, drawn in the line boxes of the English it replaces. The third
-- level after words and phrases; same Off/Auto/On control as phrases.
-- A sentence is drawn only when all of it is on the current page and its
-- translation fits those lines at 80% of the book's type size or more.
local Core=require('exposure_core')
local Layout=require('sentence_layout')
local S={}
S.PER_PAGE=1

-- On for one language (or for any active language when code is nil). With a
-- learner model the autopilot decides per language; without one, only the
-- Phrases & sentences override can turn them on.
function S.on(self,code)
    if not code then
        for _,c in ipairs(Core.activeLanguages(self.options)) do if S.on(self,c) then return true end end
        return false
    end
    if self.knowledge then
        local extra=self.knownBesides and self:knownBesides(code) or nil
        local ok,_,sentences=pcall(require('autopilot').levels,self.knowledge,code,self.options,nil,extra)
        return ok and sentences==true
    end
    return Core.sentencesOn(self.options,nil)
end

-- Stable per-page rotation of eligible sentence languages so mixed-language readers
-- see sentences in all their eligible languages rather than always the first.
function S.order(langs,page_id)
    if type(langs)~='table' or #langs<=1 then return langs or {} end
    local h=0
    local key=tostring(page_id or '')
    for i=1,#key do h=(h*31+key:byte(i))%1000003 end
    local start=(h%#langs)+1
    local out={}
    for i=0,#langs-1 do out[#out+1]=langs[((start-1+i)%#langs)+1] end
    return out
end

function S.load(self,DataStorage,JSON)
    self.sentence_packs={}
    if not self.book_md5 then return end
    for _,code in ipairs(Core.activeLanguages(self.options)) do
        -- Loaded whatever the level (the page checks S.on): it may turn on while offline.
        local f=io.open(DataStorage:getSettingsDir()..'/languageexposure/packs/'..self.book_md5..'-'..code..'-sentences.json','rb')
        if f then
            local raw=f:read('*a');f:close()
            local ok,value=pcall(JSON.decode,raw or '')
            local pack=ok and Core.validate(value,self.book_md5)
            if pack then self.sentence_packs[code]=pack end
        end
    end
end

-- A sentence starting at this word: looked up like a word (first word and
-- its context); the words that follow must spell the rest. Engine words such
-- as "don't" or "well-known" count as their letter runs, as on the relay.
-- Returns entry, language and the end of its last word, only if that is
-- still on this page.
function S.match(self,doc,word,before,after,ending,active)
    local excluded=self.options and self.options.excluded
    for _,code in ipairs(active) do
        local pack=self.sentence_packs and self.sentence_packs[code]
        local entry=pack and Core.lookup(pack,word,before,after)
        if entry and entry[code] and entry.kind=='sentence' and type(entry.phrase)=='string'
            and not ((excluded and excluded[code] or {})[Core.sense(entry,code)]) then
            local parts=Core.words(entry.phrase)
            local n,last,ok=1,ending,parts[1]==word:lower()
            local steps=0
            while ok and n<#parts do
                steps=steps+1
                if steps>#parts*3+10 then ok=false;break end
                local start=doc:getNextVisibleWordStart(last)
                local stop=start and doc:getNextVisibleWordEnd(start)
                local text=stop and doc:getTextFromXPointers(start,stop)
                if not text then ok=false;break end
                for _,t in ipairs(Core.words(text)) do
                    n=n+1
                    if parts[n]~=t then ok=false;break end
                end
                last=stop
            end
            if ok and n==#parts and doc:isXPointerInCurrentPage(last) then return entry,code,last end
        end
    end
end

-- What goes on the page: the text (the reading alone when a language with a reading aid is set to show that);
-- the card shows both.
function S.label(entry,code,options)
    if Core.readingMode(options,code)=='reading' then return Core.reading(entry,code),'en' end
    return entry[code].text,code
end

-- Lay the translation into the sentence's line boxes; nil leaves it English.
function S.build(self,doc,entry,code,pointer,last,deps)
    local rects=Layout.lines(doc:getScreenBoxesFromPositions(pointer,last,true))
    if #rects==0 or #rects>Layout.MAX_LINES then return end
    local smallest=math.huge
    for _,r in ipairs(rects) do
        if r.w<=2 or r.h<=2 then return end
        smallest=math.min(smallest,r.h)
    end
    local text,lang=S.label(entry,code,self.options)
    for _,scale in ipairs(Layout.SCALES) do
        local ok,face=pcall(deps.face,scale)
        if not ok or not face then return end
        local cache,tallest={},0
        local function measure(t)
            if not cache[t] then
                local w=deps.TextWidget:new{text=t,face=face,padding=0,lang=lang,use_xtext=true}
                local size=w:getSize();w:free()
                cache[t]=size.w;tallest=math.max(tallest,size.h)
            end
            return cache[t]
        end
        local lines=Layout.layout(text,rects,measure,lang)
        -- Taller than the line it sits in would paint over the next line.
        if lines and tallest<=smallest*1.15 then
            local pieces={}
            for _,line in ipairs(lines) do
                local rect=rects[line.rect]
                for _,p in ipairs(line.pieces) do
                    local w=deps.TextWidget:new{text=p.text,face=face,padding=0,fgcolor=deps.black,lang=lang,use_xtext=true}
                    local size=w:getSize()
                    pieces[#pieces+1]={widget=w,x=rect.x+p.x,y=rect.y+math.floor((rect.h-size.h)/2)}
                end
            end
            return {entry=entry,language=code,available={[code]=entry},rects=rects,pieces=pieces,box=rects[1],scale=scale}
        end
    end
end

function S.free(self)
    for _,item in ipairs(self.sentence_overlays or {}) do
        for _,p in ipairs(item.pieces) do p.widget:free() end
    end
    self.sentence_overlays={}
end

function S.contains(rects,x,y)
    for _,r in ipairs(rects or {}) do if Core.contains(r,x,y) then return true end end
    return false
end

-- Blank the English lines and draw the translation; a sentence touching a
-- highlight, a link or the screen edge stays English.
function S.paint(self,bb,x,y,highlight,background)
    local doc=self.ui.document
    for _,item in ipairs(self.sentence_overlays or {}) do
        local blocked=false
        for _,r in ipairs(item.rects) do
            if r.x+x<0 or r.y+y<0 or r.x+x+r.w>bb:getWidth() or r.y+y+r.h>bb:getHeight() then blocked=true end
            for _,hl in ipairs(highlight.visible_boxes or {}) do
                if hl.rect and Core.overlap(r,hl.rect) then blocked=true end
            end
            local href=not blocked and doc:getLinkFromPosition({x=r.x+r.w/2,y=r.y+r.h/2})
            if type(href)=='string' and href~='' then blocked=true end
            if blocked then break end
        end
        if not blocked then
            local screen={}
            for _,r in ipairs(item.rects) do
                bb:paintRect(r.x+x,r.y+y,r.w,r.h,background)
                screen[#screen+1]={x=r.x+x,y=r.y+y,w=r.w,h=r.h}
            end
            for _,p in ipairs(item.pieces) do p.widget:paintTo(bb,p.x+x,p.y+y) end
            self.hits[#self.hits+1]={entry=item.entry,language=item.language,available=item.available,box=screen[1],rects=screen}
            if self.display_stats then self.display_stats.sentences_drawn=(self.display_stats.sentences_drawn or 0)+1 end
        end
    end
end

-- Tap on a drawn sentence: the translation, its pinyin and the English.
function S.card(self,entry,language,box)
    local translation=entry[language]
    local key=Core.sense(entry,language)
    local dialog
    local UIManager=require('ui/uimanager')
    local buttons={{{text='Keep in English',style='quiet',callback=function()
        self.options.excluded=self.options.excluded or {}
        self.options.excluded[language]=self.options.excluded[language] or {}
        self.options.excluded[language][key]=true
        UIManager:close(dialog);self:save()
    end}}}
    -- The word card's look: compact, on the side away from the sentence.
    local View=require('study_view')
    local placement='bottom'
    if View.away then placement=View.away(box) else
        local has_device,device=pcall(require,'device')
        local height=has_device and device.screen and device.screen.getHeight and device.screen:getHeight()
        if box and box.y and height and box.y>height*.5 then placement='top' end
    end
    local multi=#Core.activeLanguages(self.options)>1
    dialog=View.show{id='sentence',compact=true,term_size=26,status=multi and Core.labels[language] or nil,
        term=Core.readingMode(self.options,language)=='reading' and Core.reading(entry,language) or translation.text,
        reading=Core.readingMode(self.options,language)~='reading' and Core.reading(entry,language) or nil,
        meaning=entry.gloss,note=Core.cardNote(entry,language),placement=placement,buttons=buttons}
    return dialog
end

return S
