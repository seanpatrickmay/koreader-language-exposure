-- Reading a book written in one of the registry's languages ("reverse" packs from the relay, the `helped` mode). The
-- page stays in that language; words the reader does not know yet get a small English overlay, and words they are
-- learning or know stay as they are (practice, and reading review for studied cards). Same knowledge keys as
-- English books (english|le port), so everything learned carries over both ways.
--
-- Every language is the same class: letters come from the registry entry's `letters` ranges, `reverse_pack` says
-- whether the language has the mode at all (a language without it reads as a plain book), and a word is whatever
-- the relay's normalization calls one: letters only, anything else (apostrophes, hyphens, guillemets) separates.
-- Lowercase: ASCII; U+00C0-U+00DE except U+00D7 -> +0x20; U+0152 -> U+0153; U+0178 -> U+00FF.
local Languages=require('languages')
local F={}

-- Code points of a UTF-8 string (invalid bytes become separators).
local function codepoints(s)
    local out,i,n={},1,#s
    while i<=n do
        local c=s:byte(i)
        local cp,len
        if c<0x80 then cp,len=c,1
        elseif c>=0xC2 and c<0xE0 and i+1<=n then cp,len=(c-0xC0)*64+(s:byte(i+1)-0x80),2
        elseif c>=0xE0 and c<0xF0 and i+2<=n then cp,len=((c-0xE0)*64+(s:byte(i+1)-0x80))*64+(s:byte(i+2)-0x80),3
        elseif c>=0xF0 and c<0xF5 and i+3<=n then cp,len=(((c-0xF0)*64+(s:byte(i+1)-0x80))*64+(s:byte(i+2)-0x80))*64+(s:byte(i+3)-0x80),4
        else cp,len=-1,1 end
        out[#out+1]=cp;i=i+len
    end
    return out
end
local function encode(cp)
    if cp<0x80 then return string.char(cp) end
    if cp<0x800 then return string.char(0xC0+math.floor(cp/64),0x80+cp%64) end
    return string.char(0xE0+math.floor(cp/4096),0x80+math.floor(cp/64)%64,0x80+cp%64)
end

-- A language's letters: the registry's `letters` ("A-Za-zÀ-ÖØ-öø-ÿŒœŸ") as code point ranges. nil when the language
-- has no reverse mode (`reverse_pack` false) or no letters: the mode is off through data.
local ranges={}
local function lettersOf(code)
    local hit=ranges[code]
    if hit~=nil then return hit or nil end
    local entry=Languages.by_code[code]
    local list=false
    if entry and entry.reverse_pack==true and type(entry.letters)=='string' and entry.letters~='' then
        list={}
        local cps,i=codepoints(entry.letters),1
        while i<=#cps do
            if cps[i+1]==45 and cps[i+2] then list[#list+1]={cps[i],cps[i+2]};i=i+3 else list[#list+1]={cps[i],cps[i]};i=i+1 end
        end
    end
    ranges[code]=list
    return list or nil
end
--- Does this language have the source-book (reverse pack) mode? Data: the registry's `reverse_pack`.
function F.enabled(code) return lettersOf(code)~=nil end
function F.letter(code,cp)
    for _,r in ipairs(lettersOf(code) or {}) do if cp>=r[1] and cp<=r[2] then return true end end
    return false
end
local function lowerCp(cp)
    if cp>=65 and cp<=90 then return cp+32 end
    if cp>=0xC0 and cp<=0xDE and cp~=0xD7 then return cp+32 end
    if cp==0x152 then return 0x153 end
    if cp==0x178 then return 0xFF end
    return cp
end

-- Normalized words of a text in language `code` ({} when the language has no source-book mode).
function F.words(code,text)
    local out,cur={},{}
    local function flush() if #cur>0 then out[#out+1]=table.concat(cur);cur={} end end
    for _,cp in ipairs(codepoints(text or '')) do
        if cp>=0 and F.letter(code,cp) then cur[#cur+1]=encode(lowerCp(cp)) else flush() end
    end
    flush()
    return out
end
-- One word, normalized, or nil when the text is not exactly one word of the language.
function F.word(code,text)
    local w=F.words(code,(tostring(text or '')):match('^%s*(.-)%s*$'))
    if #w~=1 then return nil end
    -- Not one word if anything but letters sat between (e.g. "l’homme" is two).
    local cps=codepoints((tostring(text)):match('^%s*(.-)%s*$'))
    for _,cp in ipairs(cps) do if cp<0 or not F.letter(code,cp) then return nil end end
    return w[1]
end
function F.context(code,text,before)
    local w,out=F.words(code,text),{}
    local first,last=1,math.min(6,#w)
    if before then first,last=math.max(1,#w-5),#w end
    for i=first,last do out[#out+1]=w[i] end
    return table.concat(out,' ')
end

local function stringOK(v,max,empty)
    return type(v)=='string' and #v<=max and (empty or #v>0) and not v:find('[%z\1-\31\127]')
end
-- A reverse entry as the relay writes it; nil when anything is off.
-- `code` is the pack's source language; the entry's own table is e[code] (its dictionary form and note).
function F.validEntry(code,e)
    local own=type(e)=='table' and e[code]
    return type(e)=='table' and F.enabled(code) and stringOK(e.id,64) and e.id:match('^[a-f0-9]+$') and stringOK(e.word,100) and e.word:match('^[a-z]+$')
        and stringOK(e.surface,100) and F.word(code,e.surface)==e.surface and stringOK(e.overlay,40)
        and stringOK(e.before,600,true) and stringOK(e.after,600,true) and F.context(code,e.before,true)==e.before
        and F.context(code,e.after,false)==e.after and stringOK(e.gloss,640) and type(own)=='table' and stringOK(own.text,240)
        and stringOK(own.note or '',800,true) and true or false
end

-- English help or the book's own language. Help on the first HELP_DAYS days a word is met
-- (Knowledge:helped counts them), and for a week after a long-press; then the
-- word is tried in its language. Words being learned, known or studied stay as they are.
F.HELP_DAYS=2
function F.needsHelp(k,key,card,known,now,lemma)
    if known then return false end
    if card and (card.ready==true or (card.ready==nil and (card.step or 0)>0)) then return false end
    if not k then return true end
    local s=k:get(key)
    if s and s.last_tap and now-s.last_tap<7*86400 then return true end
    -- Learned in any form (from English books too): the book's language.
    if k:learning(key,now,lemma) or k:recognised(key,now,lemma) or k:mastered(key,now,lemma) then return false end
    if not s then return true end
    return (s.help_days or 0)<F.HELP_DAYS
end

F.MAX_HELP=40   -- English overlays a page, at most

return F
