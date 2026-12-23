-- 不碰網路的函式。參數：腳本以 "test" 身分執行時回傳的表
local M = ...
local BOM = "\239\187\191"
local HEAD = "Timestamp,Username,Quote,Clip\n"

local function eq(got, want)
  if got ~= want then
    assert(false, ("得到 %q\n應為 %q\n%s"):format(tostring(got), tostring(want), debug.traceback("", 2)))
  end
end

-- 指令
eq(M.match_command("!名言 你好", "!名言"), "你好")
eq(M.match_command("  !名言你好  ", "!名言"), "你好")
eq(M.match_command("!QUOTE Hello  World", "!quote"), "Hello  World")
eq(M.match_command("!名言　全形空白　", "!名言"), "全形空白")
eq(M.match_command("!名言 重複\243\160\128\128", "!名言"), "重複")
eq(M.match_command("!名言", "!名言"), nil)
eq(M.match_command("!名言 \243\160\128\128", "!名言"), nil)
eq(M.match_command("他說 !名言 你好", "!名言"), nil)
eq(M.match_command("隨便", ""), nil)

-- 頻道名稱
for _, s in ipairs({ "Streamer", " @streamer ", "https://www.twitch.tv/Streamer", "twitch.tv/streamer/", "https://www.twitch.tv/streamer?referrer=raid",
  "https://m.twitch.tv/streamer/videos", "https://www.twitch.tv/popout/streamer/chat?popout=", "https://www.twitch.tv/moderator/streamer",
  "https://www.twitch.tv/popout/moderator/streamer/chat", "https://dashboard.twitch.tv/popout/u/streamer/stream-manager/chat" }) do
  eq(M.clean_channel(s), "streamer")
end
eq(M.clean_channel(""), "")
eq(M.clean_channel("小明台"), "小明台")
eq(M.clean_channel("https://www.twitch.tv/moderator"), "moderator")

-- 誰可以用指令。標記的格式照真的聊天室
local function may(role, badges, tags)
  local allowed = {}
  for name in role:gmatch("%w+") do allowed["who_" .. name] = true end
  return M.may_use(M.parse_irc("@badge-info=;badges=" .. badges .. ";" .. tags .. ";user-type= :a!a@a PRIVMSG #b :x").tags, allowed) or false
end
for _, person in ipairs({ -- 哪些身分、徽章、標記
  { "viewer", "", "mod=0;subscriber=0" },
  { "viewer", "premium/1", "mod=0;subscriber=0" },
  { "subscriber", "subscriber/12,bits/100", "mod=0;subscriber=1" },
  { "subscriber", "founder/0", "mod=0;subscriber=0" },
  { "vip", "vip/1", "mod=0;subscriber=0;vip=1" },
  { "vip subscriber", "vip/1,subscriber/3", "mod=0;subscriber=1;vip=1" },
  { "moderator", "moderator/1", "mod=1;subscriber=0" },
  { "moderator subscriber", "lead_moderator/1,subscriber/3", "mod=1;subscriber=1" },
  { "broadcaster", "broadcaster/1,subscriber/0", "mod=0;subscriber=1" },
}) do
  for _, role in ipairs({ "viewer", "subscriber", "vip", "moderator", "broadcaster" }) do
    eq(person[2] .. role .. tostring(may(role, person[2], person[3])), person[2] .. role .. tostring(person[1]:find(role, 1, true) ~= nil))
  end
  eq(may("", person[2], person[3]), false)
end

-- 中文字數
eq(M.utf8_len("a名言😀"), 4)
eq(M.utf8_sub("a名言😀b", 4), "a名言😀")
eq(M.utf8_sub("名言", 9), "名言")

