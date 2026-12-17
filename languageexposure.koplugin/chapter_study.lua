-- The page-turn side of the chapter break (plan 5 section 2.9): at a boundary the one unit card (unit_break.lua) is shown, never anything
-- else. A boundary is a new chapter (or, with no chapter map, every 15 page turns) once at least 5 minutes have been read.
local UIManager=require('ui/uimanager')
local Core=require('exposure_core')
local Plan=require('study_plan')
local Break=require('unit_break')
local ChapterStudy={};ChapterStudy.__index=ChapterStudy
function ChapterStudy.new(owner) return setmetatable({owner=owner},ChapterStudy) end
function ChapterStudy:cancel()
    if self.pending then UIManager:unschedule(self.pending);self.pending=nil end
    if self.owner.break_reviews then self.owner.break_reviews:cancel() end
end
-- Something of ours is on screen.
function ChapterStudy:busy() local a=self.owner.break_reviews;return a~=nil and a.dialog~=nil end
-- Called at every real page turn (turn=true) and at other moments (opening a book, a new pack; turn=nil, which count nothing).
function ChapterStudy:queue(turn)
    if not turn or not self.owner.turns_live then return end
    if #Core.activeLanguages(self.owner.options)==0 then
        self:cancel()
        if not self.said_no_language then self.said_no_language=true;Break.note('no_language') end   -- once per opening, not every turn
        return
    end
    local ok_t,due=pcall(Break.track,self.owner)
    if not ok_t or not due then return end
    if self.pending or self:busy() then                                                  -- the break waits for the next turn
        self.owner.break_run.armed=true;Break.note('waits');return
    end
    local tries=0
    local function attempt()
        self.pending=nil
        if self.owner.closed then return end
        if UIManager.getTopmostVisibleWidget then
            local top=UIManager:getTopmostVisibleWidget()
            if top and top~=self.owner.ui and top~=self.owner.ui.dialog then
                -- A menu or dialog is open: wait for it to close (for up to a minute).
                tries=tries+1
                if tries<=40 then self.pending=attempt;UIManager:scheduleIn(1.5,attempt)
                else Break.lost('A break was skipped: a menu or dialog stayed open for a minute.') end
                return
            end
        end
        local ok,err=pcall(Break.present,self.owner)
        if not ok then
            Plan.log('prompt_error',tostring(err):sub(1,200),'The break card failed: '..tostring(err):sub(1,200))
            Break.note('error',{why=tostring(err)})
        end
    end
    self.pending=attempt
    UIManager:scheduleIn(.7,self.pending)
end
-- Learn > Study and the Home row: the break card now (the next step, then the due reviews), whatever the boundary rule says.
function ChapterStudy:open()
    local o=self.owner
    if o.closed then return end
    local plan=Break.compose(Break.env(o,os.time()))
    if not plan then o:message('Nothing to study right now. Sync to download the course, or come back when a review is due.');return end
    Break.show(o,plan,{})
end

return ChapterStudy
