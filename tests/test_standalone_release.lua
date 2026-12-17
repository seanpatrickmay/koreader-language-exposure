-- SPDX-License-Identifier: AGPL-3.0-or-later
-- End-to-end verification of the built standalone languageexposure.koplugin
-- release bundle running on stock KOReader (zero personal shell, zero patches,
-- zero personal_compat, zero amazon_block, zero book_review, zero update_install).
local tmp = os.tmpname()
os.remove(tmp)
assert(os.execute("mkdir -p '" .. tmp .. "/out' '" .. tmp .. "/settings' '" .. tmp .. "/data'") == 0)

-- Build and verify the standalone release bundle into an isolated temp directory.
assert(os.execute("python3 tools/package_plugin.py --out '" .. tmp .. "/out' --verify >/dev/null") == 0,
    "tools/package_plugin.py --verify must succeed")

local bundle = tmp .. "/out/languageexposure.koplugin"
-- Load ONLY from the built bundle (never from the source folder).
package.path = bundle .. "/?.lua;tests/support/luajson/?.lua"

-- Verify _meta.lua has clean public metadata and no deprecated `name` field.
local meta = assert(dofile(bundle .. "/_meta.lua"))
assert(meta.fullname == "Language exposure" and meta.name == nil and type(meta.version) == "string" and meta.version:match("^%d+%.%d+%.%d+"),
    "clean _meta.lua with semantic version")

-- Minimal stock KOReader UI stubs.
local shown_messages, shown_widgets = {}, {}
local function cls()
    local c = {}
    c.__index = c
    function c:extend(t)
        local sub = t or {}
        sub.__index = sub
        return setmetatable(sub, { __index = self })
    end
    function c:new(o)
        local inst = setmetatable(o or {}, self)
        if inst.init then inst:init() end
        return inst
    end
    return c
end

