-- SPDX-License-Identifier: AGPL-3.0-or-later
-- One request to the sync relay without blocking the screen: a child process does
-- the HTTPS call (as companion_client.lua does) and the answer
-- is picked up by polling. Works with or without a book open.
-- call(method, route, body_table_or_nil, done(result, code, err)).
local C={}
C.TIMEOUT=40
C.CONFIG_FILE='languageexposure-relay.json'

local function readJson(path)
    local f=io.open(path,'rb')
    if not f then return nil end
    local raw=f:read('*a');f:close()
    local ok,v=pcall(require('json').decode,raw)
    if ok and type(v)=='table' then return v end
end

function C.config()
    local ok,c=pcall(function()
        local base=require('datastorage'):getSettingsDir()
        local cfg=readJson(base..'/'..C.CONFIG_FILE)
        if cfg then return cfg end
        local ok_compat,Compat=pcall(require,'personal_compat')
        if ok_compat and type(Compat)=='table' and type(Compat.relayConfig)=='function' then
            return Compat.relayConfig(base,function(p)
                local f=io.open(p,'rb');if not f then return nil end
                local raw=f:read('*a');f:close();return raw
            end,function(raw)
                local okd,v=pcall(require('json').decode,raw or '')
                if okd and type(v)=='table' then return v end
            end)
        end
    end)
    if ok and type(c)=='table' and type(c.url)=='string' and c.url:match('^https://[%w%.%-]+$')
        and type(c.token)=='string' and #c.token>=32 then return c end
end

-- The child's answer, to `out` through a .part file that is removed when the write fails (a full disk) or the
-- rename does. Returns true when `out` is in place.
function C.writeAnswer(out,data)
    local part=out..'.part'
    local f=io.open(part,'wb')
    if not f then
        local dir=out:match('^(.*)/[^/]+$')
        if dir and dir~='' then
            pcall(function() require('util').makePath(dir) end)
            f=io.open(part,'wb')
        end
    end
    if not f then return false end
    local ok=f:write(data)
    if ok then ok=f:flush() end
    local closed=f:close()
    if ok and closed and os.rename(part,out) then return true end
    os.remove(part)
    return false
end

function C.call(method,route,body,done)
    local UIManager=require('ui/uimanager')
    local JSON=require('json')
    local config=C.config()
    if not config then return done(nil,nil,'The relay is not set up on this Kindle') end
    local ffiutil=require('ffi/util')
    local DataStorage=require('datastorage')
    local out=DataStorage:getSettingsDir()..'/languageexposure/relay-call-'..tostring(os.time())..'-'..tostring(math.random(1e6))..'.json'
    local payload=body and JSON.encode(body) or nil
    -- (curl on macOS: no network call in a forked child, safe_https.lua)
    local https=require('safe_https')
    local pid=ffiutil.runInSubProcess(function()
        local ltn12=require('ltn12')
        require('socketutil'):set_timeout(10,30)
        local parts,size={},0
        local res,code=https.request({url=config.url..route,method=method,verify='peer',cafile='data/ca-bundle.crt',
            protocol='tlsv1_2',redirect=false,
            headers={Authorization='Bearer '..config.token,['Content-Type']='application/json',
                ['Content-Length']=tostring(payload and #payload or 0)},
            source=payload and ltn12.source.string(payload) or nil,
            sink=function(chunk,err)
                if err then return nil,err end
                if chunk then size=size+#chunk;if size>2*1024*1024 then return nil,'too large' end;parts[#parts+1]=chunk end
                return 1
            end},{connect=10,timeout=30,max_bytes=2*1024*1024+1})
        C.writeAnswer(out,JSON.encode{code=tonumber(code) or 0,ok=res~=nil,body=table.concat(parts)})
    end)
    if not pid then return done(nil,nil,'Could not start the request') end
    local started=os.time()
    local function poll()
        if not ffiutil.isSubProcessDone(pid) then
            if os.time()-started>C.TIMEOUT then
                pcall(ffiutil.terminateSubProcess,pid)
                os.remove(out);os.remove(out..'.part')   -- (a child cut off mid-write)
                return done(nil,nil,'The relay took too long to answer')
            end
            return UIManager:scheduleIn(0.5,poll)
        end
        local f=io.open(out,'rb')
        local raw=f and f:read('*a');if f then f:close() end
        os.remove(out);os.remove(out..'.part')
        local ok,r=pcall(JSON.decode,raw or '')
        if not ok or type(r)~='table' then return done(nil,nil,'No answer from the relay') end
        local okb,result=pcall(JSON.decode,r.body or '')
        result=okb and type(result)=='table' and result or nil
        if r.code==200 or r.code==201 then return done(result,r.code) end
        return done(result,r.code,(result and result.message) or ('The relay answered '..tostring(r.code)))
    end
    UIManager:scheduleIn(0.5,poll)
end

return C
