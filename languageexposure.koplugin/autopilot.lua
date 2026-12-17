-- Reading autopilot: decides, per language, how many translated words a page
-- gets, how many of them may be new, which languages lead, and when phrases
-- and sentences join in, from what reading shows (taps, recognition, pace and
-- due reviews). Pure logic over the knowledge store; every change it makes is
-- written to the adaptation log with the reason in words.
--
-- options.overrides pins any of these: density=n, levels='on'|'off',
-- weights={fr=..}. nil means Auto. (New words are never pinned: the course decides which words exist for a language.)
local Core=require('exposure_core')
local A={}
A.COLD,A.WARM,A.MAX=3,5,12      -- words per page: new language, after 50 exposures, cap
A.COLD_EXPOSURES=50
A.STEP_PAGES=10                 -- at most one step of density per 10 pages
A.FAMILIAR_DAYS=14              -- "I know this" is checked for two weeks…
A.FAMILIAR_GAP=10               -- …showing the word at most once every 10 pages
A.LEVEL_WINDOW=10               -- phrase/sentence exposures judged together
A.BACKOFF=7*86400
A.PROBE_PAGES=5                 -- new words paused: one still every 5 pages

local function log(key,value,why,now)
    local ok,Log=pcall(require,'adapt_log')
    if ok and type(Log)=='table' and Log.record then pcall(Log.record,key,value,why,now or os.time()) end
end
A.log=log
local function pct(rate) return math.floor((rate or 0)*100+0.5)..'%' end
local function auto(k)
    local a=k:auto()
    for _,f in ipairs({'density','pages','slots','levels','familiar'}) do a[f]=a[f] or {} end
    return a
end
local function overrides(options) return options.overrides or {} end
local function name(lang) return Core.labels[lang] or lang end
local function words(n) return n..(n==1 and ' word' or ' words') end

-- Where density is heading for this language, and why.
function A.densityTarget(k,lang,now)
    local s=k:summary(lang,now)
    local base=(s.exposures or 0)<A.COLD_EXPOSURES and A.COLD or A.WARM
    -- Density adds or removes words you have studied (new words have their own
    -- slots, A.newSlots), so it follows the taps on those. The pooled rate rose
    -- as density fell (the new-word share of each page grew) and pushed it lower.
    local studied=k:tapRate(lang,'studied')
    local rate=studied or s.tap_rate
    local adj,why=0,nil
    local start=base==A.COLD and 'new language, starting at '..base
        or 'usual level '..base..' after '..A.COLD_EXPOSURES..'+ words met'
    if rate then
        if rate<0.03 then adj=2 elseif rate<0.08 then adj=1 elseif rate>0.35 then adj=-2 elseif rate>0.25 then adj=-1 end
        why=start..'; you tapped '..pct(rate)..' of recent '..(studied and 'words you have studied' or 'words')
            ..(adj>0 and ', so '..adj..' more' or adj<0 and ', so '..(-adj)..' fewer' or '')
    else
        why=start..(base==A.COLD and '' or '; not enough recent pages to judge taps yet')
    end
    -- Reading speed per word, on pages read straight through (no word card opened).
    local pace=k:pace(now)
    if pace.baseline and pace.translated and pace.translated>pace.baseline*1.25 then
        adj=adj-1
        why=why..'; pages with translations take you '..pct(pace.translated/pace.baseline-1)..' longer a word'
    end
    return math.max(1,math.min(A.MAX,base+adj)),why
end

-- Words per page for one language right now (read-only).
function A.density(k,lang,options,now)
    local pinned=overrides(options).density
    if type(pinned)=='number' then return math.max(0,math.floor(pinned)) end
    local d=auto(k).density[lang]
    if d and d.value then return d.value end
    return ((k:summary(lang,now).exposures or 0)<A.COLD_EXPOSURES) and A.COLD or A.WARM
end

