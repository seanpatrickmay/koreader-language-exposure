-- Small authored vocabulary bank, used only in a conservative noun pattern.
-- Ambiguous words such as bank, light, watch and right are deliberately absent.
local bank=require("simple_lexicon_data")
local determiners={a=true,an=true,the=true,my=true,his=true,her=true,their=true,our=true,this=true,that=true}
local followers={is=true,was=true,lay=true,sat=true,stood=true,fell=true,on=true,["in"]=true,beside=true,["and"]=true,["or"]=true,under=true}
local Lexicon={}
function Lexicon.has(word) return bank[word]~=nil end
function Lexicon.lookup(word,before,after)
    local e=bank[word]
    if not e or not determiners[(before or ""):match("([a-z]+)$")]
        or not followers[(after or ""):match("^([a-z]+)")] then return end
    local entry={id="simple-"..word,word=word,before=before,after=after,gloss=e.gloss}
    for code,translation in pairs(e) do
        if type(translation)=="table" then
            local copy={}
            for k,v in pairs(translation) do copy[k]=v end
            entry[code]=copy
        end
    end
    return entry
end
return Lexicon
