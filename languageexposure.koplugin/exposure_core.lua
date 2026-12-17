-- Pure logic shared by the native plug-in and host-side tests. No network or I/O.
local Core = {}
-- The supported languages are the registry's (languages.lua, generated from the vendored LKE registry): every code is
-- the same class of entity, and anything that differs is a field of its entry (Core.registry[code]).
local Languages=require("languages")
Core.registry=Languages.by_code
Core.languages={}
Core.labels={}
for i,code in ipairs(Languages.order) do Core.languages[i]=code;Core.labels[code]=Languages.by_code[code].label end
function Core.emptyExcluded() local out={};for _,code in ipairs(Core.languages) do out[code]={} end;return out end
function Core.defaultWeights() local out={};for _,code in ipairs(Core.languages) do out[code]=1 end;return out end
-- The reading aid of an entry's translation (pinyin for Mandarin, nothing for languages without one): the registry's
-- `reading` names the field, so the stored pack shape never changes.
function Core.reading(entry,code)
    local reg=Core.registry[code]
    local t=reg and reg.reading and entry[code]
    return t and t[reg.reading] or nil
end
-- How a language with a reading aid shows its translations: 'both' (text and reading), 'text' or 'reading'. Stored in
-- options.reading_display[code]; an older book's `<code>_display` ('pinyin', 'characters', 'both') is read the same way.
function Core.readingMode(options,code)
    local reg=Core.registry[code]
    if not (reg and reg.reading) then return 'both' end
    local m=(options.reading_display or {})[code] or options[code..'_display']
    if m==reg.reading or m=='reading' then return 'reading' end
    if m=='characters' or m=='text' then return 'text' end
    return 'both'
end
-- Which languages are on: the registry's languages the stored copy of LKE's toggles (language_toggles.lua, set by the plug-in at
-- start) has on, with a balance above 0. One global set, not a book's setting: `options` only supplies the balance.
Core.toggles=nil
function Core.setToggles(toggles) Core.toggles=toggles end
function Core.enabled(code)
    local t=Core.toggles
    if t and t.enabled then return t:enabled(code) end
    return true
