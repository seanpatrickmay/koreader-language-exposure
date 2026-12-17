-- The review cards of the Kindle (plan 5 section 9): the cards that exist stay in due reviews until they retire, in the break card after
-- the unit step. Nothing here makes a card: no chapter's words and no look-up becomes one. Elapsed time determines the spaced reviews;
-- reading a word does not prove recall.
local Core=require('exposure_core')
local Languages=require('languages')
local Study={}
-- The label of a card: the text, with the reading aid when the language has one (registry `reading`) and the
-- reader's display choice (Core.readingMode) asks for it.
function Study.label(entry,language,options)
    local reading=Core.reading(entry,language)
    if reading then
        local mode=Core.readingMode(options,language)
        if mode=='reading' then return reading,'en' end
        if mode=='both' then return entry[language].text..' ('..reading..')',language end
    end
    return entry[language].text,language
end
function Study.cardLabel(card,options)
    local own={text=card.text}
    local reading=(Languages.by_code[card.language] or {}).reading
    if reading then own[reading]=card.reading or card.pinyin end
    return Study.label({[card.language]=own},card.language,options)
end
function Study.ready(entry,language,familiar,cards)
    local sense=Core.sense(entry,language)
    if (familiar[language] or {})[sense] then return true end
    local card=cards[language..':'..sense]
    return card and (card.ready==true or (card.ready==nil and (card.step or 0)>0)) or false
end
-- Reverse card ("say it in the language"): unlocked once the word is recalled
-- reliably (a forward memory of `threshold` days: 4, or 10 when reverse cards
-- were missed often lately) or recognised while reading.
Study.REVERSE='#rev'
function Study.isReverse(key) return type(key)=='string' and key:sub(-#Study.REVERSE)==Study.REVERSE end
function Study.reverseReady(card,key,knowledge,threshold)
    if not card or not card.ready then return false end
    local s=card.schedule or {}
    if s.phase=='review' and ((s.stability or s.interval or 0)>=(threshold or 4)) then return true end
    if not s.phase and (card.step or 0)>=3 then return true end
    local ok,recognised=pcall(function() return knowledge and knowledge:recognised(key) end)
    return ok and recognised or false
end
-- The translation without a leading article ("le bord" → "bord").
-- (The registry's one-word articles; "l'" counts as "l", "de la" is two words and is left out.)
local ARTICLES={}
for code,reg in pairs(Languages.by_code) do
    ARTICLES[code]={}
    for _,a in ipairs(reg.articles) do
        if not a:find(' ',1,true) then ARTICLES[code][a:gsub("'$",'')]=1 end
    end
end
function Study.articleKey(text,language)
    text=tostring(text or ''):lower():gsub('’',"'"):match('^%s*(.-)%s*$')
    local first,rest=text:match("^([^%s']+)['%s]%s*(.+)$")
    if first and (ARTICLES[language] or {})[first] then return rest end
    return text
end
-- The cards due now, as review items {key, entry, language, reverse, due, ...}: the longest overdue first, whatever book they came from,
-- at most `limit`. Only a card that exists is ever reviewed (Study.isDue: studied, scheduled, not known, not kept in English, not resting,
-- not an identical translation); `served(language)` (optional) leaves out the languages this Kindle does not serve now.
function Study.reviews(cards,options,familiar,now,limit,served)
    now=now or os.time()
    options=options or {}
    local active={};for _,code in ipairs(Core.activeLanguages(options)) do active[code]=true end
    local out={}
    for key,card in pairs(cards or {}) do
        local language=card.language
        if type(card)=='table' and active[language] and (not served or served(language)) and Study.isDue(card,options,familiar,now,key) then
            local entry={id=card.entry_id,word=card.word,phrase=card.phrase,gloss=card.gloss,
                dictionary=card.source=='dictionary' or nil,sentence=card.sentence}
            entry[language]={text=card.text,note=card.note or '',gender=card.gender}
            local rname=(Languages.by_code[language] or {}).reading
            if rname then entry[language][rname]=card.reading or card.pinyin end
            out[#out+1]={key=key,entry=entry,language=language,reverse=Study.isReverse(key) or nil,due=tonumber(card.due) or 0,
                chapter_index=type(card.chapter_index)=='number' and card.chapter_index or nil}
        end
    end
    -- (a comparison error here would close KOReader: every field compared is a number or a string)
    table.sort(out,function(a,b) if a.due~=b.due then return a.due<b.due end return tostring(a.key)<tostring(b.key) end)
    if limit then for i=#out,limit+1,-1 do out[i]=nil end end
    return out
end
-- A leech resting from card review (it still appears in the book).
function Study.resting(card,now)
    return type(card)=='table' and type(card.leech_until)=='number' and card.leech_until>(now or os.time()) or false
end
-- A due word: studied and scheduled, not known, not kept in English, and not
-- a word whose translation is the same as the English (nothing to learn).
-- A saved word never studied yet is new, not due: sessions offer it within the
-- new-word budget. key (optional): a reverse card counts only while they are on.
function Study.isDue(card,options,familiar,now,key)
    local language=card.language
    options=options or {}
    if type(card.text)~='string' or type(card.word)~='string' or (tonumber(card.due) or 0)>now then return false end
    if card.studied==false or (card.studied==nil and not card.ready and (tonumber(card.step) or 0)==0) then return false end
    if key and Study.isReverse(key) and options.reverse_cards==false then return false end
    if card.text:lower()==card.word:lower() or Study.resting(card,now) then return false end
    -- The same sense as Core.sense: a phrase card is keyed by its phrase.
    local sense=(card.phrase or card.word)..'|'..card.text
    if ((familiar or {})[language] or {})[sense] then return false end
    if (((options.excluded or {})[language]) or {})[sense] then return false end
    return true
end
function Study.dueCount(cards,options,familiar,now,served)
    now=now or os.time()
    local active={};for _,code in ipairs(Core.activeLanguages(options)) do active[code]=true end
    local n=0
    for key,card in pairs(cards or {}) do
        if active[card.language] and (not served or served(card.language)) and Study.isDue(card,options,familiar,now,key) then n=n+1 end
    end
    return n
end
return Study
