-- Bold and italic of the English word a translation covers, read from the page
-- as drawn (the book's CSS is not available per word without slowing every
-- page turn). Pure functions over `ink(x,y)` (true for a dark pixel), so they
-- are tested on synthetic bitmaps.
--
-- Bold: vertical stems are thicker. The typical horizontal run of ink in the
-- English word is compared with the same in the regular the language rendering at
-- the same font and size.
-- Italic: stems lean (about 12°). Shearing the word back by that slant lines
-- its stems up, so its column profile gets sharper; upright text gets blurrier.
local S={}
S.BOLD_RATIO=1.35
S.SLANT=0.21          -- tan(12°)
S.ITALIC_GAIN=1.12

-- Median length of the horizontal ink runs (stem thickness, in pixels).
function S.stroke(ink,w,h)
    local runs={}
    for y=0,h-1 do
        local run=0
        for x=0,w do
            if x<w and ink(x,y) then run=run+1
            elseif run>0 then runs[#runs+1]=run;run=0 end
        end
    end
    if #runs<6 then return nil end
    table.sort(runs)
    return runs[math.floor((#runs+1)/2)]
end

-- Sharpness of the column profile after shearing by `slant` (x' = x + slant·(y − middle)).
local function sharpness(ink,w,h,slant)
    local cols,mid,total={},(h-1)/2,0
    for y=0,h-1 do
        local shift=math.floor(slant*(mid-y)+0.5)
        for x=0,w-1 do
            if ink(x,y) then
                local c=x+shift;cols[c]=(cols[c] or 0)+1;total=total+1
            end
        end
    end
    if total<20 then return nil end
    local sum=0;for _,n in pairs(cols) do sum=sum+n*n end
    return sum/total
end
-- Positive slant: the top of a stem sits to the right of its foot (italic).
function S.italic(ink,w,h)
    local upright,leaning=sharpness(ink,w,h,0),sharpness(ink,w,h,-S.SLANT)
    if not upright or not leaning then return false end
    return leaning>upright*S.ITALIC_GAIN
end

-- {bold=?, italic=?} for the original word; `regular` is the stem width of the
-- regular rendering (nil: bold is not judged).
function S.detect(ink,w,h,regular)
    local stem=S.stroke(ink,w,h)
    local bold=stem~=nil and regular~=nil and regular>0 and stem>=regular*S.BOLD_RATIO and stem-regular>=1
    return {bold=bold or false,italic=S.italic(ink,w,h)}
end

-- "b", "i", "bi" or nil: the key and markup of a style.
function S.code(style)
    if type(style)~='table' then return nil end
    local c=(style.bold and 'b' or '')..(style.italic and 'i' or '')
    return c~='' and c or nil
end

return S
