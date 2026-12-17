-- The Units overview (Learn > Units): for every enabled language the current unit, its step, the check, the units done and how
-- old the synced state is. Pure: it reads a units_store.lua store (the last synced state merged with this device's own steps), so
-- it works fully offline. Every language is the same class: no branch on a code, only data (labels, the toggle, the content).
local U=require('unit_steps')
local V={}

local function plural(n,one,many) return n..' '..(n==1 and one or many) end
function V.ago(seconds)
    if seconds<90 then return 'just now' end
    if seconds<3600 then return plural(math.floor(seconds/60),'minute','minutes')..' ago' end
    if seconds<2*86400 then return plural(math.floor(seconds/3600),'hour','hours')..' ago' end
    return plural(math.floor(seconds/86400),'day','days')..' ago'
end

-- Whether the unit's check is open: every counted item presented and 80% passed, or 2 days after the last presentation.
function V.checkOpen(unit,state,now,hidden)
    local ids=U.counted_items(unit.body,hidden)
    if #ids==0 then return false end
    local latest,passed=0,0
    for _,i in ipairs(ids) do
        local s=state.items[i] or {}
        if s.first_presented_at==nil then return false end
        latest=math.max(latest,s.first_presented_at)
        if (s.delayed_passes or 0)>0 or s.known then passed=passed+1 end
    end
    return passed>=U.OPEN_FRACTION*#ids or now-latest>=U.OPEN_AFTER
end

-- How far through the unit's steps this Kindle is: steps with nothing left to do, of the unit's steps (retake not counted).
local function progress(unit,state,channel)
    local total,done=0,0
    local attempts=state.attempts or {}
    for _,st in ipairs(unit.body.steps or {}) do
        total=total+1
        if st.type=='check' then
            local ok=false
            for _,a in ipairs(attempts) do
                if a.unit==unit.id and not a.pretest and (a.answered or 0)>=(st.part or 1)*U.PART then ok=true end
            end
            if ok or state.done[unit.id]=='check' or state.done[unit.id]=='pretest' then done=done+1 end
        else
            if #U.step_left(st,state,channel)==0 then done=done+1 end
        end
    end
    return done,total
end

-- The overview model. `store`: units_store; `order`: the registry's language codes; `labels`: code -> name.
function V.model(store,order,labels,now)
    local langs={}
    local fetched_any
    for _,l in ipairs(store:langs(order)) do
        local content=store:content(l.code)
        local state,fetched,pending=store:state(l.code)
        fetched_any=fetched and math.max(fetched_any or 0,fetched) or fetched_any
        local row={code=l.code,label=labels[l.code] or l.code,enabled=l.enabled,home=l.home,pending=pending or 0,later=state and tonumber(state.later_count) or 0,
            age=fetched and math.max(0,now-fetched) or nil,total=#content.units,done_units={},built={}}
        if state then
            local gate=false
            for app in pairs(state.last_at_by_app or {}) do if tostring(app):match('^gate') then gate=true end end
            for n,u in ipairs(content.units) do
                local by=state.done[u.id]
                if by~=nil then
                    row.done_units[#row.done_units+1]={n=u.seq or n,title=u.body and u.body.title,by=by}
                    -- A unit done with no typed production (typing is the gate's): "built on Kindle".
                    local typed,produced=0,0
                    for _,st in ipairs(u.body.steps or {}) do
                        for _,i in ipairs(st.typed or {}) do
                            typed=typed+1
                            if ((state.items[i] or {}).produce_passes or 0)>0 then produced=produced+1 end
                        end
                    end
                    row.done_units[#row.done_units].built=typed>0 and produced==0
                    local has_audio=type(state.audio)=='table' and state.audio[u.id]~=nil
                    row.done_units[#row.done_units].no_audio=has_audio and (tonumber(state.audio[u.id]) or 0)==0 or (not has_audio and not gate)
                end
            end
            local cur
            for _,u in ipairs(content.units) do if u.id==state.current then cur=u;break end end
            if cur then
                local vis=U.visible(cur,content.hidden)
                local d,t=progress(vis,state,'kindle')
                row.unit={id=cur.id,n=cur.seq,title=cur.body and cur.body.title}
                row.step={n=math.min(t,d+1),total=t}
                local tries,best,live=0,0,nil
                for _,a in ipairs(state.attempts or {}) do
                    if a.unit==cur.id and not a.pretest then
                        tries=tries+1
                        if not a.complete then live=a end
                        best=math.max(best,a.passes or 0)
                    end
                end
                local scale=U.check_scale(U.check_available(cur.body,content.hidden))
                row.check={attempts=tries,size=scale.size,pass=scale.pass,best=best,live=live and live.answered or nil}
                row.check.status=V.checkOpen(vis,state,now,content.hidden) and 'open' or 'not open'
            end
        end
        langs[#langs+1]=row
    end
    return {langs=langs,age=fetched_any and math.max(0,now-fetched_any) or nil}
end

-- The lines of the screen: {heading, detail...} per language, then one line about the sync.
function V.lines(model)
    local out={}
    for _,l in ipairs(model.langs) do
        if l.enabled then
            local block={heading=l.label,code=l.code,can_continue=l.unit~=nil}
            local function add(t) block[#block+1]=t end
            if l.unit then
                add('Unit '..l.unit.n..(l.unit.title and (': '..l.unit.title) or '')..' · step '..l.step.n..'/'..l.step.total)
                local c=l.check
                local text
                if c.status=='open' then
                    text='Check open'
                    if c.live then text=text..' · '..c.live..'/'..c.size..' answered' end
                else text='Check not open' end
                if c.attempts>0 then text=text..' · '..plural(c.attempts,'attempt','attempts') end
                add(text)
                if (l.later or 0)>0 then add('Put off '..plural(l.later,'time','times')..' (Later)') end
            elseif #l.done_units==l.total and l.total>0 then add('Every unit done')
            else add('No unit yet · sync to download the course') end
            if #l.done_units>0 then
                local nums,built,audio={},false,false
                for _,d in ipairs(l.done_units) do
                    nums[#nums+1]=tostring(d.n);built=built or d.built;audio=audio or d.no_audio
                end
                local text='Done: unit '..table.concat(nums,', ')..' ('..#l.done_units..' of '..l.total..')'
                if built then text=text..' · built on Kindle' end
                if audio then text=text..' · no audio yet' end
                add(text)
            end
            if l.pending>0 then add(plural(l.pending,'step','steps')..' on this Kindle not synced yet') end
            if l.home=='gate' and (not model.age or model.age>=U.FRESH) then add('Waits for a sync: its steps are served at the gate') end
            out[#out+1]=block
        end
    end
    out.sync=model.age and ('Course state synced '..V.ago(model.age)) or 'Never synced: connect to Wi-Fi once to download the course'
    return out
end

return V
