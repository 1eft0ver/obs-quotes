-- 假的 obslua：只有腳本用得到的部分。tests/run.py 用它在 OBS 外面跑腳本。
-- 參數：腳本路徑、腳本內容、設定（Lua 程式碼，回傳一張表）
local path, source, settings_code = ...
local settings = loadstring(settings_code)()
local defaults = {}

-- OBS 也是這樣換掉的：只寫 log，不會中斷
function error(message) io.stderr:write("[obs error()] ", tostring(message), "\n") end

local function get(empty)
  return function(data, name)
    if data[name] ~= nil then return data[name] end
    if defaults[name] ~= nil then return defaults[name] end
    return empty
  end
end
local function set_default(_, name, v) defaults[name] = v end
local function add(page, name, description, extra)
  local prop = { name = name, description = description, visible = true, extra = extra }
  page[#page + 1], page[name] = prop, prop
  return prop
end

obslua = {
  OBS_TEXT_DEFAULT = 0, OBS_TEXT_INFO = 3,
  OBS_PATH_FILE_SAVE = 1, OBS_GROUP_NORMAL = 1, OBS_GROUP_CHECKABLE = 2,
  obs_data_get_string = get(""), obs_data_get_bool = get(false), obs_data_get_int = get(0),
  obs_data_set_default_string = set_default, obs_data_set_default_bool = set_default, obs_data_set_default_int = set_default,
  obs_data_set_string = function(data, name, v) data[name] = v end,
  obs_data_erase = function(data, name) data[name] = nil end,
  obs_get_version_string = function() return "33.0.3" end,
  obs_get_locale = function() return os.getenv("QTC_LOCALE") or "zh-TW" end,
  obs_properties_create = function() return {} end,
  obs_properties_add_text = add, obs_properties_add_path = add, obs_properties_add_int_slider = add,
  obs_properties_add_button = add, obs_properties_add_bool = add, obs_properties_add_int = add,
  obs_frontend_streaming_active = function() return false end,
  obs_properties_add_group = function(page, name, description, _, group)
    add(page, name, description)
    for _, prop in ipairs(group) do page[prop.name] = prop end
  end,
  obs_properties_get = function(page, name) return assert(page[name], name) end,
  obs_property_set_description = function(prop, text) prop.description = text end,
  obs_property_set_visible = function(prop, visible) prop.visible = visible end,
  obs_property_set_modified_callback = function(prop, callback) prop.modified = callback end,
  OBS_FRONTEND_EVENT_STREAMING_STARTED = 1, OBS_FRONTEND_EVENT_STREAMING_STOPPED = 3,
  obs_frontend_add_event_callback = function(callback) on_frontend_event = callback end,
  obs_frontend_get_scene_collections = function() return { "主要" } end,
}

-- 這兩個程式庫在 OBS 外面用不了。給一個假的主視窗，自動更新設定頁的那條執行緒才會跑（這裡沒有腳本視窗，找不到按鈕就會結束）。
-- 記錄都寫到 stderr，別的執行緒的也是
local ffi = require("ffi")
local load = ffi.load
local profile = ffi.new("char[?]", 1000, os.getenv("QTC_PROFILE") or "")
local fake = {
  ["obs-frontend-api"] = {
    obs_frontend_get_main_window_handle = function() return ffi.cast("void *", 1) end,
    obs_frontend_get_current_profile_path = function() return profile end,
  },
  obs = { bfree = function() end, blog = function(_, _, text) io.stderr:write(text, "\n") end },
}
function ffi.load(name) return fake[name] or load(name) end

assert(loadstring(source, path))()

local page -- 最近一次打開的設定頁
local function open_page()
  page = script_properties()
  return page
end
-- 說明文字會顯示什麼：設定裡有同名的值，OBS 就顯示那個
local function shown(prop) return prop.extra == obslua.OBS_TEXT_INFO and settings[prop.name] or prop.description end

-- 給 run.py 呼叫的
function start() script_defaults(settings) script_load(settings) script_update(settings) end
function streaming(event) on_frontend_event(obslua["OBS_FRONTEND_EVENT_STREAMING_" .. event]) end
function change(name, v) -- 使用者在設定頁改了一個欄位。選檔案時，選到同一個也算
  settings[name] = v
  script_update(settings)
  local prop = (page or open_page())[name]
  if prop.modified then prop.modified(page, prop, settings) end
end
function added() -- OBS 30.2 加入或重新載入腳本之後，會拿一份空白的設定來通知「檔案選過了」
  local prop = open_page().csv_path
  prop.modified(page, prop, {})
end
function save() script_save(settings) end
function infos() -- 所有說明文字的名稱
  local names = {}
  for name, prop in pairs(open_page()) do
    if type(name) == "string" and prop.extra == obslua.OBS_TEXT_INFO then names[#names + 1] = name end
  end
  return table.concat(names, " ")
end
function setting(name) return tostring(settings[name]) end
function default(name) return tostring(defaults[name]) end
function show(name)
  local prop = open_page()[name]
  return (prop.visible and "" or "(隱藏)") .. shown(prop)
end
function last(name) return shown(page[name]) end -- 不重開設定頁，看現在畫著什麼
function click(name)
  open_page()
  page[name].extra(page, page[name])
  return shown(page.status)
end
