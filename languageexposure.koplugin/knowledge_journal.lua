-- The knowledge event journal: every change to the known-words record
-- (knowledge.lua K:event) is kept here, durably, until the relay has it.
-- Several devices then build one shared record by replaying all their events.
--
-- Files (settings/languageexposure/):
--   knowledge-seg-NNNNNN.jsonl  the rows, in segments of about SEG_ROWS rows each, oldest first. Only the newest
--                            ("open") segment is appended to; a sealed segment is never rewritten, only deleted whole.
--   knowledge-journal.json   metadata, written atomically (safe_file) AFTER the segment it describes: the format
--                            version `v`, the client id, the next sequence number, sync status, the sent
--                            ranges and `segs`: {n, lo, hi, count, u (rows not yet sent), bytes, client} per segment.
--   knowledge-events.jsonl   a legacy-format MIRROR of the unsent rows (at most MIRROR_ROWS of the oldest, plus every row
--                            appended since it was last rewritten), kept so that a Kindle rolled back to update 48
--                            (which reads only this file and the meta's client and seq) finds its unsent
--                            rows and a next seq that cannot collide, and its own 6,000-row trim can drop nothing that is
--                            not also in a segment. It is rewritten with every meta save that follows an ack or a roll,
--                            so the meta's seq and the file together always cover the newest row. Rows an older build
--                            appends there are imported on the next open.
-- Event ids are "<client32hex>:<seq>". The client id is made up the first time the journal is created, and again
-- whenever its meta is lost (never the study answers' id with a seq that starts over: the relay would see two
-- different rows under one id). seq never repeats (it survives acknowledging everything).
--
-- Bounded memory: J.open decodes the meta and the open segment only (at most SEG_ROWS rows), however many rows the
-- Kindle holds; unsent(n) streams from the oldest segment that still has unsent rows, one segment at a time.
-- Never lossy for an unsent row. A row leaves the device only when its whole segment is sent (the ack marks it) AND
-- the engine has folded it (J:trimFolded(through): `through` is the engine's journal_through for this client), and
-- then the segment is deleted without rewriting anything. A Kindle that reaches Wi-Fi once in a couple of weeks keeps
-- every page it read: 12 weeks at 200 pages a day is about 23,000 rows in a dozen segments.
-- Safety valve (J:valve): the relay keeps every row it acked and the pipe resends from its own mark, so sent rows
-- may go on the ack alone when more than VALVE_SENT_ROWS sent rows are kept, or `through` has stood still behind rows the
-- relay holds for VALVE_STALL seconds (the clock starts when that is first seen, never from an old `through`). It never removes an unsent row, logs when it fires, and the check-in reports it.
local J={};J.__index=J
J.FORMAT=2              -- meta.v. Code that finds a LARGER number refuses to open the journal (never rewrites it)
J.SEG_ROWS=2000
J.MIRROR_ROWS=2000
J.MAX_EVENTS=6000       -- the size of update 48's file bound (warning level only here)
J.MAX_BYTES=6*1024*1024 -- warning level only
J.WARN_UNSENT=25000     -- the check-in warns from this many rows the relay does not have
J.VALVE_SENT_ROWS=5000
J.VALVE_STALL=7*86400
J.PARK_AGE=30*86400        -- a row the relay keeps refusing for a reason about the row itself moves to the parked file after this long
J.PARK_MAX_BYTES=1024*1024 -- the parked file's size (a row that does not fit stays where it is)

local function jsonlib() return require('json') end
local function safe() return require('safe_file') end
-- fsync an open file; false when it failed (safe_file.fsync). A safe_file without the call (a test's stub) cannot sync: true.
local function fsync(h) local f=safe().fsync;if f then return f(h) end return true end

local function readAll(path)
    local f=io.open(path,'rb');if not f then return nil end
    local data=f:read('*a');f:close();return data
end
local function exists(path) local f=io.open(path,'rb');if f then f:close();return true end return false end
local function split(id)
    if type(id)~='string' then return nil end
    local c,s=id:match('^(%x+):(%d+)$')
    return c,tonumber(s)
end
local function randomClient()
    local f=io.open('/dev/urandom','rb')
    local bytes=f and f:read(16);if f then f:close() end
    bytes=bytes or (tostring(os.time())..tostring(os.clock())..tostring({}))
    local hex=(bytes:gsub('.',function(c) return string.format('%02x',c:byte()) end))
    if #hex<32 then hex=hex..string.rep('0',32-#hex) end
    return hex:sub(1,32)
end

-- {lo,hi} ranges sorted and merged (touching ranges join).
function J.mergeRanges(list)
    table.sort(list,function(a,b) if a[1]~=b[1] then return a[1]<b[1] end return a[2]<b[2] end)
    local out={}
    for _,r in ipairs(list) do
        local last=out[#out]
        if last and r[1]<=last[2]+1 then if r[2]>last[2] then last[2]=r[2] end
        else out[#out+1]={r[1],r[2]} end
    end
    return out
end
local function inRanges(ranges,seq)
    for _,r in ipairs(ranges) do
        if seq<r[1] then return false end
        if seq<=r[2] then return true end
    end
    return false
end
local function ranges(self,client)
    if client==self.meta.client then return self.meta.sent end
    local f=self.meta.fsent;return f and f[client] or {}
end
local function cleanRanges(list)
    local ranges={}
    for _,r in ipairs(type(list)=='table' and list or {}) do
        if type(r)=='table' and tonumber(r[1]) and tonumber(r[2]) and r[1]<=r[2] then ranges[#ranges+1]={r[1],r[2]} end
    end
    return J.mergeRanges(ranges)
end

local function segPath(self,n) return string.format('%s/knowledge-seg-%06d.jsonl',self.dir,n) end

-- The rows of a file: {rows, bytes, clean}. A line that is not a row (a torn last line) makes it unclean.
local function readRows(path)
    local JSON=jsonlib()
    local data=readAll(path) or ''
    local rows,bytes,seen={},0,{}
    local clean=data=='' or data:sub(-1)=='\n'
    for line in data:gmatch('[^\n]+') do
        local okd,e=pcall(JSON.decode,line)
        if okd and type(e)=='table' and type(e.id)=='string' and type(e.op)=='string' and not seen[e.id] then
            seen[e.id]=true;rows[#rows+1]=e;bytes=bytes+#line+1
        else clean=false end
    end
    return rows,bytes,clean
end

-- Which clients' rows a file holds. A segment file is one client's rows.
local function describe(rows,bytes,client,sentRanges)
    local lo,hi,u
    u=0
    for _,e in ipairs(rows) do
        local _,seq=split(e.id)
        if seq then
            if not lo or seq<lo then lo=seq end
            if not hi or seq>hi then hi=seq end
            if not (sentRanges and inRanges(sentRanges,seq)) then u=u+1 end
        else u=u+1 end
    end
    return {lo=lo or 0,hi=hi or 0,count=#rows,u=u,bytes=bytes,client=client}
end

-- A meta that can be trusted to describe the journal: a client id, a seq, and (v 2) a segment list whose numbers are below next_seg.
local function metaConsistent(m)
    if type(m)~='table' or type(m.client)~='string' or not m.client:match('^%x+$') then return false end
    if tonumber(m.seq)==nil then return false end
    if (tonumber(m.v) or 1)>=2 then
        if type(m.segs)~='table' then return false end
        local top=0
        for _,d in ipairs(m.segs) do
            if type(d)~='table' or tonumber(d.n)==nil or tonumber(d.lo)==nil or tonumber(d.hi)==nil then return false end
            if d.n>top then top=d.n end
        end
        if tonumber(m.next_seg)==nil or m.next_seg<=top then return false end
    end
    return true
end

-- The meta a cut-off write left that is the journal's own: of the temp files that decode, the consistent ones first, then the one
-- with the highest seq (a later meta never has a lower one); the file time only breaks a tie (vfat times are coarse and a copy
-- of the card can reset them: never adopt by time alone).
local function newestPendingMeta(paths)
    local JSON=jsonlib()
    local okl,lfs=pcall(require,'lfs')
    local best
    for _,path in ipairs(paths) do
        local raw=readAll(path)
        local ok,m=pcall(JSON.decode,raw or '')
        if ok and type(m)=='table' and type(m.client)=='string' and m.client:match('^%x+$') then
            local mt=0
            if okl and type(lfs)=='table' and lfs.attributes then
                local okm,t=pcall(lfs.attributes,path,'modification');if okm and tonumber(t) then mt=t end
            end
            local seq=tonumber(m.seq) or 0
            local good=metaConsistent(m) and 1 or 0
            local better=not best or good>best.good or (good==best.good and (seq>best.seq or (seq==best.seq and mt>best.mt)))
            if better then best={path=path,meta=m,mt=mt,seq=seq,good=good} end
        end
    end
    return best
end

-- ===== open =====
-- dir: the folder for the files. opts: write(path,data,durable), seg_rows (test seam), client (a 32-hex id for a journal that has never existed here: tests only; main.lua
-- passes none, so a new journal always gets its own random id).
function J.open(dir,opts)
    opts=opts or {}
    local self=setmetatable({dir=dir,events_path=dir..'/knowledge-events.jsonl',meta_path=dir..'/knowledge-journal.json',
        rows={},segs={},bytes=0,unsent_n=0,
        seg_rows=opts.seg_rows or J.SEG_ROWS,
        write=opts.write or function(path,data,durable) return safe().write(path,data,durable) end},J)
    local JSON=jsonlib()
    local raw=readAll(self.meta_path)
    local ok,meta=pcall(JSON.decode,raw or '')
    local fresh=not (raw and ok and type(meta)=='table' and type(meta.client)=='string' and meta.client:match('^%x+$'))
    local adopted
    if fresh then
        -- A power cut between a meta's temp file and its rename leaves the meta missing (or old): the newest temp file that
        -- decodes is the journal's own meta, with its client id, its seq and its sent ranges. Only then is the journal new.
        local _,metas=self:pendingFiles()
        adopted=newestPendingMeta(metas)
        if adopted then
            if raw then pcall(safe().quarantine,self.meta_path) end
            meta=adopted.meta;fresh=false
        end
    end
    if fresh then
        if raw then pcall(safe().quarantine,self.meta_path) end   -- a damaged meta is kept aside, never overwritten
        local remnants=self:segmentFiles()
        local had=#remnants>0 or exists(self.events_path)
        -- A journal that has never existed here may take the caller's id (tests); one whose meta is lost never does: its old
        -- rows are still in the files under the old id, and a new row must not reuse an id with a restarted seq.
        local client=(not had) and type(opts.client)=='string' and opts.client:match('^%x+$') and opts.client or randomClient()
        meta={v=J.FORMAT,client=client,seq=0,rejected=0,sent={},segs=self.segs,next_seg=1}
        self.meta=meta
        if had then self:recover(remnants) end
        self:saveMeta()
        self:loadOpen()
        self:rewriteMirror()
        self:cleanPending()
        return self
    end
    local v=tonumber(meta.v) or 1
    if v>J.FORMAT then
        error('the knowledge journal is format '..v..', newer than this code ('..J.FORMAT..'): not opened',0)
    end
    self.meta=meta
    meta.seq=tonumber(meta.seq) or 0;meta.rejected=tonumber(meta.rejected) or 0
    local diskSeq=meta.seq
    self.durable_seq=meta.seq   -- the seq the meta on the disk claims: what an older build numbers its rows after
    -- what this build's own meta claimed on the disk (a save made during this open moves meta.segseq on): seqs above it are an
    -- older build's (accountLost)
    self.diskSegseq=tonumber(meta.segseq) or false
    meta.lost=(tonumber(meta.lost) or 0)>0 and tonumber(meta.lost) or nil
    meta.sent=cleanRanges(meta.sent)
    meta.fsent=type(meta.fsent)=='table' and meta.fsent or nil
    if v<2 then self:migrate() else
        self.segs=type(meta.segs)=='table' and meta.segs or {}
        meta.segs=self.segs
        local found=self:adoptUnlisted()
        if self:loadOpen() then found=true end
        -- The rows an older build appended to the mirror join the segments first (the mirror is rewritten from the segments below,
        -- and must not drop them).
        -- (the mirror is not rewritten until they are: an intent a cut left is finished first, with the import flag up)
        self.importing=true
        self:reseqRecover()
        local imported=self:importMirror()
        if self:accountRaised() then found=true end
        -- A seq on the disk that is below the newest row (a power cut between the segment's fsync and the mirror's, before the meta
        -- was saved) is raised only in memory here. An older build that is run next numbers its rows from the meta and the mirror,
        -- so both are made right now: it would otherwise hand out a seq that a row of the segments already holds.
        local raised=meta.seq>diskSeq
        if (found or raised) and imported==0 then
            local oks=pcall(self.saveMeta,self)
            if raised then
                if oks then self:rewriteMirror() else meta.mirror_stale=true end
            end
        end
        if adopted then
            meta.recovered_meta={at=os.time()}
            -- the adopted temp file is now the meta (written under its own name), and the stale ones go
            self:saveMeta()
            local _,metas=self:pendingFiles()
            for _,path in ipairs(metas) do os.remove(path) end
        end
        if meta.mirror_stale then self:rewriteMirror();meta.mirror_stale=nil;pcall(self.saveMeta,self) end
    end
    self:cleanPending()
    return self
end

-- Temp files a cut-off safe write left ("<path>.pending-<pid>-<n>") are stale once the journal is open on its real meta: a temp file
-- is never newer than what loadOpen and adoption have just read from it (a missing segment, a missing meta), and one that is left is
-- only clutter that the next cut-off adds to.
function J:cleanPending()
    for _,name in ipairs(self:listDir()) do
        if name:match('^knowledge%-.*%.pending%-%d+%-%d+$') then pcall(os.remove,self.dir..'/'..name) end
    end
end

-- Segment files the meta does not list: a roll whose meta never reached the disk (a power cut between the segment and the meta,
-- or a meta write that failed), or a segment a trim dropped from the meta and had not yet deleted. A file with a row the relay
-- may not have (not marked sent) is kept as a segment, as it is (never rewritten, never overwritten by the next roll: next_seg
-- moves past it); one with only sent rows, or none, is removed, however many there are.
function J:adoptUnlisted()
    local meta=self.meta
    local listed={}
    for _,d in ipairs(self.segs) do listed[d.n]=true end
    local top=meta.next_seg or 1
    for _,d in ipairs(self.segs) do if d.n>=top then top=d.n+1 end end
    local changed=false
    for _,n in ipairs(self:segmentFiles()) do
        if not listed[n] then
            local rows,bytes=readRows(segPath(self,n))
            local client=rows[1] and split(rows[1].id)
            local sentRanges=client and (client==meta.client and meta.sent or (meta.fsent or {})[client] or {}) or {}
            local d=client and describe(rows,bytes,client,sentRanges)
            if d and d.u>0 then
                d.n=n
                self.segs[#self.segs+1]=d
                changed=true
            else pcall(os.remove,segPath(self,n)) end
            if n>=top then top=n+1 end
        end
    end
    if changed then table.sort(self.segs,function(a,b) return a.n<b.n end) end
    if changed or top>(meta.next_seg or 1) then meta.next_seg=top end
    if changed then meta.recovered_unlisted=(tonumber(meta.recovered_unlisted) or 0)+1 end
    return changed
end

-- Every file name in the folder (lfs, else ls).
function J:listDir()
    local names={}
    local okl,lfs=pcall(require,'lfs')
    local listed=false
    if okl and type(lfs)=='table' and lfs.dir then
        listed=pcall(function() for name in lfs.dir(self.dir) do names[#names+1]=name end end)
    end
    if not listed then
        names={}
        local p=io.popen("ls -1 '"..self.dir:gsub("'","'\\''").."' 2>/dev/null")
        if p then
            for name in p:lines() do names[#names+1]=name end
            p:close()
        end
    end
    return names
end

-- Every segment file in the folder, by number (a lost meta cannot say which exist).
function J:segmentFiles()
    local found={}
    for _,name in ipairs(self:listDir()) do
        local n=name:match('^knowledge%-seg%-(%d+)%.jsonl$')
        if n then found[#found+1]=tonumber(n) end
    end
    table.sort(found)
    return found
end

-- Temp files a cut-off safe write left behind (safe_file: "<path>.pending-<pid>-<n>"; the vfat rename is not crash-atomic,
-- so one may be complete while its target is gone or old). Returns {n -> {paths}} for segments and {paths} for the meta.
function J:pendingFiles()
    local segs,meta={},{}
    for _,name in ipairs(self:listDir()) do
        local n=name:match('^knowledge%-seg%-(%d+)%.jsonl%.pending%-')
        if n then n=tonumber(n);segs[n]=segs[n] or {};segs[n][#segs[n]+1]=self.dir..'/'..name
        elseif name:match('^knowledge%-journal%.json%.pending%-') then meta[#meta+1]=self.dir..'/'..name end
    end
    return segs,meta
end

-- Rows from files into segments, oldest first. `emit(row)` is called for each row in order.
-- A segment holds one client's rows, so a change of client (only after a lost meta) starts a new one.
function J:fill(rows_iter)
    local meta=self.meta
    local buf,cur,bytes={},nil,0
    local JSON=jsonlib()
    local function flush()
        if #buf==0 then return end
        local parts={}
        for i,e in ipairs(buf) do parts[i]=JSON.encode(e) end
        local text=table.concat(parts,'\n')..'\n'
        local n=meta.next_seg or 1
        meta.next_seg=n+1
        self.write(segPath(self,n),text,true)
        local ranges=cur==meta.client and meta.sent or ((meta.fsent or {})[cur] or {})
        local d=describe(buf,#text,cur,ranges);d.n=n
        self.segs[#self.segs+1]=d
        buf,bytes={},0
    end
    for e in rows_iter do
        local c=split(e.id)
        if c then
            if cur and (c~=cur or #buf>=self.seg_rows) then flush() end
            cur=c;buf[#buf+1]=e
            if c==meta.client then local _,s=split(e.id);if s and s>meta.seq then meta.seq=s end end
        end
    end
    flush()
end

-- Rows of the single legacy file, streamed (a big file is never held whole).
local function streamRows(path)
    local JSON=jsonlib()
    local f=io.open(path,'rb')
    local seen={}
    return function()
        if not f then return nil end
        for line in f:lines() do
            local okd,e=pcall(JSON.decode,line)
            if okd and type(e)=='table' and type(e.id)=='string' and type(e.op)=='string' and not seen[e.id] then
                seen[e.id]=true;return e
            end
        end
        f:close();f=nil
        return nil
    end
end

-- First open of a single-file journal (update 48's; a U1-shaped one with `sent` ranges is read too): the rows go into segments, then the meta
-- (v 2) is written. Nothing is deleted. A crash before the meta leaves the old file and meta untouched and the next open
-- migrates again (the segment files are replaced, not appended to); a crash after the meta leaves the old file as it was
-- and the mirror is rewritten on the next open (meta.mirror_stale).
function J:migrate()
    local meta=self.meta
    -- (segment files beside a v1 meta: an older build made a new meta over a journal whose own was lost. Their rows stay where they
    -- are, and the mirror's rows that they lack are added; nothing is written over a segment that holds rows.)
    local remnants=self:segmentFiles()
    self.segs={}
    meta.next_seg=1
    if #remnants>0 then self:recover(remnants)
    else self:fill(streamRows(self.events_path)) end
    meta.segs=self.segs
    meta.v=J.FORMAT
    meta.mirror_stale=true
    self:saveMeta()
    self:loadOpen()
    -- A single-file journal drops a row from its file when the relay has acknowledged it, so a seq below meta.seq that no row holds
    -- is one the relay has (counted as sent, meta.unverified), not a row that is gone.
    meta.segseq=0;self.diskSegseq=0
    if self:accountRaised() then self:saveMeta() end
    self:rewriteMirror()
    meta.mirror_stale=nil
    self:saveMeta()
end

-- A lost meta with rows still on disk: segment files stay where they are (described, not rewritten); the legacy file's rows
-- go into segments. Their sent-ness is unknown, so every one is resent (the relay keeps a row once, by id).
function J:recover(numbers)
    local meta=self.meta
    local known={}
    for _,n in ipairs(numbers) do
        local rows,bytes=readRows(segPath(self,n))
        for _,e in ipairs(rows) do known[e.id]=true end
        if #rows>0 then
            local client=split(rows[1].id)
            local d=describe(rows,bytes,client,client==meta.client and meta.sent or (meta.fsent or {})[client]);d.n=n
            self.segs[#self.segs+1]=d
        else pcall(os.remove,segPath(self,n)) end
        if n>=(meta.next_seg or 1) then meta.next_seg=n+1 end
    end
    meta.segs=self.segs
    -- The legacy file is the mirror of rows the segments already hold (or, if there are no segments, the old single file).
    local all=streamRows(self.events_path)
    self:fill(function() for e in all do if not known[e.id] then return e end end end)
    for _,d in ipairs(self.segs) do
        if d.client==meta.client then meta.seq=math.max(meta.seq,d.hi) end
    end
    meta.recovered={at=os.time(),segs=#self.segs}
end

-- A segment the meta lists whose file is gone (a cut-off write on vfat, or something else deleted it): its rows come back from a
-- temp file a safe write left for it (when that decodes), then from the legacy mirror (every unsent row in its seq range).
-- The file is written again. Returns the rows and their description, or nil when no copy of any row exists.
function J:restoreSegment(d,isLast,pending,mirror)
    local meta=self.meta
    local byid,rows={},{}
    local function take(e) if not byid[e.id] then byid[e.id]=true;rows[#rows+1]=e end end
    local best,bestClean
    for _,path in ipairs(pending[d.n] or {}) do
        local r,_,clean=readRows(path)
        if #r>0 and (not best or (clean and not bestClean) or (clean==bestClean and #r>#best)) then best,bestClean=r,clean end
    end
    for _,e in ipairs(best or {}) do take(e) end
    -- the newest segment may hold rows above the hi its last description recorded
    local hi=d.hi or 0
    if isLast and (tonumber(meta.seq) or 0)>hi then hi=meta.seq end
    local sent=ranges(self,d.client)
    for _,e in ipairs(mirror()) do
        local c,s=split(e.id)
        if c==d.client and s and s>=(d.lo or 0) and s<=hi and not inRanges(sent,s) then take(e) end
    end
    if #rows==0 then return nil end
    table.sort(rows,function(a,b) local _,x=split(a.id);local _,y=split(b.id);return (x or 0)<(y or 0) end)
    local JSON=jsonlib()
    local parts,bytes={},0
    for i,e in ipairs(rows) do parts[i]=JSON.encode(e);bytes=bytes+#parts[i]+1 end
    self.write(segPath(self,d.n),table.concat(parts,'\n')..'\n',true)
    for _,path in ipairs(pending[d.n] or {}) do pcall(os.remove,path) end
    return rows,describe(rows,bytes,d.client,sent)
end

-- The part of lo..hi that no sent range covers: {{a,b},...}.
local function unsentParts(lo,hi,sent)
    local out,from={},lo
    for _,r in ipairs(sent or {}) do
        if r[2]>=from then
            if r[1]>hi then break end
            if r[1]>from then out[#out+1]={from,r[1]-1} end
            from=r[2]+1
            if from>hi then break end
        end
    end
    if from<=hi then out[#out+1]={from,hi} end
    return out
end

-- Seqs of this client that no row, and no sent range, accounts for: they were counted (the meta's seq is above them) and are not
-- anywhere. Never silent: kept in meta.gaps, which the check-in reports. (The engine's contiguous mark stops at a gap for good.)
function J:recordGap(lo,hi)
    local meta=self.meta
    if not lo or not hi or hi<lo then return end
    local list={}
    for _,g in ipairs(type(meta.gaps)=='table' and meta.gaps or {}) do list[#list+1]={g[1],g[2]} end
    -- what is already recorded (or sent) is not counted again: every open that finds the same hole would otherwise add it once more
    local known={}
    for _,g in ipairs(list) do known[#known+1]={g[1],g[2]} end
    for _,r in ipairs(meta.sent or {}) do known[#known+1]={r[1],r[2]} end
    local n=0
    for _,part in ipairs(unsentParts(lo,hi,J.mergeRanges(known))) do list[#list+1]=part;n=n+part[2]-part[1]+1 end
    if n==0 then return end
    list=J.mergeRanges(list)
    while #list>50 do list[#list-1]={list[#list-1][1],list[#list][2]};list[#list]=nil end
    meta.gaps=list
    meta.gap_rows=(tonumber(meta.gap_rows) or 0)+n
    local okl,logger=pcall(require,'logger')
    if okl and type(logger)=='table' and logger.warn then logger.warn('knowledge journal: '..n..' rows are gone, seq '..lo..'-'..hi) end
end

-- Seqs above what this build's last meta claimed (meta.segseq) that no row holds: an older build (update 48) numbered them, and its
-- ack removes a row from its file once the relay has it, so the relay has most of them; a lost write is possible and cannot be told
-- apart. They are counted as sent (meta.unverified says how many, the check-in reports it), not as rows that are gone. Seqs up to
-- segseq were this build's own and are real gaps.
local function segCut(self)
    local c=self.diskSegseq
    if c==nil then return tonumber(self.meta.segseq) end
    return c or nil
end

function J:accountLost(lo,hi)
    local meta=self.meta
    if not lo or not hi or hi<lo then return end
    local cut=segCut(self)
    if not cut or lo<=cut then
        self:recordGap(lo,cut and math.min(hi,cut) or hi)
        lo=cut and cut+1 or hi+1
    end
    if hi<lo then return end
    local list={}
    for _,r in ipairs(meta.sent or {}) do list[#list+1]={r[1],r[2]} end
    local n=0
    local parts=unsentParts(lo,hi,J.mergeRanges(list))
    for _,part in ipairs(parts) do list[#list+1]=part;n=n+part[2]-part[1]+1 end
    if n==0 then return end
    meta.sent=J.mergeRanges(list)
    meta.unverified=(tonumber(meta.unverified) or 0)+n
end

-- Rows of the open segment that are missing from its file (seqs from the segment's first, as the meta described it, up to the meta's
-- seq that no row, no sent range and no recorded gap accounts for): a tail the meta counted before it reached the disk (an older
-- build did that), or a hole inside the file (the disk wrote a later block and lost an earlier one). Every one that the legacy
-- mirror still holds (an unsent row) goes back in its place and the file is written again; the rest are recorded as gaps by the
-- caller. `rows` is the segment's rows (changed in place). Returns the seqs that have no copy, and how many came back.
function J:restoreMissing(rows,missing,mirror)
    local meta=self.meta
    local want={};for _,sq in ipairs(missing) do want[sq]=true end
    local back,found={},0
    for _,e in ipairs(mirror()) do
        local c,sq=split(e.id)
        if c==meta.client and sq and want[sq] and not back[sq] then back[sq]=e;found=found+1 end
    end
    if found>0 then
        for _,e in pairs(back) do rows[#rows+1]=e end
        table.sort(rows,function(a,b) local _,x=split(a.id);local _,y=split(b.id);return (x or 0)<(y or 0) end)
        meta.restored_tail=(tonumber(meta.restored_tail) or 0)+found
    end
    local lost={}
    for _,sq in ipairs(missing) do if not back[sq] then lost[#lost+1]=sq end end
    return lost,found
end

-- Decode the newest segment (the open one) and count what the meta cannot know.
function J:loadOpen()
    local meta=self.meta
    self.rows={};self.bytes=0;self.unsent_n=0
    -- A listed segment whose file is gone gets its rows back from a copy (a temp file, the mirror); only what has no copy
    -- is lost, and counted.
    local pending,mirror_rows
    local function mirror()
        if not mirror_rows then mirror_rows=readRows(self.events_path) end
        return mirror_rows
    end
    -- A roll whose meta save failed leaves rows in the segment before the newest one that its description does not count (the open
    -- segment of that moment was full by the description, not by the file): that segment is read once, and what it holds above its
    -- description is adopted before anything is restored into the newest one.
    local i,changed=1,false
    do
        local last=self.segs[#self.segs]
        local prev=self.segs[#self.segs-1]
        if last and prev and last.client==meta.client and prev.client==meta.client and (last.count or 0)==0 then
            local prows,pbytes=readRows(segPath(self,prev.n))
            if #prows>(prev.count or 0) then
                local pd=describe(prows,pbytes,meta.client,meta.sent)
                prev.lo,prev.hi,prev.count,prev.u,prev.bytes=pd.lo,pd.hi,pd.count,pd.u,pd.bytes
                if (tonumber(last.lo) or 0)<=pd.hi then last.lo=pd.hi+1;last.hi=pd.hi end
                changed=true
            end
        end
    end
    while i<=#self.segs do
        local d=self.segs[i]
        if exists(segPath(self,d.n)) then i=i+1
        else
            changed=true
            pending=pending or (self:pendingFiles())
            local was=d.u or 0
            local okr,rows,nd=pcall(self.restoreSegment,self,d,i==#self.segs,pending,mirror)
            if okr and rows then
                if d.client==meta.client then
                    -- (the newest segment may hold rows above the hi its description recorded: loadOpen restores or records those)
                    local have={};for _,e in ipairs(rows) do local _,sq=split(e.id);have[sq]=true end
                    local top=i==#self.segs and math.min(d.hi or 0,meta.seq) or (d.hi or 0)
                    for sq=d.lo or 0,top do
                        if not have[sq] and sq>=1 then self:recordGap(sq,sq) end
                    end
                end
                d.lo,d.hi,d.count,d.u,d.bytes=nd.lo,nd.hi,nd.count,nd.u,nd.bytes
                if was>nd.u then meta.lost=(meta.lost or 0)+(was-nd.u) end
                meta.restored=(tonumber(meta.restored) or 0)+1   -- segments brought back from a copy (a diagnostic)
                i=i+1
            else
                if was>0 then meta.lost=(meta.lost or 0)+was end
                if d.client==meta.client then self:recordGap(d.lo or 0,math.min(d.hi or 0,meta.seq)) end
                table.remove(self.segs,i)
            end
        end
    end
    local function inGaps(sq)
        for _,g in ipairs(type(meta.gaps)=='table' and meta.gaps or {}) do if sq>=g[1] and sq<=g[2] then return true end end
        return false
    end
    local function loadLast()
        local last=self.segs[#self.segs]
        if last and last.client==meta.client then
            local rows,bytes,clean=readRows(segPath(self,last.n))
            local from=tonumber(last.lo) or meta.seq+1
            local d0=describe(rows,bytes,meta.client,meta.sent)
            if #rows>0 and d0.lo<from then from=d0.lo end
            -- Seqs the meta counts and this segment should hold, that are not in the file (a lost tail, or a hole in the middle).
            local have={}
            for _,e in ipairs(rows) do local c,sq=split(e.id);if c==meta.client and sq then have[sq]=true end end
            local missing={}
            for sq=math.max(from,1),math.max(meta.seq,#rows>0 and d0.hi or 0) do
                if not have[sq] and not inRanges(meta.sent,sq) and not inGaps(sq) and not self:reseqReserved(sq) then missing[#missing+1]=sq end
            end
            local found=0
            if #missing>0 then
                local lost
                lost,found=self:restoreMissing(rows,missing,mirror)
                -- what has no copy is recorded, one run of seqs at a time (the engine's contiguous mark stops at it for good)
                local a
                for idx=1,#lost+1 do
                    local sq=lost[idx]
                    if a and (not sq or sq~=lost[idx-1]+1) then self:accountLost(a,lost[idx-1]);a=nil end
                    if sq and not a then a=sq end
                end
                changed=true
            end
            if found>0 or not clean then
                -- the file is written again from memory: restored rows in place, a cut-off last line gone
                self.rows=rows
                self:compact()
                bytes=last.bytes
            end
            local d=describe(rows,bytes,meta.client,meta.sent)
            if #rows<self.seg_rows then
                self.rows=rows
                last.lo=#rows>0 and d.lo or last.lo or meta.seq+1;last.hi=#rows>0 and d.hi or (last.lo-1)
                last.count=d.count;last.u=d.u;last.bytes=d.bytes
            else
                self.rows={}
                last.lo,last.hi,last.count,last.u,last.bytes=d.lo,d.hi,d.count,d.u,d.bytes
            end
        end
        return last
    end
    loadLast()
    for _,d in ipairs(self.segs) do
        self.unsent_n=self.unsent_n+(d.u or 0);self.bytes=self.bytes+(d.bytes or 0)
        if d.client==meta.client and d.hi>meta.seq then meta.seq=d.hi end
    end
    -- What this open found (segments back from a copy, a lost count) is saved now, not at the next ack.
    return changed
end

-- The open segment is rewritten from memory (a cut-off last line). Temp file + rename (safe_file).
function J:compact()
    local last=self.segs[#self.segs]
    if not last then return end
    if self.fh then self.fh:close();self.fh=nil end
    local JSON=jsonlib()
    local parts={};local bytes=0
    for _,e in ipairs(self.rows) do local line=JSON.encode(e);parts[#parts+1]=line;bytes=bytes+#line+1 end
    self.write(segPath(self,last.n),#parts>0 and table.concat(parts,'\n')..'\n' or '',true)
    last.bytes=bytes
end

-- Flush and fsync the open segment's and the mirror's handles, so that the rows a meta is about to claim (its seq) are on the
-- disk before it is. Returns false when a flush or an fsync failed (a full disk, a failing card): the meta must not outrun its rows,
-- and nothing may be acknowledged or sent on the strength of rows that are not durable. A missing fsync (KOReader's ffi/util is the
-- only way to it, and it is not there in a test or an old build) cannot be helped.
-- A failed fsync is never retried: on Linux the pages of a failed writeback are marked clean, so the next fsync of the same file
-- succeeds although the data never reached the disk. The file is written again whole, by temp file + fsync + rename, from what this
-- process reads back (the same pages), and only that counts as durable. A file that could not be rewritten stays tainted (the next
-- sync tries again; nothing is acknowledged meanwhile).
function J:syncHandles()
    local ok=true
    local function taint(path) self.tainted=self.tainted or {};self.tainted[path]=true end
    local function sync(h,path)
        local okf,r=pcall(h.flush,h)
        if not okf or not r or not fsync(h) then
            pcall(h.close,h)
            if h==self.fh then self.fh=nil;self.tail_torn=true end
            if h==self.mfh then self.mfh=nil;self.mirror_bad=true end
            taint(path)
        end
    end
    local last=self.segs[#self.segs]
    if self.fh and last then sync(self.fh,segPath(self,last.n)) end
    if self.mfh then sync(self.mfh,self.events_path) end
    -- Rows were written to the open segment and its handle has since been closed (a failed write drops it): they may still be
    -- only in the page cache, so the file is written again.
    if self.rows_unsynced and not self.fh and last then taint(segPath(self,last.n)) end
    for path in pairs(self.tainted or {}) do
        local okr
        if last and path==segPath(self,last.n) then
            -- the open segment: from memory when it is loaded, else from what the file reads back (a torn last line is dropped)
            okr=pcall(function()
                if #self.rows==0 and last.count>0 then self.rows=readRows(path) end
                self:compact()
                last.count=#self.rows;self.tail_torn=nil
            end)
        elseif not exists(path) then okr=true   -- (gone: a trim, a roll that replaced it)
        else
            -- the mirror, or a segment that is no longer the open one: written again whole from what is read back
            okr=pcall(self.write,path,readAll(path) or '',true)
            if okr and path==self.events_path then self.mirror_bad=nil end
        end
        if okr then self.tainted[path]=nil;if last and path==segPath(self,last.n) then self.rows_unsynced=nil end
        else ok=false end
    end
    if self.rows_unsynced and ok and not self.fh and not (last and self.tainted and self.tainted[segPath(self,last.n)]) then self.rows_unsynced=nil end
    if self.rows_unsynced and self.fh and ok then self.rows_unsynced=nil end
    return ok
end

-- The meta is written AFTER the rows it counts: seq says "every row up to here is in a segment", so the rows are made durable
-- first (a power cut after the meta but before the page cache reached the disk left a seq above the rows: a gap, and rows the
-- mirror held for an older build were then dropped by the next rewrite).
function J:saveMeta()
    if not self:syncHandles() then error('could not flush the knowledge journal rows before its meta',0) end
    self.meta.segseq=self.meta.seq
    self.write(self.meta_path,jsonlib().encode(self.meta),true)
    self.durable_seq=self.meta.seq
end

-- Nothing goes to the relay under a seq that the durable meta (or the mirror) does not cover: update 48 numbers its rows after
-- the larger of its meta's seq and the newest id of the mirror, and it forgets every id the relay rejects (seq_reused too), so a
-- row sent under a seq that update 48 may hand out again is lost when update 48 sends its own. Called before every send;
-- false when the meta could not be made durable (nothing is sent).
function J:coverSeq()
    if (self.durable_seq or 0)>=self.meta.seq then return true end
    return (pcall(self.saveMeta,self))
end

-- ===== the mirror: update 48's file, holding what an older build needs =====

-- Append a row to the mirror. A cut-off earlier append leaves half a line: the new row would join it and neither would decode, so
-- a mirror that does not end in a newline gets one first. Errors are checked; on one the handle is dropped (the next append opens
-- it again, and ends the torn line) and the mirror is rewritten whole at the next ack or roll (rewriteMirror).
function J:mirrorAppend(line)
    local ok=pcall(function()
        if not self.mfh then
            local prefix=''
            local r=io.open(self.events_path,'rb')
            if r then
                local size=r:seek('end')
                if size and size>0 then r:seek('set',size-1);if r:read(1)~='\n' then prefix='\n' end end
                r:close()
            end
            local existed=io.open(self.events_path,'rb')
            if existed then existed:close() end
            self.mfh=assert(io.open(self.events_path,'ab'))
            if prefix~='' then assert(self.mfh:write(prefix)) end
            self.mfh_new=not existed
        end
        assert(self.mfh:write(line,'\n'))
        assert(self.mfh:flush())
        if self.mfh_new then
            -- a file made by this append has its folder entry in the page cache only: a power cut would take the whole file
            local sd=safe().fsyncDir
            if sd and not sd(self.events_path) then error('could not sync the folder of the mirror',0) end
            self.mfh_new=nil
        end
    end)
    if not ok then
        if self.mfh then pcall(self.mfh.close,self.mfh);self.mfh=nil end
        self.mirror_bad=true
        self.meta.mirror_errors=(tonumber(self.meta.mirror_errors) or 0)+1
    end
    return ok
end

-- (Not while an older build's rows are being imported, or when the import stopped on an error: the mirror holds them until they are
-- all in the segments, and a rewrite from the segments would drop the rest.)
function J:rewriteMirror()
    if self.importing then return false,'rows of an older build are still to be imported' end
    if self.mfh then self.mfh:close();self.mfh=nil end
    local JSON=jsonlib()
    local parts={}
    -- (a held row is in the segments only: an older build must not send it under its fresh seq before the relay has been asked)
    local held=type(self.meta.hold)=='table' and self.meta.hold or {}
    local nheld=0;for _ in pairs(held) do nheld=nheld+1 end
    for _,e in ipairs(self:unsent(J.MIRROR_ROWS+nheld)) do
        if not held[e.id] and #parts<J.MIRROR_ROWS then parts[#parts+1]=JSON.encode(e) end
    end
    local ok,err=pcall(self.write,self.events_path,#parts>0 and table.concat(parts,'\n')..'\n' or '',true)
    if ok then self.mirror_bad=nil end
    return ok,err
end
local function segRows(self,d)
    if d==self.segs[#self.segs] and d.client==self.meta.client and #self.rows>0 then return self.rows end
    return (readRows(segPath(self,d.n)))
end

local function sameBody(a,b)
    if type(a)~=type(b) then return false end
    if type(a)~='table' then return a==b end
    for k,v in pairs(a) do if k~='id' and not sameBody(v,b[k]) then return false end end
    for k in pairs(b) do if k~='id' and a[k]==nil then return false end end
    return true
end

-- Seqs above the meta's own claim (segseq) up to the seq an older build left in the meta that no row holds (it numbered them, and
-- its ack removed them from its file): counted as sent, see accountLost. Returns whether it changed the meta.
function J:accountRaised()
    local meta=self.meta
    local cut=segCut(self)
    if not cut or meta.seq<=cut then return false end
    local have={}
    for _,d in ipairs(self.segs) do
        if d.client==meta.client and d.hi>cut then
            for _,r in ipairs(segRows(self,d)) do local _,sq=split(r.id);if sq then have[sq]=true end end
        end
    end
    local before=tonumber(meta.unverified) or 0
    local a
    for sq=cut+1,meta.seq+1 do
        local miss=sq<=meta.seq and not have[sq] and not inRanges(meta.sent,sq) and not self:reseqReserved(sq)
        if miss and not a then a=sq end
        if not miss and a then self:accountLost(a,sq-1);a=nil end
    end
    return (tonumber(meta.unverified) or 0)~=before
end

-- ===== re-sequencing: one id, two rows =====
-- Two different rows can carry one id: update 48 numbers a row from a meta and a mirror that are behind the segments (a rollback), and
-- the relay holds only one of them under that id (it answers the other seq_reused). Which one is the relay's is only known by the
-- relay, so nothing is decided by guessing, and no row is sent twice:
--   * The relay refused the id of a row of the segments (J:resequence, mode 'ack'): it holds another row there. The row is copied under
--     a fresh seq and the old id counts as sent (the relay does hold that id). meta.reseq[oldId]={new=newId} is saved BEFORE the copy
--     exists (with meta.seq already at the new seq, so nothing else takes it); the copy is appended; then the old row is retired in
--     the save that closes the intent. Each step is a no-op when it is done, so a cut anywhere is finished at the next open.
--   * An older build's row in the mirror has the id of a segment row with another body (importMirror): the segment row stays as it
--     is and the older build's row joins the segments under a fresh seq, HELD (meta.hold[newId]={orig=itsId}): it is not sent. The
--     next sync asks the relay about it in a request of its own (S.plan probes: the row under its original id, after the rows of
--     the segments): refused (the relay holds another row there) = it is not on the relay, the hold is released and the row goes
--     under its fresh seq; acknowledged = the relay has it (or took it now), the copy is retired. Never sent under both ids.
function J:reseqReserved(sq)
    local meta=self.meta
    for _,t in ipairs({type(meta.reseq)=='table' and meta.reseq or {},type(meta.hold)=='table' and meta.hold or {}}) do
        for k,it in pairs(t) do
            local _,s=split(it.new or k)
            if s==sq then return true end
        end
    end
    return false
end

local function findRow(self,id)
    local c,s=split(id)
    if not c or not s then return nil end
    for _,d in ipairs(self.segs) do
        if d.client==c and s>=d.lo and s<=d.hi then
            for _,r in ipairs(segRows(self,d)) do if r.id==id then return r,d end end
        end
    end
    return nil
end

function J:isHeld(id) return type(self.meta.hold)=='table' and self.meta.hold[id]~=nil end

local function closeIntent(meta,old)
    meta.reseq[old]=nil
    if not next(meta.reseq) then meta.reseq=nil end
end

-- Take the next seqs for these ids and save the intents (a failed save leaves nothing behind). `table_name` is 'reseq' (keyed by the
-- old id, value {new=}) or 'hold' (keyed by the new id, value {orig=,pending=true}).
function J:reseqBegin(ids,kind)
    local meta=self.meta
    local made={}
    meta[kind]=type(meta[kind])=='table' and meta[kind] or {}
    for _,id in ipairs(ids) do
        local seq=meta.seq+1
        local nid=meta.client..':'..seq
        if kind=='reseq' then
            if not meta.reseq[id] then meta.seq=seq;meta.reseq[id]={new=nid};made[#made+1]=id end
        else
            meta.seq=seq;meta.hold[nid]={orig=id,pending=true};made[#made+1]=nid
        end
    end
    if #made>0 then
        meta.resequenced=(tonumber(meta.resequenced) or 0)+#made
        local ok,err=pcall(self.saveMeta,self)
        if not ok then
            -- not rolled back: the save may have raised after its rename (the folder sync failed), so the new meta, with these seqs
            -- and intents, can already be the durable one. They stay in memory (the next save writes them; a retry finishes them).
            error(err,0)
        end
    end
end

-- The copy of a row under its new id (no-op when it is there). false when there is nothing to copy it from.
function J:reseqCopy(from,nid)
    local f=findRow(self,nid)
    if f then
        -- a row at the new id is the copy only when it has the source's body (another row there: the old row stays, nothing is retired)
        if not from or sameBody(f,from) then return true end
        return false
    end
    if not from then return false end
    local copy={};for k,v in pairs(from) do copy[k]=v end
    copy.id=nid
    self:append(copy,true)
    self.meta.mirror_stale=true
    return true
end

-- Finish one 'ack' intent: the copy, then the old row retired in the save that closes the intent.
function J:reseqFinish(old,it)
    local meta=self.meta
    if not self:reseqCopy(findRow(self,old),it.new) then
        closeIntent(meta,old)
        pcall(self.saveMeta,self)
        return
    end
    closeIntent(meta,old)
    local n=self:ack({old},0)
    if n==0 then self:saveMeta() end
    if not self:rewriteMirror() and not self.importing then meta.mirror_stale=true end
end

-- Intents a cut left (open): 'ack' ones are finished; 'hold' ones by resequenceCollisions, which has the mirror's rows.
function J:reseqRecover()
    local list={}
    for old,it in pairs(type(self.meta.reseq)=='table' and self.meta.reseq or {}) do list[#list+1]={old,it} end
    table.sort(list,function(a,b) local _,x=split(a[2].new);local _,y=split(b[2].new);return (x or 0)<(y or 0) end)
    for _,x in ipairs(list) do pcall(self.reseqFinish,self,x[1],x[2]) end
end

-- The relay refused these rows' ids (seq_reused): each gets a fresh seq and is sent again. Returns how many were re-sequenced.
function J:resequence(ids)
    local meta=self.meta
    local list,seen={},{}
    for _,id in ipairs(ids or {}) do
        local c,s=split(id)
        if c==meta.client and s and not seen[id] and (not inRanges(meta.sent,s) or (meta.reseq and meta.reseq[id])) then
            seen[id]=true;list[#list+1]=id
        end
    end
    if #list==0 then return 0 end
    table.sort(list,function(a,b) local _,x=split(a);local _,y=split(b);return x<y end)
    self:reseqBegin(list,'reseq')
    local n=0
    for _,id in ipairs(list) do
        local it=meta.reseq and meta.reseq[id]
        if it then self:reseqFinish(id,it);n=n+1 end
    end
    return n
end

-- The relay answered the probe of a held row. `taken`: it holds the row under its original id (the copy is retired); else it holds
-- another row there, so this row is not on the relay (the hold is released and the row goes under its fresh seq).
function J:resolveHold(id,taken,rejected)
    local meta=self.meta
    if not self:isHeld(id) or meta.hold[id].pending then return end
    meta.hold[id]=nil
    if not next(meta.hold) then meta.hold=nil end
    if taken then
        local n=self:ack({id},rejected and 1 or 0)
        if n==0 then self:saveMeta() end
    else self:saveMeta() end
end

-- Rows an older build wrote to the mirror under an id that a row of the segments holds, with another body: held (see above).
-- Returns how many holds it made or finished.
function J:resequenceCollisions(mrows)
    local meta=self.meta
    local byid={}
    for _,e in ipairs(mrows) do byid[e.id]=e end
    local n=0
    local used={}
    for _,h in pairs(type(meta.hold)=='table' and meta.hold or {}) do used[h.orig]=true end
    local want,any={},false
    for _,e in ipairs(mrows) do
        local c,s=split(e.id)
        if c==meta.client and s and not used[e.id] then want[s]=e;any=true end
    end
    if any then
        local clash={}
        for _,d in ipairs(self.segs) do
            if d.client==meta.client then
                local hit=false
                for s in pairs(want) do if s>=d.lo and s<=d.hi then hit=true;break end end
                if hit then
                    for _,r in ipairs(segRows(self,d)) do
                        local _,s=split(r.id)
                        local m=want[s]
                        if m and m.id==r.id and not sameBody(m,r) and not (meta.reseq and meta.reseq[r.id]) then clash[#clash+1]=r.id end
                    end
                end
            end
        end
        table.sort(clash,function(a,b) local _,x=split(a);local _,y=split(b);return x<y end)
        if #clash>0 then self:reseqBegin(clash,'hold') end
    end
    -- the copies of held rows (the ones just begun, and ones a cut left without their copy). A row at the reserved id with another
    -- body than the older build's row is not its copy (a row appended after a save that failed): that hold starts again.
    local function pendingCopies()
        local pend,redo={},{}
        for nid,h in pairs(type(meta.hold)=='table' and meta.hold or {}) do if h.pending then pend[#pend+1]=nid end end
        table.sort(pend,function(a,b) local _,x=split(a);local _,y=split(b);return x<y end)
        for _,nid in ipairs(pend) do
            local h=meta.hold[nid]
            local m=byid[h.orig]
            local f=findRow(self,nid)
            if f and m and not sameBody(f,m) then
                meta.hold[nid]=nil
                redo[#redo+1]=h.orig
            elseif (f and (not m or sameBody(f,m))) or (not f and m and self:reseqCopy(m,nid)) then
                h.pending=nil;n=n+1
            else
                -- (the older build's row is nowhere: nothing to hold)
                meta.hold[nid]=nil
                if not next(meta.hold) then meta.hold=nil end
                self:recordGap(select(2,split(nid)),select(2,split(nid)))
            end
        end
        return redo
    end
    local redo=pendingCopies()
    if #redo>0 then
        self:reseqBegin(redo,'hold')
        pendingCopies()
    end
    if n>0 then self:saveMeta() end
    return n
end

-- Rows an older build appended to the mirror after a rollback (a seq above everything the segments hold) join the segments.
function J:importMirror()
    local meta=self.meta
    local mrows=readRows(self.events_path)
    local newest
    for _,e in ipairs(mrows) do
        local c,s=split(e.id);if c==meta.client and s and (not newest or s>newest) then newest=s end
    end
    local floor=math.max(tonumber(meta.segseq) or 0,self.segs[#self.segs] and self.segs[#self.segs].client==meta.client and self.segs[#self.segs].hi or 0)
    local n=0
    self.importing=true
    local okimp=pcall(function()
        if newest then
            -- rows above the floor are the older build's: they join the segments
            table.sort(mrows,function(a,b) local _,x=split(a.id);local _,y=split(b.id);return (x or 0)<(y or 0) end)
            if newest>floor then
                local got={}
                for _,e in ipairs(mrows) do
                    local c,s=split(e.id)
                    if c==meta.client and s and s>floor then self:append(e,true);n=n+1;got[s]=true end
                end
                -- seqs between what the segments hold and the newest row that no row has: the older build acknowledged them
                -- (its ack removes a row from its file) or the disk lost them: counted (accountLost), not called gone
                local a
                for sq=floor+1,newest+1 do
                    local miss=sq<=newest and not got[sq] and not inRanges(meta.sent,sq) and not self:reseqReserved(sq)
                    if miss and not a then a=sq end
                    if not miss and a then self:accountLost(a,sq-1);a=nil end
                end
            end
        end
        -- ... and the ones whose id a row of the segments holds under another body
        n=n+self:resequenceCollisions(mrows)
    end)
    if okimp then self.importing=nil end
    if n>0 then
        local oks=pcall(self.saveMeta,self)
        if oks and okimp then self:rewriteMirror() end
    end
    return n
end

-- ===== reading =====

function J:isSent(e)
    local c,s=split(e.id)
    return c~=nil and s~=nil and inRanges(ranges(self,c),s)
end

-- Rows the relay does not have yet.
function J:unsentCount() return self.unsent_n end
-- Every row kept (sent or not): the rows the engine may not have folded yet.
function J:retainedCount()
    local n=0;for _,d in ipairs(self.segs) do n=n+(d.count or 0) end
    return n
end
-- Up to n rows the relay does not have, oldest first (references: do not modify). Streams from the oldest segment that
-- still holds unsent rows, one segment in memory at a time.
function J:unsent(n)
    local out={}
    n=n or math.huge
    for _,d in ipairs(self.segs) do
        if #out>=n then break end
        if (d.u or 0)>0 then
            for _,e in ipairs(segRows(self,d)) do
                if #out>=n then break end
                if not self:isSent(e) then out[#out+1]=e end
            end
        end
    end
    return out
end
-- Calls fn(row) for every row the relay does not have, oldest first, reading one segment at a time (the sync's replay of the
-- pending events: J:unsent() with no limit would hold every row of a Kindle that was offline for weeks).
function J:eachUnsent(fn)
    for _,d in ipairs(self.segs) do
        if (d.u or 0)>0 then
            for _,e in ipairs(segRows(self,d)) do
                if not self:isSent(e) then fn(e) end
            end
        end
    end
end
-- Calls fn(row) for every retained row, oldest first (sent or not), reading one segment at a time: K:applyBase replays them, and a
-- Kindle that was offline for weeks holds tens of thousands (J:pending would hold them all at once).
function J:eachRetained(fn)
    for _,d in ipairs(self.segs) do
        for _,e in ipairs(segRows(self,d)) do fn(e) end
    end
end
-- Every retained row, oldest first, up to n (sent or not). Loads segments one by one but returns them all: for tests and
-- diagnostics; the sync and the base apply stream (J:eachRetained).
function J:pending(n)
    local out={}
    n=n or math.huge
    for _,d in ipairs(self.segs) do
        if #out>=n then break end
        for _,e in ipairs(segRows(self,d)) do if #out>=n then break end;out[#out+1]=e end
    end
    return out
end
-- The newest row kept, or nil.
-- The newest row that is not a held copy (a held row goes out only as its own probe).
function J:newest()
    for i=#self.rows,1,-1 do if not self:isHeld(self.rows[i].id) then return self.rows[i] end end
    for i=#self.segs,1,-1 do
        local rows=segRows(self,self.segs[i])
        for k=#rows,1,-1 do if not self:isHeld(rows[k].id) then return rows[k] end end
    end
end
-- The highest seq S such that every retained row of this client at or below it is sent (all rows sent: the newest seq).
function J:sentSeq()
    for _,d in ipairs(self.segs) do
        if d.client==self.meta.client and (d.u or 0)>0 then
            for _,e in ipairs(segRows(self,d)) do
                if not self:isSent(e) then local _,s=split(e.id);return (s or 1)-1 end
            end
        end
    end
    return self.meta.seq
end

-- ===== writing =====

-- Seal the open segment and start the next. The new segment's file is written, then the meta that lists it; the in-memory
-- list and next_seg change only once that meta is on the disk. A failed roll leaves everything as it was (the empty file it
-- made is removed) and raises: J:append then keeps its row in the segment that is still open.
function J:roll()
    local meta=self.meta
    if self.fh then
        -- the sealed segment is never rewritten: it must be whole on the disk before anything lists its successor
        local okf=self:syncHandles()
        pcall(self.fh.close,self.fh);self.fh=nil
        if not okf then error('could not flush the segment before rolling',0) end
    end
    local n=meta.next_seg or ((self.segs[#self.segs] and self.segs[#self.segs].n or 0)+1)
    -- never over a file that holds rows (a segment the meta does not list: the next open adopts it)
    local old=io.open(segPath(self,n),'rb')
    if old then
        local size=old:seek('end');old:close()
        if size and size>0 then error('knowledge segment '..n..' already holds rows',0) end
    end
    self.write(segPath(self,n),'',true)
    local segs={}
    for i,d in ipairs(self.segs) do segs[i]=d end
    segs[#segs+1]={n=n,lo=meta.seq+1,hi=meta.seq,count=0,u=0,bytes=0,client=meta.client}
    local old_segs,old_next=meta.segs,meta.next_seg
    meta.segs=segs;meta.next_seg=n+1
    local ok,err=pcall(self.saveMeta,self)
    if not ok then
        meta.segs=old_segs;meta.next_seg=old_next
        pcall(os.remove,segPath(self,n))
        error(err,0)
    end
    self.segs=segs
    self.rows={}
    self:rewriteMirror()
end

-- The row is kept (written, flushed) before it takes its seq for good: a write that fails leaves meta.seq as it was, so there
-- is no gap and no seq is handed out twice; the caller keeps the event and tries again (knowledge.lua K:journalEvent).
function J:append(e,imported)
    local meta=self.meta
    -- A full (or missing) open segment is replaced BEFORE this row takes its seq, so the meta a roll saves never claims a seq
    -- whose row is not on disk yet (a gap would stall the engine's contiguous mark for good). If the roll fails (full disk,
    -- a meta that cannot be written), the row goes into the segment still open, past its usual size, and the next append tries
    -- the roll again: the event is never only counted as an error.
    local last=self.segs[#self.segs]
    if not last or last.client~=meta.client or last.count>=self.seg_rows or (not self.fh and #self.rows==0 and last.count>0) then
        local okr,err=pcall(self.roll,self)
        if okr then last=self.segs[#self.segs]
        else
            last=self.segs[#self.segs]
            if not last or last.client~=meta.client then error(err,0) end
            meta.roll_errors=(tonumber(meta.roll_errors) or 0)+1
            -- a full segment's rows were not loaded (loadOpen); the segment is the open one again
            if #self.rows==0 and last.count>0 then self.rows=readRows(segPath(self,last.n)) end
        end
    end
    local seq
    if imported then
        local _,s=split(e.id);seq=s
    else
        seq=meta.seq+1
    end
    local prev_id=e.id
    if not imported then e.id=meta.client..':'..seq end
    local line=jsonlib().encode(e)
    if self.tail_torn then
        -- an earlier write may have left half a line: the open segment is rewritten from memory before anything is added
        if #self.rows==0 and last.count>0 then self.rows=readRows(segPath(self,last.n)) end
        local okc,cerr=pcall(self.compact,self)
        if not okc then e.id=prev_id;error(cerr,0) end
        last.count=#self.rows;self.tail_torn=nil
    end
    local okw,werr=pcall(function()
        if not self.fh then self.fh=assert(io.open(segPath(self,last.n),'ab')) end
        self.rows_unsynced=true
        assert(self.fh:write(line,'\n'))
        assert(self.fh:flush())
    end)
    if not okw then
        if self.fh then pcall(self.fh.close,self.fh);self.fh=nil end
        self.tail_torn=true;e.id=prev_id
        error(werr,0)
    end
    if not imported then
        meta.seq=seq
        -- The mirror gets the line too (an older build reads that file).
        self:mirrorAppend(line)
    elseif seq and seq>meta.seq then meta.seq=seq end
    self.rows[#self.rows+1]=e
    -- (a row can arrive below the ones already in the segment: the copy of a re-sequenced or held row is written after later rows)
    do
        local sq=seq or meta.seq
        if last.count==0 or sq<last.lo then last.lo=sq end
        if last.count==0 or sq>last.hi then last.hi=sq end
    end
    last.count=last.count+1;last.u=last.u+1;last.bytes=last.bytes+#line+1
    self.bytes=self.bytes+#line+1
    self.unsent_n=self.unsent_n+1
    -- No bound: an unsent row is never dropped (J:trimFolded only deletes whole sent, folded segments).
    -- (The counter is saved with the next acknowledgement; on a restart it is recovered from the segments.)
    return e
end

-- Make what is in the files survive a power cut (called with the knowledge flush). Returns false when it could not.
function J:flush()
    return self:syncHandles()
end

-- The relay has these (stored them, or refused them for good): mark them SENT. Nothing is removed.
-- `rejected` counts the refused ones among them. Returns how many rows it newly marked.
function J:ack(ids,rejected)
    local meta=self.meta
    local add,n={},0
    local by={}
    for _,id in ipairs(ids or {}) do
        local c,s=split(id)
        if c and s and not inRanges(ranges(self,c),s) then
            for _,d in ipairs(self.segs) do
                if d.client==c and s>=d.lo and s<=d.hi and (d.u or 0)>0 then
                    -- (a duplicate id in one answer counts once)
                    local key=c..':'..s
                    if not by[key] then
                        by[key]=true
                        add[c]=add[c] or {};add[c][#add[c]+1]={s,s}
                        d.u=d.u-1;self.unsent_n=self.unsent_n-1;n=n+1
                    end
                    break
                end
            end
        end
    end
    if n==0 then return 0 end
    for c,list in pairs(add) do
        local merged=ranges(self,c)
        for _,r in ipairs(merged) do list[#list+1]=r end
        if c==meta.client then meta.sent=J.mergeRanges(list)
        else meta.fsent=meta.fsent or {};meta.fsent[c]=J.mergeRanges(list) end
    end
    meta.rejected=meta.rejected+(rejected or 0)
    self:saveMeta()
    self:rewriteMirror()
    return n
end

-- Delete the segments that are wholly sent AND at or below min(through, sentSeq): `through` is the engine's journal_through
-- for this client (it has folded them). NEVER a segment with an unsent row (guard G1). Nothing is rewritten: the meta
-- (without the segments) is saved first, then the files go, so a crash between loses nothing but a stray file.
-- Another client's segment (after a lost meta) has no engine mark: it goes when it is wholly sent.
-- Returns the number of rows dropped.
function J:trimFolded(through,now)
    through=tonumber(through)
    if not through then return 0 end
    local cap=math.min(through,self:sentSeq())
    local keep,drop,dropped={},{},0
    local known=tonumber(self.meta.through) or 0
    local hold
    for _,d in ipairs(self.segs) do
        local own=d.client==self.meta.client
        if (d.u or 0)==0 and (not own and true or (d.hi<=cap and d.count>0)) then
            drop[#drop+1]=d;dropped=dropped+d.count
            -- Rows that go without the engine's word (another client's segment, or a trim on the ack alone above what the engine
            -- folded) are not in any base until it folds them: no base is applied that does not hold them (J:baseHold).
            if d.count>0 and (not own or (through==math.huge and d.hi>known)) then
                hold=hold or {};hold[d.client]=math.max(hold[d.client] or 0,d.hi)
            end
        else keep[#keep+1]=d end
    end
    if #drop==0 then return 0 end
    local old_hold,old_since,old_seen=self.meta.trim_hi,self.meta.trim_since,self.meta.trim_seen
    if hold then
        local cur=type(old_hold)=='table' and old_hold or {}
        local merged={};for c,hi in pairs(cur) do merged[c]=hi end
        for c,hi in pairs(hold) do merged[c]=math.max(merged[c] or 0,hi) end
        self.meta.trim_hi=merged
        if not old_since or type(old_hold)~='table' then self.meta.trim_since=now or os.time() end
        -- what the engine had folded for each held client when the hold began: a base above it is the engine moving (J:baseHold)
        local seen={};for c,v in pairs(type(old_seen)=='table' and old_seen or {}) do seen[c]=v end
        for c in pairs(hold) do if seen[c]==nil then seen[c]=c==self.meta.client and known or 0 end end
        self.meta.trim_seen=seen
    end
    local old_segs,old_rows=self.segs,self.rows
    local last=old_segs[#old_segs]
    self.segs=keep;self.meta.segs=keep
    for _,d in ipairs(drop) do if d==last then
        if self.fh then self.fh:close();self.fh=nil end
        self.rows={}
    end end
    if through~=math.huge then self.meta.through=math.max(tonumber(self.meta.through) or 0,through) end
    local ok,err=pcall(self.saveMeta,self)
    if not ok then
        self.segs=old_segs;self.meta.segs=old_segs;self.rows=old_rows
        self.meta.trim_hi,self.meta.trim_since,self.meta.trim_seen=old_hold,old_since,old_seen
        error(err,0)
    end
    for _,d in ipairs(drop) do
        os.remove(segPath(self,d.n))
        self.bytes=self.bytes-(d.bytes or 0)
    end
    return dropped
end

-- A base may not replace the cache while rows this journal let go of (J:trimFolded without the engine's word) are above its
-- `through`: the cache is rebuilt from the base and the rows still kept, so those rows would vanish from the view until the engine
-- folds them. Returns nil (apply it) or {client=,hi=,have=} (hold it: the cache stays as it is, and the next base is tried).
-- It never holds for longer than J.VALVE_STALL: a `through` that does not move for that long is a stalled engine, and the view
-- follows the base again (the relay still has every row). `through` is the base's per-client maximum. The week runs from the last
-- time a base's `through` rose for a held client (meta.trim_seen), not from the first trim: an engine that is slow but folding is
-- not a stalled one, and a base it sends is still missing the rows trimmed after the first. A clock that went back (a Kindle whose
-- clock reset) starts the week again at the earlier time, so a hold never outlasts a week of the device's own clock.
function J:baseHold(through,now)
    local meta=self.meta
    if type(meta.trim_hi)~='table' then return nil end
    through=type(through)=='table' and through or {}
    now=now or os.time()
    local seen=type(meta.trim_seen)=='table' and meta.trim_seen or {}
    meta.trim_seen=seen
    local since=tonumber(meta.trim_since) or now
    if since>now then since=now end
    local worst
    for c,hi in pairs(meta.trim_hi) do
        local have=tonumber(through[c]) or 0
        if have>(tonumber(seen[c]) or 0) then seen[c]=have;since=now end
        if have<hi and (not worst or c<worst.client) then worst={client=c,hi=hi,have=have} end
    end
    meta.trim_since=since
    if not worst then return nil end
    if (now-since)>J.VALVE_STALL then
        meta.trim_hi=nil;meta.trim_since=nil;meta.trim_seen=nil
        meta.trim_lifted=now
        return nil
    end
    return worst
end
-- A base was applied: what its `through` covers is no longer held back.
function J:baseApplied(through)
    local meta=self.meta
    if type(meta.trim_hi)~='table' then return end
    through=type(through)=='table' and through or {}
    local left,n={},0
    for c,hi in pairs(meta.trim_hi) do
        if (tonumber(through[c]) or 0)<hi then left[c]=hi;n=n+1 end
    end
    if n==0 then meta.trim_hi=nil;meta.trim_since=nil;meta.trim_seen=nil else meta.trim_hi=left end
end

-- The safety valve: sent rows go on the ack alone when too many are kept or `through` has stood still for a week. The relay
-- keeps every row it acked (D1) and the pipe resends from its own mark, so a sent row is not needed here for safety; it is
-- kept only for the Kindle's overlay until the engine folds it. Returns the rows dropped (0: not fired).
function J:valve(now)
    now=now or os.time()
    local meta=self.meta
    local sent_kept=self:retainedCount()-self.unsent_n
    if sent_kept<=0 then return 0 end
    local why
    if sent_kept>J.VALVE_SENT_ROWS then why='sent_rows' end
    -- The stall clock runs only while the engine is behind rows the relay holds (through < sentSeq) and `through` stands still.
    -- It starts when that is first SEEN and restarts whenever `through` moves: a Kindle that was offline for a week, and then
    -- sends rows the engine has not folded yet, has not stalled anything.
    local through=tonumber(meta.through) or 0
    if through<self:sentSeq() then
        if not meta.stall_since or tonumber(meta.stall_through)~=through then meta.stall_since=now;meta.stall_through=through
        elseif not why and (now-meta.stall_since)>J.VALVE_STALL then why='through_stalled' end
    else meta.stall_since=nil;meta.stall_through=nil end
    if not why then return 0 end
    local dropped=self:trimFolded(math.huge,now)
    if dropped>0 then
        meta.valve={at=now,rows=dropped,why=why,times=((meta.valve and meta.valve.times) or 0)+1,
            sent_kept=sent_kept,through=tonumber(meta.through)}
        local okl,logger=pcall(require,'logger')
        if okl and type(logger)=='table' and logger.warn then
            logger.warn('knowledge journal valve: trimmed '..dropped..' sent rows ('..why..'), '..sent_kept..' were kept, through '..tostring(meta.through))
        end
        pcall(self.saveMeta,self)
    end
    return dropped
end

-- ===== parked rows =====
-- A row the relay refuses but does not keep (too large, seq_reused, an op or a clock an older relay refused) stays unsent and is sent
-- again each sync (S.PARK_REASONS, S.OLD_RELAY_REASONS). Trimming is by whole segment and by the contiguous sent prefix, so such a row
-- holds its own segment and, through sentSeq, every later one: the journal would grow without end. The bound, for the two reasons
-- that are about the row and not about the relay's age (too large, seq_reused) only: a row refused for J.PARK_AGE is copied to
-- knowledge-parked.jsonl (a file of its own, never read by the sync, at most J.PARK_MAX_BYTES) and then counts as sent, so the trim
-- goes on. The row is kept, not forgotten: meta.parked_out counts them, the check-in reports it, and the file holds the rows for a
-- manual resend. Nothing else triggers it (not how many rows are parked, not how big the journal is): the newer relay stores the rows
-- the older one refused (unknown op, clock ahead), so those never leave the journal.
-- The clock (meta.parked_first) is merged, never replaced: a failed sync, or one that sent only the first PER_SYNC rows, says nothing
-- about the rows it did not ask about. A row leaves it when it is sent, or when the relay now refuses it for another reason.
function J:parkTrack(ids,now,other)
    local meta=self.meta
    local first=type(meta.parked_first)=='table' and meta.parked_first or {}
    for _,id in ipairs(ids) do if first[id]==nil then first[id]=now end end
    for id in pairs(first) do
        local c,sq=split(id)
        if not c or inRanges(ranges(self,c),sq) then first[id]=nil end
    end
    for _,id in ipairs(other or {}) do first[id]=nil end
    meta.parked_first=next(first) and first or nil
    -- only a row this sync saw refused again can be moved: a sync that did not ask about it (it was past the per-sync limit, the
    -- sync was cut short) says nothing about whether the relay still refuses it
    local due,seen={},{}
    for _,id in ipairs(ids) do
        if not seen[id] and first[id] and (now-first[id])>J.PARK_AGE then due[#due+1]=id end
        seen[id]=true
    end
    if #due==0 then return 0 end
    table.sort(due)
    return self:parkOut(due)
end

-- Move these unsent rows to the parked file and mark them sent. A row counts as sent only after the file holding its copy has been
-- written whole and synced (see below); a row whose copy is already there (a cut between the copy and the ack) is not written
-- twice. Returns how many rows it moved.
function J:parkOut(ids)
    local meta=self.meta
    local want={};for _,id in ipairs(ids) do want[id]=true end
    local JSON=jsonlib()
    local path=self.dir..'/knowledge-parked.jsonl'
    local existing=readAll(path) or ''
    local have={}
    for line in existing:gmatch('[^\n]+') do
        local okd,e=pcall(JSON.decode,line);if okd and type(e)=='table' and type(e.id)=='string' then have[e.id]=true end
    end
    local lines,done,size={},{},#existing
    for _,d in ipairs(self.segs) do
        if (d.u or 0)>0 then
            for _,e in ipairs(segRows(self,d)) do
                if want[e.id] and not self:isSent(e) then
                    local line=JSON.encode(e)
                    if have[e.id] then done[#done+1]=e.id
                    elseif size+#line+1<=J.PARK_MAX_BYTES then
                        lines[#lines+1]=line;size=size+#line+1;done[#done+1]=e.id
                    end
                end
            end
        end
    end
    if #done==0 then return 0 end
    -- The copy is on the disk before the rows count as sent. The file is written again whole (temp file + fsync + rename + folder
    -- fsync, safe_file) from what is read back, never appended to and synced: after a failed fsync (a write error) the same file's
    -- next fsync can succeed on Linux with the lines not on the disk, and what is already there (a cut between the copy and the ack)
    -- may be such a line. A half line a cut left is dropped; the lines that decode are kept.
    do
        local keep={}
        for line in existing:gmatch('[^\n]+') do
            local okd,e=pcall(JSON.decode,line);if okd and type(e)=='table' and type(e.id)=='string' then keep[#keep+1]=line end
        end
        for _,line in ipairs(lines) do keep[#keep+1]=line end
        local okw,werr=pcall(self.write,path,table.concat(keep,'\n')..'\n',true)
        if not okw then error('could not write '..path..': '..tostring(werr),0) end
    end
    local first=type(meta.parked_first)=='table' and meta.parked_first or {}
    for _,id in ipairs(done) do first[id]=nil end
    meta.parked_first=next(first) and first or nil
    meta.parked_out=(tonumber(meta.parked_out) or 0)+#done
    self:ack(done,0)
    return #done
end

-- For the sync: `events` (from unsent) without the held rows, and the probes: each held row under the id it had (its own copy, apart
-- from the rows of the segments, which are sent first).
function J:splitHeld(events)
    local held=self.meta.hold
    if type(held)~='table' or not next(held) then return events,{} end
    local out,probes={},{}
    for _,e in ipairs(events) do
        local h=held[e.id]
        if h and not h.pending then
            local copy={};for k,v in pairs(e) do copy[k]=v end
            copy.id=h.orig
            probes[#probes+1]={hold=e.id,event=copy}
        elseif not h then out[#out+1]=e end
    end
    return out,probes
end

-- What the check-in reports about the journal.
function J:size()
    local retained=self:retainedCount()
    return {pending=self.unsent_n,retained=retained,bytes=self.bytes,sent_seq=self:sentSeq(),through=tonumber(self.meta.through),
        segments=#self.segs,valve=self.meta.valve,
        warn=self.unsent_n>=J.WARN_UNSENT or nil}
end


return J
