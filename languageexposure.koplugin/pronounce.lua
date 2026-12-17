-- Pronunciation hints (IPA), offline, for every language whose registry entry names an `ipa_file` (dict_fr_ipa.lua
-- in the plug-in folder: tools/build_pronunciation.py, from Lexique 3.83) and has sound rules (pronounce_rules.lua).
-- A language without either gets no hint: off through data. One sorted line per form, "form<TAB>ipa", found by
-- binary search like translation_dict.lua.
-- P.text turns a card's text ("l’homme", "les amis", "avaient abandonné")
-- into "/lɔm/", "/le.z‿a.mi/", "/a.vɛ a.bɑ̃.do.ne/": elided words join the next
-- one, and the liaisons that are always made are shown. nil when any word is
-- missing: a partial hint would mislead.
local Book=require('source_book')
local Languages=require('languages')
local Rules=require('pronounce_rules')
local P={files={},cache={}}

-- The IPA file and sound rules of a language, or nil when it has none.
local function setup(code)
    local reg=Languages.by_code[code]
    local rules=Rules[code]
    if reg and reg.ipa_file and rules then return reg.ipa_file,rules end
end
local function open(dir,code)
    local file=setup(code);if not file then return nil end
    local path=dir..'/'..file
    local cached=P.files[path]
    if cached~=nil then return cached or nil end
    local f=io.open(path,'rb')
    if not f then P.files[path]=false;return nil end
    cached={f=f,size=f:seek('end')};P.files[path]=cached
    return cached
end
function P.close()
    for path,c in pairs(P.files) do if c then pcall(c.f.close,c.f) end;P.files[path]=nil end
    P.cache={}
end
local function lineAfter(f,pos)
    f:seek('set',pos)
    if pos>0 then f:read('*l') end
    return f:read('*l')
end
-- The header comment sorts first, the "~" footer last; keys compare as bytes.
local function before(line,key)
    if not line then return false end
    local k=line:match('^([^\t]*)\t')
    if not k then return line:sub(1,1)~='~' end
    return k<key
end

-- One normalized word of language `code` (lowercase, accents kept) → IPA, or nil.
function P.word(dir,code,word)
    if type(dir)~='string' or type(word)~='string' or word=='' or word:find('[%s\t]') then return nil end
    local key=word:gsub('œ','oe'):gsub('æ','ae')
    local d=open(dir,code);if not d then return nil end
    local lo,hi=0,d.size
    while lo<hi do
        local mid=math.floor((lo+hi)/2)
        if before(lineAfter(d.f,mid),key) then lo=mid+1 else hi=mid end
    end
    local line=lineAfter(d.f,lo)
    if line and line:sub(1,#key+1)==key..'\t' then return line:sub(#key+2) end
    return nil
end

-- Words of a text with what came before each: {w=word, elided=true} for
-- "l" in "l’homme". Hyphens and spaces separate; apostrophes elide.
local function parts(code,text)
    local out={}
    for chunk in tostring(text or ''):gsub('’',"'"):gmatch("[^%s%-]+") do
        local pieces={}
        for piece in (chunk.."'"):gmatch("([^']*)'") do pieces[#pieces+1]=piece end
        for i,piece in ipairs(pieces) do
            local words=Book.words(code,piece)
            for j,w in ipairs(words) do
                out[#out+1]={w=w,elided=(i<#pieces and j==#words) or nil}
            end
        end
    end
    return out
end

function P.text(dir,code,text)
    local _,rules=setup(code)
    if not rules then return nil end
    if type(text)~='string' or text=='' then return nil end
    local ck=(dir or '')..'\0'..code..'\0'..text
    local hit=P.cache[ck]
    if hit~=nil then return hit or nil end
    local list=parts(code,text)
    local spoken,prefix,prev={},'',nil
    for _,p in ipairs(list) do
        if p.elided and rules.elide[p.w] then
            prefix=prefix..rules.elide[p.w];prev=nil
        else
            local ipa=P.word(dir,code,p.w)
            if not ipa then P.cache[ck]=false;return nil end
            if prev and rules.liaison[prev] and prefix=='' and p.w:match(rules.vowel) then
                spoken[#spoken]=spoken[#spoken]..'.'..rules.liaison[prev]..'‿'..ipa
            else
                spoken[#spoken+1]=prefix..ipa
            end
            prefix,prev='',p.w
        end
    end
    if #spoken==0 then P.cache[ck]=false;return nil end
    local out='/'..table.concat(spoken,' ')..'/'
    P.cached=(P.cached or 0)+1
    if P.cached>500 then P.cache,P.cached={},1 end
    P.cache[ck]=out
    return out
end

-- Speech, on macOS only (KOReader for macOS): the registry's `mac_voice` for the language through the system `say`.
-- A language without a voice, a voice this Mac does not have installed (`say -v` would silently use another one),
-- or any other device (the Kindle) has no speech and no button: off through data.
local SAY='/usr/bin/say'
-- The installed voice names, asked once (`say -v '?'`: "Name   xx_XX   # sample"); an empty set when the list cannot be read.
function P.installedVoices()
    if P.voices then return P.voices end
    local list,out={},{}
    local lines=P.lister and P.lister() or (function()
        local h=io.popen(SAY.." -v '?' 2>/dev/null");if not h then return {} end
        local t={};for line in h:lines() do t[#t+1]=line end;h:close();return t
    end)()
    for _,line in ipairs(lines) do
        local name=line:match('^(.-)%s+%a%a%a?[_%-]%w+%s+#') or line:match('^(.-)%s+%a%a%a?[_%-]%w+%s*$')
        if name and name~='' then list[name]=true end
    end
    for name in pairs(list) do out[name]=true end
    P.voices=out
    return out
end
function P.voice(code)
    if (P.os or jit.os)~='OSX' then return nil end
    local reg=Languages.by_code[code]
    local voice=reg and reg.mac_voice
    if type(voice)~='string' or voice=='' or voice:find("[%c']") then return nil end
    if P.installedVoices()[voice] then return voice end
end
local function quote(text) return "'"..text:gsub("'","'\\''").."'" end
-- The first `max` bytes of `text`, cut on a UTF-8 character boundary.
local function clip(text,max)
    if #text<=max then return text end
    local cut=max
    while cut>0 do
        local b=text:byte(cut+1)
        if b<0x80 or b>=0xC0 then break end
        cut=cut-1
    end
    return text:sub(1,cut)
end
-- Speaks `text` in the language's voice without blocking the reader; false when there is no voice or nothing to say.
function P.speak(code,text,run)
    local voice=P.voice(code)
    if not voice or type(text)~='string' or not text:find('%S') then return false end
    local cmd=SAY..' -v '..quote(voice)..' -- '..quote(clip(text,200))..' >/dev/null 2>&1 &'
    return (run or os.execute)(cmd)~=false
end

return P
