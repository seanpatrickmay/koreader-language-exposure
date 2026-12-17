-- Small, dismissible sync card. A bar is shown only for measured work.
-- Success says "Done" and closes itself after two seconds (no Retry then).
local UIManager=require("ui/uimanager")
local View=require("study_view")
local Panel={}
Panel.__index=Panel
Panel.DONE_SECONDS=2
function Panel.new(client)
    return setmetatable({client=client},Panel)
end
function Panel:unschedule()
    if self.auto_close then
        if UIManager.unschedule then UIManager:unschedule(self.auto_close) end
        self.auto_close=nil
    end
end
function Panel:close()
    self:unschedule()
    local dialog=self.dialog
    self.dialog=nil
    if dialog then UIManager:close(dialog) end
end
-- A finished sync that needs nothing from the reader.
function Panel.clean(state)
    return state.stage=="done" and not tostring(state.detail or ""):find("attention",1,true)
end
function Panel:spec(state)
    state=state or {}
    local detail=state.detail or "Connecting…"
    local done,total=tonumber(state.completed),tonumber(state.total)
    local fraction,count=-1,nil
    if done and total and total>0 then
        fraction=math.max(0,math.min(1,done/total))
        if state.unit=="bytes" then
            if total>=1024*1024 then
                count=string.format("%.1f / %.1f MB",done/(1024*1024),total/(1024*1024))
            else count=string.format("%d / %d KB",math.floor(done/1024),math.ceil(total/1024)) end
        elseif state.unit=="files" then
            count=string.format("%d / %d files",done,total)
        else count=string.format("%d / %d passages",done,total) end
    elseif state.stage=="done" then fraction=1 end
    local running=self.client:isRunning()
    local function close() self:close() end
    if state.stage=="done" then
        -- (The details stay readable underneath; a tap anywhere closes it.)
        return {id="sync_done",title="Sync",bar=1,headline="Done",note=detail,placement="top",tap_close=true,
            close=function() self:unschedule();self.dialog=nil end,buttons={}}
    end
    return {id="sync",title="Sync",bar=fraction,meaning=detail,status=count,placement="top",
        close=function() self:unschedule();self.dialog=nil end,buttons={{
            {text="Keep reading",style="primary",callback=close},
            {text=running and "Stop sync" or "Retry",callback=function()
                local was_running=self.client:isRunning()
                close()
                if was_running then self.client:stop() else self.client.owner:checkpoint(true) end
            end}}}}
end
function Panel:schedule(state)
    self:unschedule()
    if not (state and Panel.clean(state)) or not UIManager.scheduleIn then return end
    self.auto_close=function()
        self.auto_close=nil
        if self.dialog then self:close() end
    end
    UIManager:scheduleIn(Panel.DONE_SECONDS,self.auto_close)
end
function Panel:show(state)
    if self.dialog then self:update(state);return end
    self.dialog=View.show(self:spec(state))
    self:schedule(state)
end
function Panel:update(state)
    if not self.dialog then return end
    self.dialog:update(self:spec(state))
    self:schedule(state)
end
return Panel
