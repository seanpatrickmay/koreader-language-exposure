-- SPDX-License-Identifier: AGPL-3.0-or-later
-- HTTPS for the child processes that talk to a sync relay (companion_client.lua,
-- relay_call.lua, and optional background update checks).
-- On a Kindle: ssl.https.request, called exactly as before.
-- On macOS: the child of fork() in a multi-threaded app (KOReader's SDL window)
-- must not call getaddrinfo or most of libSystem (it crashed in os_log under
-- getaddrinfo), so the request runs in /usr/bin/curl, a fresh process
-- (fork + exec), and the child only reads and writes files.
-- request(req, opts) takes ssl.https's table (url, method, headers, source,
-- sink, cafile, protocol, redirect=false) and answers as it does:
-- 1, code, headers, status, or nil, err. opts (curl only): connect, timeout
-- (seconds), max_bytes.
local M={}
M.os=nil           -- tests: 'OSX' or 'Linux' in place of jit.os
M.CURL='/usr/bin/curl'
M.MAX_BYTES=64*1024*1024

function M.useCurl() return (M.os or jit.os)=='OSX' end

local function quote(s) return "'"..tostring(s):gsub("'","'\\''").."'" end
M.quote=quote
-- Overridable in tests.
M.tmpname=os.tmpname
function M.execute(cmd) return os.execute(cmd) end
local function readAll(path)
    local f=io.open(path,'rb');if not f then return nil end
    local d=f:read('*a');f:close();return d
end
local function writeAll(path,data)
    local f=io.open(path,'wb');if not f then return false end
    local ok=f:write(data);local closed=f:close()
    return ok and closed and true or false
end
-- os.execute's answer as an exit code: LuaJIT gives system()'s wait status
-- (exit*256), Lua 5.2 mode gives true/false, 'exit', code.
local function exitCode(a,_,c)
    if type(a)=='number' then return a>255 and math.floor(a/256) or a end
    if a==true then return 0 end
    return tonumber(c) or 1
end

-- The headers of the last response in a -D dump (one block per response,
-- names lowercased as luasocket gives them), and its status line.
function M.parseHeaders(raw)
    local headers,status={},nil
    for line in (raw or ''):gmatch('[^\r\n]+') do
        if line:match('^HTTP/') then headers,status={},line
        else
            local name,value=line:match('^([^:%s]+):%s*(.-)%s*$')
            if name then
                name=name:lower()
                headers[name]=headers[name] and (headers[name]..', '..value) or value
            end
        end
    end
    return headers,status
end

-- The curl command line (no secret on it: headers go through a file).
function M.command(req,opts,files)
    local parts={quote(M.CURL),'-sS','--proto','=https','--tlsv1.2',
        '--connect-timeout',tostring(math.floor(opts.connect or 10)),
        '--max-time',tostring(math.floor(opts.timeout or 60)),
        '--max-filesize',tostring(math.floor(opts.max_bytes or M.MAX_BYTES)),
        '-X',quote(req.method or 'GET'),
        '-H',quote('@'..files.headers),
        '-o',quote(files.body),'-D',quote(files.dump),'-w',quote('%{http_code}')}
    if req.redirect~=false then parts[#parts+1]='-L' end
    if req.cafile then parts[#parts+1]='--cacert';parts[#parts+1]=quote(req.cafile) end
    if files.upload then parts[#parts+1]='--data-binary';parts[#parts+1]=quote('@'..files.upload)
    elseif req.method and req.method~='GET' and req.method~='HEAD' then
        parts[#parts+1]='--data-binary';parts[#parts+1]="''"   -- Content-Length: 0, as ssl.https sends
    end
    parts[#parts+1]='--';parts[#parts+1]=quote(req.url)
    return table.concat(parts,' ')..' >'..quote(files.code)..' 2>'..quote(files.err)
end

function M.curlRequest(req,opts)
    opts=opts or {}
    if type(req)~='table' or type(req.url)~='string' or not req.url:match('^https://') then
        return nil,'only https URLs'
    end
    local lines={}
    for name,value in pairs(req.headers or {}) do
        name,value=tostring(name),tostring(value)
        -- curl sets the length itself from what it sends.
        if name:lower()~='content-length' then
            if (name..value):find('[\r\n]') then return nil,'bad header' end
            lines[#lines+1]=name..': '..value
        end
    end
    local files={}
    for _,k in ipairs({'headers','body','dump','code','err'}) do files[k]=M.tmpname() end
    local function cleanup() for _,p in pairs(files) do os.remove(p) end end
    if not writeAll(files.headers,table.concat(lines,'\n')..'\n') then cleanup();return nil,'cannot write request' end
    if req.source then
        local parts={}
        local ok,serr=pcall(function()
            while true do
                local chunk,err=req.source()
                if chunk==nil then return err end
                parts[#parts+1]=chunk
            end
        end)
        if not ok then cleanup();return nil,tostring(serr) end
        if serr~=nil then cleanup();return nil,serr end
        files.upload=M.tmpname()
        if not writeAll(files.upload,table.concat(parts)) then cleanup();return nil,'cannot write request' end
    end
    local exit=exitCode(M.execute(M.command(req,opts,files)))
    local code=tonumber((readAll(files.code) or ''):match('(%d%d%d)'))
    local errtext=(readAll(files.err) or ''):gsub('%s+$','')
    local headers,status=M.parseHeaders(readAll(files.dump))
    local body=readAll(files.body) or ''
    cleanup()
    if exit~=0 or not code or code==0 then
        return nil,'curl '..tostring(exit)..(errtext~='' and (': '..errtext) or '')
    end
    if req.sink then
        local pos=1
        while pos<=#body do
            local ok,err=req.sink(body:sub(pos,pos+8191))
            if not ok then return nil,err end
            pos=pos+8192
        end
        req.sink(nil)
    end
    return 1,code,headers,status
end

function M.request(req,opts)
    if M.useCurl() then return M.curlRequest(req,opts) end
    return require('ssl.https').request(req)
end

return M