local WidgetContainer = cls()
package.loaded["ui/widget/container/widgetcontainer"] = WidgetContainer
package.loaded["ui/widget/buttondialog"] = cls()
package.loaded["ui/widget/infomessage"] = { new = function(_, o) shown_messages[#shown_messages + 1] = o.text; return o end }
package.loaded["ui/widget/spinwidget"] = { new = function(_, o) shown_widgets[#shown_widgets + 1] = o; return o end }
package.loaded["ui/widget/textwidget"] = cls()
package.loaded["ui/font"] = { getFace = function() return { name = "cfont", size = 20 } end }
package.loaded["ffi/blitbuffer"] = { COLOR_BLACK = 0, COLOR_WHITE = 255, COLOR_DARK_GRAY = 64, COLOR_LIGHT_GRAY = 200 }
package.loaded["ui/uimanager"] = {
    show = function(_, w) shown_widgets[#shown_widgets + 1] = w end,
    close = function() end,
    scheduleIn = function() end,
    unschedule = function() end,
    setDirty = function() end,
}
package.loaded["datastorage"] = {
    getSettingsDir = function() return tmp .. "/settings" end,
    getDataDir = function() return tmp .. "/data" end,
}
package.loaded["device"] = {
    isKindle = function() return false end,
    screen = { scaleBySize = function(_, v) return v end, getWidth = function() return 1072 end, getHeight = function() return 1448 end },
}
package.loaded["ffi/util"] = {
    runInSubProcess = function() return nil end,
    isSubProcessDone = function() return true end,
    terminateSubProcess = function() end,
}
package.loaded["ui/network/manager"] = {
    getWifiState = function() return false end,
    getConnectionState = function() return false end,
    isConnected = function() return false end,
}
package.loaded["logger"] = { info = function() end, warn = function() end, err = function() end, dbg = function() end }
package.loaded["util"] = {
    makePath = function(p) os.execute("mkdir -p '" .. p .. "'") end,
    partialMD5 = function() return "0123456789abcdef0123456789abcdef" end,
}

local function makeStore(initial)
    local t = initial or {}
    return {
        readSetting = function(_, k, default)
            if t[k] == nil then return default end
            return t[k]
        end,
        saveSetting = function(_, k, v) t[k] = v end,
        flush = function() end,
    }
end
package.loaded["luasettings"] = { open = function() return makeStore({}) end }
G_reader_settings = makeStore({})

-- 1. Load main.lua from the standalone bundle and initialize on a stock KOReader UI.
local Exposure = require("main")
local registered = nil
local post_ready_cb = nil
local view_module_name = nil
local touch_zones = nil
local doc_settings = makeStore({})
local ui = {
    doc_settings = doc_settings,
    document = { file = tmp .. "/sample.epub" },
    rolling = {},
    view = {
        view_mode = "page",
        registerViewModule = function(_, name) view_module_name = name end,
    },
    menu = { registerToMainMenu = function(_, obj) registered = obj end },
    registerPostReaderReadyCallback = function(_, cb) post_ready_cb = cb end,
    registerTouchZones = function(_, zones) touch_zones = zones end,
}
local plugin = Exposure:new{ ui = ui, path = bundle }
assert(registered == plugin, "plugin must register itself with stock KOReader main menu")

-- 2. Verify stock KOReader Tools -> Language exposure menu works completely offline.
local menu_items = {}
plugin:addToMainMenu(menu_items)
local root = assert(menu_items.languageexposure, "menu_items.languageexposure must be populated")
assert(root.text == "Language exposure" and root.sorting_hint == "tools")
assert(type(root.sub_item_table) == "table" and #root.sub_item_table >= 8)

-- Languages submenu reflects the registry and toggles cleanly.
local lang_menu = root.sub_item_table[1]
assert(lang_menu.text_func():find("French", 1, true), "languages text_func lists active languages")
local fr_item = lang_menu.sub_item_table[1]
assert(fr_item.checked_func() == true)
fr_item.callback()
assert(fr_item.checked_func() == false, "toggling French off updates checked state immediately")
fr_item.callback()
assert(fr_item.checked_func() == true, "toggling French back on restores active state")

-- Words per page submenu supports Auto, Off, and exact SpinWidget selection.
local density_menu = root.sub_item_table[2]
assert(density_menu.text_func():find("Auto", 1, true))
density_menu.sub_item_table[2].callback() -- Off
assert(density_menu.text_func() == "Words per page (Off)")
assert(plugin:densityOff() == true)
density_menu.sub_item_table[1].callback() -- Auto
assert(density_menu.text_func():find("Auto", 1, true))

-- Phrases & sentences submenu toggles cleanly.
local levels_menu = root.sub_item_table[3]
assert(levels_menu.text_func() == "Phrases & sentences (Auto)")
levels_menu.sub_item_table[2].callback()
assert(levels_menu.text_func() == "Phrases & sentences (On)")
levels_menu.sub_item_table[3].callback()
assert(levels_menu.text_func() == "Phrases & sentences (Off)")
levels_menu.sub_item_table[1].callback()
assert(levels_menu.text_func() == "Phrases & sentences (Auto)")

-- 3. Post-reader-ready callback, lifecycle hooks, and optional fallbacks work cleanly without personal modules.
assert(type(post_ready_cb) == "function")
post_ready_cb()
assert(view_module_name == "languageexposure", "paint view module must register on stock KOReader")
assert(type(touch_zones) == "table" and touch_zones[1].id == "languageexposure_tap", "tap touch zone must register")
assert(plugin.client and plugin.client.config == nil, "offline by default with no relay config")

-- Even on Kindle, dailyNotices must NOT prompt to edit /etc/hosts when amazon_block is absent.
package.loaded["device"].isKindle = function() return true end
local before_widgets = #shown_widgets
plugin:dailyNotices()
assert(#shown_widgets == before_widgets, "dailyNotices stays silent without amazon_block")
package.loaded["device"].isKindle = function() return false end

-- showLanguages / onSuspend / onResume / onEndOfBook must never throw in standalone mode.
plugin:onSuspend()
plugin:onResume()
plugin:onEndOfBook()
plugin:showLanguages()

-- 4. Starter lexicon matches offline with zero packs installed.
local avail, first = plugin:match("cat", "she saw the", "was sitting", { "fr", "zh", "es" }, {})
assert(first and avail.fr and avail.fr.fr.text == "chat" and avail.zh.zh.text == "猫" and avail.es.es.text == "gato")

-- 5. Optional sync client stays off without settings/languageexposure-relay.json, and reads it when present.
local Client = require("companion_client")
assert(Client.new(plugin).config == nil, "no relay config without settings/languageexposure-relay.json")
assert(require("relay_call").config() == nil, "relay_call stays off without settings/languageexposure-relay.json")

local pub = assert(io.open(tmp .. "/settings/languageexposure-relay.json", "wb"))
pub:write('{"url":"https://sync.example.org","token":"' .. string.rep("b", 40) .. '"}')
pub:close()
local configured = Client.new(plugin)
assert(configured.config and configured.config.url == "https://sync.example.org" and configured.config.relay == true,
    "standalone build loads settings/languageexposure-relay.json")
assert(Client.cafile(configured.config) == "data/ca-bundle.crt")
assert(Client.installedUpdate() == nil)
assert(require("relay_call").config().url == "https://sync.example.org")

os.execute("rm -rf '" .. tmp .. "'")
print("PASS: standalone languageexposure.koplugin release bundle (menu, offline mode, zero personal leaks, public relay config)")
