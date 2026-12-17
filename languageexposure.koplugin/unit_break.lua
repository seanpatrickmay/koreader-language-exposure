-- The chapter break is one card: the unit (plan 5 section 2.9). It replaces required study, the chapter study offer, the monthly word
-- test and the quick check. The card is
--   1. the next unit step from the shared scheduler (unit_steps.lua, through units_store.lua), then
--   2. the due reviews of the cards that exist, at most 7 minus the step's answers.
-- Debt guard: when more than 7 reviews are due the step is cut to 3 items (a check part or a retake is kept whole) and the rest of the
-- break is reviews; the step's other items resume at the next break. A backlog that never drops to 7 no longer stops the unit for good.
-- It opens whenever a step or a due review exists, with or without words in the chapter. Pure parts first (the boundary rule, the
-- composition), the widget last.
local B={}
B.BUDGET=7                 -- answers in a break: one step plus the reviews that fit in 7 - step
B.MIN_READ=5*60            -- the first boundary counts once this many seconds have been read since opening
B.TURNS=15                 -- a book with no chapter map: every 15 page turns is a break
B.IDLE=120                 -- a gap between two page turns longer than this is not reading time
B.DEBT_STEP=3              -- in debt (more than BUDGET due) the step is cut to this many items
B.FALLBACK=20*60           -- with a chapter map: this much read since the last break arms one (long chapters, shared titles)

-- What happened to a break, in the break log (break_log.lua, sent with the check-in). Never fails.
function B.note(o,info,now)
    local ok,L=pcall(require,'break_log')
    if ok and type(L)=='table' then pcall(L.note,o,info,now or os.time()) end
end

-- A break that is lost is not lost without a word: one line in the adaptation log (Learn shows them), under the key break_lost.
function B.lost(why,now)
    local ok,Plan=pcall(require,'study_plan')
    if ok and type(Plan)=='table' then pcall(Plan.log,'break_lost',now or os.time(),why,now) end
    B.note('lost',{why=why},now)
end

-- ------------------------------------------------------------------------------------------------ the boundary rule
-- `run`: in-memory state of this opening of the book ({} at first); `saved`: the persisted pointer {book, chapter} (the chapter the
-- last page turn was in, so reopening a book in the same chapter is no boundary). `chapter` is the chapter's key from the book's map
-- (the table of contents), or nil when there is none. Called at every page turn; true when a break is due now.
-- A new chapter (or the first sight of a book) ARMS a break; it fires at the first page turn with >= 5 minutes read since opening, so
-- the first boundary counts, and a chapter flipped through in the first minutes is not lost. Without a chapter map every 15 turns arms.
-- With a chapter map, 20 minutes read since the last break (or the opening) also arms, so a long chapter, or a run of chapters sharing
-- one title, is not a long stretch with no break. `run.armed_why` says what armed it: chapter | turns | reading.
function B.turn(run,saved,now,book,chapter)
    if run.last and now>run.last then
        local d=math.min(now-run.last,B.IDLE)
        run.read=(run.read or 0)+d;run.since=(run.since or 0)+d
    end
    run.last=now
    local changed=false
    if chapter~=nil then
        local here=tostring(book)..':'..tostring(chapter)
        if saved.chapter~=here then saved.book,saved.chapter=book,here;changed=true;run.armed=true;run.armed_why='chapter'
        elseif not run.armed and (run.since or 0)>=B.FALLBACK then run.armed=true;run.armed_why='reading' end
    else
        run.turns=(run.turns or 0)+1
        if run.turns>=B.TURNS then run.turns=0;run.armed=true;run.armed_why='turns' end
    end
    if run.armed and (run.read or 0)>=B.MIN_READ then run.armed=false;run.since=0;return true,changed end
    return false,changed
end

