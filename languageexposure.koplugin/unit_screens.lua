-- The screens of a unit step on the Kindle (plan 5 section 2.4, 2.5, 2.9): what each item of a step shows, how a tap becomes an answer,
-- and what is shown after it. Pure, as clients/weave/gate-core.js is for the gate: no widgets, no clock of its own, no storage of
-- its own. The widget layer (unit_play.lua) only draws `flow:model()` and calls `flow:press(id)`, so all of it runs headless.
--
-- The Kindle has no keyboard worth using (plan 5 section 2.9: one e-ink refresh per key), so every form is answered by tapping:
--   choice, use, intro, cloze, recall, cell  -> the form's `options` as buttons (the Kindle choice; the content ships them)
--   tiles                                    -> build the sentence from tiles
--   a form with no options at all            -> the only typed screen: "Type the answer" opens one input box (unit_play.lua)
-- No language is named here: how a language differs is a field of the item body (`reading`, `tiles`, `orders`, `features`) or of the
-- registry (`tokenizer`, which unit_steps.lua reads), never a branch on a code.
--
-- Guards (each has a mutation test in kindle/test_unit_screens.lua):
--   * a screen has an answer id; the first tap takes it and the screen is dead afterwards (`taken`), so a double tap is one answer;
--   * the same id reaches units_store:answer, which journals it once even if the flow is re-entered;
--   * a tap in the first DEBOUNCE seconds after a screen is drawn is ignored (the tap that answered must not also answer the next);
--   * an answer the store could not record neither advances nor marks the screen answered: the person is told, and may try again;
--   * what a screen holds before the answer never contains the key (`answer`, `answers`, `accept`, `orders`).
local U=require('unit_steps')
local P={}

P.DEBOUNCE=0.35
P.TILES_PER_ROW=3
P.BLANK='___'
-- What a form of each type may show before the answer (the gate's DRAWN, plus `options`, which the Kindle's recall and cell draw
-- as their choices).
P.DRAWN={choice={'type','prompt','options','en'},use={'type','prompt','options','reading'},intro={'type','prompt','options','en'},
    cloze={'type','prompt','options','en'},recall={'type','prompt','en','options'},cell={'type','prompt','features','options'},
    tiles={'type','prompt','en','tiles'}}
P.FORM_DROP={unit=true,lang=true,item=true,v=true,step=true,steps=true,forms=true,check=true}
P.SECRET={answer=true,answers=true,accept=true,orders=true}
P.STEP_NAMES={introduce='introduce',recognise='recognise',produce='produce',practise='practise',use='use',check='check',retake='retake'}

local function listOf(v) return type(v)=='table' and v or {} end
local function nonEmpty(v) return type(v)=='table' and #v>0 end

