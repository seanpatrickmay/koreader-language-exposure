-- A book can come back as a new file: Amazon re-downloads it, the Kindle
-- Library re-converts it, and KOReader gives the new file fresh settings. When
-- a book's language settings were never touched, take them once from an
-- earlier copy of the same book (same ASIN, else same title and authors) in
-- the same folder. Nothing is copied when the reader already chose settings.
local M={}

local function norm(s) return type(s)=='string' and s:lower():gsub('%s+',' '):gsub('^ ',''):gsub(' $','') or '' end

-- Stable identity from KOReader's doc_props: the ASIN when known.
function M.identity(props)
    if type(props)~='table' then return nil end
    local ids=type(props.identifiers)=='string' and props.identifiers or ''
    local asin=ids:match('urn:asin:([%w]+)') or ids:match('[Aa][Ss][Ii][Nn]:([%w]+)')
    if asin then return 'asin:'..asin:upper() end
    local title=norm(props.title)
    if title=='' then return nil end
    return 'title:'..title..'|'..norm(props.authors)
end

-- Settings the reader never touched: language off, nothing chosen or studied.
function M.untouched(raw)
    if type(raw)~='table' then return true end
    if raw.adoption_checked then return false end
    if raw.language~=nil and raw.language~='off' then return false end
    for _,k in ipairs({'anki_ready','anki_sessions','previous_single_language','mixed_upgrade'}) do
        if type(raw[k])=='table' and next(raw[k]) or (type(raw[k])~='table' and raw[k]~=nil) then return false end
    end
    return true
end

local function clone(t) if type(t)~='table' then return t end;local r={};for k,v in pairs(t) do r[k]=clone(v) end;return r end

local function load(path)
    local chunk=loadfile(path)
    if not chunk then return nil end
    setfenv(chunk,{})
    local ok,data=pcall(chunk)
    return ok and type(data)=='table' and data or nil
end

-- Candidate sidecars: <dir>/*.sdr/metadata.*.lua, excluding this file's own.
-- list(dir) returns entry names; mtime(path) returns a number or nil.
function M.find(file,props,md5,fs)
    local id=M.identity(props)
    if not id or type(file)~='string' then return nil end
    local dir,name=file:match('^(.*)/([^/]+)$')
    if not dir then return nil end
    local own=name:gsub('%.[^.]+$','')..'.sdr'
    local best,best_time
    for _,entry in ipairs(fs.list(dir) or {}) do
        if entry~=own and entry:match('%.sdr$') then
            for _,meta in ipairs(fs.list(dir..'/'..entry) or {}) do
                if meta:match('^metadata%.[%w]+%.lua$') then
                    local path=dir..'/'..entry..'/'..meta
                    local data=load(path)
                    local opts=data and data.languageexposure
                    if opts and data.partial_md5_checksum~=md5 and M.identity(data.doc_props)==id
                        and type(opts.language)=='string' and opts.language~='off' then
                        local t=fs.mtime(path) or 0
                        if not best_time or t>best_time then best,best_time={options=opts,md5=data.partial_md5_checksum},t end
                    end
                end
            end
        end
    end
    return best
end

-- Returns the options to use: adopted from an earlier copy, or raw as given.
function M.adopt(raw,file,props,md5,fs)
    if not M.untouched(raw) or not M.identity(props) then return raw,nil end
    local found=M.find(file,props,md5,fs)
    local result=found and clone(found.options) or (raw or {})
    result.adoption_checked=true
    if found then result.adopted_from=found.md5 end
    return result,found
end


-- What the relay needs to find this book on Hardcover: title, first author,
-- ISBN-13s (ISBN-10s converted) and the Amazon ASIN, from KOReader's doc_props.
local function isbn13(code)
    code=code:gsub('%-',''):upper()
    if #code==13 and code:match('^%d+$') then return code end
    if #code~=10 or not code:sub(1,9):match('^%d+$') then return nil end
    local core='978'..code:sub(1,9);local sum=0
    for i=1,12 do sum=sum+tonumber(core:sub(i,i))*(i%2==1 and 1 or 3) end
    return core..tostring((10-sum%10)%10)
end
function M.lookupIds(props)
    if type(props)~='table' then return nil end
    local title=type(props.title)=='string' and props.title:gsub('%s+',' '):gsub('^ ',''):gsub(' $','') or ''
    if title=='' then return nil end
    local out={title=title:sub(1,300)}
    if type(props.authors)=='string' and props.authors~='' then
        out.authors=(props.authors:match('^[^\n;&]+') or props.authors):gsub('%s+',' '):gsub('^ ',''):gsub(' $',''):sub(1,200)
    end
    local ids=type(props.identifiers)=='string' and props.identifiers or ''
    local isbns,seen={},{}
    for raw in ids:gmatch('[Ii][Ss][Bb][Nn][:%s]*([%dXx%-]+)') do
        local code=isbn13(raw)
        if code and code:match('^97[89]%d+$') and not seen[code] and #isbns<5 then seen[code]=true;isbns[#isbns+1]=code end
    end
    if #isbns>0 then out.isbn=isbns end
    local asin=ids:match('urn:asin:([%w]+)') or ids:match('[Aa][Ss][Ii][Nn]:([%w]+)') or ids:match('mobi%-asin:([%w]+)')
    if asin and #asin==10 then out.asin=asin:upper() end
    return out
end

function M.koreaderFs()
    local lfs=require('libs/libkoreader-lfs')
    return {
        list=function(dir)
            local names={};local ok=pcall(function() for n in lfs.dir(dir) do if n~='.' and n~='..' then names[#names+1]=n end end end)
            return ok and names or {}
        end,
        mtime=function(path) return lfs.attributes(path,'modification') end,
    }
end

return M
