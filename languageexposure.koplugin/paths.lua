-- Where books live, in one place. On a Kindle: /mnt/us/Books (plus KOReader's
-- home folder), Amazon's /mnt/us/documents and its Downloads folder, exactly as
-- the plugin has always used them. On any other device (KOReader for macOS):
-- KOReader's home folder, else ~/Books (created on first use), and no Amazon
-- folders at all.
local P={}
P.KINDLE_BOOKS='/mnt/us/Books'
P.KINDLE_DOCUMENTS='/mnt/us/documents'
P.KINDLE_DOWNLOADS='/mnt/us/documents/Downloads/Items01'

-- Device and settings access, replaceable in tests.
P.env={
    isKindle=function()
        local ok,Device=pcall(require,'device')
        if not ok or type(Device)~='table' or type(Device.isKindle)~='function' then return nil end
        local okk,k=pcall(Device.isKindle,Device)
        if not okk or type(k)~='boolean' then return nil end
        return k
    end,
    homeDir=function() return G_reader_settings and G_reader_settings:readSetting('home_dir') or nil end,
    HOME=function() return os.getenv('HOME') end,
    mkdir=function(path)
        local ok,lfs=pcall(require,'libs/libkoreader-lfs')
        if not ok then return false end
        if lfs.attributes(path,'mode')=='directory' then return true end
        return lfs.mkdir(path)==true
    end,
}

function P.isKindle() return P.env.isKindle()==true end
-- True only when device detection worked and said "not a Kindle". Decisions that must never reach a Kindle (the OPDS plug-in,
-- which holds a Calibre login) use this: when detection fails the device is treated as a Kindle.
function P.isDesktop() return P.env.isKindle()==false end

local function usable(dir) return type(dir)=='string' and dir~='' end

-- The folders that hold book files, the main one first. A Kindle: Books, then
-- KOReader's home folder (as the plugin always listed them; the caller checks
-- which exist). Elsewhere: the home folder, else ~/Books, made if missing.
-- `home`: KOReader's home folder when the caller has it (default: the setting).
function P.books(home)
    if home==nil then home=P.env.homeDir() end
    if P.isKindle() then return {P.KINDLE_BOOKS,home} end
    if usable(home) then return {home} end
    local base=P.env.HOME()
    if not usable(base) then return {} end
    local dir=base..'/Books'
    pcall(P.env.mkdir,dir)
    return {dir}
end
-- Amazon's documents folder (Kindle only), else nil.
function P.kindleDocuments() return P.isKindle() and P.KINDLE_DOCUMENTS or nil end
-- Amazon's downloads in progress (Kindle only), else nil.
function P.kindleDownloads() return P.isKindle() and P.KINDLE_DOWNLOADS or nil end

return P
