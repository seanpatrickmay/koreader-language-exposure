-- Multi-device knowledge: the sync of the Kindle's event journal and the base (plan 2).
--   upload  the journal's unsent rows go to the relay (POST /v1/knowledge/events); the relay acks, and answers with the engine's
--           `through` per client (what LKE has folded);
--   base    AFTER the upload's ack, GET /v1/knowledge/base (the relay's proxy of GET /v1/subjects?prefix=kindle:) with
--           If-None-Match: LKE's per-subject facts, which become the device's cache with this device's own newer rows replayed
--           on top (knowledge.lua K:applyBase). 304, 503 or any failure keeps the cache; 404/410 (LKE_BASE off, or a relay
--           before plan 2) leaves everything as it is and the check-in says `base: unsupported`.
-- The device keeps working from its persisted cache for any length of time; the journal keeps every unsent row (plan 1 G1).
local K=require('knowledge')
local S={}

-- ---- the sync: worker side (a child process, all HTTP) and the parent's side ----
-- DELETE-BY 2026-12-31 plan-1 relay_unknown_op_park: reasons only the relay before plan 1 R1 gives for a well-formed row.
S.OLD_RELAY_REASONS={['unknown op']=true,['clock ahead']=true}
-- Reasons the relay keeps a row's id but not the row (it is not stored, so the row must not be forgotten): a row over its size
-- limit, and an id the relay holds with a different body. Parked like the reasons above: never marked sent, sent again each sync,
-- reported in the check-in (parked, parked_reasons). A row parked longer than J.PARK_AGE moves to knowledge-parked.jsonl so it no
-- longer pins its segment (knowledge_journal.lua J:parkTrack).
S.PARK_REASONS={['too large']=true,['seq_reused']=true}
S.BATCH=500
S.PER_SYNC=10000       -- a Kindle that syncs every couple of weeks sends it over a few rounds (batches of S.BATCH)
S.RETRY_AFTER=6*3600    -- a relay without the routes is asked again after this long
S.BASE_LIMIT=16*1024*1024 -- the worker's cap on the base (the relay's limit; about 100,000 subjects)

