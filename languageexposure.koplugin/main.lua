-- SPDX-License-Identifier: AGPL-3.0-or-later
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local ButtonDialog = require("ui/widget/buttondialog")
local InfoMessage = require("ui/widget/infomessage")
local SpinWidget = require("ui/widget/spinwidget")
local TextWidget = require("ui/widget/textwidget")
local Font = require("ui/font")
local Blitbuffer = require("ffi/blitbuffer")
local UIManager = require("ui/uimanager")
local LuaSettings = require("luasettings")
local DataStorage = require("datastorage")
local JSON = require("json")
local util = require("util")
local Core = require("exposure_core")
local Lexicon = require("simple_lexicon")
local Study = require("study_core")
local Sentences = require("sentences")
local Auto = require("autopilot")
local Recall = require("recall")
local SourceBook = require("source_book")
local OfflineBook = require("offline_book")

local Exposure = WidgetContainer:extend{name = "languageexposure", is_doc_only = true}

function Exposure:init()
    self.settings = LuaSettings:open(DataStorage:getSettingsDir() .. "/languageexposure.lua")
    self.familiar = self.settings:readSetting("familiar", {})
    for _,code in ipairs(Core.languages) do self.familiar[code]=self.familiar[code] or {} end
    self.options = self.ui.doc_settings:readSetting("languageexposure", {})
    -- A re-downloaded or re-converted book keeps its language settings.
    pcall(function()
        local Identity=require("book_identity")
        local file=self.ui.document and self.ui.document.file
        local props=self.ui.doc_settings:readSetting("doc_props") or self.ui.doc_props
        local adopted,found=Identity.adopt(self.options,file,props,file and util.partialMD5(file),Identity.koreaderFs())
        self.options=adopted
        if found then self.adopted_settings=true end
    end)
    -- Which languages are on is one global set (language_toggles.lua), not a book's setting: its stored copy answers every
    -- "is it on" question (Core.activeLanguages).
    self.toggles=require("language_toggles").new()
    Core.setToggles(self.toggles)
    self.options.density = self.options.density or 6
    -- (Once: languages with a reading aid show text and reading together. The flag was stored as `zh_parentheses_v1`: still honoured, then renamed.)
    if self.options.zh_parentheses_v1 then self.options.reading_both_v1=true;self.options.zh_parentheses_v1=nil end
    if not self.options.reading_both_v1 then
        self.options.reading_display=self.options.reading_display or {}
        for _,code in ipairs(Core.languages) do
            if Core.registry[code].reading then self.options.reading_display[code]='both' end
        end
        self.options.reading_both_v1=true
    end
    self.options.study_enabled=self.options.study_enabled~=false
    -- Autopilot: the reading settings people used to set by hand go back to
    -- Auto once. A deliberate "no translations" (0 words a page) is kept as an
    -- override; languages, known words, exclusions and the reading display stay.
    if not self.options.autopilot_v1 then
        local o=self.options
        o.overrides=o.overrides or {}
        if (o.density or 6)<=0 then o.overrides.density=0 end
        o.studied_only,o.adaptive,o.phrases,o.sentences=nil,nil,nil,nil
        -- Chapter study and look-ahead are decided by study_plan from now on.
        o.anki_required,o.study_enabled=nil,nil
        o.weights=Core.defaultWeights()
        o.autopilot_v1=true
    end
    self.options.overrides=self.options.overrides or {}
    self.options.excluded = self.options.excluded or {}
    for _,code in ipairs(Core.languages) do self.options.excluded[code]=self.options.excluded[code] or {} end
    self.options.weights=self.options.weights or Core.defaultWeights()
    self.ui.doc_settings:saveSetting("languageexposure",self.options)
    self:startSession()
    self.review_cards =self.settings:readSetting("review_cards", {})
    local ok_k,knowledge=pcall(function() return require("knowledge").new() end)
    self.knowledge=ok_k and knowledge or nil
    pcall(self.attachKnowledgeJournal,self)
    pcall(self.startFamiliar,self)
    pcall(self.attachKnowledgeBase,self)
    self.overlays, self.hits = {}, {}
    if self.ui and self.ui.menu and self.ui.menu.registerToMainMenu then
        self.ui.menu:registerToMainMenu(self)
    end
    self.ui:registerPostReaderReadyCallback(function() self:ready() end)
end

-- Every change to the known-words record is also kept as an event until the relay has it
-- (knowledge_journal.lua), so several devices can build one shared record.
function Exposure:attachKnowledgeJournal()
    local k=self.knowledge
    if not k or k.journal then return end
    local Journal=require("knowledge_journal")
    local dir=DataStorage:getSettingsDir().."/languageexposure";util.makePath(dir)
    -- No `client`: the journal makes up its own id (a new one whenever its meta is lost). The study answers' id must never be
    -- reused here: a journal that started over would send different rows under ids the relay already holds.
    k:attachJournal(Journal.open(dir))
    -- (the baseline file of a build before plan 2: nothing reads it any more)
    pcall(os.remove,dir.."/knowledge-baseline.json")
    pcall(os.remove,dir.."/knowledge.pre-merge.json")
    -- Once: one `legacy` row per sense, the engine's seed for its recognition rule (plan 1 K4).
    pcall(k.legacySeed,k)
end
-- The base (plan 2): the last copy of LKE's facts this device fetched, kept in knowledge-base.json. A base that was saved but whose
-- cache never was (a crash between the two) is applied again at start.
function Exposure:attachKnowledgeBase()
    local k=self.knowledge
    if not k or k.base then return end
    local okb,KB=pcall(require,"knowledge_base")
    if not okb then return end
    local ok,store=pcall(KB.new)
    if not ok then return end
    k.base=store
    if store.held then pcall(self.applyKnowledgeBase,self,store.held,true) end