-- 回覆
local values = { quote = "好", date = "2026/12/22", streamer_name = "小明台", clip_url = "" }
eq(M.reply_text("「{quote}」 by {streamer_name} on {date} {clip_url}", values), "「好」 by 小明台 on 2026/12/22")
eq(M.reply_text("{quote} {不認得} {unknown} %1", values), "好 {不認得} {unknown} %1")
values.quote, values.clip_url = ("字"):rep(495), "https://www.twitch.tv/streamer/clip/Slug"
local long = M.reply_text("「{quote}」 {clip_url}", values)
eq(M.utf8_len(long), 500)
eq(long:sub(-#values.clip_url), values.clip_url)
eq(M.utf8_len(M.reply_text(("長"):rep(600), values)), 500)

-- JSON
local j = M.json_decode('{"a":[1,-2.5e2,true,false,null,"x"],"s":"\\u540d\\u8a00 \\ud83d\\ude00 \\"q\\" \\\\ \\n","o":{},"e":[]}')
eq(j.a[1] + j.a[2], -249)
eq(j.a[6], "x")
eq(j.s, '名言 😀 "q" \\ \n')
local back = M.json_decode(M.json_encode({ s = 'C:\\名言\\"a"\n\1', n = 30, t = true, f = false }))
eq(back.s, 'C:\\名言\\"a"\n\1')
eq(back.n, 30)
eq(back.t, true)
eq(back.f, false)
eq(pcall(M.json_decode, "<html>"), false)
eq(pcall(M.json_decode, ""), false)
eq(pcall(M.json_decode, '{"a":'), false)

-- CSV
eq(M.csv_row("t", "u", 'a,"b"', ""), 't,u,"a,""b""",\n')
eq(M.csv_upgrade(""), nil)
eq(M.csv_upgrade(HEAD .. "t,u,q,\n"), nil)
eq(M.csv_upgrade(BOM .. "Timestamp,Username,Quote,Clip\r\nt,u,q,\r\n"), nil)
eq(M.csv_upgrade("Timestamp,Username,Quote\r\nt,u,q\r\n"), HEAD .. "t,u,q,\n")
eq(M.csv_upgrade(BOM .. "Timestamp,Username,Quote\nt,u,q"), BOM .. HEAD .. "t,u,q,\n")
eq(M.csv_upgrade('t,u,"a,\nb ""c"""\nt,u,q,https://x\n'), HEAD .. 't,u,"a,\nb ""c""",\nt,u,q,https://x\n')
eq(M.csv_upgrade("2024-01-01 10:00:00,u,q,Clip\nt,u,q2,\n"), HEAD .. "2024-01-01 10:00:00,u,q,\nt,u,q2,\n")

-- 舊插件各個版本留下的狀況
local ROW = "2024-01-01 10:00:00,u,"
eq(M.csv_upgrade(BOM .. "Timestamp,Username,Quote\n" .. BOM .. ROW .. "一\n" .. BOM .. ROW .. "二\n"), BOM .. HEAD .. ROW .. "一,\n" .. ROW .. "二,\n")
eq(M.csv_upgrade(HEAD .. ROW .. "一,Clip\n" .. ROW .. "二,\n"), HEAD .. ROW .. "一,\n" .. ROW .. "二,\n") -- 標題列後來補上了
eq(M.csv_upgrade(HEAD .. BOM .. "Timestamp,Username,Quote,\n" .. ROW .. "一,\n"), HEAD .. ROW .. "一,\n")
eq(M.csv_upgrade(HEAD .. "Timestamp,Username,Quote\n" .. ROW .. "一\n"), HEAD .. ROW .. "一,\n")
eq(M.csv_upgrade(ROW .. "一\n" .. ROW .. "二\n"), HEAD .. ROW .. "一,\n" .. ROW .. "二,\n") -- 完全沒有標題列
eq(M.csv_upgrade(HEAD .. ROW .. '"a,Clip",\n' .. ROW .. "Clip,https://x\n"), nil) -- 名言本身就是這個字，不能動
eq(M.csv_upgrade(ROW .. "Clip\n"), HEAD .. ROW .. "Clip,\n")
eq(M.csv_upgrade(ROW .. '"多行\nTimestamp,Username,Quote\n",Clip\n'), HEAD .. ROW .. '"多行\nTimestamp,Username,Quote\n",\n')

-- 裡面有幾則
local function count(content) return (select(2, M.csv_upgrade(content))) end
eq(count(""), 0)
eq(count(HEAD), 0)
eq(count(BOM .. HEAD .. "t,u,q,\r\nt,u,q2,"), 2) -- 最後一行沒有換行
eq(count(HEAD .. 't,u,"a,\nb ""c""",\nt,u,q,https://x\n'), 2) -- 名言裡有換行
eq(count(ROW .. "一\nTimestamp,Username,Quote\n" .. ROW .. "二\n\n"), 2) -- 標題列和空行不算
eq(count(HEAD .. "t,u,q,\n,,,\n"), 1) -- 在 Excel 清空的列還會留著逗號

-- 每種語言都要有同樣的文字、同樣的 {欄位}
local function fields(text)
  local found = {}
  for name in text:gmatch("{([%w_]+)}") do found[#found + 1] = name end
  table.sort(found)
  return table.concat(found, ",")
end
for language, texts in pairs(M.TEXT) do
  for key, text in pairs(M.TEXT.en) do eq(language .. key .. fields(texts[key] or "沒有翻譯"), language .. key .. fields(text)) end
  for key in pairs(texts) do assert(M.TEXT.en[key], language .. " 多了 " .. key) end
end
for locale, language in pairs({ ["zh-TW"] = "zh-TW", ["zh-CN"] = "zh-TW", ["en-US"] = "en", ["en-GB"] = "en", ["ja-JP"] = "en", [""] = "en" }) do
  eq(M.pick_language(locale), language)
end

-- 剪輯長度：剛開播時不能要求比 Twitch 收到的還長
eq(M.clip_length(60, nil), 60)
eq(M.clip_length(60, 3600), 60)
eq(M.clip_length(30, 31), 21)
eq(M.clip_length(60, 15.2), 5)
eq(M.clip_length(60, 14.9), nil)

-- 公式：Excel 會執行的要變成文字，一般聊天不要動
for _, s in ipairs({ "=1+1", "=HYPERLINK(\"http://x\")", "＝1", "+cmd|' /C calc'!A0", "-2+3+cmd|' /C calc'!A0", "@SUM(1)", "－A(1)" }) do eq(M.csv_text(s), "'" .. s) end
for _, s in ipairs({ "你好", "-_-", "@某人 早安", "+1", "1=1", "" }) do eq(M.csv_text(s), s) end
eq(M.csv_text("a\1b\tc"), "a b c")
eq(M.csv_text("\1=1+1"), "'=1+1")
eq(M.csv_text("a;=cmd|' /C calc'!A0;b"), "a；=cmd|' /C calc'!A0；b")
eq(M.csv_text("a;b"), "a;b")

-- 觀眾不能讓實況主的帳號說出指令
local function reply(template, quote) return M.reply_text(template, { quote = quote, clip_url = "" }) end
eq(reply("{quote}", "/ban x"), "> /ban x")
eq(reply(" {quote} {clip_url}", "!title x"), "> !title x")
eq(reply("\227\128\128{quote}", "/ban x"), "> /ban x")
eq(reply("{quote}", "你好"), "你好")
eq(reply("「{quote}」", "!title x"), "「!title x」")
eq(reply("!q {quote}", "x"), "!q x") -- 實況主自己寫的不管
eq(reply("{quote}", "{clip_url}{quote}"), "> {clip_url}{quote}")

-- 聊天室
local m = M.parse_irc("@id=abc;room-id=1000;source-room-id= :viewer!viewer@viewer.tmi.twitch.tv PRIVMSG #streamer :!名言 a : b")
eq(m.command, "PRIVMSG")
eq(m.nick, "viewer")
eq(m.text, "!名言 a : b")
eq(m.tags["room-id"], "1000")
eq(m.tags["source-room-id"], "")
eq(M.parse_irc("PING :tmi.twitch.tv").text, "tmi.twitch.tv")
eq(M.parse_irc(":tmi.twitch.tv NOTICE * :Login authentication failed").text, "Login authentication failed")
eq(M.parse_irc(":tmi.twitch.tv RECONNECT").command, "RECONNECT")
eq(M.parse_irc("").command, nil)

-- 診斷資訊
local home = "C:\\Users\\Ann Lee"
eq(M.hide_user("C:/Users/Ann Lee/Documents/a.csv\nC:\\USERS\\ann lee\\x", home), "C:/Users/…/Documents/a.csv\nC:\\USERS\\…\\x")
eq(M.hide_user("D:/Ann Lee 2/a.csv Ann Lee", home), "D:/Ann Lee 2/a.csv Ann Lee")
eq(M.hide_user("C:\\Users\\小明\\文件\\a.csv", "C:\\Users\\小明"), "C:\\Users\\…\\文件\\a.csv")
eq(M.hide_user("a/b//c", ""), "a/b//c")
local logged = "1: CPU Name: x\r\n2: [quotes-to-csv] a\r\n3: ==== Streaming Start ====\r\n4: - source: 'x'\r\n5: Loaded lua script: quotes-to-csv.lua"
eq(table.concat(M.log_lines(logged, 9), "|"), "2: [quotes-to-csv] a|3: ==== Streaming Start ====|5: Loaded lua script: quotes-to-csv.lua")
eq(table.concat(M.log_lines(logged, 2), "|"), "3: ==== Streaming Start ====|5: Loaded lua script: quotes-to-csv.lua")
eq(#M.log_lines("", 9), 0)

eq(M.escape_html('<img src="//x/y">&'), "&lt;img src=&quot;//x/y&quot;&gt;&amp;")
