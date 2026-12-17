-- Small conveniences around reading: words on the sleep screen, and a
-- heads-up when Amazon downloads are stuck.
local Core=require('exposure_core')
local X={}

-- Sleep screen: up to three words for the card at the top of the sleep
-- screen (sleep_screen.lua draws it): due words first, soonest first, then
-- what was studied most recently.
function X.pickWords(cards,active,now,n)
    local list={}
    for _,c in pairs(cards or {}) do
        if active[c.language] and type(c.text)=='string' and type(c.word)=='string' and c.studied~=false
            and c.text:lower()~=c.word:lower() then
            local due=c.due or 0
            list[#list+1]={card=c,score=due<=now and due or now+due}
        end
    end
    table.sort(list,function(a,b)
        if a.score~=b.score then return a.score<b.score end
        return a.card.text<b.card.text
    end)
    local out={}
    for i=1,math.min(n or 3,#list) do
        local c=list[i].card
        out[i]={language=c.language,label=Core.labels[c.language] or c.language,text=c.text,
            reading=c.reading or c.pinyin,word=c.word,due=(c.due or 0)<=now}
    end
    return out
end

-- Store the words for the sleep screen (G_reader_settings, read by the
-- patch), or clear them. KOReader's own sleep message, which older versions
-- used for the word, is put back as it was.
X.WORDS_KEY='languageexposure_sleep_words'
function X.applySleepWords(G,settings,items,enabled)
    local backup=settings:readSetting('sleep_word_backup')
    if backup then
        -- A list, not a table of values: nil (never set) must be removed too.
        for _,pair in ipairs({{'screensaver_show_message','show'},{'screensaver_message','message'},
            {'screensaver_message_vertical_position','position'}}) do
            local value=backup[pair[2]]
            if value==nil then G:delSetting(pair[1]) else G:saveSetting(pair[1],value) end
        end
        settings:delSetting('sleep_word_backup')
    end
    if enabled and items and #items>0 then
        G:saveSetting(X.WORDS_KEY,{items=items})
        return true
    end
    G:delSetting(X.WORDS_KEY)
    return false
end

-- Amazon's own downloads stall while KOReader is open.
function X.stalledDownloads(list,dir)
    local n=0
    for _,name in ipairs(list(dir) or {}) do if name:match('_EBOK%.partial$') then n=n+1 end end
    return n
end

return X
