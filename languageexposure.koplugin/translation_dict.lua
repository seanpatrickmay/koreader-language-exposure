-- Offline English→<language> word lists, one per registry language that has one (dict_en_<code>.lua,
-- built from Wiktionary translation tables), used when
-- a long-pressed word isn't in the book's prepared vocabulary.
-- Each file is one sorted line per word, "word<TAB>json", found by a binary
-- search over byte offsets, so nothing is loaded into memory up front.
local Languages=require('languages')
local D={files={}}
local STOP={the=true,a=true,an=true,of=true,to=true,['and']=true,['or']=true,['in']=true,on=true,at=true,by=true,
    ['for']=true,with=true,from=true,as=true,is=true,be=true,it=true,its=true,that=true,this=true,one=true,
    someone=true,something=true,used=true,which=true,who=true,very=true,being=true,etc=true,any=true,other=true}

local function open(dir,code)
    local path=dir..'/dict_en_'..code..'.lua'
    local cached=D.files[path]
    if cached~=nil then return cached or nil end
    local f=io.open(path,'rb')
    if not f then D.files[path]=false;return nil end
    local size=f:seek('end')
    cached={f=f,size=size};D.files[path]=cached
    return cached
end

function D.close()
    for path,c in pairs(D.files) do if c then pcall(c.f.close,c.f) end;D.files[path]=nil end
end

-- The first whole line starting at or after byte `pos`.
local function lineAfter(f,pos)
    f:seek('set',pos)
    if pos>0 then f:read('*l') end
    return f:read('*l')
end
-- Keys are [a-z]+. The header comment line sorts first and the "~" footer last.
local function before(line,key)
    if not line then return false end
    local k=line:match('^([^\t]*)\t')
    if not k then return line:sub(1,1)~='~' end
    return k<key
end

-- The raw JSON for a word, or nil.
function D.raw(dir,code,word)
    if type(word)~='string' or not word:match('^[A-Za-z]+$') then return nil end
    local d=open(dir,code);if not d then return nil end
    local key=word:lower()
    local lo,hi=0,d.size
    while lo<hi do
        local mid=math.floor((lo+hi)/2)
        if before(lineAfter(d.f,mid),key) then lo=mid+1 else hi=mid end
    end
    local line=lineAfter(d.f,lo)
    if line and line:sub(1,#key+1)==key..'\t' then return line:sub(#key+2) end
    return nil
end

function D.senses(dir,code,word,decode)
    local raw=D.raw(dir,code,word);if not raw then return nil end
    local ok,senses=pcall(decode,raw)
    return ok and type(senses)=='table' and #senses>0 and senses or nil
end

local function words(text)
    local set={}
    for w in (text or ''):lower():gmatch('%a+') do if #w>2 and not STOP[w] then set[w]=true end end
    return set
end
-- The sense whose gloss shares words with the sentence ("bank" near "river"),
-- else the first (Wiktionary lists the main sense first).
function D.pick(senses,context)
    local near=words(context)
    local best,score=1,0
    for i,s in ipairs(senses) do
        local n=0
        for w in pairs(words(s[2])) do if near[w] then n=n+1 end end
        if n>score then best,score=i,n end
    end
    return best
end

-- (A language with a reading aid lists it as the second field; the others list a gender or nothing.)
local function shown(code,t) return Languages.by_code[code].reading and t[2]~='' and (t[1]..' '..t[2]) or t[1] end
-- A word-card entry (same shape as a pack entry) for one language.
function D.entry(word,code,senses,context)
    local i=D.pick(senses,context)
    local s=senses[i]
    local first=s[3][1]
    local t={text=first[1]}
    local reg=Languages.by_code[code]
    if reg.reading then t[reg.reading]=first[2]~='' and first[2] or nil
    else
        for _,g in ipairs(reg.genders) do if first[2]==g then t.gender=g end end
    end
    local also={}
    for j=2,#s[3] do also[#also+1]=shown(code,s[3][j]) end
    for j,other in ipairs(senses) do
        if j~=i and #also<4 then also[#also+1]=shown(code,other[3][1])..' ('..other[2]..')' end
    end
    if #also>0 then t.note='Also: '..table.concat(also,' · ') end
    local lemma=s[4]
    local gloss=s[2]
    if lemma and lemma:lower()~=word:lower() then gloss=lemma..': '..gloss end
    return {word=word:lower(),gloss=gloss,pos=s[1],lemma=lemma,dictionary=true,[code]=t}
end

-- {code=entry} for every active language the word lists list, and the first.
function D.match(dir,word,before_text,after_text,active,decode)
    local available,first={},nil
    local context=(before_text or '')..' '..(after_text or '')
    for _,code in ipairs(active) do
        local senses=D.senses(dir,code,word,decode)
        if senses then
            local ok,entry=pcall(D.entry,word,code,senses,context)
            if ok and entry then available[code]=entry;first=first or entry end
        end
    end
    return available,first
end

return D
