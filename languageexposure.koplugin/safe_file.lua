-- Saving files so that a full disk or a power cut never puts a short file in
-- place of a good one. KOReader's util.writeToFile ignores write and close
-- errors and returns true, so a full disk renamed cut-off files over good ones
-- (a cut-off offline-study.json closed KOReader on every book open).
local F={}
local counter=0
local pid_cache
-- This process (sync workers are forked; two at once must not share a temp name).
local ffi_getpid
local function pid()
    local f=io.open('/proc/self/stat','rb')
    local id=f and (f:read('*l') or ''):match('^(%d+)')
    if f then f:close() end
    if id then return id end
    if ffi_getpid==nil then
        local ok,ffi=pcall(require,'ffi')
        if ok and type(ffi)=='table' and ffi.cdef and ffi.C then
            pcall(ffi.cdef,'int getpid(void);')
            ffi_getpid=function()
                local okp,n=pcall(function() return tonumber(ffi.C.getpid()) end)
                return okp and n and n>0 and tostring(n) or nil
            end
        else ffi_getpid=false end
    end
    return (ffi_getpid and ffi_getpid()) or pid_cache or '0'
end

-- fsync an open file (KOReader's ffi/util is the only way to it). Returns false when the call raised or said it failed: the bytes
-- may then be only in the page cache, and nothing that depends on them being on the disk (an ack, a meta that counts them) may go
-- on. A build without the call (a test, an old KOReader) cannot be helped: that is true.
local function call(name,arg)
    local okr,u=pcall(require,'ffi/util')
    if not okr or type(u)~='table' or not u[name] then return true end   -- no way to sync here: nothing can be done about it
    local ok,r,err=pcall(u[name],arg)
    if not ok then return false end
    if r==false or (r==nil and err~=nil) then return false end
    return true
end
function F.fsync(h) return call('fsyncOpenedFile',h) end
-- fsync the folder of `path` (a created, renamed or removed name is only durable after this). Same contract as F.fsync.
function F.fsyncDir(path) return call('fsyncDirectory',path) end

-- Write `data` to `path`: all of it to a temporary file, checked (write, flush,
-- close, size), fsynced, then renamed over. Raises on any failure, leaving the
-- old file untouched. durable=false skips the fsyncs (caches, temporary files).
function F.write(path,data,durable)
    counter=counter+1
    local tmp=path..'.pending-'..pid()..'-'..counter
    local f,err=io.open(tmp,'wb')
    if not f then error('Could not save '..path..': '..tostring(err),2) end
    local ok,werr=f:write(data)
    if ok then ok,werr=f:flush() end
    if ok and durable~=false and not F.fsync(f) then ok,werr=false,'fsync failed' end
    local closed,cerr=f:close()
    local size
    if ok and closed then
        local c=io.open(tmp,'rb');if c then size=c:seek('end');c:close() end
    end
    if not ok or not closed or size~=#data then
        os.remove(tmp)
        error('Could not save '..path..' (is the Kindle full?): '..tostring(werr or cerr or 'only part was written'),2)
    end
    local renamed,rerr=os.rename(tmp,path)
    if not renamed then os.remove(tmp);error('Could not save '..path..': '..tostring(rerr),2) end
    -- the new name is only durable once its folder is: a failure here is raised (the file is in place, but the caller must not
    -- count on it surviving a power cut)
    if durable~=false and not F.fsyncDir(path) then error('Could not save '..path..': the folder could not be synced',2) end
    return true
end

-- An unreadable file is moved aside (kept for recovery), never overwritten.
-- Returns the new name, or nil when there was nothing to move.
function F.quarantine(path)
    local aside=path..'.damaged-'..os.date('%Y%m%d-%H%M%S')
    if os.rename(path,aside) then return aside end
end

-- The whole file, or nil when it is missing or larger than `limit`.
function F.read(path,limit)
    local f=io.open(path,'rb');if not f then return nil end
    local size=f:seek('end');f:seek('set',0)
    if limit and size and size>limit then f:close();return nil end
    local data=f:read('*a');f:close()
    return data
end

return F