-- A page was read with these languages on: count it, and every 10 pages
-- move each language's density one step toward its target.
function A.advance(k,langs,options,now)
    now=now or os.time()
    local a=auto(k)
    a.total=(a.total or 0)+1
    for _,lang in ipairs(langs) do
        a.pages[lang]=(a.pages[lang] or 0)+1
        if type(overrides(options).density)~='number' then
            local d=a.density[lang]
            if not d then
                d={value=A.density(k,lang,options,now),at=a.pages[lang]-1};a.density[lang]=d
            end
            if a.pages[lang]-(d.at or 0)>=A.STEP_PAGES then
                local target,why=A.densityTarget(k,lang,now)
                if target~=d.value then
                    local was=d.value
                    d.value=d.value+(target>d.value and 1 or -1)
                    log('density:'..lang,d.value,name(lang)..': '..words(d.value)..' a page, heading for '..target..' — '..why..' (was '..was..')',now)
                end
                d.at=a.pages[lang]
            end
        end
    end
    k:touch()
end

-- New (unstudied) words allowed on a page for this language. How many stays an exposure setting; WHICH words may be new is the course's
-- (plan 5 section 8): only the words of the current and earlier units (the caller filters by units_store S:reached), so a word the course
-- has not reached is never woven in as new. `pool` is the number of such words for the language: 0 means a course exists and has reached none, nil
-- means there is no course on this device (or the caller does not know): no filter, weaving goes on.
function A.newSlots(k,lang,due,options,now,pool)
    local n,why
    if options.studied_only==true then
        n,why=0,'only studied words are shown'
    elseif pool==0 then
        n,why=0,'your units have not reached any words for it yet'
    else
        local rate=k:tapRate(lang,'unstudied')
        -- A 3-point margin around each threshold: a rate sitting at 25% switched
        -- between 1 and 2 six times in one evening (9 November).
        local was=auto(k).slots[lang]
        local two=was==2 and 0.28 or 0.22
        local none=was==0 and 0.47 or 0.5
        if not rate then n,why=1,'one new word a page to start'
        elseif rate>none then n,why=0,'you tapped '..pct(rate)..' of new words, so only studied words for now'
        elseif rate<two and (due or 0)<20 then n,why=2,'new words are sticking ('..pct(rate)..' taps) and reviews are light'
        else n,why=1,'new words need some taps ('..pct(rate)..')' end
    end
    local a=auto(k)
    if a.slots[lang]~=n then
        if a.slots[lang]~=nil then log('new_words',n,name(lang)..': '..n..' new '..(n==1 and 'word' or 'words')..' a page from your units so far — '..why,now) end
        a.slots[lang]=n;k:touch()
    end
    -- Paused for taps: still one new word every PROBE_PAGES pages, so the tap
    -- rate that paused them can recover (without new words it never changed).
    if n==0 and options.studied_only~=true and pool~=0
        and (a.total or 0)%A.PROBE_PAGES==0 then return 1,why end
    return n,why
end

