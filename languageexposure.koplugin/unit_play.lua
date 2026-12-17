-- Playing a unit step on the Kindle: the widget half of unit_screens.lua. It draws `flow:model()` on the one study card
-- (study_view.lua) and sends each tap to `flow:press(id)`; every rule lives in unit_screens.lua, which the tests drive without a screen.
--
-- E-ink: one card for the whole step, updated in place (a tap redraws the card's own region once, no animation); large pills, two
-- options to a row where they are short; a tap the flow ignores (the debounce, a dead screen) redraws nothing.
local P=require('unit_screens')
local M={}

local counter=0
-- A token that differs for every screen of every run of the plug-in.
local function nonce()
    counter=counter+1
    return tostring(os.time())..'.'..counter..'.'..tostring(math.floor((os.clock()*1000)%100000))
end
local function mono()
    local ok,time=pcall(require,'ui/time')
    if ok and time and time.now and time.to_s then
        local ok2,t=pcall(function() return time.to_s(time.now()) end)
        if ok2 and tonumber(t) then return tonumber(t) end
    end
    return os.time()
end

-- The card spec of a model: the same text slots as every other card (study_view.lua).
function M.spec(model,press,placement)
    local spec={id='unit-'..tostring(model.id),title=model.title,progress=model.progress,prompt=model.prompt,
        headline=model.headline,meaning=model.meaning,note=model.note,status=model.status,placement=placement or 'center',modal=true,buttons={}}
    if model.term and model.term~='' then
        spec.term=model.term
        spec.term_size=#model.term>40 and 24 or #model.term>18 and 30 or nil
        spec.reading=model.reading
    end
    for r,row in ipairs(model.rows or {}) do
        spec.buttons[r]={}
        for i,b in ipairs(row) do
            spec.buttons[r][i]={text=b.text,style=b.style,wrap=b.wrap,enabled=b.enabled,tall=true,
                callback=function() press(b.id) end}
        end
    end
    return spec
end

-- The one typed screen (a form with no options at all): KOReader's input box.
local function ask(title,done)
    local ok,InputDialog=pcall(require,'ui/widget/inputdialog')
    local UI=require('ui/uimanager')
    if not ok then return false end
    local dialog
    dialog=InputDialog:new{title=title,input='',buttons={{
        {text='Cancel',callback=function() UI:close(dialog) end},
        {text='Check',is_enter_default=true,callback=function() local text=dialog:getInputText();UI:close(dialog);done(text) end}}}}
    UI:show(dialog)
    pcall(function() dialog:onShowKeyboard() end)
    return true
end

-- Open the next step of `lang` for the plug-in instance `o` (o:unitsStore(), o.knowledge, o:message).
function M.open(o,lang,opts)
    opts=opts or {}
    local Core=require('exposure_core')
    local View=require('study_view')
    local store=o:unitsStore()
    local flow=P.new{store=store,k=o.knowledge,order={lang},labels=Core.labels,now=os.time,mono=mono,nonce=nonce,
        after_step=opts.after_step,after_label=opts.after_label}
    local card,closed
    local function render()
        if closed then return end                 -- the card was put away (✕): a late callback draws nothing
        local spec=M.spec(flow:model(),function(id) M.tap(flow,id,function() render() end,function() if card then card:dismiss() end end,
            function(typed) if not ask(flow:label(lang),typed) then o:message('Typing is not available here.') end end) end,opts.placement)
        if card then card:update(spec) else spec.close=function() closed=true end;card=View.show(spec) end
    end
    if opts.step then flow:start(opts.step) else flow:open(lang) end
    render()
    return flow
end

-- One tap: the flow decides; the widget only draws what it says.
function M.tap(flow,id,redraw,close,asktext)
    local r=flow:press(id)
    if r=='redraw' then redraw()
    elseif r=='close' then close()
    elseif r=='ask' then asktext(function(text) local r2=flow:press('typed',text);if r2=='redraw' then redraw() end end) end
    return r
end

return M