-- ------------------------------------------------------------------------------------------------ the composition
-- env: store (units_store), order (language codes), now, reviews(limit) -> review items (Study.reviews), due_count() -> number.
-- Returns nil when there is nothing to show, else {step=step|nil, reviews={...}, debt=bool, due=n}.
function B.compose(env)
    local n=env.due_count()
    local debt=n>B.BUDGET
    local step
    local ok,s=pcall(env.store.nextStep,env.store,env.order,env.now)
    if ok and type(s)=='table' and s.lang then step=s end
    if step and debt and step.via~='check' and step.via~='retake' and type(step.items)=='table' and #step.items>B.DEBT_STEP then
        local short={};for k,v in pairs(step) do short[k]=v end
        short.items={};for i=1,B.DEBT_STEP do short.items[i]=step.items[i] end
        step=short
    end
    local room=B.BUDGET-(step and #step.items or 0)
    local reviews=room>0 and env.reviews(room) or {}
    if not step and #reviews==0 then return nil end
    return {step=step,reviews=reviews,debt=debt,due=n}
end

local function plural(n,one,many) return n..' '..(n==1 and one or many) end
-- "German · recognise · unit 2 step 7/16": the header of the card, from the units overview model of the step's language.
function B.header(plan,labels,overview)
    local st=plan.step
    if not st then return 'Review' end
    local name=(labels or {})[st.lang] or st.lang
    local row
    for _,l in ipairs(overview and overview.langs or {}) do if l.code==st.lang then row=l end end
    local kind=st.via=='retake' and 'retake' or st.type or 'step'
    local out=name..' · '..kind..(st.pretest and ' · pretest' or '')
    if row and row.unit then out=out..' · unit '..row.unit.n..' step '..row.step.n..'/'..row.step.total end
    return out
end
-- "5 items, then 2 reviews"
function B.summary(plan)
    local parts={}
    if plan.step then parts[#parts+1]=plural(#plan.step.items,'item','items') end
    if #plan.reviews>0 then parts[#parts+1]=plural(#plan.reviews,'review','reviews') end
    return table.concat(parts,', then ')
end

-- ------------------------------------------------------------------------------------------------ the widget
-- The env of a plug-in instance `o` (the same for the break and for Learn > Study).
function B.env(o,now)
    local Core=require('exposure_core')
    local Study=require('study_core')
    local store=o:unitsStore()
    pcall(store.noteActive,store,Core.activeLanguages(o.options))
    local cards=o.review_cards or {}
    local function served(lang) return store:serves(lang,now) end
    return {store=store,order=Core.languages,now=now,
        reviews=function(limit) return Study.reviews(cards,o.options,o.familiar,now,limit,served) end,
        due_count=function() return Study.dueCount(cards,o.options,o.familiar,now,served) end}
end

-- Show the break card for `plan`. required: locked (no ✕), Later is the way out. Returns the card spec shown first.
function B.show(o,plan,opts)
    opts=opts or {}
    local Core=require('exposure_core')
    local View=require('study_view')
    local store=o:unitsStore()
    local now=os.time()
    local okv,overview=pcall(function() return require('units_view').model(store,Core.languages,Core.labels,now) end)
    local card
    local function close() if card then local c=card;card=nil;pcall(function() c:dismiss() end) end end
    local function reviews()
        if #plan.reviews==0 then return end
        local A=require('anki_study').new(o)
        o.break_reviews=A
        A:review(plan.reviews,{placement='bottom',required=opts.required})
    end
    local function steps()
        require('unit_play').open(o,plan.step.lang,{step=plan.step,placement='bottom',after_label=#plan.reviews>0 and plural(#plan.reviews,'review','reviews') or 'Done',
            after_step=function() close();reviews() end})
    end
    local function later()
        -- no penalty; a touch for the scheduler's rotation, so the next break offers another language (a reviews-only card has none)
        if plan.step then
            local ok,kept=pcall(store.later,store,o.knowledge,plan.step.lang,plan.step.unit,os.time(),'breaklater:'..tostring(plan.step.step)..':'..tostring(os.time()))
            if not ok or kept==false then B.lost('Later could not be saved: the break was closed without it counting.') end
        end
        close()
    end
    local state=plan.step and store:state(plan.step.lang)
    local laters=state and tonumber(state.later_count) or 0
    local spec={id='unit-break',title=B.header(plan,Core.labels,okv and overview or nil),meaning=B.summary(plan),
        status=(plan.debt and (plan.step and plural(plan.due,'word is','words are')..' due: a short step, then reviews'
                or 'Reviews first: '..plural(plan.due,'word is','words are')..' due') or nil)
            or (laters>0 and 'Put off '..plural(laters,'time','times') or nil),
        placement='bottom',compact=true,locked=opts.required or nil,modal=opts.required or nil,
        buttons={{{text='Start',style='primary',tall=true,callback=function() close();if plan.step then steps() else reviews() end end},
            {text='Later',tall=true,callback=later}}}}
    spec.close=function() card=nil end
    card=View.show(spec)
    return spec
end

-- A page turn: count it (the boundary rule). True when a break is due now. Counting is synchronous, so no turn is lost while a card waits.
function B.track(o)
    local k=o.knowledge
    if not k then return false end
    local saved=(function() k.state.auto=k.state.auto or {};local st=k.state.auto.unit_break;if type(st)~='table' then st={};k.state.auto.unit_break=st end;return st end)()
    o.break_run=o.break_run or {}
    local chapter,index
    local toc=o.ui and o.ui.toc
    if toc and o.ui.document then
        local ok,title,idx=pcall(function()
            local here=o.ui.document:getXPointer()
            return toc:getTocTitleByPage(here),type(toc.getTocIndexByPage)=='function' and toc:getTocIndexByPage(here) or nil
        end)
        if ok and type(title)=='string' and title:match('%S') then chapter=(title:lower():gsub('%s+',' '));index=idx end
    end
    local run=o.break_run
    local was_armed=run.armed
    -- Two chapters with the same title are one chapter to the boundary rule (its key is the title): say so once per crossing.
    if chapter and index and run.toc_chapter==chapter and run.toc_index and run.toc_index~=index then
        B.lost('Two chapters share the title "'..chapter..'": no break between them.')
    end
    if chapter and index then run.toc_chapter,run.toc_index=chapter,index end
    local now=os.time()
    local due,changed=B.turn(o.break_run,saved,now,o.book_md5 or '',chapter)
    if changed then k:touch() end
    if (run.armed or due) and not was_armed then B.note('armed',{why=run.armed_why},now) end
    return due
end

-- The break is due: show the card if the mode allows and there is a step or a due review. True when shown.
function B.present(o)
    local Plan=require('study_plan')
    local mode=Plan.mode(o.options)
    local now=os.time()
    if #Plan.interruptions(mode,true)==0 then B.note('off',{mode=mode},now);return false end
    local env=B.env(o,now)
    local plan=B.compose(env)
    if not plan then
        local ok,n=pcall(env.due_count)
        B.note('empty',{due=ok and n or nil},now)
        return false
    end
    local st=plan.step or {}
    B.note('shown',{lang=st.lang,unit=st.unit,step=st.step,type=st.type,via=st.via,items=plan.step and #plan.step.items or 0,
        reviews=#plan.reviews,due=plan.due,debt=plan.debt},now)
    B.show(o,plan,{required=mode=='require'})
    return true
end

return B