end
function Core.activeLanguages(options)
    local out={}
    local weights=type(options)=='table' and options.weights or {}
    for _,code in ipairs(Core.languages) do
        if Core.enabled(code) and (weights[code] or 1)>0 then out[#out+1]=code end
    end
    return out
end
-- Stable weighted balance among languages available for this occurrence.
function Core.languageOrder(available,active,weights,counts)
    local result={}
    for i,code in ipairs(active) do
        if available[code] and (weights[code] or 1)>0 then
            result[#result+1]={code=code,score=(weights[code] or 1)/((counts[code] or 0)+1),order=i}
        end
    end
    table.sort(result,function(a,b) return a.score>b.score or (a.score==b.score and a.order<b.order) end)
    local out={};for _,item in ipairs(result) do out[#out+1]=item.code end;return out
end

-- A learning day starts at 04:00 local time, so late-night reading stays on
-- the day it began (the Anki convention).
function Core.learningDay(now)
    return os.date('%Y-%m-%d',(now or os.time())-4*3600)
end
-- The learning day `n` calendar days before a YYYY-MM-DD learning day. Stepping by date (at noon), never by
-- 86400 s, so a 23- or 25-hour daylight-saving day cannot repeat or skip a day.
function Core.dayBefore(day,n)
    local y,m,d=tostring(day):match('^(%d+)-(%d+)-(%d+)$')
    if not y then return day end
    return os.date('%Y-%m-%d',os.time({year=tonumber(y),month=tonumber(m),day=tonumber(d)-(n or 1),hour=12}))
end
-- The Phrases & sentences override: 'on', 'off' or nil (Auto). Older settings
-- kept the same choice in options.phrases.
function Core.levelOverride(options)
    local o=(options.overrides or {}).levels
    if o=='on' or o=='off' then return o end
    if options.phrases=='on' or options.phrases=='off' then return options.phrases end
end

function Core.words(text)
    local result = {}
    for word in (text or ""):gmatch("[A-Za-z]+") do result[#result + 1] = word:lower() end
    return result
end

function Core.context(text, before)
    local words, result = Core.words(text), {}
    local first, last = 1, math.min(6, #words)
    if before then first, last = math.max(1, #words - 5), #words end
    for i = first, last do result[#result + 1] = words[i] end
    return table.concat(result, " ")
end

local function stringOK(value, max, empty)
    return type(value) == "string" and #value <= max and (empty or #value > 0)
        and not value:find("[%z\1-\31\127]")
end

-- A forward entry's translations, checked per language against the registry: at least one language present; a
-- version 1 pack carries every language the registry marks `pack.legacy`; each translation is {text, note} (and the
-- language's `reading` field when it has one) inside that language's byte limits.
function Core.translationsOK(e, sentence, version)
    local any = false
    for _, code in ipairs(Core.languages) do
        local reg, t = Core.registry[code], e[code]
        if t == nil then
            if version == 1 and reg.pack.legacy then return false end
        else
            any = true
            local limit = reg.pack
            if type(t) ~= "table" or not stringOK(t.text, sentence and limit.sentence_bytes or limit.word_bytes)
                or not stringOK(t.note, 800, true) then return false end
            if reg.reading and not stringOK(t[reg.reading], sentence and limit.reading_sentence_bytes or limit.reading_word_bytes) then return false end
        end
    end
    return any
end

function Core.validate(pack, book_md5)
    if type(pack) ~= "table" or pack.format ~= "language-exposure-pack" or (pack.version ~= 1 and pack.version ~= 2)
        or pack.context_words ~= 6 or type(pack.book) ~= "table"
        or pack.book.koreader_md5 ~= book_md5 or type(pack.entries) ~= "table"
        or #pack.entries > 60000 or type(pack.complete) ~= "boolean"
        or type(pack.prepared_sections) ~= "number" or type(pack.total_sections) ~= "number"
        or pack.prepared_sections < 0 or pack.prepared_sections > pack.total_sections then
        return nil, "This translation pack is invalid or belongs to another book."
    end
    local chapters=pack.chapters or {}
    if type(chapters)~='table' or #chapters>2000 then return nil,'Invalid chapter map.' end
    local last_stop,last_index=0,0
    for _,c in ipairs(chapters) do
        if type(c)~='table' or not stringOK(c.title,1200) or not stringOK(c.key,1200)
            or type(c.index)~='number' or c.index~=last_index+1
            or type(c.start)~='number' or c.start<last_stop or c.start%1~=0
            or type(c.stop)~='number' or c.stop<=c.start or c.stop%1~=0 then return nil,'Invalid chapter map.' end
        last_stop,last_index=c.stop,c.index
    end
    local index, count = {}, 0
    -- A source-language book (source_book.lua): entries keyed by the word as the book writes it.
    if pack.reverse == true then
        local source = pack.source_language
        for _, e in ipairs(pack.entries) do
            if not require("source_book").validEntry(source, e) then return nil, "This translation pack contains an invalid vocabulary entry." end
            if e.chapter_index~=nil and (type(e.chapter_index)~='number' or e.chapter_index%1~=0
                or not chapters[e.chapter_index] or type(e.source_index)~='number' or e.source_index%1~=0
                or e.source_index<chapters[e.chapter_index].start or e.source_index>=chapters[e.chapter_index].stop) then
                return nil,'Vocabulary does not match its chapter.'
            end
            local bucket = index[e.surface] or {}
            index[e.surface] = bucket
            local key = e.before .. "|" .. e.after
            if bucket[key] ~= nil then bucket[key] = false else bucket[key] = e end
            count = count + 1
        end
        return {index = index, count = count, complete = pack.complete, languages=pack.languages, reverse=true, source_language=source,
            chapters=chapters,entries=pack.entries,coverage=require('offline_book').clean(pack.coverage),
            prepared_sections = pack.prepared_sections, total_sections = pack.total_sections}
    end
    for _, e in ipairs(pack.entries) do
        -- A whole translated sentence is longer than a word (bytes).
        local sentence = type(e) == "table" and e.kind == "sentence"
        if type(e) ~= "table" or not stringOK(e.id, 64) or not e.id:match("^[a-f0-9]+$")
            or not stringOK(e.word, 100) or not e.word:match("^[a-z]+$")
            or not stringOK(e.before, 600, true) or not stringOK(e.after, 600, true)
            or not stringOK(e.gloss, 640) or not Core.translationsOK(e, sentence, pack.version)
            or (sentence and (not stringOK(e.phrase, 600) or #Core.words(e.phrase) < 2 or Core.words(e.phrase)[1] ~= e.word))
            or Core.context(e.before, true) ~= e.before or Core.context(e.after, false) ~= e.after then
            return nil, "This translation pack contains an invalid vocabulary entry."
        end
        -- The display sentence is optional: a bad one is dropped, never fatal.
        if e.sentence ~= nil and not stringOK(e.sentence, 400) then e.sentence = nil end
        if e.chapter_index~=nil and (type(e.chapter_index)~='number' or e.chapter_index%1~=0
            or not chapters[e.chapter_index] or type(e.source_index)~='number' or e.source_index%1~=0
            or e.source_index<chapters[e.chapter_index].start or e.source_index>=chapters[e.chapter_index].stop) then
            return nil,'Vocabulary does not match its chapter.'
        end
        local bucket = index[e.word] or {}
        index[e.word] = bucket
        local key = e.before .. "|" .. e.after
        -- Duplicate contexts are never guessed between, even in a hand-edited pack.
        if bucket[key] ~= nil then bucket[key] = false else bucket[key] = e end
        count = count + 1
    end
    return {index = index, count = count, complete = pack.complete, languages=pack.languages,
        chapters=chapters,entries=pack.entries,coverage=require('offline_book').clean(pack.coverage),
        prepared_sections = pack.prepared_sections, total_sections = pack.total_sections}
end

function Core.lookup(pack, word, before, after)
    if pack and pack.reverse then return Core.lookupSource(pack, word, before, after) end
    if not pack or type(word) ~= "string" or not word:match("^[A-Za-z]+$") then return nil end
    local bucket = pack.index[word:lower()]
    return bucket and bucket[Core.context(before, true) .. "|" .. Core.context(after, false)] or nil
end

-- A source-language book (a reverse pack): the reader's word is what KOReader calls one word, which can be two
-- tokens ("l’homme"): the last is looked up, the others join the context before it (as the relay tokenizes).
function Core.sourceKey(code, word, before)
    local Book = require("source_book")
    local parts = Book.words(code, word)
    if #parts == 0 then return nil end
    local head = table.concat(parts, " ", 1, #parts - 1)
    return parts[#parts], Book.context(code, (before or "") .. " " .. head, true)
end
function Core.lookupSource(pack, word, before, after)
    if type(word) ~= "string" then return nil end
    local key, context = Core.sourceKey(pack.source_language, word, before)
    local bucket = key and pack.index[key]
    return bucket and bucket[context .. "|" .. require("source_book").context(pack.source_language, after, false)] or nil
end
-- A phrase entry's sense is the whole English phrase, never its first word.
function Core.sense(e, language)
    return (e.phrase or e.word) .. "|" .. e[language].text
end
-- Phrase level: "on" always, "off" never, "auto" once reading shows the words
-- are sticking (40+ words recognised without a tap, and few taps lately).
function Core.phrasesOn(options, summary)
    local level = Core.levelOverride(options) or "auto"
    if level == "on" then return true end
    if level ~= "auto" or type(summary) ~= "table" then return false end
    local rate = Core.levelRate(summary)
    return (summary.recognised or 0) >= 40 and rate ~= nil and rate <= 0.15
end
-- The tap rate the levels go by: on words already studied, once there are
-- enough of them (brand-new words are meant to be tapped; counting them kept
-- phrases off for a reader who knew their studied words well).
function Core.levelRate(summary)
    if type(summary) ~= "table" then return nil end
    return summary.studied_tap_rate or summary.tap_rate
end
-- Sentence level follows the same control (Off/Auto/On). "auto" needs a much
-- larger reading vocabulary than phrases: 150 words recognised without a tap
-- (a whole sentence is only worth showing when most of its words are known)
-- and at most one tap in ten exposures lately. options.sentences=="off" opts
-- out of sentences alone.
Core.SENTENCE_WORDS, Core.SENTENCE_TAP_RATE = 150, 0.10
function Core.sentencesOn(options, summary)
    if options.sentences == "off" then return false end
    local level = Core.levelOverride(options) or "auto"
    if level == "on" then return true end
    if level ~= "auto" or type(summary) ~= "table" then return false end
    local rate = Core.levelRate(summary)
    return (summary.recognised or 0) >= Core.SENTENCE_WORDS and rate ~= nil
        and rate <= Core.SENTENCE_TAP_RATE
end

-- Noun gender for any language whose registry entry lists genders, read from the pack note ("Masculine noun.",
-- "Noun, feminine.", "feminine noun", "neuter"). Ambiguous notes give nil.
local GENDER_WORDS = {m = "masculine", f = "feminine", n = "neuter"}
function Core.gender(entry, language)
    local reg = Core.registry[language]
    local t = reg and #(reg.genders or {}) > 0 and entry[language]
    if not t then return nil end
    for _, g in ipairs(reg.genders) do if t.gender == g then return g end end
    local note = (t.note or ""):lower()
    local found
    for _, a in ipairs(reg.genders) do
        if note:find(GENDER_WORDS[a] .. ":", 1, true) then return nil end
        for _, b in ipairs(reg.genders) do
            if a ~= b and note:find(GENDER_WORDS[a] .. " or " .. GENDER_WORDS[b], 1, true) then return nil end
        end
        if note:find(GENDER_WORDS[a], 1, true) then
            if found then return nil end
            found = a
        end
    end
    return found
end
-- A language's leading articles as card-text prefixes: "le ", "l'" and "l’", "de la ".
local articlePrefixes = {}
local function prefixes(language)
    local list = articlePrefixes[language]
    if list then return list end
    list = {}
    for _, a in ipairs(Core.registry[language].articles) do
        if a:sub(-1) == "'" then list[#list + 1] = a;list[#list + 1] = a:gsub("'", "’")
        else list[#list + 1] = a .. " " end
    end
    articlePrefixes[language] = list
    return list
end
-- "la rivière", "l’eau", "el río", "das Haus": the dictionary-style form for cards (registry: article_forms by
-- gender, article_elide, article_exceptions; the elided form is the `articles` entry that ends in an apostrophe). Plurals and phrases that already carry an article are left as they are.
function Core.withArticle(entry, language, text)
    local gender = Core.gender(entry, language)
    if not gender or not text or text:find(" ", 1, true) then return text end
    local reg = Core.registry[language]
    local lower = text:lower()
    for _, a in ipairs(prefixes(language)) do if lower:sub(1, #a) == a then return text end end
    local word = (entry.word or ""):lower()
    if word:match("[^s]s$") and lower:match("[sx]$") then return text end  -- plural
    local elide = reg.article_elide
    if elide then
        local first = lower:match("^[%z\1-\127\194-\244][\128-\191]*")
        if first and elide.before:find(first, 1, true) then
            for _, a in ipairs(reg.articles) do if a:sub(-1) == "'" or a:sub(-3) == "\226\128\153" then
                -- (v6 lists the elided article with a straight apostrophe; cards have always shown the typographic one.)
                return (a:gsub("'", "\226\128\153")) .. text
            end end
        end
    end
    local article = reg.article_exceptions[lower] or reg.article_forms[gender]
    return article and (article .. " " .. text) or text
end
-- A note that only restates the gender is redundant once the article shows it.
function Core.cardNote(entry, language)
    local note = entry[language] and entry[language].note or ""
    if Core.gender(entry, language) then
        local bare = note:lower():gsub("[%p%s]", "")
        if bare == "masculinenoun" or bare == "femininenoun" or bare == "nounmasculine"
            or bare == "nounfeminine" or bare == "masculine" or bare == "feminine" then return nil end
    end
    return note ~= "" and note or nil
end
function Core.genderLabel(entry, language)
    local g = Core.gender(entry, language)
    return g and GENDER_WORDS[g] or nil
end

function Core.overlap(a, b)
    return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h
end

-- A light wavy line (1 px, period 4 px) from x to x+w-1 along y and y+1.
function Core.squiggle(bb, x, y, w, color)
    if w<=0 or y<0 or y+1>=bb:getHeight() then return end
    for i=0,w-1 do
        if x+i>=0 and x+i<bb:getWidth() then bb:paintRect(x+i, y+(math.floor(i/2)%2), 1, 1, color) end
    end
end
-- Within `slop` pixels of the rectangle (0 when inside).
function Core.distance(rect, x, y)
    local dx=math.max(rect.x-x, 0, x-(rect.x+rect.w-1))
    local dy=math.max(rect.y-y, 0, y-(rect.y+rect.h-1))
    return math.max(dx, dy)
end

function Core.contains(rect, x, y)
    return x >= rect.x and x < rect.x + rect.w and y >= rect.y and y < rect.y + rect.h
end

function Core.allowed(entry, language, density, known, excluded, new_count)
    if density <= 0 or not Core.labels[language] or not entry[language] then return false end
    if entry[language].text:lower()==(entry.phrase or entry.word) then return false end
    local key = Core.sense(entry, language)
    if excluded[key] then return false end
    return known[key] == true or new_count < density
end

-- A copy fit to save: KOReader's JSON turns null into a function (its null
-- marker), and KOReader writes a function into a settings file as text that
-- will not load again, so the whole file is lost. Functions (and anything
-- else that cannot be saved) are dropped; tables are copied all the way down.
function Core.plain(value,depth)
    depth=depth or 0
    local t=type(value)
    if t=='string' or t=='boolean' then return value end
    if t=='number' then return value==value and value~=math.huge and value~=-math.huge and value or nil end
    if t~='table' or depth>40 then return nil end
    local out={}
    for k,v in pairs(value) do
        local kt=type(k)
        if kt=='string' or (kt=='number' and k==k) then out[k]=Core.plain(v,depth+1) end
    end
    return out
end
-- The same, in place (for tables other code holds on to, like a book's options).
function Core.scrub(t,depth)
    depth=depth or 0
    if type(t)~='table' or depth>40 then return t end
    for k,v in pairs(t) do
        local vt=type(v)
        if vt=='table' then Core.scrub(v,depth+1)
        elseif vt=='function' or vt=='userdata' or vt=='thread' or (vt=='number' and (v~=v or v==math.huge or v==-math.huge)) then t[k]=nil end
    end
    return t
end

return Core
