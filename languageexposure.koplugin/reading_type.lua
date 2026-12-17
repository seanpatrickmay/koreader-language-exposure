-- Use the reader's actual font file and effective size, not the UI font. A
-- translation that does not fit stays English instead of becoming tiny type.
local Typography={}
-- scale (optional): a smaller size of the same face, e.g. 0.9 for a sentence
-- that needs a little more room.
function Typography.face(document,Font,Screen,cre,scale)
    local name,pixels=document:getFontFace(),document:getFontSize()
    if type(name)~='string' or type(pixels)~='number' or pixels<1 then return end
    pixels=pixels*(scale or 1)
    local path,index=cre.getFontFaceFilenameAndFaceIndex(name)
    if not path then return end
    -- Font:getFace applies DPI scaling. Invert that mapping once so an
    -- already-scaled engine size is never scaled a second time.
    local best,delta
    for logical=1,200 do
        local diff=math.abs(Screen:scaleBySize(logical)-pixels)
        if not delta or diff<delta then best,delta=logical,diff end
        if diff==0 then break end
    end
    local face=Font:getFace(path,best,index)
    return face,name,pixels
end
return Typography