-- Language balance for mixed reading: languages with reviews piling up, or
-- that you read more easily than the others, get more of the page.
function A.weights(k,active,due_by,options,now)
    local pinned=overrides(options).weights
    if type(pinned)=='table' then return pinned end
    local rates,sum,n={},0,0
    for _,lang in ipairs(active) do
        local r=k:tapRate(lang)
        if r then rates[lang]=r;sum=sum+r;n=n+1 end
    end
    local mean=n>0 and sum/n or nil
    local weights,parts={},{}
    for _,lang in ipairs(active) do
        local w=1+math.min(2,(due_by[lang] or 0)/15)
        if mean and rates[lang] and rates[lang]<mean then w=w+0.5 end
        weights[lang]=math.floor(w*2+0.5)/2
        parts[#parts+1]=name(lang)..' '..weights[lang]
    end
    local a=auto(k)
    local signature=table.concat(parts,', ')
    if #active>1 and a.weights_seen~=signature then
        if a.weights_seen then log('weights',weights,'Language mix: '..signature..' — more for languages with reviews due or read more easily',now) end
        a.weights_seen=signature;k:touch()
    end
    return weights
end

-- Words known besides those recognised from reading: cards remembered for a
-- week or more (FSRS stability) and words marked "I know this", each once.
-- Recognition from reading is the slowest signal: counted alone, it kept
-- phrases off for a reader who already knew dozens of words from cards.
A.KNOWN_STABILITY=7
function A.knownBesides(k,lang,cards,familiar,now)
    now=now or os.time()
    local n,seen,prefix=0,{},lang..':'
    for key,c in pairs(cards or {}) do
        if type(key)=='string' and key:sub(1,#prefix)==prefix and not key:find('#',1,true) and type(c)=='table'
            and type(c.schedule)=='table' and (tonumber(c.schedule.stability) or 0)>=A.KNOWN_STABILITY
            and not k:recognised(key,now) then n=n+1;seen[key]=true end
    end
    for sense,on in pairs((familiar or {})[lang] or {}) do
        local key=prefix..tostring(sense)
        if on==true and not seen[key] and not k:recognised(key,now) then n=n+1 end
    end
    return n
end

-- Phrases and sentences for one language: on once enough words are known
-- (recognised in reading, plus `extra` from A.knownBesides) and studied words
-- rarely need a tap (per language); off for a week after two rough windows.
function A.levels(k,lang,options,now,extra)
    now=now or os.time()
    local pinned=Core.levelOverride(options)
    if pinned=='on' then return true,options.sentences~='off' end
    if pinned=='off' then return false,false end
    local s=k:summary(lang,now)
    if (tonumber(extra) or 0)>0 then
        local copy={};for key,v in pairs(s) do copy[key]=v end
        copy.recognised=(s.recognised or 0)+extra;s=copy
    end
    local st=auto(k).levels[lang] or {}
    local phrases=Core.phrasesOn({},s) and not (st.phrases_off_until and now<st.phrases_off_until)
    local sentences=Core.sentencesOn({sentences=options.sentences},s)
        and not (st.sentences_off_until and now<st.sentences_off_until)
    local a=auto(k)
    a.levels[lang]=st
    if st.phrases_on~=phrases or st.sentences_on~=sentences then
        if st.phrases_on~=nil then
            local what=sentences and 'phrases and sentences' or phrases and 'phrases' or 'words only'
            log('levels:'..lang,{phrases=phrases,sentences=sentences},name(lang)..': '..what..' — '..(s.recognised or 0)
                ..' words known, '..pct(Core.levelRate(s))..' taps'..(s.studied_tap_rate and ' on studied words' or ''),now)
        end
        st.phrases_on,st.sentences_on=phrases,sentences;k:touch()
    end
    return phrases,sentences
end

-- Share of eligible pages that get a sentence (ramps up as they go well).
function A.sentenceShare(k,lang)
    local st=auto(k).levels[lang] or {}
    return st.sentence_p or 0.25
end
-- Whether this page is one of them: a stable choice per page and language.
function A.sentencePage(k,lang,page_key)
    local h=0
    for i=1,#(page_key or '') do h=(h*31+page_key:byte(i))%1000003 end
    for i=1,#lang do h=(h*31+lang:byte(i))%1000003 end
    return (h%1000)/1000<A.sentenceShare(k,lang)
end

-- A phrase or sentence was on a finished page: judge them 10 at a time.
function A.recordLevel(k,lang,kind,tapped,now)
    now=now or os.time()
    local a=auto(k)
    local st=a.levels[lang] or {};a.levels[lang]=st
    local w=st[kind] or {n=0,taps=0,bad=0};st[kind]=w
    w.n=w.n+1;if tapped then w.taps=w.taps+1 end
    if w.n>=A.LEVEL_WINDOW then
        local rate=w.taps/w.n
        if rate>0.5 then w.bad=w.bad+1 else w.bad=0 end
        if kind=='sentence' then
            local p=st.sentence_p or 0.25
            if rate<=0.2 then p=math.min(1,p+0.25) elseif rate>0.5 then p=0.25 end
            if p~=(st.sentence_p or 0.25) then
                log('levels:'..lang,p,name(lang)..': sentences on '..pct(p)..' of pages — you tapped '..pct(rate)..' of the last '..w.n,now)
            end
            st.sentence_p=p
        end
        if w.bad>=2 then
            st[kind=='sentence' and 'sentences_off_until' or 'phrases_off_until']=now+A.BACKOFF
            if kind=='sentence' then st.sentence_p=0.25 end
            log('levels:'..lang,false,name(lang)..': '..kind..'s paused for a week — over half needed a tap twice in a row',now)
            w.bad=0
        end
        w.n,w.taps=0,0
    end
    k:touch()
end

-- Page order (lower first): 1 due or leech cards (practice in context),
-- 1.5 studied words in the boost experiment, 2 tapped in the last week, 3 on the way to recognised (seen untapped
-- lately), 3.5 never yet read untapped, 4 recognised, 5 mastered or known.
-- (Words on the way come before brand-new ones: recognition needs the same
-- word on four different days, which a stream of new words never gave.)
function A.boosted(key)
    local ok,E=pcall(require,'experiments')
    return ok and E.arm('boost',key)==1
end
function A.priority(k,key,card,known,now,lemma)
    now=now or os.time()
    -- A leech rests from card review; until then the page gives it practice.
    if card and ((card.leech==true and (card.leech_until==nil or card.leech_until>now)) or ((card.ready==true or (card.ready==nil and (card.step or 0)>0))
        and (card.due or math.huge)<=now)) then return 1 end
    if known then return 5 end
    -- Experiment "boost" (experiments.lua): half of the studied words, between
    -- their reviews, come next.
    if card and card.ready==true and (tonumber(card.due) or 0)>now and A.boosted(key) then return 1.5 end
    local s=k:get(key)
    if s and s.last_tap and now-s.last_tap<7*86400 then return 2 end
    if k:mastered(key,now,lemma) then return 5 end
    if k:recognised(key,now,lemma) then return 4 end
    if k:learning(key,now,lemma) then return 3 end
    return 3.5
end

-- "I know this": marked words stay on the page now and then for two weeks
-- (at most once every 10 pages); a tap in that time sends them back.
-- The pacing entry of a marked word, made from the record's mark when it has none yet (a mark made on another device, or before this
-- build): the same two-week recheck. It is pacing only: whether a word is marked is state.familiar, never this table.
local function pacing(k,key)
    local f=auto(k).familiar
    if f[key]~=nil then return f[key] end
    local lang,sense=tostring(key):match('^(%a+):(.+)$')
    local marks=lang and type(k.state.familiar)=='table' and k.state.familiar[lang]
    local at=type(marks)=='table' and marks[sense]
    if at then
        f[key]={at=tonumber(at) or os.time(),mark=auto(k).total or 0};k:touch()
        return f[key]
    end
    return nil
end
function A.markFamiliar(k,key,on,now)
    local a=auto(k)
    -- `mark`: the page count when it was marked; only taps on later pages count.
    a.familiar[key]=on and {at=now or os.time(),mark=a.total or 0} or nil
    k:touch()
end
function A.familiarEligible(k,key,now)
    local f=pacing(k,key)
    if not f or (now or os.time())-f.at>=A.FAMILIAR_DAYS*86400 then return true end
    return f.page==nil or (auto(k).total or 0)-f.page>=A.FAMILIAR_GAP
end
function A.familiarShown(k,key)
    local f=pacing(k,key)
    if f then f.page=auto(k).total or 0;k:touch() end
end
-- Returns true when a tapped "known" word should go back to learning.
-- After the two weeks: taps on two different days, however late, send it back
-- too (a word marked known by mistake was otherwise gone for good).
function A.familiarTapped(k,key,now)
    now=now or os.time()
    local f=pacing(k,key)
    if type(f)~='table' then return false end
    if now-(tonumber(f.at) or 0)>=A.FAMILIAR_DAYS*86400 then
        local day=Core.learningDay(now)
        f.late=type(f.late)=='table' and f.late or {}
        if f.late[#f.late]~=day then f.late[#f.late+1]=day;k:touch() end
        while #f.late>2 do table.remove(f.late,1) end
        if #f.late<2 then return false end
    elseif f.mark and (auto(k).total or 0)<=f.mark then return false end
    auto(k).familiar[key]=nil;k:touch()
    local days=math.floor((now-(tonumber(f.at) or now))/86400)
    local lang=key:match('^(%a+):') or ''
    local word=key:match('|(.*)$') or key
    log('familiar:'..lang,word,'“'..word..'” is back to learning — you tapped it '
        ..(days==0 and 'the same day' or days..(days==1 and ' day' or ' days')..' after marking it known'),now)
    return true
end

return A