-- What the worker needs, or nil when there is nothing to do (no journal, or the
-- relay answered 404 recently: stay with the older whole-record upload).
function S.plan(k,now,toggles)
    local j=k and k.journal
    if not j then return nil end
    now=now or os.time()
    local meta=j.meta
    if (tonumber(meta.unsupported_until) or 0)>now then return nil end
    -- The rows about to go out must be on the disk first: a Kindle that loses power after the relay stored a row but before the row
    -- reached the card would number a different row the same (the relay then refuses it as seq_reused).
    local durable=j:flush()
    if durable and not j:coverSeq() then durable=false end
    local events=durable and j:unsent(S.PER_SYNC) or {}
    local probes
    events,probes=j:splitHeld(events)
    if not durable then meta.sync_held=(tonumber(meta.sync_held) or 0)+1 end   -- (a disk that will not take a flush: nothing goes out that may not be on it)
    -- Nothing new to send, but rows are kept until the engine folds them and only a reply to a POST carries `through`
    -- (the relay asks the engine for the clients of the rows it just stored): send the newest row again. The relay
    -- stores it once (same id) and answers; a row already acknowledged changes nothing here.
    local probe
    if durable and #events==0 and j:retainedCount()>0 then
        local newest=j:newest()
        local seq=tonumber(newest and type(newest.id)=='string' and newest.id:match(':(%d+)$'))
        if seq and seq>(tonumber(meta.through) or 0) then probe={newest} end
    end
    -- The base is asked for after the upload; a relay that answered 404 to it recently is not asked again for a few hours.
    local held=k.base and k.base.held
    local ask_base=(tonumber(meta.base_unsupported_until) or 0)<=now
    return {now=now,events=events,probe=probe,probes=#probes>0 and probes or nil,client=meta.client,
        base=ask_base,base_etag=held and held.etag or nil,toggles=toggles and #toggles>0 and toggles or nil}
end

-- The wire form of an event: a list that is empty is left out (JSON writes an empty Lua table as {}, which
-- the relay refused as "not a list": update 45 and before lost every page without a tap that way).
function S.wire(e)
    local out
    for _,f in ipairs({'tapped','studied','shown'}) do
        if type(e[f])=='table' and next(e[f])==nil then
            if not out then out={};for k,v in pairs(e) do out[k]=v end end
            out[f]=nil
        end
    end
    return out or e
end

-- The worker's exchange with the relay. http(method,route,body,content_type,limit,transfer,total,raw,headers)
-- returns the decoded answer (or the raw text with raw=true) or nil,message;
-- status() is the last HTTP status. env: {read(path), write(path,data), json}.
-- Returns {acked={ids}, rejected_ids={ids}, through=, base='ok'|'unchanged'|'unsupported'|'error'|nil, base_path=, base_etag=,
-- unsupported= (the events route is not there), error=}.
function S.exchange(http,status,plan,env,out_path)
    local JSON=env.json
    local r={acked={},rejected_ids={},parked_ids={},parked_reasons={},parked_why={}}
    local sent=0
    local events=#plan.events>0 and plan.events or plan.probe or {}
    while sent<#events do
        local batch={}
        for i=sent+1,math.min(#events,sent+S.BATCH) do batch[#batch+1]=S.wire(events[i]) end
        local answer=http('POST','/v1/knowledge/events',JSON.encode({events=batch}),nil,1024*1024)
        if status()==404 or status()==410 then r.unsupported=true;return r end
        if type(answer)~='table' or type(answer.acked)~='table' then r.error='events';break end
        -- The engine's journal_through per client (the relay adds it when the journal pipe is on).
        if type(answer.through)=='table' then r.through=answer.through end
        local mine={};for _,e in ipairs(batch) do mine[e.id]=true end
        for _,id in ipairs(answer.acked) do if mine[id] then r.acked[#r.acked+1]=id end end
        -- Refused for good (invalid): never going to be accepted, so forgotten too. Except what only an OLDER relay
        -- refuses: it takes a fixed list of ops and rejects a clock that ran ahead, and the relay that replaces it
        -- stores both (plan 1 §2.9). Those rows stay (unsent) and go again until a relay takes them.
        for _,x in ipairs(type(answer.rejected)=='table' and answer.rejected or {}) do
            local id=type(x)=='table' and x.id or x
            if mine[id] then
                if type(x)=='table' and (S.OLD_RELAY_REASONS[x.reason] or S.PARK_REASONS[x.reason]) then
                    r.parked_ids[#r.parked_ids+1]=id;r.parked_why[id]=x.reason
                    r.parked_reasons[x.reason]=(r.parked_reasons[x.reason] or 0)+1
                else r.rejected_ids[#r.rejected_ids+1]=id end
            end
        end
        sent=sent+#batch
    end
    if r.error then return r end
    -- Held rows (an older build's row whose id a row of the journal also had, J:resequenceCollisions): each is asked about under the
    -- id it had, in a request of its own after the rows above. Acknowledged: the relay has it. Refused as seq_reused: it does not.
    -- Anything else says nothing, and the hold stays.
    if plan.probes then
        r.probe_acked,r.probe_refused,r.probe_dropped={},{},{}
        local i=0
        while i<#plan.probes do
            local batch,by={},{}
            for k=i+1,math.min(#plan.probes,i+S.BATCH) do
                local p=plan.probes[k];batch[#batch+1]=S.wire(p.event);by[p.event.id]=p.hold
            end
            local answer=http('POST','/v1/knowledge/events',JSON.encode({events=batch}),nil,1024*1024)
            -- (a 404 here is no answer about the held rows only: the rows above were stored and are acknowledged by the caller)
            if status()==404 or status()==410 then break end
            if type(answer)~='table' or type(answer.acked)~='table' then break end
            for _,id in ipairs(answer.acked) do if by[id] then r.probe_acked[by[id]]=true end end
            for _,x in ipairs(type(answer.rejected)=='table' and answer.rejected or {}) do
                local id=type(x)=='table' and x.id or x
                if by[id] then
                    local why=type(x)=='table' and x.reason or nil
                    -- seq_reused, too large: the relay does not hold the row (the hold is released: it goes under its fresh id and
                    -- meets the same answer there). An older relay's reasons: asked again later. Anything else is refused for good, as
                    -- for any row: forgotten.
                    if S.PARK_REASONS[why] then r.probe_refused[by[id]]=true
                    elseif not S.OLD_RELAY_REASONS[why] then r.probe_dropped[by[id]]=true end
                end
            end
            i=i+#batch
        end
    end
    -- Language toggles made on this Kindle (language_toggles.lua): PUT /v1/languages/<code> {enabled, at}; the relay keeps the row
    -- with the higher `at`. A relay without the route (404/410) leaves them queued for later.
    if plan.toggles then
        r.toggles_sent={}
        for _,t in ipairs(plan.toggles) do
            local answer=http('PUT','/v1/languages/'..t.code,JSON.encode({enabled=t.enabled,at=t.at}),nil,64*1024)
            local code=status()
            if code==404 or code==410 then break end
            if answer~=nil then
                r.toggles_sent[t.code]=t.at
                -- the row the relay holds (it may be another device's newer one): the stored copy takes it, not the Kindle's own value
                if type(answer)=='table' and type(answer.enabled)=='boolean' and tonumber(answer.at) then
                    r.toggles_rows=r.toggles_rows or {}
                    r.toggles_rows[t.code]={enabled=answer.enabled,at=tonumber(answer.at)}
                end
            end
        end
    end
    -- The base, only now: the upload above was acknowledged (an error returned before this point). 304 keeps the cache, so does any
    -- failure (a 503 while the engine is unavailable); 404 and 410 mean the relay does not serve it (LKE_BASE off, or a relay
    -- before plan 2), and the Kindle carries on as it is.
    if plan.base==false then return r end
    local headers=plan.base_etag and {['If-None-Match']=plan.base_etag} or nil
    local raw=http('GET','/v1/knowledge/base',nil,nil,S.BASE_LIMIT,nil,nil,true,headers)
    local code=status()
    if code==404 or code==410 then r.base='unsupported'
    elseif code==304 then r.base='unchanged'
    elseif type(raw)=='string' and code and code<300 then
        local ok,body=pcall(JSON.decode,raw)
        if ok and type(body)=='table' and type(body.rows)=='table' then
            env.write(out_path,raw)
            r.base='ok';r.base_path=out_path;r.base_etag=env.etag and env.etag() or nil
        else r.base='error';r.base_why='unreadable' end
    else r.base='error';r.base_why=tostring(code) end
    return r
end

-- The parent's side: the worker's answer applied. env: {now, read(path), apply(base_table, etag) -> result|nil, why}. The acks come
-- first (the journal keeps every row until the engine has folded it), then the base. Returns {base=ok|unchanged|unsupported|error,
-- applied=, ...}.
function S.receive(k,r,env)
    local j=k and k.journal
    if not j or type(r)~='table' then return nil end
    env=env or {}
    local now=env.now or os.time()
    local meta=j.meta
    if r.unsupported then
        meta.unsupported_until=now+S.RETRY_AFTER;j:saveMeta()
        return {mode='legacy',base='unsupported'}
    end
    local ids={}
    for _,id in ipairs(r.acked or {}) do ids[#ids+1]=id end
    for _,id in ipairs(r.rejected_ids or {}) do ids[#ids+1]=id end
    if #ids>0 then j:ack(ids,#(r.rejected_ids or {})) end
    for hid in pairs(r.probe_acked or {}) do pcall(j.resolveHold,j,hid,true) end
    for hid in pairs(r.probe_refused or {}) do pcall(j.resolveHold,j,hid,false) end
    for hid in pairs(r.probe_dropped or {}) do pcall(j.resolveHold,j,hid,true,true) end
    -- Parked rows (the relay did not store them): shown in the check-in; after J.PARK_AGE the ones refused for a reason about the row
    -- go to the parked file, so a row the relay will never take does not hold its segment, and every segment after it, on the Kindle
    -- for good. A sync that failed says nothing about them: what the last good one saw stays, and the park clock is not touched.
    if not r.error then
        -- An id the relay holds with another body, for a row of THIS client (a rollback to an older build numbered another row the
        -- same): the row is given a fresh seq and sent again (J:resequence), not parked. Another client's row stays parked.
        do
            local again,keep,why,reasons={},{},{},{}
            for _,id in ipairs(r.parked_ids or {}) do
                local w=r.parked_why and r.parked_why[id]
                local c=type(id)=='string' and id:match('^(%x+):%d+$')
                if w=='seq_reused' and c==meta.client then again[#again+1]=id
                else keep[#keep+1]=id;why[id]=w;if w then reasons[w]=(reasons[w] or 0)+1 end end
            end
            if #again>0 then
                pcall(j.resequence,j,again)
                r.parked_ids,r.parked_why,r.parked_reasons=keep,why,reasons
            end
        end
        meta.parked=#(r.parked_ids or {})>0 and #r.parked_ids or nil
        meta.parked_reasons=next(r.parked_reasons or {}) and r.parked_reasons or nil
        local movable,other={},{}
        local whyAll=true
        for reason in pairs(r.parked_reasons or {}) do if not S.PARK_REASONS[reason] then whyAll=false end end
        for _,id in ipairs(r.parked_ids or {}) do
            local why=r.parked_why and r.parked_why[id]
            if S.PARK_REASONS[why] or (why==nil and whyAll) then movable[#movable+1]=id else other[#other+1]=id end
        end
        pcall(j.parkTrack,j,movable,now,other)
    end
    -- The base first, while the journal still holds every row this device sent and the engine has not folded: the cache is rebuilt
    -- from the base plus those rows, and the trims below (which may let go of rows the base lacks) come after.
    local out={base=r.base,toggles_sent=r.toggles_sent,toggles_rows=r.toggles_rows}
    if r.base=='unsupported' then meta.base_unsupported_until=now+S.RETRY_AFTER
    elseif r.base=='ok' or r.base=='unchanged' then meta.base_unsupported_until=nil end
    if r.base=='ok' and r.base_path then
        local raw=env.read and env.read(r.base_path)
        os.remove(r.base_path)
        local okj,body=pcall(require('json').decode,raw or '')
        if okj and type(body)=='table' and env.apply then
            out.languages=body.languages
            local okp,applied,why=pcall(env.apply,body,r.base_etag)
            if okp and applied then
                out.applied=applied
                -- what the base says the engine has folded moves the trim as well (never down: watermark.lua)
                local bt=type(applied.through)=='table' and tonumber(applied.through[meta.client]) or nil
                if bt then
                    local W=require('watermark')
                    local nt=W.advance({[meta.client]=meta.through},{[meta.client]=bt})[meta.client]
                    if nt then meta.through=nt;pcall(j.trimFolded,j,nt,now) end
                end
            elseif okp and why=='stale' then out.base='unchanged'   -- an older answer than the one held: nothing to do
            elseif okp and why=='behind_trim' then out.base='held';out.why=why   -- the cache is kept: this base lacks rows the journal let go of
            else out.base='error';out.why=okp and why or tostring(applied) end
        else out.base='error';out.why='unreadable' end
    end
    -- Acknowledged rows stay until the engine has folded them: trimFolded drops only rows that are
    -- sent and at or below through[this client]. through never goes down (watermark.lua).
    if type(r.through)=='table' then
        meta.through_seen=true
        local W=require('watermark')
        local now_through=W.advance({[meta.client]=meta.through},r.through)[meta.client]
        if now_through then
            meta.through=now_through;pcall(j.trimFolded,j,now_through,now)
        end
    elseif not meta.through_seen then
        -- DELETE-BY 2026-12-31 plan-1 journal_through_fallback: a relay that has never sent `through` (today's live
        -- relay, or one running with the journal pipe off) cannot say what the engine folded, and nothing reads the
        -- Kindle's copy yet, so acknowledged rows go as they always did. After the first `through` this never runs.
        pcall(j.trimFolded,j,math.huge,now)
    end
    -- Safety valve (knowledge_journal.lua J:valve): too many sent rows kept, or through stuck for a week behind rows the relay holds: sent rows go on
    -- the ack alone. The relay keeps every row it acked, and the pipe resends from its own mark.
    pcall(j.valve,j,now)
    j:saveMeta()
    return out
end

return S
