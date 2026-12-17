-- How far this book reads with translations offline. Each words pack says
-- which stretches of the book its prepared passages cover ([from, to] shares
-- of the book's words); the relay prepares the reading window at once and the
-- rest of the book in a batch that arrives within a day. Pure logic: main.lua
-- supplies the packs, the position and the last sync's report.
local O={}
O.WARN=0.02            -- warn this close (share of the book) to the end of what is ready
local SLACK=0.002      -- page positions and word shares differ a little

-- Coverage as given by the relay, checked: sorted, non-overlapping, within 0–1.
function O.clean(coverage)
    if type(coverage)~='table' or #coverage>5000 then return nil end
    local out,last={},0
    for _,r in ipairs(coverage) do
        if type(r)~='table' or type(r[1])~='number' or type(r[2])~='number'
            or r[1]<last or r[2]<=r[1] or r[2]>1 then return nil end
        out[#out+1]={r[1],r[2]};last=r[2]
    end
    return out
end

-- Where the prepared stretch holding position p ends (nil: p is not prepared).
function O.readyUntil(coverage,p)
    for _,r in ipairs(coverage or {}) do
        if p>=r[1]-SLACK and p<r[2]+SLACK then return r[2] end
    end
    return nil
end

-- Share of the book prepared.
function O.share(coverage)
    local n=0
    for _,r in ipairs(coverage or {}) do n=n+(r[2]-r[1]) end
    return n
end

-- Across the active languages' packs: how far the reader can go from p, the
-- share of the whole book ready, and whether every language is complete.
-- Languages without a pack (or an older pack without coverage) count as unknown.
function O.reach(packs,active,p)
    local reach,share,complete,known=1,1,true,false
    for _,code in ipairs(active) do
        local pack=packs[code]
        local coverage=pack and pack.coverage
        if pack and coverage then
            known=true
            reach=math.min(reach,O.readyUntil(coverage,p) or p)
            share=math.min(share,O.share(coverage))
            complete=complete and pack.complete==true
        else complete=false end
    end
    if not known then return nil end
    return {reach=reach,share=share,complete=complete}
end

local function pct(x) return math.floor(x*100+0.5)..'%' end

-- The warning to show once per prepared end, or nil. state: the book's
-- options table (remembers the end already warned about).
function O.warning(state,r,p,offline)
    if not r or r.complete or r.reach>=0.999 then return nil end
    if r.reach-p>O.WARN then return nil end
    local key=string.format('%.3f',r.reach)
    if state.offline_warned==key then return nil end
    state.offline_warned=key
    local preparing=type(offline)=='table' and offline.status=='preparing'
    if r.reach<=p then
        return 'This part of the book has no translations yet.'
            ..(preparing and ' The rest of the book is being prepared; sync again later.' or ' Sync to prepare it.')
    end
    return 'Translations are ready up to '..pct(r.reach)..' of this book.'
        ..(preparing and ' The rest is being prepared; sync again later today.' or ' Sync before reading on to prepare more.')
end

-- One line for Learn and the sync report.
function O.summary(r,offline)
    local status=type(offline)=='table' and offline.status
    if r and r.complete then return 'whole book ready offline' end
    if status=='preparing' then return 'rest of the book arriving (within a day)' end
    if r then return pct(r.share)..' of the book ready offline' end
    return nil
end

-- What the last sync said about the whole book, for the sync report.
function O.syncLine(offline)
    if type(offline)~='table' then return nil end
    if offline.status=='preparing' then
        return 'The rest of the book is being prepared for reading offline; it arrives within a day.'
    elseif offline.status=='needs_attention' and type(offline.message)=='string' then
        return 'Whole-book preparation: '..offline.message
    end
    return nil
end

return O
