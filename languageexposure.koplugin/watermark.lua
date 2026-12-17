-- Watermarks: "the engine (or the relay) has folded everything of client c up to seq N".
-- One shared rule for the knowledge journal (journal_through) and the study answers (their own
-- through map: study seqs and journal seqs are different counters under the same client id).
-- Pure; used by knowledge_sync.lua and offline_study.lua (and later by plan 2's overlay).
--   W.advance(old,new)  per-client maximum: a watermark never goes down (an old or reordered response
--                       cannot move it back, and a damaged value is ignored).
--   W.after(rows,through,client)  the rows of `client` whose seq is above through[client] (all of them
--                       when it has none), in seq order: what is not folded yet and must be replayed.
local W={}

local function number(v) return type(v)=='number' and v==v and v>=0 and v~=math.huge and math.floor(v) or nil end

function W.advance(old,new)
    local out={}
    for client,seq in pairs(type(old)=='table' and old or {}) do
        if type(client)=='string' and number(seq) then out[client]=number(seq) end
    end
    for client,seq in pairs(type(new)=='table' and new or {}) do
        local n=type(client)=='string' and number(seq)
        if n and (out[client]==nil or n>out[client]) then out[client]=n end
    end
    return out
end

-- "<client>:<seq>" -> client, seq
function W.split(id)
    if type(id)~='string' then return nil end
    local client,seq=id:match('^(%x+):(%d+)$')
    return client,tonumber(seq)
end

function W.after(rows,through,client)
    local floor=number(type(through)=='table' and through[client]) or 0
    local out={}
    for _,row in ipairs(rows or {}) do
        local c,seq=W.split(row.id)
        if c==client and seq and seq>floor then out[#out+1]={seq=seq,row=row} end
    end
    table.sort(out,function(a,b) return a.seq<b.seq end)
    for i,x in ipairs(out) do out[i]=x.row end
    return out
end

return W