-- ------------------------------------------------------------------------------------------------ the model of one item
-- What a form shows before the answer: the form cut to what its type draws, never the key.
function P.public_form(body,step_type)
    local st=step_type=='retake' and 'check' or step_type
    -- (as steps.py public_form: the step's own form, else the item's fields; never the two merged, which would draw the introduce
    -- form's options in a recall)
    local over=type(body.forms)=='table' and body.forms[st]
    local f=over
    if type(f)~='table' or next(f)==nil then
        f={}
        for k,v in pairs(body) do if not P.FORM_DROP[k] then f[k]=v end end
    end
    local kind=f.type or 'choice'
    local keys=P.DRAWN[kind] or P.DRAWN.choice
    local out={}
    for _,k in ipairs(keys) do
        if not P.SECRET[k] and f[k]~=nil and f[k]~='' then out[k]=f[k] end
    end
    if out.en~=nil and out.en==out.prompt then out.en=nil end
    return out
end

-- How a form is answered: tiles (build), choice (tap an option), typed (no options: the one typed screen).
function P.mode_of(form)
    if type(form)~='table' then return 'choice' end
    if form.type=='tiles' and nonEmpty(form.tiles) then return 'tiles' end
    if nonEmpty(form.options) then return 'choice' end
    return 'typed'
end

local function featureLabel(features)
    local out={}
    for _,f in ipairs(listOf(features)) do out[#out+1]=tostring(f):gsub('^[a-z]+%-','') end
    return table.concat(out,' · ')
end
P.feature_label=featureLabel

-- A teach item: its table (a paradigm has a label per row) and examples, as lines.
function P.teach_model(body)
    local rows,paradigm={},false
    for _,r in ipairs(listOf(body.rows)) do
        local label=featureLabel(r.features)
        if label~='' then paradigm=true end
        rows[#rows+1]={form=r.form,label=label,note=r.note}
    end
    local examples={}
    for _,e in ipairs(listOf(body.examples)) do examples[#examples+1]={text=e.text,en=e.en} end
    return {view='teach',title=body.title,concept=body.concept,rows=rows,paradigm=paradigm,examples=examples}
end

-- The screens of one item in a step. An introduce step shows a teach item as a teach screen and any other item as the word first
-- (`intro`) and then its immediate choice; every other step shows the item's form for that step. The answer (or presentation) is
-- recorded by the LAST screen of the item.
function P.item_screens(item,step)
    local body=item.body or {}
    local st=step.type or 'check'
    if st=='introduce' then
        if body.type=='teach' then
            local m=P.teach_model(body);m.record=true;m.mode='ack'
            return {m}
        end
        local intro={view='intro',intro={form=body.form or body.prompt,en=body.en or body.meaning or body.answer,reading=body.reading,
            example=type(body.example)=='table' and body.example.text or nil,example_en=type(body.example)=='table' and body.example.en or nil,
            pos=body.pos}}
        if body.type~='intro' then intro.intro.en=body.answer end
        local q=P.question(item,'recognise');q.record=true
        return {intro,q}
    end
    local q=P.question(item,st);q.record=true
    return {q}
end

-- The question screen of an item for a step type: UI-neutral.
function P.question(item,step_type)
    local form=P.public_form(item.body or {},step_type)
    local mode=P.mode_of(form)
    local m={view=mode,mode=mode,form_type=form.type,prompt=form.prompt or '',en=form.en,options={},tiles={},reading=nil,
        features=form.features and featureLabel(form.features) or nil}
    if mode=='choice' then for i,o in ipairs(form.options) do m.options[i]=tostring(o) end end
    if mode=='tiles' then for i,t in ipairs(form.tiles) do m.tiles[i]=tostring(t) end end
    -- a form's `reading` is the prompt's reading only where the prompt is the foreign text (use, choice)
    if form.type=='use' or form.type=='choice' then m.reading=form.reading end
    if type(m.prompt)=='string' and m.prompt:find(P.BLANK,1,true) then m.has_blank=true end
    m.step_type=step_type
    return m
end

-- ------------------------------------------------------------------------------------------------ "another word", for the marks rule
-- The marks rule says a missing mark is partial when the unmarked letters spell ANOTHER word (schon for schön, ma for mā). The
-- Kindle's words are the bank's: every intro word, every cell answer and every reading of the language's content (the gate adds
-- the whole lexeme catalog, which is not on the device).
function P.word_index(items)
    local idx,meaning={},{}
    local function add(text,en)
        if type(text)~='string' or text=='' then return end
        local n=U.norm(text)
        local spaced={n,(n:gsub('%s+',''))}
        for _,sp in ipairs(spaced) do
            local key=U.unmarked(sp)
            local set=idx[key] or {};idx[key]=set;set[sp]=true
        end
        if en and meaning[U.canon(text):lower()]==nil then meaning[U.canon(text):lower()]=en end
    end
    for _,it in ipairs(listOf(items)) do
        local b=type(it)=='table' and it.body
        if type(b)=='table' then
            if b.type=='intro' and b.form then add(b.form,b.en or b.meaning) end
            if b.type=='cell' and type(b.answer)=='string' then add(b.answer) end
            if b.type=='intro' and b.reading then add(b.reading) end
        end
    end
    return {forms=idx,meaning=meaning}
end

-- The `words` of one item: a table whose [unmarked form] is true when some word other than the item's own answer spells it.
function P.words_for(index,body,step_type)
    local own={}
    local form=U.form_for(body or {},step_type or 'check')
    local list={}
    if nonEmpty(form.answers) then for _,a in ipairs(form.answers) do list[#list+1]=a end elseif form.answer~=nil then list[1]=form.answer end
    for _,a in ipairs(listOf(form.accept)) do list[#list+1]=a end
    for _,a in ipairs(list) do own[U.norm(a)]=true end
    return setmetatable({},{__index=function(_,got)
        local set=index and index.forms[got]
        if set then for sp in pairs(set) do if not own[sp] then return true end end end
        return nil
    end})
end

-- A wrong option's meaning ("eine means a, an"): the English of the bank word spelled like the response, if there is one.
function P.meaning_of(index,text)
    if type(text)~='string' or text=='' or not index then return nil end
    return index.meaning[U.canon(text):lower()]
end

-- ------------------------------------------------------------------------------------------------ the flow
local Flow={}
Flow.__index=Flow

-- env: store (units_store), k (knowledge, may be nil: nothing can be recorded), order (language codes), labels (code -> name),
-- now() (wall seconds), mono() (a monotonic clock in seconds, for the debounce), nonce() (a fresh token per screen).
function P.new(env)
    local self=setmetatable({env=env,results={pass=0,partial=0,fail=0,seen=0},indexes={}},Flow)
    self.view='none'
    return self
end

function Flow:label(lang) return (self.env.labels or {})[lang] or lang end
function Flow:index(lang)
    local c=self.indexes[lang]
    if c==nil then
        local content=self.env.store:content(lang)
        c=content and P.word_index(content.doc and content.doc.items or {}) or false
        self.indexes[lang]=c
    end
    return c or nil
end
function Flow:mono() local f=self.env.mono;return f and f() or nil end
-- A screen was drawn: the debounce clock starts, and the screen gets its answer id.
function Flow:shown(view)
    self.view=view
    self.shown_at=self:mono()
    self.screen_no=(self.screen_no or 0)+1
    return view
end

local function wait_text(next_in)
    local s=tonumber(next_in) or 10800
    local h=math.floor(s/3600+.5)
    if h>=1 then return 'No step now, next in '..h..' h' end
    return 'No step now, next in '..math.max(1,math.floor(s/60+.5))..' min'
end
P.wait_text=wait_text

-- Open the next step of one language (the scheduler's rules 1-6 over that language alone). Returns the view name.
function Flow:open(lang)
    local store=self.env.store
    self.lang=lang;self.step=nil;self.items=nil;self.notice=nil
    self.results={pass=0,partial=0,fail=0,seen=0}
    local content=store:content(lang)
    if not content then
        self.message='No course for '..self:label(lang)..' on this Kindle yet. It downloads with the next sync.'
        return self:shown('none')
    end
    local enabled=store.isEnabled and store:isEnabled(lang) or (not store.isEnabled and not store.meta.off[lang])
    if not enabled then
        self.message=self:label(lang)..' is switched off.'
        return self:shown('none')
    end
    local ok,step=pcall(store.nextStep,store,{lang},self.env.now())
    if not ok or type(step)~='table' then
        self.message='The course could not be read. Sync, then try again.'
        return self:shown('none')
    end
    if not step.lang then
        local state=store:state(lang)
        local langs=store:langs({lang})
        local gate=langs[1] and langs[1].home=='gate'
        local fresh=store.meta.synced_at~=nil and self.env.now()-store.meta.synced_at<U.FRESH
        if state and state.current==nil and #content.units>0 then self.message='Every unit of '..self:label(lang)..' is done.'
        elseif gate and not fresh then self.message=self:label(lang)..' is served at the gate until this Kindle syncs again.'
        else self.message=wait_text(step.next_in) end
        return self:shown('none')
    end
    return self:start(step)
end

-- Play a given step (the scheduler's, or a fixed one in a test): its items from the saved content, the first screen shown.
function Flow:start(step)
    local lang=step.lang or self.lang
    self.lang=lang
    local items=self.env.store:stepItems(lang,step)
    if #items==0 then
        self.message='This step is not on the Kindle yet. Sync, then try again.'
        return self:shown('none')
    end
    self.step=step;self.items=items;self.pos=1
    return self:begin_item()
end

-- Start item `pos`: its screens, the first one shown.
function Flow:begin_item()
    local item=self.items[self.pos]
    self.item=item
    self.screens=P.item_screens(item,self.step)
    self.si=1
    return self:begin_screen()
end
function Flow:begin_screen()
    local sc=self.screens[self.si]
    self.screen=sc
    sc.taken=false
    sc.aid=table.concat({self.step.step or '?',self.item.item,self.env.nonce and self.env.nonce() or tostring(self.screen_no or 0)},':')
    sc.built={}
    return self:shown(sc.view)
end

local function join(parts,spaced) return table.concat(parts,spaced and ' ' or '') end

-- What is shown after an answer: the label, the correction, the key when it was missed, a wrong option's meaning.
function Flow:feedback_for(sc,response,outcome,correction,recorded_exposure)
    local body=self.item.body or {}
    local st=self.step.type=='introduce' and 'recognise' or (self.step.type or 'check')
    local f=U.form_for(body,st)
    local spaced=U.spaced(self.lang)
    local fb={}
    if recorded_exposure then
        -- a presentation: the choice that follows is a learning step only, so nothing is graded here (the gate says "Saved")
        local ok=sc.mode~='ack' and U.grade(body,response,'recognise',not spaced)
        fb.label=sc.mode=='ack' and 'Got it' or (ok and 'Right' or 'Not quite')
        fb.neutral=true;fb.pass=ok and true or false
        if sc.mode~='ack' and not ok then fb.answer=tostring(f.answer) end
    else
        fb.label=outcome=='pass' and 'Right' or outcome=='partial' and 'Almost' or 'Not quite'
        fb.pass=outcome=='pass'
        if outcome~='pass' then
            if sc.mode=='tiles' then
                local o=nonEmpty(f.orders) and f.orders[1]
                fb.answer=o and join(o,spaced) or tostring(f.answer)
            else fb.answer=correction or tostring(f.answer) end
        end
    end
    if correction and (outcome=='pass' or outcome=='partial') and not recorded_exposure then fb.correction=correction end
    if outcome=='fail' and type(response)=='string' and response~='' then
        local m=P.meaning_of(self:index(self.lang),response)
        if m then fb.wrong_meaning=m;fb.wrong_word=response end
    end
    local reading=body.reading or f.reading
    if reading and outcome~='pass' then fb.reading=reading end
    return fb
end

-- The answer to the current screen: `response` is an option's text, a list of tiles, or typed text; `mode` choice | tiles | typed.
-- The first call for a screen takes it; a second one (a double tap) does nothing. Returns 'answered' | 'ignored' | 'not recorded'.
function Flow:answer(response,mode)
    local sc=self.screen
    if not sc or sc.taken or self.view=='feedback' then return 'ignored' end
    sc.taken=true
    -- a retry after a refused save answers what was first tapped (the store holds that one); the screen never says otherwise
    if sc.first then response,mode=sc.first[1],sc.first[2] else sc.first={response,mode} end
    local store=self.env.store
    local item,step=self.item,self.step
    local words=P.words_for(self:index(self.lang),item.body,step.type=='introduce' and 'recognise' or step.type)
    local outcome,correction
    if sc.record then
        local ok,o,c=pcall(store.answer,store,self.env.k,self.lang,step,item,response,self.env.now(),mode,words,sc.aid)
        if not ok or (o==nil and c=='not recorded') then      -- nothing was kept: the screen lives, nothing advances, reader is told
            sc.taken=false
            self.notice='Could not save that answer. Try again.'
            return 'not recorded'
        end
        outcome,correction=o,c
    end
    self.notice=nil
    local exposure=step.via=='introduce'
    if exposure then self.results.seen=self.results.seen+1
    else self.results[outcome or 'fail']=(self.results[outcome or 'fail'] or 0)+1 end
    self.fb=self:feedback_for(sc,response,outcome,correction,exposure)
    self:shown('feedback')
    return 'answered'
end

-- What the tap on a screen's button did. `id`: 'opt:N' | 'tile:N' | 'built:N' | 'check' | 'idk' | 'type' | 'typed' (with `text`) |
-- 'ack' | 'go' | 'next' | 'later' | 'again' | 'done'. Returns 'redraw' | 'ignored' | 'ask' | 'close'.
function Flow:press(id,text)
    -- the debounce: the tap that answered must not also act on the screen that replaced it
    local now=self:mono()
    if now and self.shown_at and now-self.shown_at<P.DEBOUNCE and self.view~='none' then return 'ignored' end
    local v=self.view
    if id=='done' then return 'close' end
    if v=='none' or v=='later' then return 'close' end
    if id=='again' and v=='summary' then
        -- inside the break card the step is followed by its reviews, not by another step
        if self.env.after_step then self.env.after_step();return 'close' end
        self:open(self.lang);return 'redraw'
    end
    if v=='summary' then return 'ignored' end
    if id=='later' then
        if v=='feedback' then return 'ignored' end
        local ok,took=pcall(self.env.store.later,self.env.store,self.env.k,self.lang,self.step.unit,self.env.now(),
            'later:'..(self.screen and self.screen.aid or ''))
        if not ok or not took then self.notice='Could not save that. Try again.';return 'redraw' end
        self.notice=nil
        self:shown('later')
        return 'redraw'
    end
    if id=='flag' and (v=='feedback' or v=='teach') then
        -- "This looks wrong": one journal row per screen (the flag id is the screen's answer id), the screen stays where it is
        local sc=self.screen
        if not sc or sc.flagged then return 'ignored' end
        local ok,took=pcall(self.env.store.flag,self.env.store,self.env.k,self.lang,self.item,self.step,self.env.now(),'flag:'..(sc.aid or ''))
        if ok and took then sc.flagged=true;self.notice=nil else self.notice='Could not save that. Try again.' end
        return 'redraw'
    end
    if v=='feedback' then
        if id~='next' then return 'ignored' end
        self.fb=nil
        if self.si<#self.screens then self.si=self.si+1;self:begin_screen();return 'redraw' end
        if self.pos<#self.items then self.pos=self.pos+1;self:begin_item();return 'redraw' end
        self:finish()
        return 'redraw'
    end
    local sc=self.screen
    if not sc then return 'ignored' end
    if v=='intro' then
        if id=='go' then self.si=self.si+1;self:begin_screen();return 'redraw' end
        return 'ignored'
    end
    if v=='teach' then
        if id=='ack' then self:answer(nil,'choice');return 'redraw' end
        return 'ignored'
    end
    if v=='choice' then
        local n=id:match('^opt:(%d+)$')
        n=n and tonumber(n)
        if n and sc.options[n] then
            local r=self:answer(sc.options[n],'choice')
            return r=='ignored' and 'ignored' or 'redraw'
        end
        return 'ignored'
    end
    if v=='tiles' then
        -- a double tap on a tile must not add it and then take it straight back: tile taps debounce against each other too
        local n=id:match('^tile:(%d+)$')
        local b0=id:match('^built:(%d+)$')
        if (n or b0) and now and self.tile_at and now-self.tile_at<P.DEBOUNCE then return 'ignored' end
        if n then
            n=tonumber(n)
            if n<1 or n>#sc.tiles or sc.taken then return 'ignored' end
            for _,b in ipairs(sc.built) do if b==n then return 'ignored' end end
            sc.built[#sc.built+1]=n;self.tile_at=now;return 'redraw'
        end
        local b=id:match('^built:(%d+)$')
        if b then
            b=tonumber(b)
            if sc.taken or not sc.built[b] then return 'ignored' end
            table.remove(sc.built,b);self.tile_at=now;return 'redraw'
        end
        if id=='check' then
            if #sc.built==0 then return 'ignored' end
            local words={}
            for i,n in ipairs(sc.built) do words[i]=sc.tiles[n] end
            local r=self:answer(words,'tiles')
            return r=='ignored' and 'ignored' or 'redraw'
        end
        if id=='idk' then local r=self:answer({},'tiles');return r=='ignored' and 'ignored' or 'redraw' end
        return 'ignored'
    end
    if v=='typed' then
        if id=='type' then return 'ask' end
        if id=='typed' then
            local r=self:answer(tostring(text or ''),'typed');return r=='ignored' and 'ignored' or 'redraw'
        end
        if id=='idk' then local r=self:answer('','typed');return r=='ignored' and 'ignored' or 'redraw' end
    end
    return 'ignored'
end

-- The step is done: its tally, and the unit's standing.
function Flow:finish()
    local state=self.env.store:state(self.lang)
    self.unit_done=state and state.done and state.done[self.step.unit] or nil
    self:shown('summary')
end

-- ------------------------------------------------------------------------------------------------ the model the widget draws
local function chunk(list,n)
    local rows={}
    for i=1,#list,n do
        local row={}
        for j=i,math.min(#list,i+n-1) do row[#row+1]=list[j] end
        rows[#rows+1]=row
    end
    return rows
end
-- Options that fit two to a row; longer ones take a row each, and wrap.
local function option_rows(options)
    local short=true
    for _,o in ipairs(options) do if #o>16 then short=false end end
    local btns={}
    for i,o in ipairs(options) do btns[i]={id='opt:'..i,text=o,wrap=not short}end
    return chunk(btns,short and 2 or 1)
end

local function flag_button(sc)
    if sc and sc.flagged then return {id='flag',text='Flagged',style='quiet',enabled=false} end
    return {id='flag',text='This looks wrong',style='quiet'}
end

-- {title, progress, prompt, term, reading, meaning, note, headline, status, rows = {{ {id,text,style,enabled,wrap} }}}. `style` primary
-- | quiet | nil. The `later` button sits on every question, intro and teach screen.
function Flow:model()
    local v=self.view
    if v=='none' then
        return {id='none',headline=self.message or 'Nothing to do',rows={{{id='done',text='Done',style='primary'}}}}
    end
    local m={id=v,title=self:label(self.lang)..' · '..(P.STEP_NAMES[self.step and (self.step.via=='retake' and 'retake' or self.step.type)] or '')
        ..(self.step and self.step.pretest and ' · pretest' or ''),
        progress={done=(self.pos or 1)-1+((v=='summary') and 1 or 0),total=self.items and #self.items or 1},rows={}}
    if self.notice then m.status=self.notice end
    local later={id='later',text='Later',style='quiet'}
    if v=='summary' then
        local r=self.results
        local n=r.pass+r.partial+r.fail
        m.headline=self.unit_done and 'Unit done' or 'Step done'
        local parts={}
        if r.seen>0 then parts[#parts+1]=r.seen..(r.seen==1 and ' item' or ' items')..' seen' end
        if n>0 then parts[#parts+1]=r.pass..' of '..n..' right'..(r.partial>0 and (', '..r.partial..' almost') or '') end
        m.meaning=table.concat(parts,' · ')
        m.progress=nil
        if self.env.after_step then m.rows={{{id='again',text=self.env.after_label or 'Reviews',style='primary'}}}
        else m.rows={{{id='again',text='Next step',style='primary'}},{{id='done',text='Done',style='quiet'}}} end
        return m
    end
    if v=='later' then
        m.headline='Put off';m.meaning='This unit comes back after your other languages.';m.progress=nil
        m.rows={{{id='done',text='Done',style='primary'}}}
        return m
    end
    if v=='feedback' then
        local fb=self.fb or {}
        m.headline=fb.label
        local lines={}
        if fb.correction then lines[#lines+1]='Mind the marks: '..fb.correction end
        if fb.answer and not fb.correction then lines[#lines+1]='Answer: '..fb.answer end
        if fb.reading then lines[#lines+1]=fb.reading end
        m.meaning=table.concat(lines,'\n')
        if fb.wrong_meaning then m.note=fb.wrong_word..' means “'..fb.wrong_meaning..'”' end
        m.rows={{{id='next',text='Next',style='primary'}},{flag_button(self.screen)}}
        return m
    end
    local sc=self.screen
    m.later=true
    if v=='intro' then
        local i=sc.intro
        m.term=i.form;m.reading=i.reading;m.meaning=i.en
        local note={}
        if i.example then note[#note+1]=i.example..(i.example_en and ('\n'..i.example_en) or '') end
        m.note=table.concat(note,'\n')
        m.rows={{{id='go',text='Next',style='primary'}},{later}}
        return m
    end
    if v=='teach' then
        m.prompt=sc.title
        local lines={}
        for _,r in ipairs(sc.rows) do
            lines[#lines+1]=(r.label~='' and (r.label..':  ') or '')..tostring(r.form)..(r.note and ('  ('..r.note..')') or '')
        end
        m.meaning=table.concat(lines,'\n')
        local ex={}
        for _,e in ipairs(sc.examples) do ex[#ex+1]=e.text..(e.en and ('  –  '..e.en) or '') end
        m.note=table.concat(ex,'\n')
        m.rows={{{id='ack',text='Got it',style='primary'}},{later,flag_button(sc)}}
        return m
    end
    -- the question screens
    local prompt=sc.prompt
    if sc.has_blank and sc.en then m.note=sc.en end
    m.term=prompt
    m.reading=sc.reading
    if sc.features and sc.features~='' then m.prompt=sc.features end
    if v=='choice' then
        m.rows=option_rows(sc.options)
        m.rows[#m.rows+1]={later}
    elseif v=='tiles' then
        if sc.en and sc.en~=prompt then m.term=sc.en;m.note=nil end
        local used={}
        for _,n in ipairs(sc.built) do used[n]=true end
        local rows={}
        local built={}
        for i,n in ipairs(sc.built) do built[i]={id='built:'..i,text=sc.tiles[n],wrap=false} end
        for _,r in ipairs(chunk(built,P.TILES_PER_ROW)) do rows[#rows+1]=r end
        local pool={}
        for n,t in ipairs(sc.tiles) do pool[n]={id='tile:'..n,text=t,enabled=not used[n]} end
        for _,r in ipairs(chunk(pool,P.TILES_PER_ROW)) do rows[#rows+1]=r end
        rows[#rows+1]={{id='check',text='Check',style='primary',enabled=#sc.built>0},{id='idk',text='I don’t know'}}
        rows[#rows+1]={later}
        m.rows=rows
    else
        m.rows={{{id='type',text='Type the answer',style='primary'},{id='idk',text='I don’t know'}},{later}}
    end
    return m
end

return P
