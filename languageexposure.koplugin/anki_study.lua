-- The review card view (plan 5 section 2.9): the due reviews of the break card, after the unit step. It only reviews cards that
-- exist (Study.reviews); it never makes one. Sync transfers the durable review journal; opening/revealing/grading a card never calls
-- the network.
local UI=require('ui/uimanager')
local Core=require('exposure_core')
local Study=require('study_core')
local Schedule=require('offline_schedule')
local View=require('study_view')
local A={};A.__index=A
-- "Got it" counts as Easy only for a review card recalled at once: the reveal
-- tapped within this long of the card appearing. (The time from reveal to
-- "Got it" says nothing about recall: it is about a second for every answer.)
A.EASY_RECALL_MS=2500
-- Milliseconds (KOReader's clock; whole seconds without it).
function A.clock()
    local ok,time=pcall(require,'ui/time')
    if ok and type(time)=='table' and time.now and time.to_ms then
        local ok2,ms=pcall(function() return time.to_ms(time.now()) end)
        if ok2 and type(ms)=='number' then return ms end
    end
    return os.time()*1000
end
-- IPA for a language's text, or nil (the language has no list or rules, none installed, or a word it lacks).
function A.sound(o,code,text)
    if type(o.path)~='string' then return nil end
    local ok,ipa=pcall(function() return require('pronounce').text(o.path,code,text) end)
    return ok and ipa or nil
end
function A.new(owner) return setmetatable({owner=owner,offline=owner:getOfflineStudy()},A) end
function A:unwait() if self.wait_timer then UI:unschedule(self.wait_timer);self.wait_timer=nil end end
function A:close() self:unwait();if self.dialog then UI:close(self.dialog);self.dialog=nil end end
function A:cancel() self:close() end
-- Require mode's way out, confirmed inside the same card.
function A:disable()
    local back=self.current
    self:show{id='disable',meaning='Make the break card optional?',note='Your answers and review schedule stay saved.',
        min_h=back and back.min_h,no_exit=true,modal=true,buttons={
            {{text='Keep studying',style='primary',tall=true,callback=function() if back then self:show(back) else self:card() end end}},
            {{text='Make study optional',style='quiet',callback=function()
                if self.owner.setStudyMode then self.owner:setStudyMode('offer') end
                self.required=false
                self:close()
            end}}}}
end
-- The frame every study screen shares: centred (or the opts.placement of the review); in Require mode locked (no ✕),
-- with "Make study optional" as its one way out.
function A:decorate(spec)
    spec.locked=(self.required and not spec.free) or nil
    spec.placement=spec.placement or self.placement or 'center'
    if spec.locked and not spec.no_exit and not spec.exit_row then
        spec.buttons=spec.buttons or {}
        spec.buttons[#spec.buttons+1]={{text='Make study optional',style='quiet',callback=function() self:disable() end}}
        spec.exit_row=true
    end
    return spec
end
-- One card for the whole session: each screen replaces the last in place.
function A:show(spec)
    self:unwait()
    self:decorate(spec)
    spec.close=function() self.dialog=nil end
    self.current=spec
    if self.dialog and self.dialog.update then self.dialog:update(spec)
    else
        if self.dialog then UI:close(self.dialog) end
        self.dialog=View.show(spec)
    end
end
-- The sentence a word came from, when the pack still has it.
local function words(text,n,from_end)
    local list={};for w in (text or ''):gmatch('%S+') do list[#list+1]=w end
    local first=from_end and math.max(1,#list-n+1) or 1
    local last=from_end and #list or math.min(#list,n)
    return table.concat(list,' ',first,last)
end
-- Collapse an immediate repeat ("chapter chapter") left by a heading.
local function tidy(text)
    local out={}
    for w in text:gmatch('%S+') do if out[#out]~=w then out[#out+1]=w end end
    return table.concat(out,' ')
end
-- The cue line under the term: the book's own sentence (newer packs), else
-- four matching words either side. `word` replaces the English word.
function A:context(item,word)
    local e=item.entry
    local source=e
    if not (e.sentence or e.before or e.after) then
        for _,candidate in ipairs((self.owner:activePacks()[item.language] or {}).entries or {}) do
            if candidate.id==e.id then source=candidate;break end
        end
    end
    word=word or e.word
    if type(source.sentence)=='string' and source.sentence~='' then
        local lower=source.sentence:lower()
        local a,b=lower:find('%f[%a]'..e.word..'%f[%A]')
        if a then return source.sentence:sub(1,a-1)..word..source.sentence:sub(b+1) end
    end
    if not (source.before or source.after) then return end
    local before,after=words(source.before,4,true),words(source.after,4)
    return '…'..tidy(before..' '..word..' '..after)..'…'
end
-- Review `items` (Study.reviews: cards that are due) one card at a time in the one card, at the foot of the page by default.
-- opts: placement ('bottom'|'center'), required (locked, with "Make study optional" as its way out).
function A:review(items,opts)
    local o=self.owner
    opts=opts or {}
    if self.dialog or o.closed then return end
    self.placement=opts.placement;self.required=opts.required and true or false
    self.session={items=items or {},completed={},recalled={},started=os.time()}
    local waiting=0
    for _,item in ipairs(self.session.items) do
        local c=self.offline.state.cards[item.key]
        -- A word with history in Anki but not yet on this Kindle: answering it now
        -- would conflict with that history forever. It waits for one Sync.
        if (c and c.rebind) or (not c and self.offline:card(item).base_token=='unbound') then
            self.session.completed[item.key]=true;waiting=waiting+1
        end
        local known=(o.familiar[item.language] or {})[Core.sense(item.entry,item.language)]
        local excluded=(((o.options.excluded or {})[item.language]) or {})[Core.sense(item.entry,item.language)]
        if known or excluded then self.session.completed[item.key]=true end
    end
    -- (Shown on the cards and the end card, never as a screen of its own.)
    self.notice=waiting>0 and (waiting..(waiting==1 and ' word waits' or ' words wait')..' for Sync to bring over its Anki history') or nil
    if #self.session.items==0 then self:complete('Nothing to review right now.',opts.quiet);return end
    self:card()
end
-- "N of M words recalled": the words answered "Got it" (or marked "I know
-- this") in this session. (Only counted: grading and scheduling are unchanged.)
-- A session started before this was recorded counts the words now ready.
function A.recalledCount(session,cards)
    local n=0
    for _,item in ipairs(session.items or {}) do
        if type(session.recalled)=='table' then
            if session.recalled[item.key] then n=n+1 end
        else
            local c=(cards or {})[item.key]
            if c and c.ready then n=n+1 end
        end
    end
    return n
end
-- The end card: one line. quiet: finish without a card (an automatic offer
-- that found nothing left to answer).
function A:complete(message,quiet)
    self.session.finished=true
    if quiet then self:close();return end
    local today=self.offline:today()
    self:show{id='done',free=true,
        meaning=message or (today>0 and ('Done · '..today..' reviewed today') or 'Done'),
        status=self.notice,
        buttons={{{text='Start reading',style='primary',tall=true,callback=function() self:close() end}}}}
    -- (✕, an outside tap or a swipe close it too; nothing is left to skip.)
    if self.current then self.current.close=function() self.dialog=nil end end
end
function A:card()
    local chosen,soon,completed=nil,nil,0;local now=os.time()
    for _,item in ipairs(self.session.items) do
        if self.session.completed[item.key] then completed=completed+1
        else
            local c=self.offline:card(item)
            if Study.resting(c,now) then completed=completed+1
            elseif c.schedule.due<=now then chosen=chosen or item
            else soon=math.min(soon or math.huge,c.schedule.due) end
        end
    end
    local total=#self.session.items
    if completed==total then self:complete();return end
    if not chosen then
        -- Every word left is waiting a few minutes (a learning step). The card
        -- moves on by itself when the next one is due; or keep reading and the
        -- session comes back on a page turn once it is due.
        local buttons={{{text='Keep reading',style='primary',tall=true,callback=function()
            self:unwait();local dialog=self.dialog;self.dialog=nil;if dialog then UI:close(dialog) end
        end}},{{text='',style='quiet',hidden=true}}}
        self:show{id='waiting',title='A little space helps recall',progress={done=completed,total=total},
            meaning='Next word in '..Schedule.label(math.max(1,soon-now))..'. It appears here by itself.',
            status=completed..' / '..total,min_h=self.card_h,modal=true,buttons=buttons}
        local dialog=self.dialog
        self.wait_timer=function()
            self.wait_timer=nil
            if self.dialog==dialog and self.session then self:card() end
        end
        UI:scheduleIn(math.max(1,soon-os.time()),self.wait_timer)
        return
    end
    self.chosen=chosen
    local e,code=chosen.entry,chosen.language

    local sense=Core.sense(e,code)
    local function finishWord(apply,recalled)
        return function()
            apply();self.owner:save()
            self.session.completed[chosen.key]=true
            if recalled then self.session.recalled=self.session.recalled or {};self.session.recalled[chosen.key]=true end
            self:card()
        end
    end
    local shown_at
    local screen
    -- One screen of the card. Front: the word and its sentence, Reveal. Back:
    -- the meaning, Not yet / Got it with their intervals, a quiet "I know this";
    -- holding the back adds "Keep in English" beside it (more=true).
    -- Front and back share one size and place: Reveal sits where the answers appear.
    local function spec(revealed,recall_ms,more)
        local buttons={}
        if not revealed then
            buttons[1]={{text=chosen.reverse and 'Reveal word' or 'Reveal meaning',style='primary',tall=true,callback=function()
                screen(true,shown_at and math.max(0,A.clock()-shown_at) or nil) end}}
            buttons[2]={{text='✓ I know this',style='quiet',hidden=true}}
        else
            buttons[1]={}
            local c=self.offline:card(chosen)
            -- Two answers. "Got it" is Good, or Easy for a review card whose
            -- reveal came within EASY_RECALL_MS of the card appearing.
            for _,choice in ipairs({{label='Not yet',grade=1},{label='Got it',grade=3}}) do
                -- Interval labels are informational: a bad clock must not crash Reveal.
                local ok_next,next_state=pcall(Schedule.next,c.schedule,choice.grade,now,self.offline:params())
                buttons[1][#buttons[1]+1]={text=choice.label,subtext=ok_next and Schedule.label(next_state.due-now) or nil,
                    style=choice.grade==3 and 'primary' or nil,tall=true,
                    callback=function()
                        local grade=choice.grade
                        if grade==3 and c.schedule.phase=='review' and recall_ms and recall_ms<=A.EASY_RECALL_MS then grade=4 end
                        local ok,graded=pcall(function() return self.offline:grade(chosen,grade,nil,nil,{source='card',response_ms=recall_ms and math.floor(recall_ms) or nil}) end)
                        if not ok then
                            local clock=not Schedule.clockValid(os.time()) or (c.schedule.last_review or 0)>os.time()
                            self.owner:message(clock and 'The Kindle’s date and time look wrong, so this answer was not saved. Set the date and time, then study again.'
                                or 'Could not save this answer. Check free storage, then try again.')
                            return
                        end
                        -- A word that just became a leech rests: it leaves the session.
                        if graded.ready or Study.resting(graded,now) then self.session.completed[chosen.key]=true end
                        if choice.grade==3 then self.session.recalled=self.session.recalled or {};self.session.recalled[chosen.key]=true end
                        self:card()
                    end}
            end
            -- Not a review answer: these change what appears in the book.
            buttons[2]={
                {text='✓ I know this',style='quiet',callback=finishWord(function()
                    self.owner:setFamiliar(code,sense,true,'user') end,true)},
            }
            if more then
                buttons[2][2]={text='Keep in English',style='quiet',callback=finishWord(function()
                    self.owner.options.excluded=self.owner.options.excluded or {}
                    self.owner.options.excluded[code]=self.owner.options.excluded[code] or {}
                    self.owner.options.excluded[code][sense]=true end)}
            end
        end
        local lapses=self.offline:card(chosen).schedule.lapses or 0
        local status=self.notice
        if revealed and lapses>=4 then status='Tricky word · missed '..lapses..' times. It will rest from cards and show up in your reading instead.' end
        local shown=e[code].text
        local term=Core.withArticle(e,code,e[code].text)
        -- How it sounds (pronounce.lua): with the word, never before it.
        local sound=A.sound(self.owner,code,term)
        local s={id=revealed and 'back' or 'front',modal=true,progress={done=completed,total=total},status=status,buttons=buttons,
            hold=revealed and not more and function() screen(true,recall_ms,true) end or nil}
        if chosen.reverse then
            -- Fill in the blank: the book's sentence with the word missing; say it
            -- in the target language, then reveal.
            s.title='Say it in '..Core.labels[code]..' · '..completed..' / '..total
            s.context=self:context(chosen,revealed and shown or '____')
            s.subtitle=e.gloss
            s.term=revealed and term or e.word
            s.reading=revealed and Core.reading(e,code) or (revealed and sound) or nil
            s.meaning=revealed and (e.word..' → '..term) or nil
            s.note=revealed and Core.cardNote(e,code) or nil
            return s
        end
        s.title=Core.labels[code]..' · '..completed..' / '..total
        s.context=self:context(chosen,revealed and e.word or shown)
        s.term=term;s.reading=Core.reading(e,code) or sound
        s.meaning=revealed and e.word..' — '..e.gloss or nil
        s.note=revealed and Core.cardNote(e,code) or nil
        return s
    end
    -- One size for the front and both backs (measured with this session's frame).
    self.card_h=View.fit and View.fit{self:decorate(spec(false)),self:decorate(spec(true,nil,true))} or nil
    screen=function(revealed,recall_ms,more)
        local s=spec(revealed,recall_ms,more);s.min_h=self.card_h
        self:show(s)
    end
    screen(false);shown_at=A.clock()
end
return A