end
-- The cache := the base + this device's own newer rows (K:applyBase); the marks the device held before the apply are migrated once
-- (K:migrateMarks); the lists follow the record. Returns {as_of, etag, rows, through, overlay, migrated} or nil, why.
function Exposure:applyKnowledgeBase(held,restart)
    local k=self.knowledge
    if not k then return nil,"no record" end
    if restart and type(k.state.base)=="table" and (tonumber(k.state.base.as_of) or 0)>=(tonumber(held.as_of) or 0) then return nil,"built" end
    local before={}
    for code,set in pairs(self.familiar or {}) do
        before[code]={};for sense,on in pairs(set) do if on then before[code][sense]=true end end
    end
    local res,why=k:applyBase(held,{now=os.time(),journal=k.journal})
    if not res then return nil,why end
    local migrated=k:migrateMarks(before,res,os.time())
    self:refreshFamiliar()
    pcall(k.flush,k)
    return {as_of=held.as_of,etag=held.etag,rows=#held.rows,through=held.through,overlay=res.overlay,migrated=migrated}
end
-- The relay's answer about known-word events: acknowledgements first (the journal keeps every row until the engine has folded it),
-- then the base, applied only after the upload's ack.
function Exposure:receiveKnowledgeSync(answer)
    local k=self.knowledge
    if not k or not k.journal then return end
    local ok,out=pcall(function()
        self:attachKnowledgeBase()
        return require("knowledge_sync").receive(k,answer,{now=os.time(),read=function(path)
                local f=io.open(path,"rb");if not f then return nil end
                local data=f:read("*a");f:close();return data
            end,apply=function(body,etag)
                local store=k.base
                if not store then return nil,"no base store" end
                -- refused before anything is stored: a base the cache will not take must not move the ETag (the next sync asks again)
                local checked,cwhy=require("knowledge_base").check(body)
                if not checked then return nil,cwhy end
                local refused,rwhy=k:baseRefusal(checked,{now=os.time(),journal=k.journal})
                if refused then return nil,rwhy end
                local held,why=store:accept(body,{etag=etag,now=os.time()})
                if not held then return nil,why end
                -- the base is on the disk before the cache is rebuilt from it (a crash between them is repaired at start)
                local saved=store:save()
                local applied,why2=self:applyKnowledgeBase(held)
                if not applied then return nil,why2 end
                applied.saved=saved and true or false
                return applied
            end})
    end)
    if ok and type(out)=="table" then
        k.base_report={base=out.base,at=os.time(),why=out.why}
        -- Toggles the relay took leave the queue; its copy of the set (the base's answer) follows.
        for code,at in pairs(out.toggles_sent or {}) do if self.toggles then self.toggles:sent(code,at,(out.toggles_rows or {})[code]) end end
        if type(out.languages)=="table" then
            self:receiveLanguages(out.languages[1] and {languages=out.languages} or out.languages)
        end
    end
end

-- The unit course (units_store.lua): the saved content and state of each language plus this Kindle's own steps. One store per
-- plug-in instance; every screen and the sync read it, so it works with no Wi-Fi.
function Exposure:unitsStore()
    if not self.units_store then
        local dir=DataStorage:getSettingsDir().."/languageexposure";util.makePath(dir)
        self.units_store=require("units_store").open(dir)
    end
    return self.units_store
end
-- What the sync worker fetches: the languages the course covers (every registry language not switched off) and the saved content
-- versions, so unchanged content is not downloaded again.
function Exposure:unitsPlan()
    local store=self:unitsStore()
    local Core=require("exposure_core")
    pcall(store.noteActive,store,Core.activeLanguages(self.options))
    local plan={langs={},versions={}}
    for _,code in ipairs(Core.languages) do
        if store:isEnabled(code) then
            plan.langs[#plan.langs+1]=code
            local c=store:content(code)
            if c and c.doc.version then plan.versions[code]=c.doc.version end
        end
    end
    return plan
end
function Exposure:receiveUnitsSync(answer,through)
    local ok,err=pcall(function()
        local store=self:unitsStore()
        local k=self.knowledge
        local client=k and k.journal and k.journal.meta and k.journal.meta.client
        local res=store:receive(answer,os.time(),through and client and through[client] or nil,client,function(path) os.remove(path) end)
        if res and next(res.changed or {}) and self.engine_hooked then pcall(self.engineRefresh,self) end
    end)
    if not ok then require("logger").warn("Units sync could not be applied",err) end
end

-- A short notice, in the same card as every other popup (tap anywhere closes it).
function Exposure:message(text)
    local ok=pcall(function() require("study_view").show{id="message",note=text,placement="center",tap_close=true} end)
    if not ok then UIManager:show(InfoMessage:new{text = text}) end
end

-- Words on the sleep screen (global setting, on by default).
function Exposure:updateSleepWord()
    if not G_reader_settings then return end
    local X=require("extras")
    local enabled=self.settings:readSetting("sleep_word")~=false
    local active={};for _,code in ipairs(Core.activeLanguages(self.options)) do active[code]=true end
    if not next(active) then for _,code in ipairs(Core.languages) do active[code]=true end end
    local items=enabled and X.pickWords(self.review_cards,active,os.time(),3) or nil
    X.applySleepWords(G_reader_settings,self.settings,items,enabled)
end
-- Once a day: stuck Amazon downloads (only when the optional amazon_block helper is installed on a Kindle).
function Exposure:dailyNotices()
    if not require("paths").isKindle() then return end
    if not pcall(require,"amazon_block") then return end
    local X=require("extras")
    local now=os.time()
    pcall(self.keepAmazonBlock,self)
    local day=os.date("%Y-%m-%d",now)
    -- While Amazon downloads are blocked, stuck ones cannot finish: no reminder.
    if self.settings:readSetting("downloads_notice_day")~=day and not self.settings:readSetting("amazon_block") then
        local ok,lfs=pcall(require,"libs/libkoreader-lfs")
        local n=ok and X.stalledDownloads(function(dir)
            local names={};pcall(function() for f in lfs.dir(dir) do names[#names+1]=f end end);return names
        end,"/mnt/us/documents/Downloads/Items01") or 0
        if n>0 then
            self.settings:saveSetting("downloads_notice_day",day)
            UIManager:show(require("ui/widget/confirmbox"):new{text="Amazon is still downloading "..n..(n==1 and " book" or " books")
                ..". To let it finish, go to the Kindle home screen on Wi-Fi for a few minutes.\n\n"
                .."If these are books you removed, you can stop Amazon downloading books instead. "
                ..self.AMAZON_BLOCK_NOTE,
                ok_text="Block downloads",cancel_text="Not now",ok_callback=function() self:setAmazonBlock(true) end})
        end
    end
    pcall(function() self.settings:flush() end)
end

-- Block Amazon downloads (opt-in, reversible; see amazon_block.lua).
Exposure.AMAZON_BLOCK_NOTE="While blocked, new Amazon purchases and Send to Kindle documents will not arrive. "
    .."Books already on this Kindle keep opening."
function Exposure:amazonBlockBackup()
    local dir=DataStorage:getSettingsDir().."/languageexposure"
    pcall(function() require("libs/libkoreader-lfs").mkdir(dir) end)
    return dir.."/hosts.before-amazon-block"
end
function Exposure:setAmazonBlock(on)
    local B=require("amazon_block")
    local ok,err=(on and B.apply or B.revert)(B.system(),self.settings,self:amazonBlockBackup())
    pcall(function() self.settings:flush() end)
    UIManager:show(InfoMessage:new{text=ok and (on and "Amazon downloads are blocked.\n\n"..self.AMAZON_BLOCK_NOTE
        or "Amazon downloads are allowed again. The Kindle's hosts file is back as it was.") or err})
    return ok
end
function Exposure:keepAmazonBlock()
    if not require("paths").isKindle() then return end
    local B=require("amazon_block")
    B.adopt(B.system(),self.settings)
    if self.settings:readSetting("amazon_block") then B.reconcile(B.system(),self.settings,self:amazonBlockBackup()) end
end
function Exposure:amazonBlockMenu()
    local on=self.settings:readSetting("amazon_block")==true
    UIManager:show(require("ui/widget/confirmbox"):new{
        text=on and "Amazon downloads are blocked.\n\nAllow them again? Books waiting in Amazon's queue may start downloading."
            or "Block Amazon downloads?\n\nStops Amazon re-downloading books you removed, and the stuck “downloading” items. "
                ..self.AMAZON_BLOCK_NOTE.." You can turn this off here at any time.",
        ok_text=on and "Allow downloads" or "Block downloads",cancel_text="Not now",
        ok_callback=function() self:setAmazonBlock(not on) end})
end

function Exposure:ready()
    self.supported = self.ui.rolling ~= nil and self.ui.document ~= nil
    if not self.supported then return end
    self.book_md5 = util.partialMD5(self.ui.document.file)
    self.client = require("companion_client").new(self)
    if self.adopted_settings then
        self.adopted_settings=nil
        UIManager:show(InfoMessage:new{text="Kept your language settings from the earlier copy of this book.",timeout=4})
    end
    self:loadPack()
    -- (Opening a book must never fail on the study file: see safe_file.lua.)
    local ok_study,study=pcall(self.getOfflineStudy,self)
    if ok_study then
        pcall(study.mirror,study)
        if study.recovered then
            UIManager:show(InfoMessage:new{text="Your offline review file could not be read, so it was set aside. Reviews come back from the relay at the next sync.",timeout=8})
        end
    end
    self.chapter_study=require('chapter_study').new(self)
    UIManager:scheduleIn(3,function() self.turns_live=true end)
    local ticks=0
    self.sync_tick=function()
        ticks=ticks+1
        self:minuteTick(ticks)
        if not self.closed then UIManager:scheduleIn(60,self.sync_tick) end
    end
    UIManager:scheduleIn(4,self.sync_tick)
    -- Optional personal compatibility hook (excluded from standalone public builds).
    pcall(function() require("personal_compat").onReaderReady() end)
    pcall(self.dailyNotices,self)
    -- This book's rendering settings, for the reading engine's one-time measurement on Home (engine_bench.lua).
    if not self.ui.document.is_engine then pcall(function() require('engine_config').remember(self.ui) end) end
    local owner = self
    -- Long-press on a prepared word shows its word card; any other word still
    -- goes to the dictionary as before.
    local dictionary=self.ui.dictionary
    if dictionary and dictionary.onLookupWord then
        local lookup=dictionary.onLookupWord
        dictionary.onLookupWord=function(dict,word,is_sane,boxes,highlight,...)
            local selected=highlight and highlight.selected_text
            if selected and not owner.closed then
                local rest={...}
                local ok,shown=pcall(owner.learnSelection,owner,{text=word,pos0=selected.pos0,pos1=selected.pos1,
                    sboxes=boxes},true,function() lookup(dict,word,is_sane,boxes,nil,unpack(rest)) end)
                if ok and shown then
                    if highlight.clear then highlight:clear() end
                    return true
                end
            end
            return lookup(dict,word,is_sane,boxes,highlight,...)
        end
    end
    self.ui.view:registerViewModule(self.name, {paintTo = function(_, bb, x, y) owner:paint(bb, x, y) end})
    -- Our reading engine (engine_switch.lua, per book): the words are real text, chosen per chapter.
    if self.ui.document.is_engine then
        local view=self.ui.document._document
        view:setSubst(require('engine_words').hook(self))
        self.engine_hooked=true
        pcall(self.engineRefresh,self)
    end
    -- A tap on a translated word opens it, wherever it sits: before page turns,
    -- the top/bottom menus, the footer, corner gestures and links (a word near
    -- the edge used to turn the page or open a menu). Elsewhere the tap passes on.
    self.ui:registerTouchZones({{id = "languageexposure_tap", ges = "tap",
        screen_zone = {ratio_x = 0, ratio_y = 0, ratio_w = 1, ratio_h = 1},
        overrides = Exposure.TAP_OVERRIDES,
        handler = function(ges)
            local hit=owner:hitAt(ges.pos.x, ges.pos.y)
            if not hit then return false end
            if hit.recall then
                -- Not a tap on a translation: the target language was never shown.
                pcall(Recall.card,owner,hit) return true
            end
            owner.page_taps=owner.page_taps or {}
            owner.page_taps[hit.language..":"..Core.sense(hit.entry,hit.language)]=true
            owner:wordCard(hit.entry,hit.language,hit.available,hit.box) return true
        end}})
end

-- Every minute while the book is open (ticks counts from 1, the first 4 s in):
-- sync only when one is due (hourly, see companion_client.lua). The reading
-- record is written every five minutes (and on sleep and close): each write is
-- the whole file, fsynced. The sleep-screen words are chosen once here and
-- again as the sleep screen is set up (sleep_screen.lua), never on a timer:
-- sorting every card each minute only kept them fresh for a screen that
-- wasn't showing.
function Exposure:minuteTick(ticks)
    if ticks==1 then pcall(self.updateSleepWord,self) end
    if self.knowledge and ticks%5==0 then self.knowledge:flush() end
    if self.client and self.client:autoDue() then self:checkpoint(false) end
end

Exposure.TAP_OVERRIDES={"tap_forward","tap_backward","readermenu_tap","readermenu_ext_tap","readerconfigmenu_tap",
    "readerconfigmenu_ext_tap","readerfooter_tap","tap_top_left_corner","tap_top_right_corner","tap_left_bottom_corner",
    "tap_right_bottom_corner","tap_link","readerhighlight_tap"}
-- The translated word (or recall word, or sentence) under a tap: the one it is
-- on, else the nearest within a few pixels (a finger lands a little off).
function Exposure:hitAt(x,y)
    local slop=8
    local ok,Device=pcall(require,'device')
    if ok and Device.screen and Device.screen.scaleBySize then slop=Device.screen:scaleBySize(8) end
    local best,distance=nil,math.huge
    for _,hit in ipairs(self.hits or {}) do
        -- (Plain the language: long-press opens it, a tap turns the page.)
        if not hit.plain then
            local d
            if hit.rects then d=Sentences.contains(hit.rects,x,y) and 0 or nil
            elseif hit.box then d=Core.distance(hit.box,x,y) end
            if d and d<distance and d<=slop then best,distance=hit,d end
            if d==0 then break end
        end
    end
    return best
end

function Exposure:loadPack()
    self.pack,self.pack_error,self.fault=nil,nil,nil
    self.packs={};self:clearPage()
    if not self.book_md5 then self.pack_error="Could not identify this book.";return end
    for _,code in ipairs(Core.activeLanguages(self.options)) do
        local paths={DataStorage:getSettingsDir().."/languageexposure/packs/"..self.book_md5.."-"..code..".json",
            self.path.."/packs/"..self.book_md5.."-"..code..".json",self.path.."/packs/"..self.book_md5..".json"}
        for _,path in ipairs(paths) do
            local f=io.open(path,"rb")
            if f then
                local size=f:seek("end");f:seek("set",0)
                local raw=size and size<=32*1024*1024 and f:read("*a");f:close()
                local ok,value=pcall(JSON.decode,raw or "")
                local pack=ok and Core.validate(value,self.book_md5)
                -- A downloaded pack that cannot be read is removed (and its version
                -- forgotten), so the next sync fetches it again instead of keeping it.
                if not pack and path==paths[1] then
                    os.remove(path)
                    os.remove(DataStorage:getSettingsDir().."/languageexposure/packs/"..self.book_md5.."-versions.json")
                end
                local present=false
                if pack then for _,entry in ipairs(value.entries) do if entry[code] then present=true;break end end end
                if present then self.packs[code]=pack;self.pack=self.pack or pack;break end
            end
        end
    end
    self.phrase_packs={}
    do
        for _,code in ipairs(Core.activeLanguages(self.options)) do
            local path=DataStorage:getSettingsDir().."/languageexposure/packs/"..self.book_md5.."-"..code.."-phrases.json"
            -- Loaded whatever the level: the autopilot may turn phrases on while offline.
            local f=io.open(path,"rb")
            if f then
                local raw=f:read("*a");f:close()
                local ok,value=pcall(JSON.decode,raw or "")
                local pack=ok and Core.validate(value,self.book_md5)
                if pack then self.phrase_packs[code]=pack end
            end
        end
    end
    pcall(Sentences.load,self,DataStorage,JSON)
    pcall(self.alignCards,self)
    if not self.pack then self.pack_error="No prepared words for these languages yet. Tap Sync to prepare nearby passages." end
    if self.engine_hooked then pcall(self.engineRefresh,self) end
end
-- A word you are learning from another book, translated here with only an
-- article different ("bord" / "le bord"), takes the card's translation: the
-- page then counts it as that card (reading review, due-first) instead of a
-- stranger. Articles only: "grande" must never replace "grands" in the text.
-- Cards only: a new card is always made from its own book's entry, which the
-- relay checks it against (offline_study O:card keeps a card's book and entry).
function Exposure:alignCards()
    local index={}
    local function add(code,word,text)
        if type(code)~='string' or type(word)~='string' or type(text)~='string' then return end
        local k=Study.articleKey(text,code);if k=='' then return end
        index[code..'|'..word:lower()..'|'..k]=text
    end
    for key,card in pairs(self.review_cards or {}) do
        if type(card)=='table' and not Study.isReverse(key) and not card.phrase and card.entry_id~='dictionary' then
            add(card.language,card.word,card.text)
        end
    end
    if not next(index) then return 0 end
    local n=0
    for code,pack in pairs(self.packs or {}) do
        for _,entry in ipairs(pack.entries or {}) do
            local t=entry[code]
            if t and type(t.text)=='string' and not entry.phrase and entry.kind~='sentence' and type(entry.word)=='string' then
                local text=index[code..'|'..entry.word:lower()..'|'..Study.articleKey(t.text,code)]
                if text and text~=t.text then t.text=text;n=n+1 end
            end
        end
    end
    return n
end
function Exposure:activePacks()
    -- Keep compatibility with older test/extension callers supplying one pack.
    if self.packs then return self.packs end
    local active=Core.activeLanguages(self.options)
    return active[1] and {[active[1]]=self.pack} or {}
end

-- Only plain data reaches the settings file (see Core.plain: one stray JSON
-- null once made it unreadable, losing known words and settings).
-- "I know this": ONE write path (plan 2 §2.5). The mark goes to the record (k:markKnown: the reducer and a journal row at the action,
-- plan 1 K6), then the reader's lists are rebuilt from the record. Callers: the word card, the study card and the autopilot's
-- take-back (why = 'user' or 'tapped'). Nothing else assigns familiar[lang][sense] (a source scan in test_familiar_marks.lua).
function Exposure:setFamiliar(lang,sense,on,why)
    local k=self.knowledge
    if not k or type(lang)~='string' or type(sense)~='string' then return false end
    local ok=pcall(k.markKnown,k,lang,sense,on and true or false,os.time(),why)
    self:refreshFamiliar()
    pcall(k.flush,k)
    return ok
end
-- self.familiar := the record's marks (the same tables, filled again), and the settings copy that study_stats.fromDisk reads.
function Exposure:refreshFamiliar()
    local k=self.knowledge
    local marks=k and k.state and type(k.state.familiar)=='table' and k.state.familiar or {}
    self.familiar=type(self.familiar)=='table' and self.familiar or {}
    local seen={}
    for _,code in ipairs(Core.languages) do seen[code]=true end
    for code in pairs(marks) do seen[code]=true end
    for code in pairs(seen) do
        local set=type(self.familiar[code])=='table' and self.familiar[code] or {}
        self.familiar[code]=set
        for sense in pairs(set) do set[sense]=nil end
        for sense,at in pairs(type(marks[code])=='table' and marks[code] or {}) do if at then set[sense]=true end end
    end
    self.settings:saveSetting("familiar",self.familiar)
end
-- At start: the lists the settings held before this build are adopted into the record ONCE (no rows: plan 1's M7 migrated the live
-- marks, and the first base compares them), then the lists are always the record's.
function Exposure:startFamiliar()
    local k=self.knowledge
    if not k then return end
    k:adoptMarks(self.familiar,os.time())
    self:refreshFamiliar()
end
function Exposure:saveLists()
    Core.scrub(self.options)
    self.familiar=Core.plain(self.familiar) or {}
    self.settings:saveSetting("familiar", self.familiar)
    if self.review_cards then
        self.review_cards=Core.plain(self.review_cards) or {}
        self.settings:saveSetting("review_cards",self.review_cards)
    end
end
function Exposure:save()
    self:saveLists()
    self.ui.doc_settings:saveSetting("languageexposure", self.options)
    local ok = pcall(function() self.settings:flush() end)
    if not ok then self:message("Could not save familiar words. Check free storage.") end
    -- (While a page is being recorded the page is already being replaced.)
    if self.recording then return end
    if self.engine_hooked then pcall(self.engineRefresh,self);return end
    self:clearPage()
    UIManager:setDirty(self.ui.dialog, "ui")
end

-- Save settings and cards without redrawing the page (safe while recording one).
function Exposure:persist()
    self:saveLists()
    self.ui.doc_settings:saveSetting("languageexposure", self.options)
    pcall(function() self.settings:flush() end)
end
-- A card for review: the same card "+ Save for review" makes.
function Exposure:saveCard(entry,language)
    local translation=entry[language]
    local review_id=language..":"..Core.sense(entry,language)
    self.review_cards=self.review_cards or {}
    if not self.review_cards[review_id] then
        local card={language=language,word=entry.word,gloss=entry.gloss,
            text=translation.text,reading=Core.reading(entry,language),note=translation.note,due=0,step=0,entry_id=entry.id,md5=self.book_md5}
        -- A dictionary word isn't in the book's vocabulary: the card carries it
        -- (the relay schedules it from the card itself).
        if entry.dictionary then
            card.source='dictionary';card.entry_id='dictionary'
            card.gender=translation.gender;card.sentence=entry.sentence
            if self.knowledge then
                pcall(self.knowledge.lookup,self.knowledge,entry.word,language,self.book_md5,nil,
                    {target=translation.text,lemma=entry.lemma,gloss=entry.gloss,pos=entry.pos})
            end
        end
        self.review_cards[review_id]=card
    end
    return review_id
end
-- Keys on this page with a studied card (or marked known).
function Exposure:studiedSet(hits)
    local set={}
    for _,hit in ipairs(hits or {}) do
        -- (Words marked known are rechecked, not studied: their untapped rechecks
        -- would pull the studied tap rate, and so density, the wrong way.)
        if not hit.entry.phrase and hit.entry.kind~='sentence'
            and not (self.familiar[hit.language] or {})[Core.sense(hit.entry,hit.language)]
            and Study.ready(hit.entry,hit.language,self.familiar,self.review_cards or {}) then
            set[hit.language..":"..Core.sense(hit.entry,hit.language)]=true
        end
    end
    return set
end
-- The page that was on screen taught something: count what was shown and
-- tapped, once per page. The same page again (after sleep, or a redraw after
-- a setting changed) only adds the taps made since.
function Exposure:recordPage()
    -- Never twice at once: a reading review saves (offline_study mirror → save →
    -- clearPage → recordPage), which counted every tap on the page a second time.
    if self.recording then return end
    self.recording=true
    local ok,err=pcall(self.recordPageNow,self)
    self.recording=nil
    if not ok then self.autopilot_error=tostring(err) end
end
function Exposure:recordPageNow()
    if not self.knowledge or not self.page_key then return end
    local now=os.time()
    local seconds=now-(self.page_shown_at or now)
    local taps=self.page_taps or {}
    -- Words left in English to recall were not read in the language: not part of the reading record.
    -- English help over a the language word (source_book.lua) is not reading the language: counted as help instead.
    local hits,helped,offered={},{},{}
    for _,hit in ipairs(self.hits or {}) do
        if hit.help then helped[#helped+1]=hit.language..":"..Core.sense(hit.entry,hit.language)
        elseif hit.recall then offered[#offered+1]=hit.language..":"..Core.sense(hit.entry,hit.language)
        else hits[#hits+1]=hit end
    end
    local engine=self.ui and self.ui.document and self.ui.document.is_engine and true or false
    local again=self.counted_key==self.page_key
    -- Not read yet (under 3 s, no taps): a later record of this page counts it.
    if not again and seconds<3 and not next(taps) then return end
    self.counted_key=self.page_key
    -- Words only: phrases and sentences have their own record (Auto.recordLevel);
    -- as "words" they inflated words seen and the new-word tap rate.
    local shown,phrase={},{}
    for _,hit in ipairs(hits) do
        if hit.entry.phrase or hit.entry.kind=='sentence' then phrase[hit.language..":"..Core.sense(hit.entry,hit.language)]=true end
    end
    if again then
        for key in pairs(taps) do if not phrase[key] then shown[#shown+1]=key end end
    else
        local tapped=0;for _ in pairs(taps) do tapped=tapped+1 end
        pcall(self.knowledge.pageTime,self.knowledge,seconds,self.display_stats and self.display_stats.visited or 0,#hits,now,tapped)
        for _,hit in ipairs(hits) do
            local key=hit.language..":"..Core.sense(hit.entry,hit.language)
            if not phrase[key] then shown[#shown+1]=key end
        end
    end
    if #shown>0 then
        local lemmas={}
        for _,hit in ipairs(hits) do
            if hit.entry and hit.entry.lemma then lemmas[hit.language..":"..Core.sense(hit.entry,hit.language)]=hit.entry.lemma end
        end
        pcall(self.knowledge.page,self.knowledge,shown,taps,self.book_md5,seconds,now,self:studiedSet(hits),lemmas,engine)
    end
    if not again and (seconds>=3 or next(taps)) then
        for _,key in ipairs(helped) do pcall(self.knowledge.helped,self.knowledge,key,self.book_md5,now) end
        -- A recall word on a page that was read: offered (the experiment's dose, knowledge.lua K:dose).
        for _,key in ipairs(offered) do pcall(self.knowledge.offered,self.knowledge,key,now,engine) end
    end
    local ok,err=pcall(self.afterPage,self,hits,taps,seconds,now,again)
    if not ok then self.autopilot_error=tostring(err) end
end
-- What a finished page teaches the autopilot.
function Exposure:afterPage(hits,taps,seconds,now,again)
    local k=self.knowledge
    local changed=false
    for _,hit in ipairs(hits) do
        local lang,entry=hit.language,hit.entry
        local sense=Core.sense(entry,lang)
        local key=lang..":"..sense
        local tapped=taps[key]==true
        if not again or tapped then
            if entry.kind=='sentence' then Auto.recordLevel(k,lang,'sentence',tapped,now)
            elseif entry.phrase then Auto.recordLevel(k,lang,'phrase',tapped,now) end
        end
        if tapped and self.familiar[lang] and self.familiar[lang][sense] and Auto.familiarTapped(k,key,now) then
            self:setFamiliar(lang,sense,false,'tapped');changed=true
        end
    end
    if not again and seconds>=3 then
        local langs={};for _,code in ipairs(Core.activeLanguages(self.options)) do langs[#langs+1]=code end
        Auto.advance(k,langs,self.options,now)
    end
    -- Reading no longer makes up review grades (plan 4): the page already journals `page` (exposed / looked up), and an
    -- answer is only ever something the reader answered.
    if changed then self:persist() end
end
-- Phrases for one language, or for any active language when code is nil.
function Exposure:phrasesOn(code)
    if not code then
        for _,c in ipairs(Core.activeLanguages(self.options)) do if self:phrasesOn(c) then return true end end
        return false
    end
    if self.knowledge then
        local ok,phrases=pcall(Auto.levels,self.knowledge,code,self.options,nil,self:knownBesides(code))
        return ok and phrases==true
    end
    return Core.phrasesOn(self.options,nil)
end
-- Words known from cards and "I know this" (autopilot A.knownBesides), counted
-- at most every ten minutes: phrasesOn runs on every page.
function Exposure:knownBesides(code)
    local now=os.time()
    local c=self.known_besides
    if not c or now-c.at>600 or now<c.at then c={at=now};self.known_besides=c end
    if c[code]==nil then
        local ok,n=pcall(Auto.knownBesides,self.knowledge,code,self.review_cards,self.familiar,now)
        c[code]=ok and n or 0
    end
    return c[code]
end
-- Fonts for laying out a sentence: the book's face at a given scale.
function Exposure:sentenceDeps()
    local doc=self.ui.document
    return {TextWidget=TextWidget,black=Blitbuffer.COLOR_BLACK,face=function(scale)
        return require('reading_type').face(doc,Font,require('device').screen,require('libs/libkoreader-cre'),scale)
    end}
end
-- A phrase starting at this word: same lookup as a word (first word and its
-- context), then the following words must spell the rest of the phrase (using
-- Core.words so punctuation and contractions match, as on the relay). Skips
-- excluded phrases, stays on the current page, and collects every eligible
-- language matching the same span into `available` for mixed-language balance.
function Exposure:matchPhrase(doc,word,before,after,pointer,ending,active)
    local excluded=self.options and self.options.excluded
    local first_entry,first_code,first_last,available
    for _,code in ipairs(active) do
        local pack=self.phrase_packs and self.phrase_packs[code]
        local entry=pack and Core.lookup(pack,word,before,after)
        if entry and entry[code] and type(entry.phrase)=="string"
            and not ((excluded and excluded[code] or {})[Core.sense(entry,code)]) then
            local parts=Core.words(entry.phrase)
            local n,last,ok=1,ending,#parts>=2 and parts[1]==word:lower()
            local steps=0
            while ok and n<#parts do
                steps=steps+1
                if steps>#parts*3+10 then ok=false;break end
                local start=doc:getNextVisibleWordStart(last)
                local stop=start and doc:getNextVisibleWordEnd(start)
                local text=stop and doc:getTextFromXPointers(start,stop)
                if not text then ok=false;break end
                local toks=Core.words(text)
                if #toks==0 then ok=false;break end
                for _,t in ipairs(toks) do
                    n=n+1
                    if parts[n]~=t then ok=false;break end
                end
                last=stop
            end
            if ok and n==#parts and (not doc.isXPointerInCurrentPage or doc:isXPointerInCurrentPage(last)) then
                if not first_entry then
                    first_entry,first_code,first_last=entry,code,last
                    available={[code]=entry}
                elseif last==first_last then
                    available[code]=entry
                end
            end
        end
    end
    return first_entry,first_code,first_last,available
end
-- An override was pinned or released in the menu: phrase and sentence packs
-- follow the levels, and the page is rebuilt (the menu redraws it).
function Exposure:onOverridesChanged(key,value)
    if self.book_md5 and self.path then pcall(self.loadPack,self) end
    self:clearPage()
end
-- "No translations" (0 words a page), as an override or an older setting.
function Exposure:densityOff()
    local pinned=(self.options.overrides or {}).density
    if pinned~=nil then return pinned<=0 end
    return (self.options.density or 6)<=0
end
-- Reviews due now, per language (forward cards only).
function Exposure:dueByLanguage(now)
    local out={}
    for key,card in pairs(self.review_cards or {}) do
        if not Study.isReverse(key) and card.language and Study.isDue(card,self.options,self.familiar,now) then
            out[card.language]=(out[card.language] or 0)+1
        end
    end
    return out
end
function Exposure:reachedWords(code,now)
    local ok,set=pcall(function() return self:unitsStore():reached(code,now) end)
    return ok and set or nil
end
-- Whether the course has reached this pack entry's word in `code` (the current and earlier units' words); true with no course downloaded.
function Exposure:courseWord(plan,code,entry)
    local set=plan.reached and plan.reached[code]
    if not set then return true end   -- no course on this device: no filter
    local U=require("unit_steps")
    local text=entry[code] and entry[code].text
    return type(text)=="string" and set[U.norm(text)]==true
end
-- What this page may show: words per page per language, how many may be
-- new, and the language balance. Without a learner model (it failed to
-- load), the older fixed settings apply.
function Exposure:pagePlan(active,now)
    now=now or os.time()
    local plan={density={},slots={},weights={},limit=0}
    if self:densityOff() then return plan end
    if not self.knowledge then
        local base=self.options.density or 0
        plan.limit=base;plan.legacy=true
        for _,code in ipairs(active) do plan.density[code]=base;plan.slots[code]=self.options.studied_only and 0 or base end
        plan.weights=self.options.weights or {}
        return plan
    end
    local k=self.knowledge
    local due=self:dueByLanguage(now)
    for _,code in ipairs(active) do
        plan.density[code]=Auto.density(k,code,self.options,now)
        -- (Each language's own reviews: a language backlog doesn't hold back the language.)
        -- (The words the course has reached for this language: a new word is woven in only from these, plan 5 section 8.)
        local reached=self:reachedWords(code,now)
        -- (nil = no course on this device: no filter, weaving goes on; an empty set from a real course = nothing reached = pool 0.)
        local pool=nil
        if reached then pool=0;for _ in pairs(reached) do pool=pool+1 end end
        plan.reached=plan.reached or {};plan.reached[code]=reached
        plan.slots[code]=Auto.newSlots(k,code,due[code] or 0,self.options,now,pool)
        plan.limit=math.max(plan.limit,plan.density[code])
    end
    plan.weights=#active>1 and Auto.weights(k,active,due,self.options,now) or {}
    return plan
end
-- Words per page (the most any active language gets).
function Exposure:effectiveDensity()
    local ok,plan=pcall(self.pagePlan,self,Core.activeLanguages(self.options))
    return ok and plan.limit or (self.options.density or 0)
end
function Exposure:languageDensity(code)
    if not self.knowledge then return self.options.density or 0 end
    local ok,value=pcall(Auto.density,self.knowledge,code,self.options)
    return ok and value or nil
end
function Exposure:clearPage()
    self:recordPage()
    self.page_taps,self.page_shown_at=nil,nil
    for _, item in ipairs(self.overlays or {}) do if item.widget then item.widget:free() end end   -- (recall items have none)
    Sentences.free(self)
    self.overlays, self.hits, self.page_key, self.plain = {}, {}, nil, {}
    self.display_stats = nil
end

function Exposure:onPageUpdate()
    -- The last real page turn (not opening the book, not a jump made by a sync): the newest one,
    -- on any device, is where every device continues.
    if self.turns_live and not (self.jump_quiet_until and os.clock()<self.jump_quiet_until) then
        self.options.read_at=os.time()
    end
    self:clearPage();if self.chapter_study then self.chapter_study:queue(true) end
    pcall(self.checkOfflineReach,self)
end
-- Reading position as a share of the book (0–1).
function Exposure:position()
    local footer=self.ui.view and self.ui.view.footer
    if footer and type(footer.percent_finished)=='number' and footer.percent_finished==footer.percent_finished then return math.max(0,math.min(1,footer.percent_finished)) end
    local doc=self.ui.document
    local pages=doc and doc:getPageCount() or 0
    return pages>0 and math.max(0,math.min(1,(doc:getCurrentPage()-1)/pages)) or 0
end
-- How far translations reach from here, across the active languages (nil before any pack).
function Exposure:offlineReach()
    if #Core.activeLanguages(self.options)==0 or self:densityOff() then return nil end
    return OfflineBook.reach(self:activePacks(),Core.activeLanguages(self.options),self:position())
end
-- Close to the end of what is prepared: say so once, briefly.
function Exposure:checkOfflineReach()
    local text=OfflineBook.warning(self.options,self:offlineReach(),self:position(),self.options.offline_state)
    if text then
        self:persist()
        UIManager:show(InfoMessage:new{text=text,timeout=6})
    end
end
function Exposure:onPosUpdate() self:onPageUpdate() end
function Exposure:onDocumentRerendered() self:clearPage() end
function Exposure:onDocumentPartiallyRerendered() self:clearPage() end
function Exposure:onSetDimensions() self:clearPage() end
-- Sleep ends the page's reading time: count it now, and start a fresh clock
-- on waking (only taps after that are added for the same page).
-- Syncing: on waking, and once 15 minutes into a sleep (the Kindle wakes
-- briefly for it, screen unchanged), so a reading session reaches the relay
-- without a sync at every short nap. Without scheduled wake-ups (another
-- device), it syncs as it goes to sleep instead.
Exposure.SLEEP_SYNC=15*60
function Exposure:onSuspend()
    -- When the sleep began: a long one installs a downloaded update on waking (update_install.lua).
    pcall(function() require('update_install').onSuspend() end)
    self:recordPage()
    self.page_taps,self.page_shown_at=nil,nil
    if self.knowledge then self.knowledge:flush() end
    local Device=require('device')
    local mgr=Device.wakeup_mgr
    if mgr and mgr.addTask and self.client then
        self:cancelSleepSync()
        -- Wi-Fi switched off: that wake-up could only find it off (it never
        -- turns it on), so the Kindle sleeps through; waking syncs as always.
        if self.client.isWifiOff and self.client:isWifiOff() then return end
        self.sleep_sync=function() self:sleepSync() end
        local ok=pcall(mgr.addTask,mgr,Exposure.SLEEP_SYNC,self.sleep_sync)
        if ok then return end
        self.sleep_sync=nil
    end
    self:checkpoint(false)
end
-- The scheduled wake-up: sync if the Wi-Fi is up (it never turns it on).
function Exposure:sleepSync()
    self.sleep_sync=nil
    if self.closed or not self.client then return end
    self.client:dueNow()
    self:checkpoint(false)
end
function Exposure:cancelSleepSync()
    if not self.sleep_sync then return end
    local mgr=require('device').wakeup_mgr
    if mgr and mgr.removeTasks then pcall(mgr.removeTasks,mgr,nil,self.sleep_sync) end
    self.sleep_sync=nil
end
function Exposure:onResume()
    if self.page_key then self.page_shown_at=os.time() end
    self:cancelSleepSync()
    -- After 30 minutes or more asleep, a downloaded update installs now (a
    -- quick restart behind a full-screen card; update_install.lua); the sync
    -- runs after it.
    local ok,restarting=pcall(function() return require('update_install').onResume() end)
    if ok and restarting then return end
    if self.client then self.client:dueNow() end
    self:checkpoint(false)
    -- Reviews saved offline go out now (book_review.lua; nothing to do when none wait or Wi-Fi is off).
    pcall(function() UIManager:scheduleIn(5,function() pcall(function() require('book_review').flush() end) end) end)
end
-- The last page: our end-of-book page, once per Kindle copy (book_review.lua,
-- review_view.lua, book_stats.lua). It replaces ZenOS's "Finished" page: the
-- update-34 setup points end_document_action away from it (2-aac).
function Exposure:onEndOfBook()
    if not self.book_md5 then return end
    local ok,should=pcall(function() return require('book_review').shouldShowEnd(self.book_md5) end)
    if not ok or not should then return end
    local tries=0
    local function open()
        if self.closed then return end
        -- (Before ZenOS took the action away, its page could still be opening: wait for it, then cover it.)
        tries=tries+1
        local top=UIManager:getTopmostVisibleWidget()
        if G_reader_settings and G_reader_settings:readSetting('end_document_action')=='zen_end_book'
            and not (top and top.name=='zen_end_book') and tries<15 then return UIManager:scheduleIn(0.3,open) end
        local shown,err=pcall(self.showEnd,self)
        if not shown then
            require('logger').warn('End-of-book page failed',err)
            pcall(self.showReview,self,true)
        end
    end
    UIManager:scheduleIn(0.5,open)
end
-- This book as the review store knows it (Hardcover's copy when linked).
function Exposure:reviewBook()
    local R=require('book_review')
    local props=self.ui.doc_props or {}
    local known=R.find(R.load(),self.book_md5)
    local author=R.author(props.authors)
    return {md5=self.book_md5,title=(known and known.title) or props.display_title or props.title,
        author=(known and known.author) or author,book_id=known and known.book_id,
        rating=known and known.rating,scores=known and known.scores,has_text=known and known.has_text,
        finished_at=(known and known.finished_at) or os.date('%Y-%m-%d')}
end
-- Rated on the last page: the book is finished (KOReader's status now,
-- Hardcover through the reading sync).
function Exposure:finishedRated()
    pcall(function()
        local summary=self.ui.doc_settings:readSetting('summary') or {}
        if summary.status~='complete' and self.ui.status then
            self.ui.status:markBook(true)
            self:checkpoint(false)
        end
    end)
end
-- Leave the book for Home or the library tab, the way ZenOS does.
function Exposure:leaveBook(where)
    local ui=self.ui
    -- Our own Home and Library (shell.lua), when they run instead of ZenOS's.
    local Shell=package.loaded['shell']
    if type(Shell)=='table' and Shell.active then
        if self.closed then return end
        return Shell.leaveBook(ui,where=='home' and 'home' or 'library')
    end
    local plugin=rawget(_G,'__ZEN_UI_PLUGIN')
    local ok=pcall(function()
        local nav=require('common/library_navigation')
        local tab='books'
        local shown=plugin and type(plugin.config)=='table' and type(plugin.config.navbar)=='table'
            and plugin.config.navbar.show_tabs
        if type(shown)=='table' and shown.kindle==true then
            local okk,K=pcall(require,'modules/filebrowser/patches/kindle_virtual_library')
            if okk and K.isAvailable() then tab='kindle' end
        end
        nav.showFromReader(ui,plugin,where=='home' and {open_home=true} or {target_tab=tab})
    end)
    -- (Once the book is closing, never close it twice.)
    if ok or self.closed then return end
    local file=ui.document and ui.document.file
    ui:onClose()
    ui:showFileManager(file)
end
function Exposure:showEnd()
    local R=require('book_review')
    local book=self:reviewBook()
    R.markPrompted(self.book_md5)
    pcall(R.recordFinish,book)
    local stats=require('book_stats').forReader(self.ui,self.book_md5)
    local cover
    pcall(function() cover=self.ui.document:getCoverPageImage() end)
    return require('review_view').ending{book=book,stats=stats,cover=cover,free_cover=cover~=nil,
        saved=function() self:finishedRated() end,
        library=function() self:leaveBook('library') end,
        home=function() self:leaveBook('home') end}
end
function Exposure:showReview(ending)
    local R=require('book_review')
    local book=self:reviewBook()
    if ending then R.markPrompted(self.book_md5);pcall(R.recordFinish,book) end
    return require('review_view').sheet{book=book,ending=ending,saved=function()
        if ending then self:finishedRated() end
    end}
end
function Exposure:onCloseDocument()
    self:recordPage();self.page_key=nil
    if self.knowledge then self.knowledge:flush() end
    if self.chapter_study then self.chapter_study:cancel() end
    if self.client then
        local ok,snapshot=pcall(self.snapshot,self)
        if ok then self.client:finish(snapshot) else self.client:cancel() end
    end
    self.closed=true
    pcall(self.cancelSleepSync,self)
    if self.sync_tick then UIManager:unschedule(self.sync_tick) end
    self:clearPage()
    for _,item in pairs(self.native_words or {}) do item.mask:free() end
    self.native_words,self.native_order=nil,nil
    pcall(function() require('translation_dict').close() end)
    if self.ui.view then self.ui.view.view_modules[self.name] = nil end
end

local Place=require('word_place')
-- Render a small, isolated text run with the same engine that draws the book.
-- UI TextWidget uses different hinting/metrics, even with the same font file.
-- Never load defaults or alter the original document, its DOM or its position.
-- style: "b", "i", "bi" or nil. scale (optional, e.g. 0.92): a smaller size on
-- the same baseline (a span inside a book-size line; word_place.lua).
function Exposure:nativeWord(text, box, language, style, scale)
    local doc=self.ui.document;local source=doc._document
    if scale==1 then scale=nil end
    local name,size=doc:getFontFace(),doc:getFontSize()
    local hint=source:getIntProperty('font.hinting.mode')
    local kern=source:getIntProperty('font.kerning.mode')
    local weight=source:getIntProperty('font.face.base.weight')
    local fallbacks=source:getStringProperty('crengine.font.fallback.faces')
    local adjusted=source:getIntProperty('crengine.font.fallback.sizes.adjusted')
    local key=table.concat({name,size,box.h,hint,kern,weight,doc:getGammaLevel(),fallbacks,adjusted,language,text,style or '',scale or 1},'|')
    self.native_words=self.native_words or {};self.native_order=self.native_order or {}
    local record=self.native_words[key]
    if not record then
        local cre=require('libs/libkoreader-cre')
        local pad=math.ceil(size/2)+4
        local width,height=2048,math.max(256,box.h+4*pad)
        local file=DataStorage:getDataDir()..'/cache/languageexposure-word.html'
        local scratch,page,mask
        local ok,result=pcall(function()
            local escaped=text:gsub('&','&amp;'):gsub('<','&lt;'):gsub('>','&gt;')
            -- The covered word's bold/italic (word_style.lua).
            if style and style:find('i',1,true) then escaped='<i>'..escaped..'</i>' end
            if style and style:find('b',1,true) then escaped='<b>'..escaped..'</b>' end
            if scale then escaped='<span>'..escaped..'</span>' end
            local f=assert(io.open(file,'wb'))
            local wrote=f:write('<html lang="'..language..'"><head><meta charset="utf-8"/></head><body><p>'..escaped..'</p></body></html>')
            f:close();assert(wrote)
            scratch=cre.newDocView(width,height,0)
            scratch:setHeaderInfo(0);scratch:setVisiblePageCount(1,false)
            scratch:setPageMargins(pad,pad,pad,pad)
            scratch:setFontFace(name);scratch:setFontSize(size)
            scratch:setDefaultInterlineSpace(100)
            scratch:setIntProperty('font.hinting.mode',hint)
            scratch:setIntProperty('font.kerning.mode',kern)
            scratch:setIntProperty('font.face.base.weight',weight)
            scratch:setStringProperty('crengine.font.fallback.faces',fallbacks)
            scratch:setIntProperty('crengine.font.fallback.sizes.adjusted',adjusted)
            -- Scroll mode ignores vertical page margins; an explicit block
            -- margin gives accents/overhangs real pixels above the line box.
            -- There is no default stylesheet here, so <b> and <i> need their
            -- own rules. A smaller size is a span: the book-size line keeps
            -- its baseline.
            scratch:setStyleSheet(nil,'html, body, p { margin: 0; padding: 0; text-indent: 0; text-align: left; hyphens: none; line-height: '..box.h..'px; } p { margin-top: '..pad..'px; }'
                ..' b { font-weight: bold; } i { font-style: italic; }'
                ..(scale and ' span { font-size: '..math.floor(scale*100+0.5)..'%; }' or ''))
            assert(scratch:loadDocument(file))
            scratch:renderDocument()
            page=Blitbuffer.new(width,height,Blitbuffer.TYPE_BB8)
            scratch:drawCurrentPage(page,false,false,false,false)
            local start=scratch:getPageXPointer(1)
            local chars=select(2,text:gsub('[^\128-\191]',''))
            local ending=start:gsub('%.%d+$','.'..chars)
            assert(scratch:getTextFromXPointers(start,ending)==text)
            local rects=scratch:getWordBoxesFromPositions(start,ending,true)
            if not rects or #rects~=1 then return end
            local r=rects[1];local w,h=r.x1-r.x0,r.y1-r.y0
            if w<=0 or h<=0 or r.x0<pad or r.y0<pad or r.x1+pad>width or r.y1+pad>height then return end
            mask=Blitbuffer.new(w+2*pad,h+2*pad,Blitbuffer.TYPE_BB8)
            mask:blitFrom(page,0,0,r.x0-pad,r.y0-pad,w+2*pad,h+2*pad)
            mask:invertRect(0,0,mask:getWidth(),mask:getHeight())
            local bounds={}
            for y=0,mask:getHeight()-1 do for x=0,mask:getWidth()-1 do
                if mask:getPixel(x,y):getColor8().a>0 then
                    bounds.left=math.min(bounds.left or x,x);bounds.right=math.max(bounds.right or x,x)
                    bounds.top=math.min(bounds.top or y,y);bounds.bottom=math.max(bounds.bottom or y,y)
                end
            end end
            if not bounds.top then return end
            for k,v in pairs(bounds) do bounds[k]=v-pad end
            return {mask=mask,w=w,h=h,pad=pad,ink=bounds,top=r.y0}
        end)
        if page then page:free() end
        if scratch then scratch:close() end
        os.remove(file)
        if (not ok or not result) and mask then mask:free() end
        if not ok then error(result) end
        if not result then return end
        record=result
        if #self.native_order>=32 then
            local oldest=table.remove(self.native_order,1)
            self.native_words[oldest].mask:free();self.native_words[oldest]=nil
        end
        self.native_words[key]=record;self.native_order[#self.native_order+1]=key
    end
    return record
end

-- The bold/italic of the English word under `box` ("b", "i", "bi" or nil),
-- read from the page as drawn (self.page_bb, set while a page is built) and
-- compared with `regular`, the plain rendering of the translation.
function Exposure:wordStyle(box,regular)
    local page=self.page_bb
    if not page then return nil end
    local bb,ox,oy=page.bb,page.x+box.x,page.y+box.y
    if ox<0 or oy<0 or ox+box.w>bb:getWidth() or oy+box.h>bb:getHeight() then return nil end
    local Style=require('word_style')
    local function original(x,y) return bb:getPixel(ox+x,oy+y):getColor8().a<128 end
    local stem
    if regular and regular.mask then
        local m,pad=regular.mask,regular.pad
        stem=Style.stroke(function(x,y) return m:getPixel(x+pad,y+pad):getColor8().a>=128 end,regular.w,regular.h)
    end
    return Style.code(Style.detect(original,box.w,box.h,stem))
end

-- A translation drawn in the English word's box, never reflowing the book:
-- the covered word's bold/italic, the book's size or a little smaller
-- (Place.SCALES), on the book's baseline. nil when it cannot fit: the word
-- stays English. Returns widget, measured {w,h,y,scale,style,ink_l,ink_r}.
function Exposure:fit(text, box, language)
    if self.ui.document._document then
        local ok,widget,measured=pcall(self.fitNative,self,text,box,language)
        if ok then return widget,measured end
        -- A failed auxiliary render must never blank or block the real book.
        self.native_font_error=true
    end
    return self:fitWidget(text,box,language)
end

function Exposure:fitNative(text,box,language)
    -- Errors here (the book-size plain render) fall back to TextWidget.
    local plain=self:nativeWord(text,box,language)
    if not plain then return end
    local y0=math.floor((box.h-plain.h)/2)
    self.last_fit={box_w=box.w,box_h=box.h,text_w=plain.w,text_h=plain.h,size=self.ui.document:getFontSize(),
        renderer='book',ink_top=y0+plain.ink.top,ink_bottom=y0+plain.ink.bottom+1}
    -- Match the covered word's bold/italic: a bold word gets bold the language or
    -- stays English, never regular the language.
    local oks,style=pcall(self.wordStyle,self,box,plain)
    style=oks and style or nil
    local full_w
    local r,y,scale=Place.ladder(function(scale)
        local x=plain
        if style or scale~=1 then
            -- Width shrinks with size: skip sizes that cannot fit (each render costs a page draw).
            if full_w and full_w*scale>(box.w-2)*1.04 then return end
            local okr,styled=pcall(self.nativeWord,self,text,box,language,style,scale)
            x=okr and styled or nil
        end
        if not x then return end
        if scale==1 then full_w=x.w end
        -- Same scratch page and book-size line in every render: the top
        -- offset keeps the smaller word on the book's baseline.
        local ry=y0+((x.top and plain.top) and x.top-plain.top or 0)
        local ox=math.floor((box.w-x.w)/2)
        if x.w<=box.w-2 and ox+x.ink.left>=0 and ox+x.ink.right<box.w and ry+x.ink.top>=0 and ry+x.ink.bottom<box.h then
            return x,ry
        end
    end)
    self.last_fit.style=style
    if not r then return end
    self.last_fit.scale=scale
    local widget={mask=r.mask:copy(),pad=r.pad,native=true}
    function widget:free() self.mask:free() end
    function widget:paintTo(bb,x,yy)
        bb:colorblitFrom(self.mask,x-self.pad,yy-self.pad,0,0,self.mask:getWidth(),self.mask:getHeight(),Blitbuffer.COLOR_BLACK)
    end
    return widget,{w=r.w,h=r.h,y=y,scale=scale,style=style,ink_l=r.ink.left,ink_r=r.ink.right}
end

-- The reading face at `scale` of the book's size (reading_type.lua), per page.
function Exposure:scaledFace(scale)
    if scale==1 then return self.reading_face end
    local cache=self.scaled_faces
    if not cache or cache.base~=self.reading_face then cache={base=self.reading_face};self.scaled_faces=cache end
    if cache[scale]==nil then
        local doc=self.ui.document
        local ok,face=pcall(function() return require('reading_type').face(doc,Font,require('device').screen,require('libs/libkoreader-cre'),scale) end)
        cache[scale]=ok and face or false
    end
    return cache[scale] or nil
end

-- TextWidget fallback (no CREngine scratch render): same size ladder and baseline.
function Exposure:fitWidget(text,box,language)
    if not self.reading_face then return end
    local render=require('ui/rendertext')
    local ref
    local widget,measured,scale=Place.ladder(function(scale)
        local face=self:scaledFace(scale)
        if not face then return end
        local widget=TextWidget:new{text=text,face=face,padding=0,
            fgcolor=Blitbuffer.COLOR_BLACK,lang=language,use_xtext=true}
        local size=widget:getSize()
        local baseline=widget:getBaseline()
        if scale==1 then
            ref={h=size.h,baseline=baseline}
            self.last_fit={box_w=box.w,box_h=box.h,text_w=size.w,text_h=size.h,size=face.size}
        end
        if ref and size.w<=box.w-2 then
            -- TextWidget height includes the font's line spacing, not just ink.
            -- CREngine's word rectangle can be shorter (e.g. 56 vs 59 px at
            -- 43 px Source Serif). Check the same shaped glyph bounds paintTo
            -- will use, including accents, fallback fonts and glyph overhangs.
            widget._xshaping=widget._xshaping or widget._xtext:shapeLine(
                widget._shape_start,widget._shape_end,widget._shape_idx_to_substitute_with_ellipsis)
            local ox=math.floor((box.w-size.w)/2)
            -- On the book-size baseline.
            local oy=math.floor((box.h-ref.h)/2)+ref.baseline-baseline
            local pen,inside,ink_top,ink_bottom,ink_l,ink_r=0,true,nil,nil,nil,nil
            for _,xglyph in ipairs(widget._xshaping) do
                local gface=widget.face.getFallbackFont(xglyph.font_num)
                local glyph=render:getGlyphByIndex(gface,xglyph.glyph,widget.bold)
                local w,h=glyph.bb:getWidth(),glyph.bb:getHeight()
                if w>0 and h>0 then
                    local left=pen+glyph.l+xglyph.x_offset
                    local top=oy+baseline-glyph.t-xglyph.y_offset
                    ink_top=math.min(ink_top or top,top);ink_bottom=math.max(ink_bottom or top+h,top+h)
                    ink_l=math.min(ink_l or left,left);ink_r=math.max(ink_r or left+w-1,left+w-1)
                    if ox+left<0 or top<0 or ox+left+w>box.w or top+h>box.h then inside=false end
                end
                pen=pen+xglyph.x_advance
            end
            if scale==1 then self.last_fit.ink_top,self.last_fit.ink_bottom=ink_top,ink_bottom end
            if inside and ink_top then return widget,{w=size.w,h=size.h,y=oy,ink_l=ink_l,ink_r=ink_r} end
        end
        widget:free()
    end)
    if widget then measured.scale=scale;self.last_fit.scale=scale end
    return widget,measured
end

-- Translations of one English word in its context, for each active language.
function Exposure:match(word,before,after,active,packs)
    local available,first={},nil
    for _,code in ipairs(active) do
        local entry=Core.lookup(packs[code],word,before,after)
        if not (entry and entry[code]) and not (packs[code] and packs[code].reverse) then
            entry=Lexicon.lookup(word:lower(),Core.context(before,true),Core.context(after,false))
        end
        if entry and entry[code] then available[code]=entry;first=first or entry end
    end
    return available,first
end
-- Long-press on a word: the word card for any prepared word, even one hidden by
-- Studied words only or the words-per-page limit. (ZenOS hides plugin items
-- in the highlight menu, so this hooks the dictionary lookup instead.)
-- quiet: return false instead of explaining (the dictionary handles it then).
function Exposure:learnSelection(selected,quiet,dictionary)
    local text=selected and selected.text or ''
    local source_book
    for _,p in pairs(self:activePacks() or {}) do if p.reverse then source_book=p.source_language end end
    local word=source_book and (#SourceBook.words(source_book,text)>0 and #SourceBook.words(source_book,text)<=2 and text:match("^%s*(.-)%s*$") or nil)
        or text:match("^%s*([A-Za-z]+)%s*$")
    if not word then if not quiet then self:message("Select one English word.") end;return false end
    local active=Core.activeLanguages(self.options)
    if #active==0 then if not quiet then self:message("Turn on a language in Learn first.") end;return false end
    if not (selected.pos0 and selected.pos1) then return false end
    -- true: keep CREngine's drawn selection if this falls through to the dictionary.
    local ok,before,after=pcall(self.ui.document.getSelectedWordContext,self.ui.document,word,12,selected.pos0,selected.pos1,true)
    if not ok then return false end
    local available,first=self:match(word,before or '',after or '',active,self:activePacks())
    -- Words kept in English stay English here too.
    first=nil
    for _,code in ipairs(active) do
        local entry=available[code]
        if entry and ((self.options.excluded or {})[code] or {})[Core.sense(entry,code)] then available[code]=nil end
        first=first or available[code]
    end
    -- Not prepared: the offline word lists (Wiktionary), when installed (English books).
    if not first and not source_book then
        local ok_d,dict_available,dict_first=pcall(require('translation_dict').match,self.path,word,before,after,active,JSON.decode)
        if ok_d and dict_first then
            available,first=dict_available,dict_first
            local sentence=((before or '')..' '..word..' '..(after or '')):gsub('%s+',' '):match('^%s*(.-)%s*$')
            if #sentence<=400 then for _,e in pairs(available) do e.sentence=sentence end end
            -- Looked up: evidence only (plan 5 section 9: no card is made from a look-up).
            if self.knowledge then
                for _,code in ipairs(active) do
                    if available[code] then
                        pcall(self.knowledge.lookup,self.knowledge,word,code,self.book_md5,nil,
                            {target=available[code][code] and available[code][code].text,lemma=available[code].lemma,
                             gloss=available[code].gloss,pos=available[code].pos})
                        break
                    end
                end
            end
        end
    end
    if not first then
        if not quiet then self:message("“"..word.."” isn’t in this book’s prepared vocabulary.") end
        return false
    end
    local language
    for _,code in ipairs(active) do if available[code] then language=code;break end end
    local box=selected.sboxes and selected.sboxes[1]
    -- Pressed a translation already on the page: open it in that language.
    if box and box.x and box.w then
        for _,hit in ipairs(self.hits or {}) do
            if available[hit.language] and Core.contains(hit.box,box.x+box.w/2,box.y+box.h/2) then
                language=hit.language
                -- Long-pressing a shown translation is a tap: it needed a look.
                if hit.entry and hit.entry[hit.language] then
                    self.page_taps=self.page_taps or {}
                    self.page_taps[hit.language..":"..Core.sense(hit.entry,hit.language)]=true
                end
                break
            end
        end
    end
    self:wordCard(available[language],language,available,box,dictionary,true)   -- long-press: with options
    return true
end

-- A source-language book: English help over a word the reader does not know yet, or
-- the word left as it is (recorded as read in its language, not drawn).
function Exposure:placeSource(candidate,active,cards,now,stats,opts)
    local fit=opts and opts.fit or function(text,box,language) return self:fit(text,box,language) end
    local overlays,plain=opts and opts.overlays or self.overlays,opts and opts.plain or self.plain
    for _,code in ipairs(active) do
        local entry=candidate.available[code]
        if entry then
            local sense=Core.sense(entry,code)
            if ((self.options.excluded or {})[code] or {})[sense] then return end
            local key=code..":"..sense
            local known=(self.familiar[code] or {})[sense]
            if self.help_count<SourceBook.MAX_HELP and SourceBook.needsHelp(self.knowledge,key,cards[key],known,now,entry.lemma) then
                local widget,measured=fit(entry.overlay,candidate.box,"en",candidate)
                if widget then
                    candidate.entry,candidate.language,candidate.help=entry,code,true
                    candidate.widget,candidate.measured=widget,measured
                    overlays[#overlays+1]=candidate
                    self.help_count=self.help_count+1;stats.fitted=stats.fitted+1
                    return
                end
                stats.fit_rejected=stats.fit_rejected+1
            end
            plain[#plain+1]={entry=entry,language=code,available=candidate.available,box=candidate.box,plain=true,xp=candidate.xp,token=candidate.token}
            return
        end
    end
end
-- Page order: priority tier, then how common the word is, then book order.
function Exposure.pageOrder(a, b)
    if a.priority~=b.priority then return a.priority<b.priority end
    local ra,rb=tonumber(a.entry.rank) or math.huge,tonumber(b.entry.rank) or math.huge
    if ra~=rb then return ra<rb end
    return a.entry.id < b.entry.id
end
function Exposure:buildPage()
    local doc=self.ui.document
    local ok,face=pcall(function() return require('reading_type').face(doc,Font,require('device').screen,require('libs/libkoreader-cre')) end)
    self.reading_face=ok and face or nil
    local active,packs=Core.activeLanguages(self.options),self:activePacks()
    local stats={visited=0,indexed=0,matched=0,fitted=0,fit_rejected=0,drawn=0,
        view_mode=self.ui.view.view_mode,stage="page_start",samples={}}
    self.display_stats=stats
    self.sentence_overlays=self.sentence_overlays or {}
    local pointer = doc:getPageXPointer(doc:getCurrentPage())
    -- Sentences ramp up: only a share of pages get one, per language.
    local sentence_page_id=tostring(doc:getCurrentPage())
    local sentence_langs=active
    if self.knowledge then
        sentence_langs={}
        for _,code in ipairs(active) do
            if (self.sentence_packs or {})[code] and Sentences.on(self,code) and Auto.sentencePage(self.knowledge,code,sentence_page_id) then
                sentence_langs[#sentence_langs+1]=code
            end
        end
    else
        sentence_langs={}
        for _,code in ipairs(active) do if Sentences.on(self,code) then sentence_langs[#sentence_langs+1]=code end end
    end
    sentence_langs=Sentences.order(sentence_langs,sentence_page_id)
    -- Phrases for the languages whose level is on now (all packs are loaded).
    local phrase_langs={}
    for _,code in ipairs(active) do
        if (self.phrase_packs or {})[code] and self:phrasesOn(code) then phrase_langs[#phrase_langs+1]=code end
    end
    -- A source-language book (reverse pack, source_book.lua): words only, English help for unknown ones.
    local reverse,source_language=false,nil
    for _,code in ipairs(active) do if packs[code] and packs[code].reverse then reverse,source_language=true,packs[code].source_language end end
    if reverse then sentence_langs,phrase_langs={},{} end
    self.plain,self.help_count={},0
    local candidates, seen = {}, {}
    local entered_page,leading_skips=false,0
    -- Bounded walk: malformed documents cannot loop forever or lock the reader.
    for _ = 1, 1800 do
        if not pointer or seen[pointer] then break end
        seen[pointer] = true
        stats.stage="visibility"
        local visible=doc:isXPointerInCurrentPage(pointer)
        if visible then entered_page=true
        elseif entered_page or leading_skips>=4 then break
        else leading_skips=leading_skips+1 end
        stats.stage="word_end"
        local ending = doc:getNextVisibleWordEnd(pointer)
        if not ending then break end
        stats.stage="word_text"
        local raw_word=visible and doc:getTextFromXPointers(pointer, ending)
        -- Engine ranges can include surrounding whitespace. Never accept a
        -- multi-word range, punctuation, or fragments of a compound word.
        local word=raw_word and raw_word:match("^%s*([A-Za-z]+)%s*$")
        -- A source-language book: any word KOReader sees, accents and elisions included ("L’homme").
        if reverse and raw_word and not word then
            local parts=SourceBook.words(source_language,raw_word)
            if #parts>=1 and #parts<=3 then word=raw_word:match("^%s*(.-)%s*$") end
        end
        if visible then stats.visited=stats.visited+1 end
        local phrase_end
        -- A whole sentence (level 3), at most one per page; its words are then skipped.
        if word and visible and #self.sentence_overlays<Sentences.PER_PAGE and next(self.sentence_packs or {}) and #sentence_langs>0 then
            local before,after=doc:getSelectedWordContext(word,12,pointer,ending,false)
            local entry,code,last=Sentences.match(self,doc,word,before,after,ending,sentence_langs)
            if entry and not ((self.options.excluded or {})[code] or {})[Core.sense(entry,code)] then
                local item=Sentences.build(self,doc,entry,code,pointer,last,self:sentenceDeps())
                if item then
                    self.sentence_overlays[#self.sentence_overlays+1]=item
                    stats.sentences=(stats.sentences or 0)+1
                    phrase_end,word=last,nil
                end
            end
        end
        if word and visible and #phrase_langs>0 then
            local before,after=doc:getSelectedWordContext(word,12,pointer,ending,false)
            local entry,code,last,avail=self:matchPhrase(doc,word,before,after,pointer,ending,phrase_langs)
            if entry then
                local boxes=doc:getScreenBoxesFromPositions(pointer,last,true)
                -- One line only: a phrase never reflows the page.
                if boxes and #boxes==1 and boxes[1].w>2 and boxes[1].h>2 then
                    candidates[#candidates+1]={entry=entry,available=avail or {[code]=entry},box=boxes[1],phrase=true,xp={pointer,last}}
                    stats.phrases=(stats.phrases or 0)+1
                    phrase_end=last
                end
            end
        end
        if phrase_end then word=nil end
        local indexed=word and not reverse and Lexicon.has(word:lower())
        if word then for _,code in ipairs(active) do
            local p=packs[code]
            local w=p and (p.reverse and Core.sourceKey(p.source_language,word) or word:lower())
            if w and p.index[w] then indexed=true end
        end end
        if word and indexed then
            stats.indexed=stats.indexed+1;stats.stage="context"
            local before,after=doc:getSelectedWordContext(word,12,pointer,ending,false)
            local available,first=self:match(word,before,after,active,packs)
            if #stats.samples<3 then stats.samples[#stats.samples+1]={word=word,
                before=Core.context(before,true),after=Core.context(after,false),matched=first~=nil} end
            if first then
                stats.matched=stats.matched+1;stats.stage="word_boxes"
                local boxes=doc:getScreenBoxesFromPositions(pointer,ending,true)
                if boxes and #boxes==1 and boxes[1].w>2 and boxes[1].h>2 then
                    candidates[#candidates+1]={entry=first,available=available,box=boxes[1],xp={pointer,ending}}
                end
            end
        end
        stats.stage="next_word"
        pointer = doc:getNextVisibleWordStart(phrase_end or ending)
    end
    local now=os.time()
    local page_id=tostring(doc:getCurrentPage())..":"..tostring(doc:getCurrentPos())
    self:choosePage(candidates,active,reverse,stats,page_id,now)
    stats.stage="slot_place"
    for _,item in ipairs(self.overlays) do
        if item.widget then
            local okp,place=pcall(self.slotPlace,self,doc,item)
            item.place=okp and place or nil
        end
    end
    stats.stage="ready";stats.leading_skips=leading_skips
end

-- The page's words: which candidates show a translation, stay in English to be
-- recalled, or get English help (a source-language book). The one policy, used for the
-- page on screen (crengine: candidates from the page, fit = drawn over the
-- English word) and by the reading engine for each page of a chapter at once
-- (engine_words.lua: opts.fit always fits, opts.defer keeps "shown" side
-- effects for when the page is really shown, opts.overlays/plain collect).
function Exposure:choosePage(candidates,active,reverse,stats,page_id,now,opts)
    local overlays=opts and opts.overlays or self.overlays
    local fit=opts and opts.fit or function(text,box,language) return self:fit(text,box,language) end
    local defer=opts and opts.defer
    -- Page order: due (or leech) cards first, for practice in context; then
    -- words tapped this week, learning, recognised, and mastered or known
    -- words last; stable occurrence id within a tier.
    local cards=self.review_cards or {}
    for _,candidate in ipairs(candidates) do
        local best=1
        if self.knowledge then
            best=9
            for code,entry in pairs(candidate.available) do
                local sense=Core.sense(entry,code)
                local ok,p=pcall(Auto.priority,self.knowledge,code..":"..sense,cards[code..":"..sense],
                    (self.familiar[code] or {})[sense],now,entry.lemma)
                best=math.min(best,ok and p or 3)
            end
        end
        candidate.priority=best
    end
    -- Within a tier, common words first (rank from the relay: everyday
    -- English frequency, which their the language follows): they come back in every
    -- book, so they are the quickest to stick.
    table.sort(candidates, Exposure.pageOrder)
    local counts,new_counts={},{}
    local plan=self:pagePlan(active,now)
    local limit=plan.limit
    stats.density=limit;stats.plan={density=plan.density,new=plan.slots}
    -- One due card word a page stays in English, in a box, to be recalled (recall.lua).
    local recalls=0
    self.recall_offered=self.recall_offered or {}
    for _,candidate in ipairs(candidates) do
        if reverse then self:placeSource(candidate,active,cards,now,stats,opts);goto next_candidate end
        if #overlays>=limit then break end
        if recalls<Recall.PER_PAGE and candidate.priority==1 and not plan.legacy and Recall.enabled(self.options) then
            local code,entry,key=Recall.choose(candidate,active,cards,self.familiar,self.recall_offered,now,page_id)
            if code then
                candidate.entry,candidate.language,candidate.recall=entry,code,true
                overlays[#overlays+1]=candidate
                counts[code]=(counts[code] or 0)+1
                if defer then candidate.recall_offer={key=key,page=page_id} else Recall.offer(self.recall_offered,key,now,page_id) end
                recalls=recalls+1;stats.recall=(stats.recall or 0)+1
                goto next_candidate
            end
        end
        local available,fresh={},{}
        for _,code in ipairs(active) do
            local entry=candidate.available[code]
            if plan.legacy then
                local learned=entry and Study.ready(entry,code,self.familiar,cards)
                if entry and (not self.options.studied_only or learned) and Core.allowed(entry,code,limit,self.familiar[code] or {},
                    self.options.excluded[code] or {},#overlays) then available[code]=entry end
            elseif entry and (counts[code] or 0)<(plan.density[code] or 0)
                and Core.allowed(entry,code,limit,{},self.options.excluded[code] or {},#overlays) then
                local sense=Core.sense(entry,code)
                local key=code..":"..sense
                local known=(self.familiar[code] or {})[sense]
                -- Studied, phrase-level, recognised words and words on the way to
                -- recognised (read untapped lately) fill the page; only brand-new
                -- ones take the few new-word slots; known words are rechecked now
                -- and then for two weeks.
                local learned=candidate.phrase or Study.ready(entry,code,self.familiar,cards)
                    or self.knowledge:recognised(key,now,entry.lemma) or self.knowledge:learning(key,now,entry.lemma)
                if known then
                    if Auto.familiarEligible(self.knowledge,key,now) then available[code]=entry end
                elseif learned then available[code]=entry
                elseif (new_counts[code] or 0)<(plan.slots[code] or 0) and self:courseWord(plan,code,entry) then available[code]=entry;fresh[code]=true end
            end
        end
        for _,code in ipairs(Core.languageOrder(available,active,plan.weights,counts)) do
            stats.stage="font_fit"
            local entry=available[code]
            local text,shaping_language=Study.label(entry,code,self.options)
            local widget,measured=fit(text,candidate.box,shaping_language,candidate)
            stats.last_fit=self.last_fit
            if widget then
                candidate.entry,candidate.language=entry,code
                candidate.widget,candidate.measured=widget,measured
                overlays[#overlays+1]=candidate
                counts[code]=(counts[code] or 0)+1
                if fresh[code] then new_counts[code]=(new_counts[code] or 0)+1 end
                if self.knowledge and (self.familiar[code] or {})[Core.sense(entry,code)] then
                    if defer then candidate.familiar_shown=code..":"..Core.sense(entry,code)
                    else Auto.familiarShown(self.knowledge,code..":"..Core.sense(entry,code)) end
                end
                stats.fitted=stats.fitted+1
                break
            else stats.fit_rejected=stats.fit_rejected+1 end
        end
        ::next_candidate::
    end
end
-- Where a translation narrower than its English word sits (word_place.lua):
-- what follows (closing punctuation), what precedes (an opening quote), and
-- whether the word starts its line. Unknown: flush left, the old rule.
function Exposure:slotPlace(doc,item)
    local s,e=item.xp and item.xp[1],item.xp and item.xp[2]
    if not (s and e) then return nil end
    local place={line_start=true}
    local after_end=doc:getNextVisibleWordEnd(e)
    place.closing=Place.closingAfter(after_end and doc:getTextFromXPointers(e,after_end) or nil)
    local prev=doc:getPrevVisibleWordStart(s)
    if prev and prev~=s and doc:isXPointerInCurrentPage(prev) then
        place.opening=Place.openingBefore(doc:getTextFromXPointers(prev,s))
        local prev_end=doc:getNextVisibleWordEnd(prev)
        local boxes=prev_end and doc:getScreenBoxesFromPositions(prev,prev_end,true)
        place.line_start=not Place.sameLine(boxes and boxes[#boxes],item.box)
    end
    return place
end

function Exposure:paint(bb, x, y)
    self.hits = {}
    if not self.supported or self.fault or #Core.activeLanguages(self.options)==0
        or self:densityOff() or self.ui.view.view_mode ~= "page" then return end
    local highlight = self.ui.view.highlight or {}
    -- Reading selections must retain their own rendering and touch behavior.
    if highlight.temp and next(highlight.temp) then return end
    local doc = self.ui.document
    if doc.is_engine then return self:paintEngine(bb, x, y) end
    local key = tostring(doc:getCurrentPage()) .. ":" .. tostring(doc:getCurrentPos())
    if key ~= self.page_key then
        self:clearPage()
        self.page_bb={bb=bb,x=x,y=y}
        local ok = pcall(function() self:buildPage() end)
        self.page_bb=nil
        if not ok then
            local stats=self.display_stats
            self:clearPage()
            self.display_stats=stats
            self.fault = "Exposure paused after a rendering error. The original book remains available."
            return
        end
        self.page_key = key
        self.page_shown_at = os.time()
    end
    self.display_stats=self.display_stats or {stage="ready",view_mode=self.ui.view.view_mode}
    self.display_stats.drawn=0
    Sentences.paint(self,bb,x,y,highlight,self.ui.view.page_bgcolor or Blitbuffer.COLOR_WHITE)
    for _, item in ipairs(self.overlays) do
        local box = item.box
        local blocked = box.x + x < 0 or box.y + y < 0 or box.x + x + box.w > bb:getWidth()
            or box.y + y + box.h > bb:getHeight()
        for _, hl in ipairs(highlight.visible_boxes or {}) do
            if hl.rect and Core.overlap(box, hl.rect) then blocked = true break end
        end
        -- Link start/end coordinates are not rectangles (same-line links can have
        -- zero height). Ask CREngine at the actual word instead.
        -- CREngine returns "" for no href, which is truthy in Lua. Only a
        -- nonempty href denotes a real link that must retain its text/tap.
        local href=doc:getLinkFromPosition({x = box.x + box.w / 2, y = box.y + box.h / 2})
        if type(href)=="string" and href~="" then blocked = true end
        if not blocked and item.recall then
            local dx, dy = box.x + x, box.y + y
            Recall.paint(bb, dx, dy, box, Blitbuffer.COLOR_GRAY_4 or Blitbuffer.COLOR_DARK_GRAY)
            self.hits[#self.hits + 1] = {entry = item.entry, language=item.language,available=item.available,recall=true,
                box = {x = dx, y = dy, w = box.w, h = box.h}}
            self.display_stats.drawn=self.display_stats.drawn+1
        elseif not blocked then
            local dx, dy = box.x + x, box.y + y
            local bg = self.ui.view.page_bgcolor or Blitbuffer.COLOR_WHITE
            -- The English word's ink past its box (a y's serif) goes too: next
            -- to a translation set against punctuation it reads as a stray mark.
            if bb.getPixel then
                local W, H = bb:getWidth(), bb:getHeight()
                local ok, runs = pcall(Place.overhangs, function(px, py)
                    local ax, ay = dx + px, dy + py
                    return ax >= 0 and ay >= 0 and ax < W and ay < H and bb:getPixel(ax, ay):getColor8().a < 200
                end, box.w, box.h)
                for _, r in ipairs(ok and runs or {}) do bb:paintRect(dx + r.x, dy + r.y, r.w, 1, bg) end
            end
            bb:paintRect(dx, dy, box.w, box.h, bg)
            -- Against punctuation that follows, centred mid-line, flush left
            -- where a line starts (word_place.lua); on the book's baseline.
            local m = item.measured
            local ox = Place.offset(box.w, m, item.place)
            item.widget:paintTo(bb, dx + ox, dy + (m.y or math.floor((box.h - m.h) / 2)))
            -- A light squiggle marks a translation (recall words are boxed instead).
            -- (Always on: the switch for it is gone.)
            do
                local sx = math.max(ox, 0)
                Core.squiggle(bb, dx + sx, dy + box.h - 2, math.min(box.w - sx, m.w), Blitbuffer.COLOR_LIGHT_GRAY)
            end
            self.hits[#self.hits + 1] = {entry = item.entry, language=item.language,available=item.available,help=item.help,
                box = {x = dx, y = dy, w = box.w, h = box.h}}
            self.display_stats.drawn=self.display_stats.drawn+1
        end
    end
    -- target-language words left as they are (a source-language book): read in the language, recorded, never drawn.
    for _, p in ipairs(self.plain or {}) do
        self.hits[#self.hits + 1] = {entry=p.entry,language=p.language,available=p.available,plain=true,
            box={x=p.box.x+x,y=p.box.y+y,w=p.box.w,h=p.box.h}}
    end
end

-- Our reading engine: the words are already in the text (engine_words.lua). The
-- page's hits come from the layout; the marks are the same as over crengine: a
-- light dotted line under a translation, a box around a recall word.
function Exposure:paintEngine(bb, x, y)
    local doc = self.ui.document
    local W = require('engine_words')
    local key = tostring(doc:getCurrentPage()) .. ":" .. tostring(doc:getCurrentPos())
    local ok, hits = pcall(W.pageHits, self, doc._document, x, y)
    if not ok then self.engine_error = tostring(hits); hits = {} end
    if key ~= self.page_key then
        self:clearPage()
        self.page_key = key
        self.page_shown_at = os.time()
        pcall(W.shown, self, hits, self.page_shown_at)
    end
    local choice = self.engine_choice and self.engine_choice[doc._document.cur.N]
    self.display_stats = self.display_stats or {stage = "ready", engine = true, view_mode = self.ui.view.view_mode,
        visited = choice and choice.stats and choice.stats.visited or 0}
    self.display_stats.drawn = 0
    self.hits = {}
    for _, h in ipairs(hits) do
        local box = h.box
        if h.recall then
            Recall.paint(bb, box.x, box.y, box, Blitbuffer.COLOR_GRAY_4 or Blitbuffer.COLOR_DARK_GRAY)
            self.display_stats.drawn = self.display_stats.drawn + 1
        elseif h.sentence then
            -- (a whole sentence is unmarked, as on crengine: a tap on it opens its card)
            self.display_stats.sentences_drawn = (self.display_stats.sentences_drawn or 0) + 1
        elseif not h.plain then
            for _, r in ipairs(h.rects or { box }) do
                Core.squiggle(bb, r.x, r.y + r.h - 2, r.w, Blitbuffer.COLOR_LIGHT_GRAY)
            end
            self.display_stats.drawn = self.display_stats.drawn + 1
        end
        self.hits[#self.hits + 1] = h
    end
end
-- The words changed (languages, density, new packs): this chapter is laid out
-- again with the new choice, at the same place.
function Exposure:engineRefresh()
    local doc = self.ui.document
    if not (doc and doc.is_engine and self.ui.rolling) then return end
    local xp = doc:getXPointer()
    self.engine_choice = {}
    doc._document:forget()
    doc:resetCallCache()
    self:clearPage()
    if xp then self.ui.rolling:_gotoXPointer(xp) end
    UIManager:setDirty(self.ui.dialog, "partial")
end

-- dictionary (optional): reopen KOReader's dictionary for this word.
-- A tap shows the meaning only (tap anywhere to close); holding the card, or
-- long-pressing the word, gives the options ("I know this", keep in English…).
function Exposure:wordCard(entry,language,available,box,dictionary,options)
    language=language or Core.activeLanguages(self.options)[1]
    if not language or not entry[language] then return end
    if entry.kind=='sentence' then return Sentences.card(self,entry,language,box) end
    local translation = entry[language]
    local key = Core.sense(entry, language)
    local dialog
    local function close() UIManager:close(dialog) end
    local review_id=language..":"..key
    local saved=self.review_cards and self.review_cards[review_id]
    local known=self.familiar[language][key]
    -- Learning actions, then other languages, then the quiet opt-out.
    local buttons={
        {{text = known and "Still learning" or "✓ I know this", callback = function()
            local on=not (self.familiar[language] or {})[key]
            self:setFamiliar(language,key,on,'user')
            -- The tap that opened this card is how "I know this" is reached:
            -- it is not a sign of not knowing the word, so it doesn't count.
            if on and self.page_taps then self.page_taps[review_id]=nil end
            -- Checked for two weeks: a tap on a later page sends it back.
            if self.knowledge then pcall(Auto.markFamiliar,self.knowledge,review_id,on) end
            close() self:save()
        end},
        {text = saved and "In review ✓" or "+ Save for review",enabled=not saved,callback=function()
            self:saveCard(entry,language)
            close();self:save()
        end}},
    }
    -- Phrases are for reading; review cards stay single words.
    if entry.phrase then table.remove(buttons[1],2) end
    -- Dictionary words aren't in the book's vocabulary: they can be saved
    -- (the card carries the word), but "I know this" is for the book's words.
    if entry.dictionary then table.remove(buttons[1],1) end
    local others={}
    for _,code in ipairs(Core.languages) do
        local other=available and available[code]
        if code~=language and other then
            local shown=other[code] and (Core.readingMode(self.options,code)=='reading' and Core.reading(other,code) or other[code].text)
            others[#others+1]={text=Core.labels[code],subtext=shown,callback=function()
                close();self:wordCard(other,code,available,box,dictionary,options)
            end}
        end
    end
    if #others>0 then buttons[#buttons+1]=others end
    if entry.dictionary then
        if dictionary then
            buttons[#buttons+1]={{text="English definition",style='quiet',callback=function() close();dictionary() end}}
        end
    else
        buttons[#buttons+1]={{text = "Keep in English", style='quiet', callback = function()
            self.options.excluded = self.options.excluded or {}
            self.options.excluded[language] = self.options.excluded[language] or {}
            self.options.excluded[language][key] = true
            close() self:save()
        end}}
        if dictionary then
            table.insert(buttons[#buttons],{text="Dictionary",style='quiet',callback=function() close();dictionary() end})
        end
    end
    -- A compact card on the side away from the tapped word, so it stays visible.
    local View=require('study_view')
    local placement=View.away and View.away(box) or 'bottom'
    local simple=not options and not dictionary and not entry.dictionary
    -- Only other languages remain (a reader with one language sees none).
    if simple then buttons=#others>0 and {others} or {} end
    local term=Core.readingMode(self.options,language)=='reading' and Core.reading(entry,language)
        or (entry.phrase and translation.text or Core.withArticle(entry,language,translation.text))
    -- KOReader for macOS only: say the word in the language's registry voice.
    if require('pronounce').voice(language) then
        -- The word itself (characters, with the article for nouns), never the pinyin a reading mode shows as the term.
        local spoken=entry.phrase and translation.text or Core.withArticle(entry,language,translation.text)
        buttons[#buttons+1]={{text="Say it",style='quiet',callback=function() require('pronounce').speak(language,spoken) end}}
    end
    -- No language header: the word says it. A quiet status only when it tells
    -- something: the language (with two or more on), the gender where the
    -- article hides it (l’, les), and "known" / "in review".
    local status={}
    if #Core.activeLanguages(self.options)>1 then status[#status+1]=Core.labels[language] end
    local gender=not entry.phrase and Core.genderLabel(entry,language) or nil
    local lower=(term or ''):lower()
    if gender and not (lower:find('^le ') or lower:find('^la ') or lower:find('^el ')) then status[#status+1]=gender end
    if known then status[#status+1]='known' elseif saved then status[#status+1]='in review' end
    -- How the target language sounds (pronounce.lua), under it like pinyin.
    local sound=require('anki_study').sound(self,language,term)
    dialog = View.show{id=simple and 'word' or 'word_options',compact=true,
        term=term,
        reading=Core.readingMode(self.options,language)=='both' and Core.reading(entry,language) or sound,
        meaning=(entry.phrase or entry.word)..' — '..entry.gloss,note=Core.cardNote(entry,language),placement=placement,buttons=buttons,
        status=#status>0 and table.concat(status,' · ') or nil,
        hint=simple and 'Hold for options' or nil,tap_close=simple or nil,
        hold=simple and function() close();self:wordCard(entry,language,available,box,nil,true) end or nil}
end

-- Switch a language on or off (the global set, language_toggles.lua): applied at once, queued as PUT /v1/languages/<code> for the
-- next sync. What the switch changes is what the apps serve; what LKE keeps is unchanged.
function Exposure:setLanguageOn(code,on)
    if not Core.labels[code] or not self.toggles then return end
    local previous=table.concat(Core.activeLanguages(self.options),',')
    if not self.toggles:set(code,on and true or false,os.time()) then return end
    self:languagesChanged(previous)
end
-- Exactly these languages on, every other registry language off (one switch per language).
function Exposure:setSelectedLanguages(selected)
    if not self.toggles then return end
    local previous=table.concat(Core.activeLanguages(self.options),',')
    local want={};for _,code in ipairs(selected or {}) do want[code]=true end
    local now=os.time()
    for _,code in ipairs(Core.languages) do self.toggles:set(code,want[code] and true or false,now) end
    self:languagesChanged(previous)
end
function Exposure:toggleLanguage(code)
    if not Core.labels[code] then return end
    self:setLanguageOn(code,not Core.enabled(code))
end
-- The set changed here or by a sync's answer: what was prepared for the old set is dropped, the page and the packs follow.
function Exposure:languagesChanged(previous)
    if previous~=table.concat(Core.activeLanguages(self.options),',') then
        self.options.study_seen={};self.options.anki_ready={};self.options.anki_sessions={}
        if self.chapter_study then self.chapter_study:cancel() end
    end
    self:loadPack();self:save()
    if self.client and self.client:isRunning() then self.client:stop() end
    self:checkpoint(false)
end
-- LKE's toggles (the checkpoint's, then the base's answer): the stored copy follows.
function Exposure:receiveLanguages(resp)
    if not self.toggles or type(resp)~='table' then return false end
    local previous=table.concat(Core.activeLanguages(self.options),',')
    local changed=self.toggles:accept(resp)
    if changed and previous~=table.concat(Core.activeLanguages(self.options),',') then pcall(self.languagesChanged,self,previous) end
    return changed
end
function Exposure:setLanguageWeight(code,value)
    if not Core.labels[code] then return end
    local previous=table.concat(Core.activeLanguages(self.options),',')
    if value<=0 then self.toggles:set(code,false,os.time()) end
    self.options.weights[code]=math.max(1,math.min(5,math.floor(value)))
    -- Setting a balance by hand pins it (the autopilot stops balancing).
    self.options.overrides=self.options.overrides or {}
    local pinned={};for c,w in pairs(self.options.weights) do pinned[c]=w end
    self.options.overrides.weights=pinned
    self:languagesChanged(previous)
end
function Exposure:setDensity(value)
    self.options.density=math.max(0,math.min(30,math.floor(value)))
    self.options.overrides=self.options.overrides or {};self.options.overrides.density=self.options.density
    self:save()
    if self.engine_hooked then pcall(self.engineRefresh,self) end
end
function Exposure:reviewWords()
    if self.chapter_study then self.chapter_study:open() else self:message("Open a book to study.") end
end
function Exposure:getOfflineStudy()
    if not self.offline_study then self.offline_study=require('offline_study').new(self) end
    return self.offline_study
end
-- Words per page for each active language, and the words kept in English (sorted, at most EXCLUDED_CAP a language): the two
-- settings the relay's study and preparation read (the known words travel as events).
local EXCLUDED_CAP=2000
function Exposure:densities()
    local out={}
    for _,code in ipairs(Core.activeLanguages(self.options)) do out[code]=self:languageDensity(code) end
    return out
end
function Exposure:excludedLists()
    local out={}
    for _,code in ipairs(Core.languages) do
        local kept={}
        for sense,on in pairs(((self.options.excluded or {})[code]) or {}) do if on then kept[#kept+1]=sense end end
        table.sort(kept)
        for i=#kept,EXCLUDED_CAP+1,-1 do kept[i]=nil end
        out[code]=kept
    end
    return out
end
function Exposure:snapshot()
    local doc=self.ui.document
    local pointer=doc:getPageXPointer(doc:getCurrentPage())
    local ending=pointer
    for _=1,28 do
        local finish=doc:getNextVisibleWordEnd(ending)
        if not finish then break end
        ending=finish
        local nextword=doc:getNextVisibleWordStart(finish)
        if not nextword then break end
        ending=nextword
    end
    local label=doc:getPageMapCurrentPageLabel()
    local summary=self.ui.doc_settings:readSetting("summary",{})
    return {xpointer=doc:getXPointer(),page=tonumber(label),
        -- (NaN would be sent as a bare NaN token the relay cannot parse.)
        percent=(function(p) p=tonumber(p) or 0;if p~=p then p=0 end;return math.max(0,math.min(1,p)) end)(self.ui.view.footer.percent_finished),
        excerpt=doc:getTextFromXPointers(pointer,ending) or "",
        status=summary.status=="complete" and "finished" or "reading",
        language=#Core.activeLanguages(self.options)==0 and "off" or "mixed",languages=Core.activeLanguages(self.options),weights=self:currentWeights(),
        density=self:effectiveDensity(),pace=self.knowledge and select(2,pcall(self.knowledge.pace,self.knowledge)) or nil,
        levels=self:currentLevels(),densities=self:densities(),excluded=self:excludedLists(),
        phrases=self:phrasesOn(),sentences=Sentences.on(self),source="koreader",
        identity=self:bookIds(),adopted_from=self.options.adopted_from,
        read_at=self:readAt(),settings_at=self:settingsAt(),base=self:sessionBase(),
        display=self.display_stats or {stage="not_painted",view_mode=self.ui.view.view_mode}}
end
-- When this book was last read here (unix s; 0 = no page turn recorded yet, so it never wins).
function Exposure:readAt() return math.floor(tonumber(self.options.read_at) or 0) end
-- A reading session starts as the book opens. Its base is the newest position this device knows of at that moment
-- (its own last read_at, which also holds any position it adopted from another device; 0 = none). Every position
-- uploaded this session carries it, so the relay can tell a position that knew about another device's from one that did not.
function Exposure:startSession()
    self.session_base={read_at=math.floor(tonumber(self.options.read_at) or 0)}
end
-- The session's base: {read_at=, device=}. The device is absent for this Kindle's own position and
-- set (the id the relay gave it) for a position adopted from another device.
function Exposure:sessionBase()
    local b=self.session_base or {read_at=0}
    return {read_at=b.read_at,device=b.device}
end
-- Having moved to another device's position, this device knows of it: later positions carry it as the base.
function Exposure:learnPosition(position)
    local theirs=math.floor(tonumber(position.read_at) or 0)
    local base=self.session_base or {read_at=0}
    if theirs>base.read_at then
        self.session_base={read_at=theirs,device=type(position.device)=="string" and position.device or nil}
    end
end
-- The reading settings that are shared between devices (what the reader pinned; the languages are LKE's global set).
function Exposure:settingsSignature()
    local o=self.options;local ov=o.overrides or {}
    local pinned={}
    for code,w in pairs(type(ov.weights)=="table" and ov.weights or {}) do pinned[#pinned+1]=code..w end
    table.sort(pinned)
    return table.concat({tostring(type(ov.density)=="number" and ov.density or ""),table.concat(pinned,",")},"|")
end
-- When the reader last changed them (unix s; 0 = never since this was first recorded).
function Exposure:settingsAt()
    local o=self.options
    local sig=self:settingsSignature()
    if o.settings_sig==nil then o.settings_sig=sig
    elseif o.settings_sig~=sig then o.settings_sig=sig;o.settings_at=os.time() end
    return math.floor(tonumber(o.settings_at) or 0)
end
-- Settings another device changed more recently: density / balance where
-- they are pinned (the autopilot's own numbers stay the autopilot's).
function Exposure:applySharedSettings(settings)
    if type(settings)~="table" or type(settings.at)~="number" then return false end
    local o=self.options
    self:settingsAt()
    if settings.at<=(tonumber(o.settings_at) or 0) then return false end
    local changed=false
    if type(settings.density)=="number" and type((o.overrides or {}).density)=="number"
        and settings.density>=0 and settings.density<=30 and o.density~=math.floor(settings.density) then
        o.density=math.floor(settings.density);o.overrides.density=o.density;changed=true
    end
    o.settings_sig=self:settingsSignature();o.settings_at=settings.at
    self:save()
    if changed then pcall(function() self:clearPage();UIManager:setDirty(self.ui.dialog,"ui") end) end
    return changed
end
-- Title, author, ISBN-13s and ASIN, so the relay can find this book on Hardcover.
function Exposure:bookIds()
    local ok,ids=pcall(function()
        local props=self.ui.doc_settings:readSetting("doc_props") or self.ui.doc_props
        return require("book_identity").lookupIds(props)
    end)
    return ok and ids or nil
end
-- The language balance in use (pinned, automatic, or the older setting).
function Exposure:currentWeights()
    local active=Core.activeLanguages(self.options)
    local ok,plan=pcall(self.pagePlan,self,active)
    if ok and next(plan.weights or {}) then return plan.weights end
    return self.options.weights
end
-- Phrases and sentences per active language.
function Exposure:currentLevels()
    local out={}
    for _,code in ipairs(Core.activeLanguages(self.options)) do
        if self.knowledge then
            local ok,phrases,sentences=pcall(Auto.levels,self.knowledge,code,self.options,nil,self:knownBesides(code))
            out[code]={phrases=ok and phrases==true or false,sentences=ok and sentences==true or false}
        else
            out[code]={phrases=self:phrasesOn(code),sentences=Sentences.on(self,code)}
        end
    end
    return out
end
-- What the relay needs to steer the words it prepares: the pace, the words per page and the levels. (The known words travel as
-- the journal's events and the kept-in-English words in the snapshot's `excluded`.)
function Exposure:learnerProfile()
    local profile={pace={},density={},levels=self:currentLevels()}
    if self.knowledge then
        local pace=self.knowledge:pace(os.time())
        profile.pace={words_per_page=pace.words_per_page,sec_per_page=pace.sec_per_page,pages_per_day=pace.pages_per_day}
    end
    for _,code in ipairs(Core.activeLanguages(self.options)) do profile.density[code]=self:languageDensity(code) end
    return profile
end
function Exposure:checkpoint(manual)
    if not self.client or not self.supported or self.closed then return end
    if self.knowledge then self.knowledge:flush() end
    -- Wi-Fi known off: an automatic sync stops before using the page, so none
    -- is captured (the minute timer asks every minute while offline).
    if not manual and self.client:isKnownOffline() then return self.client:checkpoint(nil,false) end
    local ok,snapshot=pcall(self.snapshot,self)
    if ok then self.client:checkpoint(snapshot,manual)
    elseif manual then self:message("Could not capture this page. Your reading position is still saved by KOReader.") end
end
-- A sync's answer: newer shared settings, then (never while the reader is mid-gesture) a newer
-- position from another device, else the Hardcover position.
function Exposure:receiveProgress(response,sent)
    if self.closed then return end
    if type(response.settings)=="table" then pcall(self.applySharedSettings,self,response.settings) end
    if type(response.languages)=="table" then pcall(self.receiveLanguages,self,response.languages[1] and {languages=response.languages} or response.languages) end
    if type(response.position)=="table" then
        local offer=type(response.superseded_mine)=="table" and response.superseded_mine or nil
        if self:applyPosition(response.position,sent,nil,{force=offer~=nil,offer=offer}) then return end
    end
    return self:receiveIncoming(response,sent)
end
function Exposure:canJump()
    local ok,busy=pcall(function()
        local hl=self.ui.highlight
        if hl and (hl.hold_pos or hl.selected_text) then return true end
        local top=UIManager:getTopmostVisibleWidget()
        if top and top~=self.ui and top~=self.ui.dialog and top.name~="ReaderUI" then return true end
        return false
    end)
    return ok and not busy or not ok
end
-- Move the reader to a position: its anchor, else its excerpt, else its percentage. Returns how, or nil.
function Exposure:gotoPosition(position)
    local doc,rolling=self.ui.document,self.ui.rolling
    local ok,how=pcall(function()
        if pcall(function() return doc:isXPointerInDocument(position.xpointer) end) and doc:isXPointerInDocument(position.xpointer) then
            rolling:onGotoXPointer(position.xpointer);return "xpointer"
        end
        if type(position.excerpt)=="string" and #position.excerpt>=20 then
            local hits=doc:findText(position.excerpt:sub(1,60),0,0,true,-1,false,1)
            local first=type(hits)=="table" and (hits[1] or hits)
            local anchor=type(first)=="table" and first.start
            if type(anchor)=="string" then rolling:onGotoXPointer(anchor);return "excerpt" end
        end
        if type(position.percent)=="number" and position.percent>=0 and position.percent<=1 then
            rolling:onGotoPercent(position.percent*100);return "percent"
        end
    end)
    return ok and how or nil
end
-- Where a position is, for people: the page when known, else the percentage.
function Exposure:placeOf(position)
    if tonumber(position.page) then return "p."..math.floor(tonumber(position.page)) end
    return string.format("%d%%",math.floor((tonumber(position.percent) or 0)*100+0.5))
end
-- This device's own position lost to another device's reading that happened at the same time (neither knew
-- about the other) and the reader has moved to the winner: offer to go back to where they were here.
function Exposure:offerSuperseded(mine,from)
    local ok,ConfirmBox=pcall(require,"ui/widget/confirmbox")
    if not ok then return end
    local where=self:placeOf(mine)
    UIManager:show(ConfirmBox:new{
        text="Continued from "..from..".\nYou were on "..where.." here. Go back?",
        ok_text="Go back",cancel_text="Stay",timeout=30,
        ok_callback=function()
            if self.closed then return end
            -- A deliberate move, so (unlike a sync's jump) it is a page turn: it is newer than what it came from.
            if self:gotoPosition(mine) then pcall(self.checkpoint,self,false) end
        end})
end
-- Continue where another device was. `extra.force`: the relay says this device's own position lost to a concurrent
-- one, so follow even though the other read_at is older; `extra.offer`: that position of this device, to offer going back.
-- Returns true when handled (jumped, or deferred).
function Exposure:applyPosition(position,sent,tries,extra)
    local doc=self.ui.document
    if not doc or type(position.xpointer)~="string" then return false end
    extra=extra or {}
    local theirs=tonumber(position.read_at) or 0
    if theirs<=self:readAt() and not extra.force then return false end
    -- The reader moved on while the sync ran: their own newer turn wins.
    if sent and sent.xpointer and doc:getXPointer()~=sent.xpointer then return false end
    if not self:canJump() then
        tries=(tries or 0)+1
        if tries<=10 then UIManager:scheduleIn(3,function()
            if not self.closed then pcall(self.applyPosition,self,position,nil,tries,extra) end
        end) end
        return true
    end
    local name=type(position.name)=="string" and position.name~="" and position.name or "your other device"
    local here=doc:getXPointer()==position.xpointer
    if not here then
        -- A jump is not a page turn: it must not look newer than the position it came from.
        self.jump_quiet_until=os.clock()+3
        if not self:gotoPosition(position) then return false end
    end
    -- Never back in time (a concurrent loser may be newer than the winner it follows), and from now on this
    -- device knows of that position.
    self.options.read_at=math.max(self:readAt(),theirs)
    self:learnPosition(position)
    self:save()
    if type(extra.offer)=="table" and not here then self:offerSuperseded(extra.offer,name)
    elseif not here then UIManager:show(InfoMessage:new{text="Continued from "..name,timeout=3}) end
    return true
end
function Exposure:receiveIncoming(response,sent)
    local incoming,binding=response.incoming,response.binding
    if type(incoming)~="table" or type(binding)~="table"
        or type(incoming.expected_value)~="table" or type(incoming.target)~="table" then return end
    -- A page turn during network work always wins over the older request.
    if self.ui.document:getXPointer()~=sent.xpointer then return end
    local function value(s)
        if s.status=="finished" then return {status="finished"} end
        return {status=s.status,page=binding.pages_verified and s.page or nil,
            percent=not binding.pages_verified and math.floor(s.percent*100+0.5) or nil}
    end
    local now=value(self:snapshot());local expected=incoming.expected_value
    if now.status~=expected.status or now.page~=expected.page or now.percent~=expected.percent then return end
    local target=incoming.target
    if target.status~="reading" and target.status~="finished" then return end
    self.options.before_reading_sync={xpointer=sent.xpointer,summary=self.ui.doc_settings:readSetting("summary",{}),command=incoming.id}
    self:save()
    if target.status=="reading" then
        if binding.pages_verified then
            local anchor
            for _,entry in ipairs(self.ui.document:getPageMap() or {}) do
                if tonumber(entry.label)==target.page then anchor=entry.xpointer;break end
            end
            if not anchor then self.client.message="That Hardcover page is not in this edition.";return end
            self.ui.rolling:onGotoXPointer(anchor)
        elseif type(target.percent)=="number" and target.percent>=0 and target.percent<=100 then
            self.ui.rolling:onGotoPercent(target.percent)
        else return end
    end
    local summary=self.ui.doc_settings:readSetting("summary",{})
    summary.status=target.status=="finished" and "complete" or "reading"
    self.ui.doc_settings:saveSetting("summary",summary)
    self.ui.rolling:onSaveSettings()
    self.ui.doc_settings:flush()
    local applied=self:snapshot();local checked=value(applied)
    if checked.status==target.status and checked.page==target.page and checked.percent==target.percent then
        self.options.pending_reading_ack={command_id=incoming.id,snapshot=applied}
        self:save();self:checkpoint(false)
    else self.client.message="Position moved; Hardcover still needs to confirm it." end
end

function Exposure:status()
    if not self.supported then return "Inline exposure currently supports reflowable books only." end
    if self.fault then return self.fault end
    if #Core.activeLanguages(self.options)==0 then return "English only. Switch a learning language on to enable exposure." end
    local display=""
    if self.ui.view.view_mode~="page" then
        display="\nSwitch View Mode to page to show translations."
    elseif self.display_stats then
        display=string.format("\nThis page: %d matching occurrences, %d displayed.",
            self.display_stats.matched or 0,self.display_stats.drawn or 0)
        if (self.display_stats.fit_rejected or 0)>0 then display=display.." Some translations are too wide for their word spaces." end
    end
    local lines={}
    local packs=self:activePacks()
    for _,code in ipairs(Core.activeLanguages(self.options)) do
        local pack=packs[code]
        lines[#lines+1]=Core.labels[code]..": "..(pack and
            (pack.prepared_sections.."/"..pack.total_sections.." passages; "..pack.count.." prepared occurrences")
            or "not prepared yet; tap Sync")
    end
    return table.concat(lines,"\n") .. display .. "\n\n"
        .. "Translations use the sentence context and work offline. Tap a translated word for its meaning. "
        .. "The exposure limit is shared across enabled languages. Zero exposure restores English. "
        .. "Words use the book font and size; translations too wide to fit stay English. "
        .. Exposure.readingHelp()
        .. "With Studied words only, complete a chapter quiz or mark a word known before it appears in the book. "
        .. "Page mode is required; highlights and links retain their original text."
end

-- "<Language> defaults to the word followed by its <reading> in parentheses." for each language with a reading aid.
function Exposure.readingHelp()
    local out={}
    for _,code in ipairs(Core.languages) do
        local reading=Core.registry[code].reading
        if reading then out[#out+1]=Core.labels[code].." defaults to the word followed by its "..reading.." in parentheses. " end
    end
    return table.concat(out)
end

-- Chapter study: Auto offers it when there is something worth studying;
-- 'off' and 'require' are overrides (study_plan decides, including older settings).
function Exposure:studyMode()
    local ok,mode=pcall(function() return require('study_plan').mode(self.options) end)
    mode=ok and mode or 'auto'
    return mode=='auto' and 'offer' or mode
end
function Exposure:setStudyMode(mode)
    if mode~='off' and mode~='offer' and mode~='require' then return end
    self.options.overrides=self.options.overrides or {}
    self.options.overrides.chapter_study=mode~='offer' and mode or nil
    self.options.study_enabled,self.options.anki_required=nil,nil
    self:save()
    if self.chapter_study then self.chapter_study:cancel() end
end
function Exposure:learningSummary()
    local active=Core.activeLanguages(self.options)
    if #active==0 or self:densityOff() then return 'English only' end
    local names={};for _,code in ipairs(active) do names[#names+1]=Core.labels[code] end
    local pinned=type((self.options.overrides or {}).density)=='number'
    return table.concat(names,' + ')..(pinned and ' · ' or ' · Auto, now ')..self:effectiveDensity()..'/page'
        ..(self.options.studied_only and ' · studied only' or '')
end
function Exposure:offlineSummary()
    if #Core.activeLanguages(self.options)==0 or self:densityOff() then return 'Learning is off. Your saved words are kept.' end
    local found,missing=false,false
    for _,code in ipairs(Core.activeLanguages(self.options)) do
        if self:activePacks()[code] then found=true else missing=true end
    end
    if not found then return 'Sync to download vocabulary for these languages.' end
    if missing then return 'Some languages need Sync. Downloaded words work offline.' end
    if self.fault then return 'Translations paused. See Learn › More › Sync & status.' end
    if self.ui.view.view_mode~='page' then return 'Use page view to display translations.' end
    local n=self.display_stats and self.display_stats.drawn
    return n and (n..' translations on this page · vocabulary saved offline')
        or 'Downloaded vocabulary is available offline.'
end
-- Standard KOReader menu (Tools -> Language exposure), so the plugin works out
-- of the box on stock KOReader (Kindle, Kobo, PocketBook, Android, macOS, Linux)
-- without any custom shell or patches.
function Exposure:addToMainMenu(menu_items)
    local language_items={}
    for _,code in ipairs(Core.languages) do
        local lang_code=code
        language_items[#language_items+1]={
            text=Core.labels[lang_code] or lang_code,
            checked_func=function() return Core.enabled(lang_code) end,
            callback=function() self:toggleLanguage(lang_code) end,
            keep_menu_open=true,
        }
    end
    local reading_aid_items={}
    for _,code in ipairs(Core.languages) do
        local reg=Core.registry[code]
        if reg and reg.reading then
            local lang_code=code
            local aid=reg.reading:gsub("^%l",string.upper)
            local mode_items={}
            for _,m in ipairs({
                {id="both",label="Word + "..aid},
                {id="text",label="Word only"},
                {id="reading",label=aid.." only"},
            }) do
                local mode_id=m.id
                mode_items[#mode_items+1]={
                    text=m.label,
                    radio=true,
                    checked_func=function() return Core.readingMode(self.options,lang_code)==mode_id end,
                    callback=function()
                        self.options.reading_display=self.options.reading_display or {}
                        self.options.reading_display[lang_code]=mode_id
                        self:save()
                        if self.engine_hooked then pcall(self.engineRefresh,self) end
                    end,
                }
            end
            reading_aid_items[#reading_aid_items+1]={
                text=(Core.labels[lang_code] or lang_code).." ("..aid..")",
                sub_item_table=mode_items,
            }
        end
    end
    local sub_items={
        {
            text_func=function()
                local names={}
                for _,code in ipairs(Core.activeLanguages(self.options)) do
                    names[#names+1]=Core.labels[code] or code
                end
                return #names>0 and ("Languages ("..table.concat(names,", ")..")") or "Languages (Off)"
            end,
            sub_item_table=language_items,
        },
        {
            text_func=function()
                local ov=(self.options.overrides or {}).density
                if ov==0 then return "Words per page (Off)" end
                if type(ov)=="number" then return "Words per page ("..tostring(ov)..")" end
                return "Words per page (Auto: "..tostring(self:effectiveDensity())..")"
            end,
            sub_item_table={
                {
                    text="Auto (adapts as you read)",
                    radio=true,
                    checked_func=function() return (self.options.overrides or {}).density==nil end,
                    callback=function()
                        self.options.overrides=self.options.overrides or {}
                        self.options.overrides.density=nil
                        self:save()
                        if self.engine_hooked then pcall(self.engineRefresh,self) end
                    end,
                },
                {
                    text="Off (English only)",
                    radio=true,
                    checked_func=function() return (self.options.overrides or {}).density==0 end,
                    callback=function() self:setDensity(0) end,
                },
                {
                    text="Set words per page…",
                    callback=function()
                        UIManager:show(SpinWidget:new{
                            title_text="Words per page",
                            value=self:effectiveDensity(),
                            value_min=0,
                            value_max=30,
                            value_step=1,
                            default_value=6,
                            ok_text="Set",
                            callback=function(spin) self:setDensity(spin.value) end,
                        })
                    end,
                },
            },
        },
        {
            text_func=function()
                local lv=Core.levelOverride(self.options)
                return "Phrases & sentences ("..(lv=="on" and "On" or lv=="off" and "Off" or "Auto")..")"
            end,
            sub_item_table={
                {
                    text="Auto",
                    radio=true,
                    checked_func=function() return Core.levelOverride(self.options)==nil end,
                    callback=function()
                        self.options.overrides=self.options.overrides or {}
                        self.options.overrides.levels=nil
                        self.options.phrases=nil
                        self:save()
                        if self.engine_hooked then pcall(self.engineRefresh,self) end
                    end,
                },
                {
                    text="On",
                    radio=true,
                    checked_func=function() return Core.levelOverride(self.options)=="on" end,
                    callback=function()
                        self.options.overrides=self.options.overrides or {}
                        self.options.overrides.levels="on"
                        self:save()
                        if self.engine_hooked then pcall(self.engineRefresh,self) end
                    end,
                },
                {
                    text="Off (single words only)",
                    radio=true,
                    checked_func=function() return Core.levelOverride(self.options)=="off" end,
                    callback=function()
                        self.options.overrides=self.options.overrides or {}
                        self.options.overrides.levels="off"
                        self:save()
                        if self.engine_hooked then pcall(self.engineRefresh,self) end
                    end,
                },
            },
        },
    }
    for _,item in ipairs(reading_aid_items) do sub_items[#sub_items+1]=item end
    sub_items[#sub_items+1]={
        text_func=function()
            local due=Study.dueCount(self.review_cards,self.options,self.familiar)
            return due>0 and ("Study & review ("..tostring(due).." due)") or "Study & review"
        end,
        callback=function() self:reviewWords() end,
        separator=true,
    }
    sub_items[#sub_items+1]={
        text="At chapter breaks",
        sub_item_table={
            {text="Offer study",radio=true,checked_func=function() return self:studyMode()=="offer" end,callback=function() self:setStudyMode("offer") end},
            {text="Don't offer",radio=true,checked_func=function() return self:studyMode()=="off" end,callback=function() self:setStudyMode("off") end},
            {text="Require study",radio=true,checked_func=function() return self:studyMode()=="require" end,callback=function() self:setStudyMode("require") end},
        },
    }
    sub_items[#sub_items+1]={
        text="Show words on sleep screen",
        checked_func=function() return self.settings:readSetting("sleep_word")~=false end,
        callback=function()
            local on=self.settings:readSetting("sleep_word")==false
            self.settings:saveSetting("sleep_word",on)
            pcall(self.updateSleepWord,self)
            pcall(function() self.settings:flush() end)
        end,
        keep_menu_open=true,
        separator=true,
    }
    sub_items[#sub_items+1]={
        text="Status & offline packs",
        callback=function() self:message(self:status()) end,
    }
    sub_items[#sub_items+1]={
        text_func=function()
            if self.client and self.client.config then
                return self.client:isRunning() and "Syncing…" or "Sync now"
            end
            return "Offline mode (sync optional)"
        end,
        callback=function()
            if self.client and self.client.config then
                self:checkpoint(true)
                self:message(self.client:status())
            else
                self:message("Language Exposure works offline using built-in starter words and local book packs in settings/languageexposure/packs/.\n\nOptional sync can be enabled by placing your relay URL and token in settings/languageexposure-relay.json.")
            end
        end,
    }
    menu_items.languageexposure={
        text="Language exposure",
        sorting_hint="tools",
        sub_item_table=sub_items,
    }
end
-- Open the custom shell tab when installed; otherwise fall back cleanly on stock KOReader.
function Exposure:showLanguages()
    local ok,rm=pcall(require,'reader_menu')
    if ok and rm and rm.open then rm.open(self.ui,'reading_learn') else self:message(self:status()) end
end
function Exposure:showStudy()
    local ok,rm=pcall(require,'reader_menu')
    if ok and rm and rm.open then rm.open(self.ui,'reading_learn') else self:reviewWords() end
end
function Exposure:showText()
    local ok,rm=pcall(require,'reader_menu')
    if ok and rm and rm.open then rm.open(self.ui,'reading_text') end
end

return Exposure
