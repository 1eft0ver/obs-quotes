-- OBS Quotes：名言存成 CSV（OBS 腳本，Windows）
--
-- 觀眾在 Twitch 聊天室輸入「!名言 內容」，就把內容存進 CSV、建立剪輯、在聊天室回覆。
-- 只需要 OBS：用 OBS 自帶的 LuaJIT 直接呼叫 OBS 自帶的 libcurl，不必另外安裝任何東西。
-- 安裝方式見 README.md，為什麼這樣設計見 docs/evaluation.md。
--
-- 這個檔案會以幾種身分執行（看第一個參數）：
--   沒有參數  OBS 載入的腳本。只負責設定頁，不連網、不開對話框。
--   "worker"  自己的執行緒：讀聊天室、存檔、剪輯、回覆、續期、更新。OBS 腳本的計時器跑在畫面執行緒上，
--             在那裡連網會掉格，所以連網全部放在這裡。
--   對話框    "connect" 連結帳號，"expired" 開 OBS 時發現授權失效，"copy" 選到的 CSV 寫不進去。
--             也在自己的執行緒，才不會擋住 worker。
--             不能開在設定頁的按鈕裡：對話框開著時 OBS 被關掉或切換場景群組，腳本會在自己的函式
--             還沒返回時被卸載，OBS 就當掉。
--   "refresh" 設定頁上的內容和現在的狀態不一樣了，讓它重畫。關著就等它打開，做完就結束。
-- 它們的 Lua 環境互相獨立，只透過一塊共用記憶體（qc_shared）交換設定與狀態。
--
-- 使用者看得到的文字都在下面的 TEXT，記錄檔一律用英文。要加一種語言，複製一份 en 來翻譯就好。
--
-- 注意：OBS 把全域的 error() 換成只寫 log、不會中斷的版本，要中斷一律用 assert(false, …)。

local ROLE, SHARED_PTR, SOURCE = ...

local VERSION = "0.1.3"
-- Twitch 開發者後台註冊的應用程式，用戶端類型要選「公開」（Public）。這不是密鑰，可以公開。
local CLIENT_ID = "5l48ik10a7hdhkvs3ih2y7ru2lt8gr"
-- 自動更新只從這裡下載，而且只裝用這把公鑰驗證得過的檔案。私鑰不在 GitHub 上，所以 repo 或帳號被盜也發不出更新。
-- 簽章的工具只放在維護者自己的電腦上。
local UPDATE_URL = "https://github.com/1eft0ver/obs-quotes/releases/latest/download/quotes-to-csv.lua"
local UPDATE_KEY = "c39fb9aa1192165b48c139337a9712ee11d6d007630cf77c9956308c7e9fd451023c4035c6401167fbb533cddbfe4b422fc12d994e806c8adfc310e0e9824293"
local SCOPES = "chat:read user:write:chat clips:edit"

local ffi = require("ffi")
if ffi.os ~= "Windows" then
  function script_description() return "Windows only. 這個腳本目前只支援 Windows。" end
  return
end
local C = ffi.C
jit.off() -- 計算量很小；關掉可以避開「編譯過的程式呼叫 C、C 又回呼 Lua」的限制

ffi.cdef [[
typedef struct lua_State lua_State;
lua_State *luaL_newstate(void);
void luaL_openlibs(lua_State *);
int luaL_loadbuffer(lua_State *, const char *, size_t, const char *);
int lua_pcall(lua_State *, int, int, int);
double lua_tonumber(lua_State *, int);
const char *lua_tolstring(lua_State *, int, size_t *);
void lua_pushlstring(lua_State *, const char *, size_t);
void lua_pushlightuserdata(lua_State *, void *);
void lua_close(lua_State *);

void *CreateThread(void *, size_t, void *, void *, uint32_t, uint32_t *);
void *CreateMutexW(void *, int, const wchar_t *);
int ReleaseMutex(void *);
uint32_t WaitForSingleObject(void *, uint32_t);
int CloseHandle(void *);
void Sleep(uint32_t);
uint64_t GetTickCount64(void);
uint32_t GetLastError(void);
uint32_t GetCurrentProcessId(void);
uint32_t GetEnvironmentVariableW(const wchar_t *, wchar_t *, uint32_t);
int SetEnvironmentVariableW(const wchar_t *, const wchar_t *);
void AcquireSRWLockExclusive(void **);
void ReleaseSRWLockExclusive(void **);
void *GetProcessHeap(void);
void *HeapAlloc(void *, uint32_t, size_t);
int HeapFree(void *, uint32_t, void *);
int GetModuleHandleExW(uint32_t, const void *, void **);
void *LocalFree(void *);

int MultiByteToWideChar(uint32_t, uint32_t, const char *, int, wchar_t *, int);
int WideCharToMultiByte(uint32_t, uint32_t, const wchar_t *, int, char *, int, const char *, int *);
void *CreateFileW(const wchar_t *, uint32_t, uint32_t, void *, uint32_t, uint32_t, void *);
int ReadFile(void *, void *, uint32_t, uint32_t *, void *);
int WriteFile(void *, const void *, uint32_t, uint32_t *, void *);
int SetFilePointerEx(void *, int64_t, int64_t *, uint32_t);
int FlushFileBuffers(void *);
int MoveFileExW(const wchar_t *, const wchar_t *, uint32_t);
int DeleteFileW(const wchar_t *);
int CopyFileW(const wchar_t *, const wchar_t *, int);
int SetFileAttributesW(const wchar_t *, uint32_t);
int GetFileAttributesExW(const wchar_t *, int, void *);
typedef struct { uint32_t attributes, created[2], accessed[2], written[2], size[2], reserved[2]; wchar_t name[260], short_name[14]; } qc_find_data;
void *FindFirstFileW(const wchar_t *, qc_find_data *);
int FindNextFileW(void *, qc_find_data *);
int FindClose(void *);

int MessageBoxW(void *, const wchar_t *, const wchar_t *, uint32_t);
void *FindWindowExW(void *, void *, const wchar_t *, const wchar_t *);
uint32_t GetWindowThreadProcessId(void *, uint32_t *);
int PostMessageW(void *, uint32_t, uintptr_t, intptr_t);
void *CreateWindowExW(uint32_t, const wchar_t *, const wchar_t *, uint32_t, int, int, int, int, void *, void *, void *, void *);
int DestroyWindow(void *);
void *GetForegroundWindow(void);
typedef struct { uint32_t size, time; } qc_last_input;
int GetLastInputInfo(qc_last_input *);
short GetAsyncKeyState(int);
int GetWindowRect(void *, int *);

int OpenClipboard(void *);
int EmptyClipboard(void);
void *SetClipboardData(uint32_t, void *);
int CloseClipboard(void);
void *GlobalAlloc(uint32_t, size_t);
void *GlobalLock(void *);
int GlobalUnlock(void *);
void *GlobalFree(void *);
int RtlGetVersion(uint32_t *);

void *ShellExecuteW(void *, const wchar_t *, const wchar_t *, const wchar_t *, const wchar_t *, int);
int SHCreateDirectoryExW(void *, const wchar_t *, void *);
int SHGetKnownFolderPath(const void *, uint32_t, void *, wchar_t **);
int SHCreateItemFromParsingName(const wchar_t *, void *, const void *, void ***);
void CoTaskMemFree(void *);
int CoInitializeEx(void *, uint32_t);
void CoUninitialize(void);
int32_t BCryptOpenAlgorithmProvider(void **, const wchar_t *, const wchar_t *, uint32_t);
int32_t BCryptCloseAlgorithmProvider(void *, uint32_t);
int32_t BCryptCreateHash(void *, void **, void *, uint32_t, const void *, uint32_t, uint32_t);
int32_t BCryptHashData(void *, const void *, uint32_t, uint32_t);
int32_t BCryptFinishHash(void *, void *, uint32_t, uint32_t);
int32_t BCryptDestroyHash(void *);
int32_t BCryptImportKeyPair(void *, void *, const wchar_t *, void **, const void *, uint32_t, uint32_t);
int32_t BCryptVerifySignature(void *, void *, const void *, uint32_t, const void *, uint32_t, uint32_t);
int32_t BCryptDestroyKey(void *);
int CoCreateInstance(const void *, void *, uint32_t, const void *, void ***);
wchar_t *SysAllocString(const wchar_t *);
void SysFreeString(wchar_t *);
int IsWindow(void *);
int IsWindowVisible(void *);
int IsWindowEnabled(void *);
void *obs_frontend_get_main_window_handle(void);
typedef struct { uint16_t type, r1, r2, r3; void *value; void *r4; } qc_variant;
typedef uint32_t (__stdcall *qc_com_release)(void *);
typedef int (__stdcall *qc_com_number)(void *, uint32_t);
typedef int (__stdcall *qc_com_text)(void *, const wchar_t *);
typedef int (__stdcall *qc_com_show)(void *, void *);
typedef int (__stdcall *qc_com_result)(void *, void ***);
typedef int (__stdcall *qc_com_path)(void *, uint32_t, wchar_t **);
typedef int (__stdcall *qc_com_from_handle)(void *, void *, void ***);
typedef int (__stdcall *qc_com_condition)(void *, int, qc_variant, void ***);
typedef int (__stdcall *qc_com_find)(void *, int, void *, void ***);
typedef int (__stdcall *qc_com_pattern)(void *, int, const void *, void ***);
typedef int (__stdcall *qc_com_invoke)(void *);
typedef int (__stdcall *qc_com_get)(void *, int *);
typedef int (__stdcall *qc_com_item)(void *, int, void ***);

typedef struct { uint32_t size; uint8_t *data; } qc_blob;
int CryptProtectData(qc_blob *, const wchar_t *, qc_blob *, void *, void *, uint32_t, qc_blob *);
int CryptUnprotectData(qc_blob *, wchar_t **, qc_blob *, void *, void *, uint32_t, qc_blob *);

typedef void CURL;
typedef size_t (*qc_write_cb)(char *, size_t, size_t, void *);
typedef int (*qc_progress_cb)(void *, int64_t, int64_t, int64_t, int64_t);
typedef uint32_t (__stdcall *qc_thread_fn)(void *);
int curl_global_init(long);
CURL *curl_easy_init(void);
void curl_easy_reset(CURL *);
void curl_easy_cleanup(CURL *);
int curl_easy_setopt(CURL *, int, ...);
int curl_easy_perform(CURL *);
int curl_easy_getinfo(CURL *, int, ...);
int curl_easy_send(CURL *, const void *, size_t, size_t *);
int curl_easy_recv(CURL *, void *, size_t, size_t *);
const char *curl_easy_strerror(int);
void *curl_slist_append(void *, const char *);
void curl_slist_free_all(void *);

void blog(int, const char *, ...);
void bfree(void *);
char *obs_frontend_get_current_profile_path(void);

typedef struct {
  void *lock;
  void *main_window;                               /* 設定頁 → 別的執行緒：OBS 的主視窗。設定頁打開過才有 */
  int stop;                                        /* 設定頁 → worker：結束 */
  int connect, login, cancel, decline, logout, allow; /* 設定頁、對話框 → worker：每按一次加 1 */
  int copied;                                      /* 對話框 → worker：CSV 複製好了，每次加 1 */
  int look;                                        /* 設定頁 → worker：剛畫好，請重新檢查 CSV，每次加 1 */
  uint32_t mark, shown;                            /* 現在的狀態、設定頁上畫的（page_mark）。shown 是 0 表示沒畫過，1 是一定要重畫 */
  int settings_rev, settings_len, status_len, copy_len;
  int streaming;                                   /* 設定頁 → worker：這個 OBS 正在開播 */
  double stream_started;                           /* 設定頁 → worker：這個 OBS 開播的時間（開機後幾秒），0 是不知道 */
  char settings[16384];                            /* 設定頁 → worker，JSON */
  char status[16384];                              /* worker → 設定頁，JSON */
  char copy[4096];                                 /* worker → 對話框：寫不進去的 CSV。複製好之後換成新的路徑 */
} qc_shared;
]]

local M = {} -- 不碰網路、可以單獨測試的函式（tests/ 用 ROLE = "test" 拿到這張表）

--------------------------------------------------------------------------------
-- 文字
--------------------------------------------------------------------------------

local TITLE = "OBS Quotes" -- 和 Twitch 授權頁上的應用程式名稱相同

local TEXT = {}
TEXT["zh-TW"] = {
  about = "觀眾在聊天室輸入「!名言 內容」，就會存進 CSV、建立剪輯，並在聊天室回覆。開 OBS 時會跟著啟動。",
  default_command = "!名言",
  default_template = "「{quote}」 by {streamer_name} on {date} {clip_url}",
  comma = "、",
  foreign = "{channel} 不是你連結的帳號。確定要在那裡剪輯和回覆，就按下面的按鈕。頻道不是你自己填的話，設定可能被別人改過，請不要按。名言照樣會記錄",
  allow = "允許在 {channel} 剪輯和回覆",
  file_not_csv = "檔名要以 .csv 結尾，請重新選擇",

  chat_starting = "正在啟動…",
  chat_connecting = "正在連線到聊天室…",
  chat_connected = "正在記錄 {channel} 的聊天室，這次開 OBS 後記了 {count} 則",
  chat_not_live = "已經連上 {channel} 的聊天室，但是沒有開台，所以不會記錄名言（可以在下面改）",
  chat_offline = "聊天室斷線，會自動重連",
  chat_no_channel = "還不知道要記錄哪個頻道。請連結 Twitch 帳號，或在下面貼上頻道網址",
  chat_not_found = "找不到頻道「{channel}」。請貼上頻道的網址，或填 Twitch ID（網址最後那段英數字，不是顯示名稱）",
  chat_standby = "另一個 OBS 或另一份腳本已經在記錄，這個先待命",
  last_quote = "最後一則：{quote}",
  auth_ok = "Twitch 已連結：{account}（會自動續期，超過 30 天沒開 OBS 才要重新連結）",
  auth_none = "還沒連結 Twitch，所以不會建立剪輯，也不會在聊天室回覆",
  auth_expired = "Twitch 授權失效，請重新連結。在那之前不會建立剪輯，也不會在聊天室回覆",
  auth_connecting = "正在連結 Twitch，請照跳出來的視窗做。完成後這裡會自己更新",
  csv_error = "CSV：{reason}",
  backup_error = "這次沒辦法備份 CSV：{reason}。名言照樣會記錄，下次開 OBS 會再試一次",
  clip_error = "上一支剪輯建立失敗：{reason}",
  reply_error = "上一則回覆沒有送出：{reason}",
  nobody = "「誰可以用指令」一個都沒勾，所以誰都不能用",
  in_downloads = "這個腳本檔放在「下載」資料夾，被清掉就不會再啟動。請移到固定的資料夾，再重新加入一次",
  collections = "這些場景群組還沒有加入這個腳本，切過去就不會記錄：{names}",
  update_ready = "已經下載新版 {version}，下次開 OBS 就會換上",
  update_failed = "有新版 {version}，但是沒辦法自動更新：{reason}",

  file_busy = "檔案正被別的程式開著（例如 Excel），關掉後會自動補寫",
  file_denied = "沒有權限寫入這個位置，請換一個資料夾",
  file_no_dir = "找不到這個資料夾",
  file_disk_full = "磁碟空間不足",
  file_other = "無法寫入（Windows 錯誤碼 {code}）",
  clip_401 = "授權失效",
  clip_403 = "頻道沒有開放剪輯，或只開放給追隨者、訂閱者",
  clip_404 = "現在沒有開台",
  clip_too_early = "剛開播不到 15 秒，Twitch 收到的畫面還不夠剪",

  connect = "連結 Twitch 帳號",
  switch_account = "改用別的 Twitch 帳號",
  disconnect = "中斷 Twitch 連結",
  group_record = "記錄",
  channel = "頻道網址或 Twitch ID",
  channel_help = "通常留空，只有當你想要把名言紀錄與開台帳號分開，或是替別人的頻道記錄與剪輯名言時，才需要填寫。",
  command = "指令",
  csv_path = "CSV 檔案",
  csv_count = "裡面有 {count} 則名言",
  csv_new = "還沒有這個檔案，記到第一則名言時會建立",
  csv_help = "要接著用舊的 CSV，就選那個檔案。Windows 問要不要「取代」時按「是」，舊的名言會留著，新的接在後面。\n"
    .. "不要直接放在 C:\\，也不要放在 Program Files 或 Windows 資料夾，那些地方寫不進去。舊檔在那裡也沒關係，選了之後會問你要複製到哪裡。\n"
    .. "選檔案時和每次啟動時都會先備份，放在 CSV 旁邊的「quotes-backup」資料夾。",
  cooldown = "冷卻時間（秒，0＝不限制）",
  allow_offline = "允許非串流時記錄名言",
  record_help = "冷卻時間內只有第一則會記錄和剪輯，其他的會略過，也不會回覆。\n沒有連結 Twitch 時，只有這個 OBS 正在開播才算開台。",
  group_who = "誰可以用指令",
  who_viewer = "一般觀眾",
  who_subscriber = "訂閱者",
  who_vip = "VIP",
  who_moderator = "MOD",
  who_broadcaster = "實況主本人",
  who_help = "有好幾種身分的人，只要有一種勾了就能用。",
  group_clip = "建立剪輯（要連結 Twitch）",
  clip_seconds = "長度（秒）",
  group_reply = "在聊天室回覆（要連結 Twitch）",
  template = "內容",
  template_help = "可以用：{quote} 名言、{date} 日期、{streamer_name} 實況主、{clip_url} 剪輯網址",
  auto_update = "自動更新（下次開 OBS 時生效）",
  refresh = "重新整理這一頁",

  group_report = "回報問題",
  copy_report = "複製診斷資訊",
  report_help = "按下去，再貼到信裡寄到 dev@etha.network。信裡會有三個問題，請填好再寄。\n"
    .. "裡面有版本、目前的狀態、設定和最近的記錄，沒有名言內容和 Twitch 授權。",
  report_copied = "已經複製。在信裡按 Ctrl+V 貼上，填好最前面的三個問題，再寄到 dev@etha.network",
  report_failed = "沒辦法複製。可能有別的程式正在用剪貼簿，所以請再按一次",
  report_form = "發生了什麼事，原本應該怎樣：\n\n大概幾點發生的：\n\n每次都會，還是偶爾：\n\n\n以下是診斷資訊，不用改",

  waiting_title = "等待 Twitch 授權",
  waiting = "已經在瀏覽器打開 Twitch 的授權頁。\n\n"
    .. "1. 確認網頁上的代碼是　{code}\n"
    .. "2. 照網頁的指示，一直按到「授權」（Authorize）\n\n"
    .. "完成後這個視窗會自己關掉。\n"
    .. "網頁沒有打開，或不小心關掉的話，按「重試」再開一次。",
  linked = "已經連結 Twitch 帳號：{account}\n\n可以建立剪輯、在聊天室回覆了。",
  not_linked = "這次沒有連結成功：{reason}\n\n請到「工具 → 腳本」再按一次「連結 Twitch 帳號」。",
  no_answer = "Twitch 沒有回應",
  no_client_id = "這個版本還沒填入 Twitch 應用程式的 Client ID",
  code_rejected = "代碼已經失效或被拒絕",
  code_expired = "代碼過期了",
  unwritable = "OBS 沒辦法寫入這個檔案：\n{path}\n\n"
    .. "要複製一份到「文件」資料夾，以後的名言都記在那一份嗎？不會動到原本的檔案。\n\n"
    .. "「是」　複製到「文件」資料夾\n"
    .. "「否」　自己選要複製到哪裡\n"
    .. "「取消」　不複製。名言會先留著，等你選了寫得進去的檔案再補進去",
  copy_failed = "沒辦法複製到 {folder}：{reason}。",
  copy_where = "要複製到哪個資料夾",
  copy_here = "複製到這裡",
  still_saving = "名言還是會照常存進 CSV。",
  expired = "Twitch 的授權已經失效。常見原因：超過 30 天沒有打開 OBS、改過 Twitch 密碼，或在 Twitch 中斷了連結。\n\n"
    .. "{still_saving}重新連結之前，不會建立剪輯，也不會在聊天室回覆。\n\n"
    .. "要現在重新連結嗎？\n\n"
    .. "「是」　打開瀏覽器，按一下「授權」就好\n"
    .. "「否」　不連結，以後也不再提醒\n"
    .. "「取消」　下次開 OBS 再問",
}
TEXT.en = {
  about = "When a viewer types \"!quote something\" in chat, this saves it to a CSV file, makes a clip and replies in chat. It runs whenever OBS is open.",
  default_command = "!quote",
  default_template = '"{quote}" by {streamer_name} on {date} {clip_url}',
  comma = ", ",
  foreign = "{channel} isn't the account you connected. If you want clips and replies there, press the button below. If you didn't enter this channel yourself, someone else may have changed your settings, so don't press it. Quotes are still saved either way",
  allow = "Allow clips and replies in {channel}",
  file_not_csv = "the file name must end in .csv. Please choose another file",

  chat_starting = "Starting…",
  chat_connecting = "Connecting to chat…",
  chat_connected = "Recording {channel}'s chat. Quotes saved since OBS started: {count}",
  chat_not_live = "Connected to {channel}'s chat, but the channel isn't live, so quotes aren't being saved (you can change this below)",
  chat_offline = "Lost the connection to chat. Reconnecting automatically",
  chat_no_channel = "No channel yet. Connect your Twitch account, or paste a channel URL below",
  chat_not_found = "Couldn't find the channel \"{channel}\". Paste its URL, or enter its username (the last part of the URL, not the display name)",
  chat_standby = "Another OBS or another copy of this script is already recording. This one is on standby",
  last_quote = "Latest: {quote}",
  auth_ok = "Twitch connected: {account} (renews itself as long as you open OBS at least once every 30 days)",
  auth_none = "Twitch isn't connected, so there are no clips or chat replies",
  auth_expired = "Twitch access has expired. There are no clips or chat replies until you reconnect",
  auth_connecting = "Connecting to Twitch. Follow the steps in the window that opens. This page updates when you're done",
  csv_error = "CSV: {reason}",
  backup_error = "Couldn't back up the CSV this time: {reason}. Quotes are still being saved, and it'll try again the next time you open OBS",
  clip_error = "Couldn't create the last clip: {reason}",
  reply_error = "Couldn't send the last chat reply: {reason}",
  nobody = "Nobody can use the command, because nothing is checked under \"Who can use the command\"",
  in_downloads = "This script is in your Downloads folder, so it stops working if you clear that folder. Move the file somewhere permanent and add it again",
  collections = "These scene collections don't have this script yet, so nothing is recorded while you use them: {names}",
  update_ready = "Downloaded version {version}. It will be used the next time you open OBS",
  update_failed = "Version {version} is available but couldn't be installed: {reason}",

  file_busy = "the file is open in another program (such as Excel). Saving continues once you close it",
  file_denied = "no permission to write here. Please choose another folder",
  file_no_dir = "can't find this folder",
  file_disk_full = "the disk is full",
  file_other = "couldn't write to the file (Windows error {code})",
  clip_401 = "Twitch access has expired",
  clip_403 = "clips are turned off for this channel, or limited to followers or subscribers",
  clip_404 = "the channel isn't live",
  clip_too_early = "the stream started less than 15 seconds ago, so Twitch doesn't have enough video yet",

  connect = "Connect Twitch account",
  switch_account = "Use a different Twitch account",
  disconnect = "Disconnect Twitch",
  group_record = "Recording",
  channel = "Channel URL or username",
  channel_help = "You can usually leave this empty. Fill it in only if you want to keep quote recording separate from the account you stream with, or to record and clip quotes for someone else's channel.",
  command = "Command",
  csv_path = "CSV file",
  csv_count = "Quotes in this file: {count}",
  csv_new = "This file doesn't exist yet. It'll be created when the first quote is saved",
  csv_help = "To keep using an existing CSV, choose that file. If Windows asks whether to replace it, answer Yes. Your old quotes stay, and new ones go at the end.\n"
    .. "Don't put the file directly in C:\\ or in the Program Files or Windows folders, because OBS can't save there. If your old file is there, choose it anyway and you'll be asked where to copy it.\n"
    .. "The file is backed up when you choose it and every time OBS starts. Backups go in the \"quotes-backup\" folder next to it.",
  cooldown = "Cooldown (seconds, 0 = none)",
  allow_offline = "Save quotes while not live",
  record_help = "During the cooldown, only the first quote is saved and clipped. The rest are ignored and get no reply.\nIf Twitch isn't connected, you only count as live while this OBS is streaming.",
  group_who = "Who can use the command",
  who_viewer = "Regular viewers",
  who_subscriber = "Subscribers",
  who_vip = "VIPs",
  who_moderator = "Moderators",
  who_broadcaster = "The streamer",
  who_help = "If someone has more than one role, one checked role is enough.",
  group_clip = "Create clips (needs Twitch)",
  clip_seconds = "Length (seconds)",
  group_reply = "Reply in chat (needs Twitch)",
  template = "Message",
  template_help = "You can use: {quote}, {date}, {streamer_name}, {clip_url}",
  auto_update = "Update automatically (takes effect the next time OBS opens)",
  refresh = "Refresh this page",

  group_report = "Report a problem",
  copy_report = "Copy diagnostic info",
  report_help = "Press this, then paste it into an email to dev@etha.network. It starts with three questions, so please answer those before you send it.\n"
    .. "It includes the version, current status, settings and recent log lines. It doesn't include any quotes or your Twitch authorization.",
  report_copied = "Copied. Press Ctrl+V in an email to dev@etha.network, and answer the three questions at the top before you send it",
  report_failed = "Couldn't copy it. Another program may be using the clipboard, so please press the button again",
  report_form = "What happened, and what did you expect instead:\n\nRoughly what time it happened:\n\nDoes it happen every time or only sometimes:\n\n\nDiagnostic info (leave this part as it is)",

  waiting_title = "waiting for Twitch",
  waiting = "The Twitch authorization page is open in your browser.\n\n"
    .. "1. Check that the code on the page is  {code}\n"
    .. "2. Follow the steps there until you've pressed Authorize\n\n"
    .. "This window closes by itself when you're done.\n"
    .. "If the page didn't open, or you closed it by accident, press Retry to open it again.",
  linked = "Connected to Twitch as {account}\n\nClips and chat replies are ready.",
  not_linked = "Couldn't connect: {reason}\n\nGo to Tools → Scripts and press \"Connect Twitch account\" again.",
  no_answer = "Twitch didn't respond",
  no_client_id = "this version doesn't have a Twitch Client ID yet",
  code_rejected = "the code expired or was declined",
  code_expired = "the code expired",
  unwritable = "OBS can't save to this file:\n{path}\n\n"
    .. "Copy it to your Documents folder and save new quotes in the copy? The original file stays as it is.\n\n"
    .. "Yes: copy it to Documents\n"
    .. "No: choose a different folder\n"
    .. "Cancel: don't copy it. New quotes are kept, and they're added once you choose a file OBS can save to",
  copy_failed = "Couldn't copy the file to {folder}: {reason}.",
  copy_where = "where to put the copy",
  copy_here = "Copy here",
  still_saving = "Quotes are still being saved to the CSV file. ",
  expired = "Twitch access has expired. This usually means OBS wasn't opened for 30 days, your Twitch password changed, or the connection was removed on Twitch.\n\n"
    .. "{still_saving}There are no clips or chat replies until you reconnect.\n\n"
    .. "Reconnect now?\n\n"
    .. "Yes: open the browser and press Authorize\n"
    .. "No: stay disconnected and don't ask again\n"
    .. "Cancel: ask again the next time OBS opens",
}

local LANG = "zh-TW"

-- OBS 的語言代碼 → 上面有的語言：先找完全一樣的，再找同一種語言的，都沒有就用英文
function M.pick_language(locale)
  if TEXT[locale] then return locale end
  local family = (locale or ""):match("^%a+")
  for name in pairs(TEXT) do
    if family and name:match("^%a+") == family then return name end
  end
  return "en"
end

-- 取一段文字，把 {名稱} 換成 values 裡的值。不認得的保持原樣
local function T(key, values)
  local text = TEXT[LANG][key] or TEXT.en[key]
  return values and (text:gsub("{([%w_]+)}", values)) or text
end
M.TEXT = TEXT

--------------------------------------------------------------------------------
-- 共用：字串與檔案
--------------------------------------------------------------------------------

-- 前後的空白：除了一般空白，還有中文輸入法的全形空白 U+3000、不換行空白 U+00A0，
-- 以及聊天程式為了重複發言而加在句尾、看不見的 U+E0000。
local INVISIBLE = { "\227\128\128", "\194\160", "\243\160\128\128" }
function M.trim(s)
  local before
  repeat
    before = #s
    s = s:gsub("^%s+", ""):gsub("%s+$", "")
    for _, ch in ipairs(INVISIBLE) do
      if s:sub(1, #ch) == ch then s = s:sub(#ch + 1) end
      if #s >= #ch and s:sub(-#ch) == ch then s = s:sub(1, -#ch - 1) end
    end
  until #s == before
  return s
end

local function utf8_step(byte)
  return byte < 0x80 and 1 or byte < 0xE0 and 2 or byte < 0xF0 and 3 or 4
end

function M.utf8_len(s)
  local n, i = 0, 1
  while i <= #s do n, i = n + 1, i + utf8_step(s:byte(i)) end
  return n
end

-- 取前 max 個字，不會把一個中文字切成兩半
function M.utf8_sub(s, max)
  local n, i = 0, 1
  while i <= #s and n < max do n, i = n + 1, i + utf8_step(s:byte(i)) end
  return s:sub(1, i - 1)
end

local function utf8_char(cp)
  local b = string.char
  if cp < 0x80 then return b(cp) end
  if cp < 0x800 then return b(0xC0 + math.floor(cp / 64), 0x80 + cp % 64) end
  if cp < 0x10000 then
    return b(0xE0 + math.floor(cp / 4096), 0x80 + math.floor(cp / 64) % 64, 0x80 + cp % 64)
  end
  return b(0xF0 + math.floor(cp / 262144), 0x80 + math.floor(cp / 4096) % 64,
    0x80 + math.floor(cp / 64) % 64, 0x80 + cp % 64)
end

local ESCAPES = { b = "\b", f = "\f", n = "\n", r = "\r", t = "\t" }
function M.json_decode(s)
  local pos, value = 1, nil
  local function fail() assert(false, "invalid JSON at byte " .. pos) end
  local function skip() pos = s:find("%S", pos) or #s + 1 end
  local function hex()
    local cp = tonumber(s:sub(pos + 2, pos + 5), 16) or fail()
    pos = pos + 6
    return cp
  end
  local function text()
    local out = {}
    pos = pos + 1
    while true do
      local plain = s:match('^[^"\\]+', pos)
      if plain then out[#out + 1], pos = plain, pos + #plain end
      local ch = s:sub(pos, pos)
      if ch == '"' then
        pos = pos + 1
        return table.concat(out)
      elseif ch ~= "\\" then
        fail()
      end
      local esc = s:sub(pos + 1, pos + 1)
      if esc == "u" then
        local cp = hex()
        if cp >= 0xD800 and cp < 0xDC00 and s:sub(pos, pos + 1) == "\\u" then
          cp = 0x10000 + (cp - 0xD800) * 0x400 + (hex() - 0xDC00)
        end
        out[#out + 1] = utf8_char(cp)
      else
        out[#out + 1], pos = ESCAPES[esc] or esc, pos + 2
      end
    end
  end
  local function list(close, item)
    local out = {}
    pos = pos + 1
    skip()
    if s:sub(pos, pos) == close then pos = pos + 1 return out end
    while true do
      item(out)
      skip()
      local ch = s:sub(pos, pos)
      pos = pos + 1
      if ch == close then return out elseif ch ~= "," then fail() end
    end
  end
  function value()
    skip()
    local ch = s:sub(pos, pos)
    if ch == '"' then return text() end
    if ch == "{" then
      return list("}", function(out)
        skip()
        if s:sub(pos, pos) ~= '"' then fail() end
        local key = text()
        skip()
        if s:sub(pos, pos) ~= ":" then fail() end
        pos = pos + 1
        out[key] = value()
      end)
    end
    if ch == "[" then
      local n = 0
      return list("]", function(out) n = n + 1 out[n] = value() end)
    end
    local word = s:match("^[%w%.%+%-]+", pos) or fail()
    pos = pos + #word
    if word == "true" then return true elseif word == "false" then return false elseif word == "null" then return nil end
    return tonumber(word) or fail()
  end
  return value()
end

-- 只需要一層的物件：設定、狀態、授權檔、送出的聊天訊息
function M.json_encode(object)
  local parts = {}
  for key, v in pairs(object) do
    if type(v) == "string" then
      v = '"' .. v:gsub('[%c"\\]', function(ch) return ("\\u%04x"):format(ch:byte()) end) .. '"'
    end
    parts[#parts + 1] = ('"%s":%s'):format(key, tostring(v))
  end
  return "{" .. table.concat(parts, ",") .. "}"
end

local function form_encode(fields)
  local parts = {}
  for key, v in pairs(fields) do
    parts[#parts + 1] = key .. "=" .. tostring(v):gsub("[^%w%-%._~]", function(ch) return ("%%%02X"):format(ch:byte()) end)
  end
  return table.concat(parts, "&")
end

local CP_UTF8 = 65001
local function wide(s)
  local n = C.MultiByteToWideChar(CP_UTF8, 0, s, #s, nil, 0)
  local buf = ffi.new("wchar_t[?]", n + 1)
  C.MultiByteToWideChar(CP_UTF8, 0, s, #s, buf, n)
  return buf
end

local function narrow(w)
  local n = C.WideCharToMultiByte(CP_UTF8, 0, w, -1, nil, 0, nil, nil)
  local buf = ffi.new("char[?]", n)
  C.WideCharToMultiByte(CP_UTF8, 0, w, -1, buf, n, nil, nil)
  return ffi.string(buf)
end

-- Windows 用的識別碼：照登錄檔的寫法 → 記憶體裡的樣子，前三段是反過來的
local function guid(text)
  local hex, bytes = text:gsub("-", ""), ffi.new("uint8_t[16]")
  for i, at in ipairs({ 4, 3, 2, 1, 6, 5, 8, 7, 9, 10, 11, 12, 13, 14, 15, 16 }) do
    bytes[i - 1] = tonumber(hex:sub(at * 2 - 1, at * 2), 16)
  end
  return bytes
end

-- Windows 元件（COM 物件）的第 slot 個函式
local function method(object, slot, type) return ffi.cast(type, ffi.cast("void ***", object)[0][slot]) end

-- 檔案一律走 Win32 的寬字元介面：Lua 內建的 io.open 在中文 Windows 上打不開含中文的 UTF-8 路徑。
-- 失敗時回傳 nil 與 Windows 錯誤碼。
local READ, WRITE, APPEND, SHARE_ALL = 0x80000000, 0x40000000, 4, 7
local CREATE_ALWAYS, OPEN_EXISTING, OPEN_ALWAYS = 2, 3, 4
local E_NOT_FOUND, E_NO_DIR, E_DENIED, E_READ_ONLY_DISK, E_SHARING, E_LOCKED, E_EXISTS, E_DISK_FULL = 2, 3, 5, 19, 32, 33, 80, 112

local function open(path, access, share, how)
  local h = C.CreateFileW(wide(path), access, share, nil, how, 0x80, nil)
  if h == ffi.cast("void *", -1) then return nil, tonumber(C.GetLastError()) end
  return h
end

local function write_all(h, data)
  local done = ffi.new("uint32_t[1]")
  if C.WriteFile(h, data, #data, done, nil) == 0 then return nil, tonumber(C.GetLastError()) end
  if done[0] ~= #data then return nil, E_DISK_FULL end
  if C.FlushFileBuffers(h) == 0 then return nil, tonumber(C.GetLastError()) end
  return true
end

-- 有給 last 的話，太大的檔案只讀最後那幾個位元組
function M.read_file(path, last)
  local h, err = open(path, READ, SHARE_ALL, OPEN_EXISTING)
  if not h then return nil, err end
  if last then C.SetFilePointerEx(h, -last, nil, 2) end -- 檔案比較小的話會失敗，就從頭讀
  local parts, buf, got = {}, ffi.new("uint8_t[65536]"), ffi.new("uint32_t[1]")
  while C.ReadFile(h, buf, 65536, got, nil) ~= 0 and got[0] > 0 do
    parts[#parts + 1] = ffi.string(buf, got[0])
  end
  C.CloseHandle(h)
  return table.concat(parts)
end

-- 修改時間和大小，有變就是檔案被改過。沒有這個檔案是 nil
function M.file_stamp(path)
  local info = ffi.new("uint32_t[9]") -- WIN32_FILE_ATTRIBUTE_DATA
  if C.GetFileAttributesExW(wide(path), 0, info) == 0 then return nil end
  return table.concat({ info[5], info[6], info[7], info[8] }, " ")
end

-- 先寫到旁邊再換過去：中途斷電也不會留下寫一半的檔案。
-- 防毒、同步軟體可能剛好開著檔案，所以寫不進去時再試一秒。
function M.write_file(path, data)
  local tmp, err = path .. ".tmp", nil
  for _ = 1, 20 do
    local h, ok
    h, err = open(tmp, WRITE, 0, CREATE_ALWAYS)
    if h then
      ok, err = write_all(h, data)
      C.CloseHandle(h)
      if ok and C.MoveFileExW(wide(tmp), wide(path), 1 + 8) ~= 0 then return true end
      if ok then err = tonumber(C.GetLastError()) end
      C.DeleteFileW(wide(tmp))
    end
    if err ~= E_DENIED and err ~= E_SHARING then break end
    C.Sleep(50)
  end
  return nil, err
end

--------------------------------------------------------------------------------
-- 共用：CSV、指令、回覆、聊天室訊息
--------------------------------------------------------------------------------

-- 欄位與 Streamlabs-Chatbot-QuotesToCSV 相同，舊檔可以直接接著用，quotes.etha.network 也讀得懂。
-- 新建的檔案多一個 BOM：Excel 靠它認出 UTF-8，不然中文會是亂碼，存檔後就救不回來。
local HEADER, OLD_HEADER = "Timestamp,Username,Quote,Clip", "Timestamp,Username,Quote"
local BOM = "\239\187\191"

-- 觀眾寫的內容可能是公式，Excel 打開 CSV 就會執行，可以偷資料或執行程式。前面加一個 ' 就會當成文字。
-- 「=」開頭一定加；+ - @ 開頭的常常只是聊天（-_-、@某人），有括號或 | 才可能有害，才加。全形的 Excel 也認。
local FORMULA = { ["="] = 2, ["＝"] = 2, ["+"] = 1, ["＋"] = 1, ["-"] = 1, ["－"] = 1, ["@"] = 1, ["＠"] = 1 }
function M.csv_text(s)
  s = M.trim((s:gsub("%c", " ")))
  -- 有些國家的 Excel 用分號分欄，分號後面的 = 會變成另一格的開頭
  if s:find(";") and (s:find("[=+%-@]") or s:find("＝") or s:find("＋") or s:find("－") or s:find("＠")) then s = s:gsub(";", "；") end
  local risk = FORMULA[M.utf8_sub(s, 1)] or 0
  if risk == 2 or risk == 1 and s:find("[(|]") then return "'" .. s end
  return s
end

function M.csv_row(...)
  local fields = { ... }
  for i, v in ipairs(fields) do
    if v:find('[,"\r\n]') then fields[i] = '"' .. v:gsub('"', '""') .. '"' end
  end
  return table.concat(fields, ",") .. "\n"
end

-- 整理既有的 CSV，不用改就回傳 nil。第二個回傳值是裡面有幾則名言。舊插件的各個版本留下過這些狀況：
--   三欄（沒有 Clip）；完全沒有標題列；標題列補了兩次，舊的那行混在名言裡；
--   把第一則名言當成標題列，在它後面接上「Clip」；每加一則就在行首多一個 BOM。
function M.csv_upgrade(content)
  local bom = content:sub(1, 3) == BOM and BOM or ""
  local body = content:sub(#bom + 1)
  if content == "" then return nil, 0 end
  local changed, count = body:match("^[^\r\n]*") ~= HEADER, 0

  -- 引號裡可以有逗號和換行，所以要逐字看，不能直接用換行切
  local out, start, commas, quoted = { bom, HEADER, "\n" }, 1, 0, false
  local function record(stop)
    local text = body:sub(start, stop):gsub("\r$", "")
    if text == "" then return end
    local fixed = text
    while fixed:sub(1, 3) == BOM do fixed = fixed:sub(4) end
    if fixed == HEADER or fixed == OLD_HEADER or fixed == OLD_HEADER .. "," then
      changed = changed or start > 1
      return
    end
    if commas == 2 then fixed = fixed .. "," end
    if commas == 3 then fixed = fixed:gsub(",Clip$", ",") end -- 剪輯欄只會是網址或空白
    changed = changed or fixed ~= text
    if fixed:find("[^,]") then count = count + 1 end -- 在 Excel 清空的列還會留著逗號
    out[#out + 1] = fixed .. "\n"
  end
  for i = 1, #body do
    local ch = body:byte(i)
    if ch == 34 then
      quoted = not quoted
    elseif not quoted and ch == 44 then
      commas = commas + 1
    elseif not quoted and ch == 10 then
      record(i - 1)
      start, commas = i + 1, 0
    end
  end
  record(#body)
  return changed and table.concat(out) or nil, count
end

-- 備份放在 CSV 旁邊的資料夾，檔名是原本的名稱加上日期時間，所以照檔名排就是照時間排。
-- 內容和上一份一樣就不重複存。留最近 30 份，加上最早的那一份：它是還沒被我們動過的原檔。
-- 建立之後又被改過的不刪：可能是使用者直接拿那份備份來記名言。
local BACKUP_FOLDER, MAX_BACKUPS = "quotes-backup", 30
function M.csv_backup(path, content)
  local file = path:match("[^/\\]*$")
  local folder, name = path:sub(1, #path - #file):gsub("/", "\\") .. BACKUP_FOLDER, file:gsub("%.[^.]*$", "")
  local old, found = {}, ffi.new("qc_find_data")
  local h = C.FindFirstFileW(wide(folder .. "\\*"), found)
  if h ~= ffi.cast("void *", -1) then
    repeat
      local other = narrow(found.name)
      if other:sub(1, #name) == name and other:find("^ %d%d%d%d%-%d%d%-%d%d %d%d%.%d%d%.%d%d%.csv$", #name + 1) then
        local changed_after = (found.written[1] - found.created[1]) * 2 ^ 32 + found.written[0] - found.created[0] -- 單位是 0.1 微秒
        old[other] = true
        if changed_after < 60e7 then old[#old + 1] = other end
      end
    until C.FindNextFileW(h, found) == 0
    C.FindClose(h)
  end
  table.sort(old)
  if old[1] and M.read_file(folder .. "\\" .. old[#old]) == content then return true end
  local at = os.time()
  repeat file, at = name .. os.date(" %Y-%m-%d %H.%M.%S.csv", at), at + 1 until not old[file] -- 同一秒有兩份也不能蓋掉
  ffi.load("shell32").SHCreateDirectoryExW(nil, wide(folder), nil)
  local ok, err = M.write_file(folder .. "\\" .. file, content)
  if not ok then return nil, err end
  for i = 2, #old + 1 - MAX_BACKUPS do C.DeleteFileW(wide(folder .. "\\" .. old[i])) end
  return true
end

-- 開始寫之前檢查一次：寫不寫得進去；first（這次執行第一次用到這個檔案）就先備份；舊格式就升級。
-- 成功回傳 true、nil、裡面有幾則名言（還沒有檔案就是 nil）、備份失敗的錯誤碼。
-- 只在檔尾加名言不會弄壞舊的，所以沒有備份也照樣記。
function M.csv_prepare(path, first)
  local h, err = open(path, WRITE, SHARE_ALL, OPEN_EXISTING)
  if h then C.CloseHandle(h) end
  if err == E_NOT_FOUND or err == E_NO_DIR then return true end -- 還沒有檔案：第一則名言進來時再建立
  if err == E_DENIED then return nil, err end -- 沒有權限寫，就不會弄壞它，不用備份
  local content, read_error = M.read_file(path)
  if not content then return nil, read_error end
  local upgraded, count = M.csv_upgrade(content)
  local saved, backup_error = true, nil
  if first or upgraded then saved, backup_error = M.csv_backup(path, content) end
  if err then return nil, err end -- 正被別的程式開著，等它關掉
  if not upgraded then return true, nil, count, backup_error end
  if not saved then return nil, backup_error end -- 沒有備份就不動原本的內容
  saved, err = M.write_file(path, upgraded)
  return saved, err, count
end

-- 加在檔尾。新檔案先寫標題列；最後一行沒有換行就先補，免得兩則黏在一起。
function M.csv_append(path, rows)
  local h, err = open(path, READ + APPEND, SHARE_ALL, OPEN_ALWAYS)
  if err == E_NO_DIR then
    local dir = path:gsub("/", "\\"):match("^(.*)\\[^\\]*$") or ""
    ffi.load("shell32").SHCreateDirectoryExW(nil, wide(dir), nil)
    h, err = open(path, READ + APPEND, SHARE_ALL, OPEN_ALWAYS)
  end
  if not h then return nil, err end
  local size, last, got = ffi.new("int64_t[1]"), ffi.new("char[1]"), ffi.new("uint32_t[1]")
  C.SetFilePointerEx(h, 0, size, 2)
  if size[0] == 0 then
    rows = BOM .. HEADER .. "\n" .. rows
  elseif C.SetFilePointerEx(h, -1, nil, 2) ~= 0 and C.ReadFile(h, last, 1, got, nil) ~= 0 and last[0] ~= 10 then
    rows = "\n" .. rows
  end
  local ok
  ok, err = write_all(h, rows)
  C.CloseHandle(h)
  return ok, err
end

-- 讀得到但沒有權限寫，複製到別的地方就能用。開在 Excel 裡或磁碟滿了的不算，處理好就能寫，不用換地方
function M.csv_needs_copy(path, err)
  if err ~= E_DENIED and err ~= E_READ_ONLY_DISK then return false end
  local h = open(path, READ, SHARE_ALL, OPEN_EXISTING)
  if h then C.CloseHandle(h) end
  return h ~= nil
end

-- 把 CSV 複製到 folder，回傳新的路徑。已經有同名的檔案就加上數字，不會蓋掉
function M.csv_copy(path, folder)
  local name, n = path:match("([^/\\]*)%.[^.]*$"), 1
  while true do
    local copy = folder:gsub("\\$", "") .. "\\" .. name .. (n > 1 and " (" .. n .. ")" or "") .. ".csv"
    if C.CopyFileW(wide(path), wide(copy), 1) ~= 0 then
      C.SetFileAttributesW(wide(copy), 0x80) -- 原本是唯讀的話，複製出來的也是唯讀
      return copy
    end
    local err = tonumber(C.GetLastError())
    if err ~= E_EXISTS then return nil, err end
    n = n + 1
  end
end

function M.file_error(code)
  if code == E_SHARING or code == E_LOCKED then return T("file_busy") end
  if code == E_DENIED or code == E_READ_ONLY_DISK then return T("file_denied") end
  if code == E_NOT_FOUND or code == E_NO_DIR then return T("file_no_dir") end
  if code == E_DISK_FULL then return T("file_disk_full") end
  return T("file_other", { code = tostring(code) })
end

-- 開頭是指令就回傳後面的內容。跟舊插件一樣：不分大小寫，指令後面可以不空格。
function M.match_command(message, command)
  message = M.trim(message)
  if command == "" or message:sub(1, #command):lower() ~= command:lower() then return nil end
  local quote = M.trim(message:sub(#command + 1))
  return quote ~= "" and quote or nil
end

-- 換掉 {quote} 這類欄位，不認得的保持原樣。Twitch 一則最多 500 字，太長就縮短名言，保住後面的剪輯網址。
local MAX_MESSAGE = 500
function M.reply_text(template, values)
  local function fill() return M.trim((template:gsub("{([%w_]+)}", values))) end
  local over = M.utf8_len(fill()) - MAX_MESSAGE
  if over > 0 then
    local keep = math.max(0, M.utf8_len(values.quote) - over - 1)
    values.quote = M.utf8_sub(values.quote, keep) .. "…"
  end
  local text = M.utf8_sub(fill(), MAX_MESSAGE)
  -- 回覆是用實況主的帳號發言。範本一開頭就是名言的話，觀眾可以讓實況主「說出」/ban 或 !別的機器人的指令
  if M.trim(template):find("^{") and text:find("^%p") then text = M.utf8_sub("> " .. text, MAX_MESSAGE) end
  return text
end

function M.parse_irc(line)
  local tags, rest = {}, line
  if rest:sub(1, 1) == "@" then
    local raw
    raw, rest = rest:match("^@(%S+) +(.*)$")
    for key, v in (raw or ""):gmatch("([^;=]+)=([^;]*)") do tags[key] = v end
  end
  local prefix
  if rest and rest:sub(1, 1) == ":" then prefix, rest = rest:match("^:(%S+) +(.*)$") end
  local command, params = (rest or ""):match("^(%S+) ?(.*)$")
  return {
    tags = tags,
    nick = prefix and prefix:match("^([^!]+)!"),
    command = command,
    text = params and params:match(":(.*)$") or "",
  }
end

-- 可以貼網址、@名稱。看不出帳號名稱時（例如填了中文的顯示名稱）原樣回傳，之後會告訴使用者找不到
function M.clean_channel(s)
  s = M.trim(s)
  local path = s:match("twitch%.tv/(.+)")
  if path then -- 彈出聊天室、管理員檢視、創作者後台的網址，頻道前面還有一兩段
    for _, page in ipairs({ "popout/", "moderator/", "embed/", "u/" }) do path = path:gsub("^" .. page, "") end
    s = path:match("^[%w_]+") or s
  end
  return (s:match("^@?([%w_]+)$") or s):lower()
end

-- 發這則訊息的人能不能用指令。allowed 是設定裡的 who_*，有好幾種身分的人符合一種就可以。
-- 實況主在自己的頻道也會有訂閱者徽章，所以只看「實況主本人」那一格
function M.may_use(tags, allowed)
  local function has(badge) return ("," .. (tags.badges or "")):find("," .. badge .. "/", 1, true) ~= nil end
  if has("broadcaster") then return allowed.who_broadcaster end
  local subscriber = tags.subscriber == "1" or has("subscriber") or has("founder") -- 最早訂閱的那幾個人是另一種徽章
  local vip, moderator = tags.vip == "1" or has("vip"), tags.mod == "1" or has("moderator")
  if not (subscriber or vip or moderator) then return allowed.who_viewer end
  return subscriber and allowed.who_subscriber or vip and allowed.who_vip or moderator and allowed.who_moderator or false
end

-- 設定頁的文字會被當成 HTML 解讀，觀眾寫的內容一定要先轉過
function M.escape_html(s)
  return (s:gsub('[&<>"]', { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;", ['"'] = "&quot;" }))
end

-- 剪輯要幾秒。Twitch 收到的畫面比要求的短時，會給網址卻永遠做不出影片，所以剛開播時要剪短一點。
-- 10 秒是保留給畫面送到 Twitch 的時間。elapsed 是開播後幾秒，不知道就是 nil；短到不能剪時回傳 nil
function M.clip_length(wanted, elapsed)
  local length = elapsed and math.min(wanted, math.floor(elapsed - 10)) or wanted
  return length >= 5 and length or nil
end

-- 最後一行是前面所有內容的簽章（ECDSA P-256、SHA-256）。key 是公鑰，x 和 y 接在一起；都寫成十六進位
function M.signed_by(source, key)
  local content, signature = source:match("^(.*\n)%-%- signature: (%x+)\n$")
  if not content or #signature ~= 128 then return false end
  local function bytes(hex) return (hex:gsub("%x%x", function(pair) return string.char(tonumber(pair, 16)) end)) end
  local bcrypt = ffi.load("bcrypt")
  local sha, ecdsa, hash, public = ffi.new("void *[1]"), ffi.new("void *[1]"), ffi.new("void *[1]"), ffi.new("void *[1]")
  local digest, blob = ffi.new("uint8_t[32]"), "ECS1" .. "\32\0\0\0" .. bytes(key)
  local valid = bcrypt.BCryptOpenAlgorithmProvider(sha, wide("SHA256"), nil, 0) == 0
    and bcrypt.BCryptCreateHash(sha[0], hash, nil, 0, nil, 0, 0) == 0
    and bcrypt.BCryptHashData(hash[0], content, #content, 0) == 0
    and bcrypt.BCryptFinishHash(hash[0], digest, 32, 0) == 0
    and bcrypt.BCryptOpenAlgorithmProvider(ecdsa, wide("ECDSA_P256"), nil, 0) == 0
    and bcrypt.BCryptImportKeyPair(ecdsa[0], nil, wide("ECCPUBLICBLOB"), public, blob, #blob, 0) == 0
    and bcrypt.BCryptVerifySignature(public[0], nil, digest, 32, bytes(signature), 64, 0) == 0
  if public[0] ~= nil then bcrypt.BCryptDestroyKey(public[0]) end
  if hash[0] ~= nil then bcrypt.BCryptDestroyHash(hash[0]) end
  if ecdsa[0] ~= nil then bcrypt.BCryptCloseAlgorithmProvider(ecdsa[0], 0) end
  if sha[0] ~= nil then bcrypt.BCryptCloseAlgorithmProvider(sha[0], 0) end
  return valid
end

-- 下載到的是不是我們發佈的新版：是就回傳版本號。版本號也在簽章範圍內，所以沒辦法拿舊版冒充新版
function M.newer_version(source, current, key)
  local version = source:match('\nlocal VERSION = "(%d+%.%d+%.%d+)"')
  if not version or not M.signed_by(source, key) or not loadstring(source, "=update") then return nil end
  local function number(v)
    local a, b, c = v:match("(%d+)%.(%d+)%.(%d+)")
    return a * 1e6 + b * 1e3 + c
  end
  return number(version) > number(current) and version or nil
end

-- 診斷資訊會寄出去，所以拿掉路徑裡的 Windows 使用者名稱。profile：使用者的資料夾，例如 C:\Users\小明
function M.hide_user(text, profile)
  local name = profile:match("[^/\\]*$"):lower()
  return (text:gsub("([/\\])([^/\\\r\n]+)", function(slash, part)
    if part:lower() == name then return slash .. "…" end
  end))
end

-- 從 OBS 的記錄檔挑出和這支腳本有關的那幾行，加上開始、停止串流的時間。最多留最後 max 行
function M.log_lines(text, max)
  local lines = {}
  for line in text:gmatch("[^\r\n]+") do
    if line:find("quotes-to-csv", 1, true) or line:find("==== Streaming St", 1, true) then lines[#lines + 1] = line end
  end
  return { unpack(lines, math.max(1, #lines - max + 1)) }
end

if ROLE == "test" then return M end

--------------------------------------------------------------------------------
-- 共用：共用記憶體、執行緒、對話框、記錄檔
--------------------------------------------------------------------------------

local LOG_WARNING, LOG_INFO = 200, 300
local obs_dll
local function log(level, text)
  text = text:gsub("%s*\n%s*", " | ") -- 一則只能有一行，診斷資訊是一行一行挑的
  if obs_dll == nil then
    local ok, lib = pcall(ffi.load, "obs")
    obs_dll = ok and lib or false
  end
  if obs_dll then
    obs_dll.blog(level, "%s", "[quotes-to-csv] " .. text)
  else
    io.stderr:write("[quotes-to-csv] ", text, "\n")
  end
end

local function locked(S, fn)
  local lock = ffi.cast("void **", S)
  C.AcquireSRWLockExclusive(lock)
  local ok, result = pcall(fn)
  C.ReleaseSRWLockExclusive(lock)
  assert(ok, result)
  return result
end

local function write_box(S, box, text)
  assert(#text < ffi.sizeof(S[box]), box .. " is too long")
  locked(S, function()
    ffi.copy(S[box], text, #text)
    S[box .. "_len"] = #text
  end)
end

local function read_box(S, box)
  return locked(S, function() return ffi.string(S[box], S[box .. "_len"]) end)
end

local function read_status(S) return M.json_decode(read_box(S, "status")) end

local function press(S, button)
  return locked(S, function()
    S[button] = S[button] + 1
    return S[button]
  end)
end

-- 開一個獨立的 Lua 環境，在自己的執行緒執行這個檔案的另一種身分
local function spawn(role, S, source)
  local L = C.luaL_newstate()
  assert(L ~= nil, "could not create a Lua state")
  C.luaL_openlibs(L)
  local failed = C.luaL_loadbuffer(L, source, #source, "=quotes-to-csv:" .. role) ~= 0
  if not failed then
    C.lua_pushlstring(L, role, #role)
    C.lua_pushlightuserdata(L, ffi.cast("void *", S))
    C.lua_pushlstring(L, source, #source)
    failed = C.lua_pcall(L, 3, 1, 0) ~= 0
  end
  if failed then
    local message = ffi.string(C.lua_tolstring(L, -1, nil))
    C.lua_close(L)
    assert(false, message)
  end
  local entry, id = ffi.cast("void *", ffi.cast("intptr_t", C.lua_tonumber(L, -1))), ffi.new("uint32_t[1]")
  local handle = C.CreateThread(nil, 0, entry, nil, 0, id)
  if handle == nil then
    C.lua_close(L)
    assert(false, "could not create a thread")
  end
  return { L = L, handle = handle, id = id[0] }
end

local function join(thread, ms)
  if C.WaitForSingleObject(thread.handle, ms) ~= 0 then return false end
  C.CloseHandle(thread.handle)
  C.lua_close(thread.L)
  return true
end

-- 語言在載入時決定，跟著設定一起交給其他執行緒：視窗標題要一致才關得掉
if ROLE then
  LANG = M.json_decode(read_box(ffi.cast("qc_shared *", SHARED_PTR), "settings")).lang
else
  LANG = M.pick_language(obslua.obs_get_locale())
end
local WAITING_TITLE = TITLE .. ": " .. T("waiting_title")

local TEST = M.json_decode(os.getenv("QTC_TEST") or "{}") -- 只有 tests/ 會設這個環境變數
CLIENT_ID = TEST.client_id or CLIENT_ID

-- Windows 的「文件」這類資料夾。可能在別的磁碟或 OneDrive，所以要問 Windows
local DOCUMENTS, APP_DATA = "fdd39ad0-238f-46af-adb4-6c85480369c7", "3eb685db-65f9-4cf6-a03a-e3ef65729f3d"
local PROFILE = "5e6c858f-0e22-4760-9afe-ea3317b67173"
local function known_folder(id)
  local out = ffi.new("wchar_t *[1]")
  if ffi.load("shell32").SHGetKnownFolderPath(guid(id), 0, nil, out) ~= 0 then return nil end
  local path = narrow(out[0])
  ffi.load("ole32").CoTaskMemFree(out[0])
  return path
end

local function open_url(url)
  if TEST.no_browser or not url:find("^https://www%.twitch%.tv/") then return end
  ffi.load("shell32").ShellExecuteW(nil, wide("open"), wide(url), nil, nil, 1)
end

local ID_CANCEL, ID_RETRY, ID_YES, ID_NO = 2, 4, 6, 7
local MB_OK, MB_YESNOCANCEL, MB_RETRYCANCEL = 0, 3, 5
local MB_WARNING, MB_INFO = 0x30, 0x40

local function message_box(title, text, style)
  local MB_SETFOREGROUND, MB_TOPMOST = 0x10000, 0x40000
  return C.MessageBoxW(nil, wide(text), wide(title), style + MB_SETFOREGROUND + MB_TOPMOST)
end

-- thread 開著的對話框，沒有就是 nil。有給 title 就只找那一種
local function box_of(thread, title)
  local class, name = wide("#32770"), title and wide(title)
  local hwnd = C.FindWindowExW(nil, nil, class, name)
  while hwnd ~= nil and C.GetWindowThreadProcessId(hwnd, nil) ~= thread.id do hwnd = C.FindWindowExW(nil, hwnd, class, name) end
  if hwnd ~= nil then return hwnd end
end

-- 從別的執行緒關掉它，等於按了取消
local function dismiss(thread, title)
  local box = box_of(thread, title)
  if box then C.PostMessageW(box, 0x0111, ID_CANCEL, 0) end -- WM_COMMAND
end

-- OBS 前面有視窗擋著，例如按「瀏覽」開的。這時候重畫設定頁，那個視窗會跟著不見
local function is_blocked(S) return C.IsWindow(S.main_window) ~= 0 and C.IsWindowEnabled(S.main_window) == 0 end

-- 替使用者按設定頁最下面的「重新整理這一頁」。OBS 沒有辦法讓腳本自己重畫設定頁，所以走 Windows 的無障礙介面（UI Automation）。
-- 要有自己的執行緒：在介面執行緒會等自己，在 worker 會耽誤聊天室。
local function run_refresh(S)
  ffi.load("ole32").CoInitializeEx(nil, 0)
  local held, out, number, pid = {}, ffi.new("void **[1]"), ffi.new("int[1]"), ffi.new("uint32_t[1]")
  local function keep(result) -- 呼叫成功就留下拿到的物件，最後一起釋放
    local object = out[0]
    out[0] = nil
    if result ~= 0 or object == nil then return nil end
    held[#held + 1] = object
    return object
  end
  local function release(count) -- 只留前面幾個
    for i = #held, count + 1, -1 do
      method(held[i], 2, "qc_com_release")(held[i])
      held[i] = nil
    end
  end

  -- 使用者正在用這個視窗的話，等他停手：重畫會漏掉正在打的字、打斷拉到一半的滑桿，按鈕也可能移位，讓他按到別的
  local function wait_for_pause(hwnd, ms)
    local input = ffi.new("qc_last_input", { 8 })
    while S.stop == 0 and C.GetForegroundWindow() == hwnd do
      C.GetLastInputInfo(input)
      local idle = (tonumber(C.GetTickCount64()) - input.time) % 2^32 -- input.time 只有 32 位元，49 天會歸零一次
      local dragging = C.GetAsyncKeyState(1) < 0 or C.GetAsyncKeyState(2) < 0
      if idle >= ms and idle < 2^31 and not dragging then return end -- 特別大的話，是輸入的時間比現在晚了一點點
      C.Sleep(50)
    end
  end

  local function find_and_press()
    local automation = keep(ffi.load("ole32").CoCreateInstance(guid("e22ad333-b25f-460c-83d0-0581107395c9"), nil, 1,
      guid("34723aff-0c9d-49d0-9896-7ab52df8cd8a"), out))
    if not automation then return end
    method(automation, 59, "qc_com_number")(automation, 0) -- 不要先把腳本視窗搶到最前面。搶不到時還會白等 2 秒
    local NAME, FOCUSABLE, INVOKE, DESCENDANTS, VT_BSTR, VT_BOOL = 30005, 30009, 10000, 4, 8, 11
    local CHECK_BOX, TEXT_BOX, SLIDER, NUMBER_BOX = 50002, 50004, 50015, 50016
    local function condition(property, type, value)
      return keep(method(automation, 23, "qc_com_condition")(automation, property, ffi.new("qc_variant", { type = type, value = value }), out))
    end
    local function named(text)
      local name = ffi.load("oleaut32").SysAllocString(wide(text))
      local result = condition(NAME, VT_BSTR, name)
      ffi.load("oleaut32").SysFreeString(name)
      return result
    end
    local is_button, is_ours, is_focusable = named(T("refresh")), named(T("channel")), condition(FOCUSABLE, VT_BOOL, ffi.cast("void *", 0xFFFF))
    if not is_button or not is_ours or not is_focusable then return end

    local function get(element, slot) return method(element, slot, "qc_com_get")(element, number) == 0 and number[0] or nil end
    local function find(window, what) return keep(method(window, 5, "qc_com_find")(window, DESCENDANTS, what, out)) end
    -- 選著別支腳本時不能按：它可能也有一個同名的按鈕
    local function find_button(window) return find(window, is_ours) and find(window, is_button) end
    -- 設定頁上的欄位，和游標在第幾個。只看欄位：按鈕會變多變少，腳本視窗的分頁標籤則是一直說游標在它那裡
    local IS_FIELD = { [CHECK_BOX] = true, [TEXT_BOX] = true, [SLIDER] = true, [NUMBER_BOX] = true }
    local function find_fields(window)
      local fields, array = {}, keep(method(window, 6, "qc_com_find")(window, DESCENDANTS, is_focusable, out))
      for i = 1, array and get(array, 3) or 0 do
        local element = keep(method(array, 4, "qc_com_item")(array, i - 1, out))
        local type = element and get(element, 21)
        if IS_FIELD[type] then
          fields[#fields + 1] = element
          if get(element, 26) == 1 then fields.focused, fields.is_text = #fields, type == TEXT_BOX end
        end
      end
      return fields
    end

    -- 設定頁在這個視窗裡的話就重畫。回傳有沒有找到
    local function refresh(hwnd)
      local window = keep(method(automation, 6, "qc_com_from_handle")(automation, hwnd, out))
      if not window or not find_button(window) then return false end
      -- 在欄位裡打字會停下來想，用輸入法選字也是，所以等久一點
      wait_for_pause(hwnd, find_fields(window).is_text and 1500 or 500)
      if S.stop ~= 0 or is_blocked(S) then return true end
      local before, button = find_fields(window), find_button(window)
      local press_it = button and keep(method(button, 14, "qc_com_pattern")(button, INVOKE, guid("fb377fbe-8ea6-46d5-9c73-6499642d3059"), out))
      if not press_it then return true end
      method(press_it, 3, "qc_com_invoke")(press_it)
      -- 重畫之後游標會不見，接著打的字也是，所以放回同一個欄位。只在使用者正在用這個視窗時做，不然會把它叫到最前面
      for _ = 1, before.focused and 60 or 0 do
        C.Sleep(25)
        if C.GetForegroundWindow() ~= hwnd or S.stop ~= 0 then break end
        if get(before[before.focused], 26) ~= 1 then -- 游標不在原本的欄位了：重畫好了，或使用者自己換了地方
          local after = find_fields(window)
          if not after.focused and #after == #before and C.GetForegroundWindow() == hwnd then
            local field = after[before.focused]
            method(field, 3, "qc_com_invoke")(field) -- SetFocus
          end
          break
        end
      end
      return true
    end

    -- 一直看有沒有新打開的視窗，直到畫好為止。腳本視窗關掉再打開，OBS 會沿用原本的畫面，所以不能只看一次。
    -- 看過的視窗 10 秒後再看一次：沒找到也可能是 OBS 正在忙，沒有回答
    local kept, looked = #held, {} -- looked：開著的視窗上次是什麼時候看的
    while S.stop == 0 and S.shown ~= S.mark do
      local open, now, hwnd = {}, tonumber(C.GetTickCount64()), not is_blocked(S) and C.FindWindowExW(nil, nil, nil, nil) or nil
      while hwnd ~= nil do
        C.GetWindowThreadProcessId(hwnd, pid)
        if pid[0] == C.GetCurrentProcessId() and C.IsWindowVisible(hwnd) ~= 0 and hwnd ~= S.main_window then
          local id = tostring(hwnd)
          open[id] = looked[id]
          if now - (looked[id] or 0) > 10000 then
            if refresh(hwnd) then return end
            open[id] = now
            release(kept)
          end
        end
        hwnd = C.FindWindowExW(nil, hwnd, nil, nil)
      end
      looked = open
      C.Sleep(250)
    end
  end
  local ok, err = pcall(find_and_press)
  release(0)
  if not ok then log(LOG_WARNING, "could not refresh the settings page: " .. tostring(err)) end
end

--------------------------------------------------------------------------------
-- 設定頁上的狀態
--------------------------------------------------------------------------------

local function marked(mark, text)
  text = M.escape_html(text)
  if mark == "▲" then return '<span style="color:#d9822b">▲ ' .. text .. "</span>" end
  if mark == "●" then return '<span style="color:#3fa45b">●</span> ' .. text end
  return mark .. " " .. text
end

local function paragraph(lines) return '<p style="line-height:120%">' .. table.concat(lines, "<br>") .. "</p>" end

-- lines：{ 記號, 文字 }，一行一個
local function html(lines)
  local out = {}
  for i, line in ipairs(lines) do out[i] = marked(line[1], line[2]) end
  return paragraph(out)
end

-- 「CSV 檔案」下面那一行。還沒檢查過（剛啟動、待命中）就是 nil
local function csv_line(status)
  if status.csv_error then return { "▲", (status.csv_error:gsub("^%l", string.upper)) } end
  if status.csv_new then return { "○", T("csv_new") } end
  return status.csv_count and { "●", T("csv_count", { count = status.csv_count }) }
end

-- 設定頁最上面那幾行
local function status_lines(status)
  local lines = {}
  local function add(mark, text) lines[#lines + 1] = { mark, text } end
  local CHAT_MARK = { connected = "●", offline = "▲", not_found = "▲" }
  local AUTH_MARK = { ok = "●", expired = "▲" }
  local chat = status.chat == "connected" and status.not_live and "not_live" or status.chat
  add(CHAT_MARK[chat] or "○", T("chat_" .. chat, { channel = status.channel or "", count = status.count }))
  if status.last then add("　", T("last_quote", { quote = status.last })) end
  if status.chat ~= "standby" and status.chat ~= "starting" then -- 待命時，帳號由另一個 OBS 管；剛啟動時還沒讀授權檔
    local auth = status.login == "waiting" and "connecting" or status.auth == "declined" and "none" or status.auth
    add(AUTH_MARK[auth] or "○", T("auth_" .. auth, { account = status.account or "" }))
  end
  if status.foreign then add("▲", T("foreign", { channel = status.foreign })) end
  if status.nobody then add("▲", T("nobody")) end
  if status.csv_error then add("▲", T("csv_error", { reason = status.csv_error })) end
  if status.backup_error then add("▲", T("backup_error", { reason = status.backup_error })) end
  if status.clip_error then add("▲", T("clip_error", { reason = status.clip_error })) end
  if status.reply_error then add("▲", T("reply_error", { reason = status.reply_error })) end
  if status.update_error then
    add("▲", T("update_failed", { version = status.update_version, reason = status.update_error }))
  elseif status.update_version then
    add("●", T("update_ready", { version = status.update_version }))
  end
  return lines
end

-- 這個狀態畫在設定頁上的樣子，換成一個數字。worker 拿它和設定頁上的比，不一樣就是設定頁舊了
local function page_mark(status)
  local n, lines = 0, status_lines(status)
  lines[#lines + 1] = csv_line(status)
  for byte in html(lines):gmatch(".") do
    n = (n * 33 + byte:byte()) % 4294967291
  end
  return n + 2 -- 0 和 1 有別的意思
end

--------------------------------------------------------------------------------
-- 對話框
--------------------------------------------------------------------------------

-- 連結帳號：打開瀏覽器，陪使用者等到按下授權，那時 worker 會把對話框關掉
local function run_connect(S)
  ffi.load("ole32").CoInitializeEx(nil, 2 + 4) -- 打開瀏覽器要用到
  local attempt = press(S, "login")
  local status
  for _ = 1, 400 do -- worker 去拿代碼，通常不到一秒
    status = read_status(S)
    if S.stop ~= 0 or (status.login_attempt or 0) >= attempt then break end
    C.Sleep(50)
  end
  local answer = ID_RETRY
  while status.login == "waiting" and S.stop == 0 do
    if answer ~= ID_RETRY then
      press(S, "cancel")
      return
    end
    open_url(status.uri)
    answer = message_box(WAITING_TITLE, T("waiting", { code = status.code }), MB_RETRYCANCEL + MB_INFO)
    status = read_status(S)
  end
  if S.stop ~= 0 then return end
  if status.login == "done" then
    message_box(TITLE, T("linked", { account = status.account or "" }), MB_OK + MB_INFO)
  else
    message_box(TITLE, T("not_linked", { reason = status.login_error or T("no_answer") }), MB_OK + MB_WARNING)
  end
end

-- 開 OBS 時發現授權失效：問要不要重新連結
local function run_expired(S)
  local saving = read_status(S).account and T("still_saving") or ""
  local answer = message_box(TITLE, T("expired", { still_saving = saving }), MB_YESNOCANCEL + MB_WARNING)
  if S.stop ~= 0 then return end
  if answer == ID_NO then press(S, "decline") end
  if answer == ID_YES then run_connect(S) end
end

-- Windows 選資料夾的視窗，先打開 start。取消就回傳 nil
local function pick_folder(start)
  local ole32, out, path = ffi.load("ole32"), ffi.new("void **[1]"), nil
  if ole32.CoCreateInstance(guid("dc1c5a9c-e88a-4dde-a5a1-60f82a20aef7"), nil, 1, guid("d57c7288-d4ad-4768-be02-9d969532d960"), out) ~= 0 then return nil end
  local box, KEEP_CURRENT_DIR, FOLDERS, REAL_FILES = out[0], 0x8, 0x20, 0x40
  method(box, 9, "qc_com_number")(box, KEEP_CURRENT_DIR + FOLDERS + REAL_FILES)
  method(box, 17, "qc_com_text")(box, wide(TITLE .. ": " .. T("copy_where")))
  method(box, 18, "qc_com_text")(box, wide(T("copy_here")))
  if start and ffi.load("shell32").SHCreateItemFromParsingName(wide(start), nil, guid("43826d1e-e718-42ee-bc55-a1e261c37bfe"), out) == 0 then
    method(box, 12, "qc_com_show")(box, out[0])
    method(out[0], 2, "qc_com_release")(out[0])
  end
  -- 讓它跟著一個看不見、永遠在最上層的視窗：開在使用者正在看的地方，也不會被設成「總在最上層」的 OBS 蓋住
  local TOPMOST, POPUP, at = 0x8, 0x80000000, ffi.new("int[4]")
  C.GetWindowRect(C.GetForegroundWindow(), at)
  local owner = C.CreateWindowExW(TOPMOST, wide("Static"), nil, POPUP, at[0], at[1], 0, 0, nil, nil, nil, nil)
  if method(box, 3, "qc_com_show")(box, owner) == 0 and method(box, 20, "qc_com_result")(box, out) == 0 then
    local folder, name, AS_PATH = out[0], ffi.new("wchar_t *[1]"), 0x80058000
    if method(folder, 5, "qc_com_path")(folder, AS_PATH, name) == 0 then
      path = narrow(name[0])
      ole32.CoTaskMemFree(name[0])
    end
    method(folder, 2, "qc_com_release")(folder)
  end
  C.DestroyWindow(owner)
  method(box, 2, "qc_com_release")(box)
  return path
end

-- 選到的 CSV 寫不進去：問要不要複製到別的資料夾，以後記在那一份
local function run_copy(S)
  ffi.load("ole32").CoInitializeEx(nil, 2 + 4)
  local path, problem, copy = read_box(S, "copy"):gsub("/", "\\"), "", nil
  local documents = TEST.documents or known_folder(DOCUMENTS)
  while not copy do
    local answer = message_box(TITLE, problem .. T("unwritable", { path = path }), MB_YESNOCANCEL + MB_WARNING)
    if S.stop ~= 0 or answer ~= ID_YES and answer ~= ID_NO then break end
    problem = ""
    local folder = answer == ID_YES and documents or answer == ID_NO and pick_folder(documents)
    if S.stop ~= 0 then break end
    if folder then
      local err
      copy, err = M.csv_copy(path, folder)
      if err then problem = T("copy_failed", { folder = folder, reason = M.file_error(err) }) .. "\n\n" end
    end
  end
  if copy then
    write_box(S, "copy", (copy:gsub("\\", "/")))
    press(S, "copied")
  end
  ffi.load("ole32").CoUninitialize()
end

--------------------------------------------------------------------------------
-- worker：所有連網與存檔
--------------------------------------------------------------------------------

local function run_worker(S)
  log(LOG_INFO, "version " .. VERSION)
  local curl, shell32, crypt32 = ffi.load("libcurl"), ffi.load("shell32"), ffi.load("crypt32")
  curl.curl_global_init(3)

  local URL = {
    id = TEST.id or "https://id.twitch.tv/oauth2",
    api = TEST.api or "https://api.twitch.tv/helix",
    update = TEST.update or UPDATE_URL,
    irc = TEST.irc or "https://irc.chat.twitch.tv:6697", -- 只用 curl 建立加密連線，裡面走 IRC
  }

  local function now() return tonumber(C.GetTickCount64()) / 1000 end

  local status = { chat = "starting", auth = "none", login_attempt = 0, count = 0 }
  local published
  local marked_at -- S.mark 上次改變的時間
  local function publish()
    local text = M.json_encode(status)
    if text == published then return end
    write_box(S, "status", text)
    published = text
    local mark = page_mark(M.json_decode(text)) -- 和設定頁用同一份內容來算
    if mark ~= S.mark then S.mark, marked_at = mark, now() end
  end

  local handled = { connect = 0, login = 0, cancel = 0, decline = 0, logout = 0, allow = 0, copied = 0, look = 0 }
  local function pressed(button)
    if S[button] == handled[button] then return false end
    handled[button] = S[button]
    return true
  end

  ---- 資料夾與授權檔 ----

  local DIR = TEST.data_dir or assert(known_folder(APP_DATA), "AppData not found") .. "\\obs-studio\\plugin_config\\quotes-to-csv"
  shell32.SHCreateDirectoryExW(nil, wide(DIR), nil)
  local AUTH_FILE, UNSAVED_FILE = DIR .. "\\twitch-auth.bin", DIR .. "\\unsaved.csv"

  -- 用 Windows 帳號加密（DPAPI）：檔案被複製到別台、別的帳號都解不開
  local function crypt(fn, text)
    local input, output = ffi.new("qc_blob"), ffi.new("qc_blob")
    input.size, input.data = #text, ffi.cast("uint8_t *", text)
    if fn(input, nil, nil, nil, nil, 1, output) == 0 then return nil end
    local result = ffi.string(output.data, output.size)
    C.LocalFree(output.data)
    return result
  end

  ---- HTTP ----

  local O = { -- libcurl 的選項編號
    URL = 10002, WRITEFUNCTION = 20011, HTTPHEADER = 10023, USERAGENT = 10018, POSTFIELDSIZE = 60, COPYPOSTFIELDS = 10165,
    NOSIGNAL = 99, TIMEOUT_MS = 155, CONNECTTIMEOUT_MS = 156, NOPROGRESS = 43, XFERINFOFUNCTION = 20219,
    SSL_OPTIONS = 216, SSL_ENABLE_ALPN = 226, CONNECT_ONLY = 141,
    FOLLOWLOCATION = 52, REDIR_PROTOCOLS_STR = 10319,
  }
  local RESPONSE_CODE, REVOKE_BEST_EFFORT, E_AGAIN = 0x200002, 8, 81

  local function setopt(h, option, v)
    if type(v) == "number" then v = ffi.cast("long", v) end
    local rc = curl.curl_easy_setopt(h, option, v)
    assert(rc == 0, "curl option " .. option .. " failed")
  end

  local chunks, received
  local MAX_RESPONSE = 4 * 1024 * 1024 -- 正常的都不到 100 KB
  local on_body = ffi.cast("qc_write_cb", function(ptr, size, n)
    local bytes = tonumber(size) * tonumber(n)
    received = received + bytes
    if received > MAX_RESPONSE then return 0 end -- 中斷連線
    chunks[#chunks + 1] = ffi.string(ptr, bytes)
    return bytes
  end)
  local on_progress = ffi.cast("qc_progress_cb", function() return S.stop end) -- OBS 要關了就中斷連線

  local function common_options(h, url)
    setopt(h, O.URL, url)
    setopt(h, O.NOSIGNAL, 1)
    setopt(h, O.CONNECTTIMEOUT_MS, 8000)
    setopt(h, O.SSL_OPTIONS, REVOKE_BEST_EFFORT) -- 與 OBS 自己的連線相同
    setopt(h, O.NOPROGRESS, 0)
    setopt(h, O.XFERINFOFUNCTION, on_progress)
  end

  -- 回傳 HTTP 狀態碼與解開的 JSON（options.download：原本的內容）；連不上時狀態碼是 nil，第三個值是原因
  local easy, code = curl.curl_easy_init(), ffi.new("long[1]")
  local function http(method, url, options)
    curl.curl_easy_reset(easy)
    chunks, received = {}, 0
    common_options(easy, options.query and url .. "?" .. form_encode(options.query) or url)
    setopt(easy, O.TIMEOUT_MS, 15000)
    setopt(easy, O.USERAGENT, "quotes-to-csv/" .. VERSION)
    setopt(easy, O.WRITEFUNCTION, on_body)
    if options.download then -- GitHub 會轉到放檔案的網址
      setopt(easy, O.FOLLOWLOCATION, 1)
      setopt(easy, O.REDIR_PROTOCOLS_STR, "https")
    end
    if method == "POST" then
      local body = options.form and form_encode(options.form) or options.json or ""
      setopt(easy, O.POSTFIELDSIZE, #body)
      setopt(easy, O.COPYPOSTFIELDS, body)
    end
    local headers
    for _, line in ipairs(options.headers or {}) do headers = curl.curl_slist_append(headers, line) end
    if headers then setopt(easy, O.HTTPHEADER, headers) end
    local rc = curl.curl_easy_perform(easy)
    if headers then curl.curl_slist_free_all(headers) end
    if rc ~= 0 then return nil, {}, ffi.string(curl.curl_easy_strerror(rc)) end
    curl.curl_easy_getinfo(easy, RESPONSE_CODE, code)
    if options.download then return tonumber(code[0]), table.concat(chunks) end
    local ok, body = pcall(M.json_decode, table.concat(chunks))
    return tonumber(code[0]), ok and type(body) == "table" and body or {}
  end

  ---- 授權 ----
  -- 存取用的 token 約 4 小時過期，到期就用續期用的 token 換新的。續期用的 token 只能用一次、30 天內有效，
  -- 每次換到新的都要立刻存檔。所以只要 30 天內開過 OBS，使用者就不用再登入。

  local auth -- { access, refresh, login, user_id }；沒有連結或已經失效是 nil
  local account -- 帳號名稱。失效時仍然記得，名言才能繼續記
  local auth_check_at = 0
  local auth_save_at -- 授權檔沒存成時，下次再存的時間
  local dialog
  -- 剛開 OBS、還沒確認過授權。只有這時候會跳視窗，直播到一半不打擾。切換場景群組也會重新載入腳本，
  -- 所以用環境變數記著：它跟著整個 OBS 程式，不會因為重新載入而不見。
  local STARTED = wide("QUOTES_TO_CSV_STARTED")
  local starting = C.GetEnvironmentVariableW(STARTED, nil, 0) == 0
  C.SetEnvironmentVariableW(STARTED, wide("1"))

  -- state：ok 已連結；expired 失效，下次開 OBS 再提醒；declined 失效，使用者說不要再提醒；none 沒有連結。
  -- 失效的兩種都還記得帳號名稱，不然「頻道」留空的人就不會再記名言了
  local function set_auth(state, new)
    auth = new
    account = state ~= "none" and (new and new.login or account) or nil
    status.auth, status.account = state, account
    auth_save_at = nil
    if state == "none" then
      C.DeleteFileW(wide(AUTH_FILE))
      return
    end
    local data = assert(crypt(crypt32.CryptProtectData, M.json_encode(new or { login = account, declined = state == "declined" })), "could not encrypt the authorization file")
    local ok, err = M.write_file(AUTH_FILE, data)
    if not ok then
      log(LOG_WARNING, "could not save the authorization file, Windows error " .. tostring(err))
      auth_save_at = now() + 10
    end
  end

  local wanted -- 要開哪一種對話框
  local function dialog_tick()
    if dialog and join(dialog, 0) then dialog = nil end
    if wanted and dialog then
      if box_of(dialog) then wanted = nil end -- 已經開著一個就用那個。看不到視窗的話，是剛關掉或正要打開，等一下再看
    elseif wanted then
      local role = wanted
      wanted = nil
      dialog = spawn(role, S, SOURCE)
    end
  end

  -- 設定頁畫好就不會自己變，所以畫在上面的和現在的狀態不一樣時，要讓它重畫
  local refresher
  local old_since, retry_at, delay = nil, 0, 1
  local function refresh_tick()
    if refresher and join(refresher, 0) then refresher = nil end
    if S.shown == 0 or S.shown == S.mark then
      old_since, retry_at, delay = nil, 0, 1
      return
    end
    old_since = old_since or now()
    if refresher or now() < retry_at then return end
    -- 等狀態停下來再畫，才不會連畫好幾次。連線通常一秒就有結果，不用先畫成「正在連線」。但是最多等兩秒
    local settle = (status.chat == "connecting" or status.chat == "starting") and 2 or 0.5
    if now() - math.max(marked_at, old_since) < settle and now() - old_since < 2 then return end
    retry_at, delay = now() + delay, math.min(delay * 2, 60) -- 按一次就夠。萬一按了沒用，越隔越久才再試
    refresher = spawn("refresh", S, SOURCE)
  end

  local function ask_reconnect()
    if starting then wanted = "expired" end
  end

  local function load_auth()
    local data = M.read_file(AUTH_FILE)
    if not data then return end
    local ok, saved = pcall(M.json_decode, crypt(crypt32.CryptUnprotectData, data) or "")
    if not ok or type(saved) ~= "table" then saved = {} end -- 解不開（例如重灌過 Windows）：當成失效
    account = saved.login
    auth = saved.refresh and saved or nil
    status.auth, status.account = auth and "ok" or saved.declined and "declined" or "expired", account
    if status.auth == "expired" then ask_reconnect() end
  end

  local function auth_expired()
    log(LOG_WARNING, "Twitch access has expired, reconnect needed")
    set_auth("expired")
    ask_reconnect()
  end

  -- true：換到新的；false：要重新登入；nil：暫時連不上，之後再試
  local function refresh()
    local http_status, body, reason = http("POST", URL.id .. "/token", {
      form = { client_id = CLIENT_ID, grant_type = "refresh_token", refresh_token = auth.refresh },
    })
    if http_status == 200 and body.access_token then
      auth.access, auth.refresh = body.access_token, body.refresh_token or auth.refresh
      set_auth("ok", auth)
      log(LOG_INFO, "Twitch access renewed")
      return true
    elseif http_status == 400 or http_status == 401 then
      auth_expired()
      return false
    end
    log(LOG_WARNING, "could not renew Twitch access, will retry: " .. (reason or body.message or tostring(http_status)))
    return nil
  end

  local function api(method, path, options)
    for attempt = 1, 2 do
      options.headers = { "Authorization: Bearer " .. auth.access, "Client-Id: " .. CLIENT_ID }
      if options.json then table.insert(options.headers, "Content-Type: application/json") end
      local http_status, body, reason = http(method, URL.api .. path, options)
      if http_status ~= 401 or attempt == 2 or not refresh() then return http_status, body, reason end
    end
  end

  -- Twitch 規定：開始使用時、以及之後每小時都要確認 token 還有效
  local function check_auth()
    local http_status, body = http("GET", URL.id .. "/validate", { headers = { "Authorization: OAuth " .. auth.access } })
    local answered = http_status == 200
    if http_status == 200 then
      if auth.login ~= body.login or auth.user_id ~= body.user_id then
        auth.login, auth.user_id = body.login, body.user_id
        set_auth("ok", auth)
      end
      if (body.expires_in or 0) < 3900 then refresh() end -- 撐不到下一次檢查，先換
    elseif http_status == 401 then
      answered = refresh() ~= nil
    end
    auth_check_at = now() + (answered and 3600 or 30)
    if answered then starting = false end
  end

  ---- 連結帳號（Device Code Flow：不需要密鑰，也不需要自己的伺服器）----

  local login -- { device_code, interval, poll_at, expires_at }
  local dismiss_until = 0

  local function finish_login(result, reason)
    login, dismiss_until = nil, now() + 5
    status.login, status.login_error, status.code, status.uri = result, reason, nil, nil
    publish() -- 對話框一關就會來看結果，要先放好
  end

  local function start_login(attempt)
    login, dismiss_until = nil, 0
    local http_status, body, reason
    if CLIENT_ID == "" then
      reason = T("no_client_id")
    else
      http_status, body, reason = http("POST", URL.id .. "/device", { form = { client_id = CLIENT_ID, scopes = SCOPES } })
    end
    if http_status == 200 and body.device_code then
      login = {
        device_code = body.device_code, interval = body.interval or 5,
        poll_at = now() + (body.interval or 5), expires_at = now() + (body.expires_in or 1800),
      }
      status.login, status.login_error = "waiting", nil
      status.code, status.uri = body.user_code, body.verification_uri
    else
      status.login, status.login_error = "failed", reason or body.message or ("HTTP " .. tostring(http_status))
      log(LOG_WARNING, "could not start connecting to Twitch: " .. status.login_error)
    end
    status.login_attempt = attempt
  end

  local function poll_login()
    login.poll_at = now() + login.interval
    local http_status, body = http("POST", URL.id .. "/token", {
      form = {
        client_id = CLIENT_ID, scopes = SCOPES, device_code = login.device_code,
        grant_type = "urn:ietf:params:oauth:grant-type:device_code",
      },
    })
    if http_status == 200 and body.access_token then
      set_auth("ok", { access = body.access_token, refresh = body.refresh_token })
      check_auth()
      finish_login("done")
      log(LOG_INFO, "Twitch account connected")
    elseif http_status == 400 and body.message ~= "authorization_pending" then
      finish_login("failed", T("code_rejected"))
    elseif now() > login.expires_at then
      finish_login("failed", T("code_expired"))
    end
  end

  local function logout()
    if auth then http("POST", URL.id .. "/revoke", { form = { client_id = CLIENT_ID, token = auth.access } }) end
    set_auth("none")
    log(LOG_INFO, "Twitch disconnected")
  end

  ---- 存檔 ----

  local settings = {}
  local rows, rows_retry_at, csv_ready = {}, 0, false -- rows：還沒寫進檔案的
  local csv_err -- 寫不進檔案的原因，Windows 錯誤碼
  local csv_logged -- 記錄檔裡最後寫的原因。每 3 秒會重試一次，一樣的就不重複記
  local backed_up = false -- 現在這個檔案，這次執行備份過了

  local function flush_rows()
    if not settings.csv_path or now() < rows_retry_at or (csv_ready and #rows == 0) then return end
    local ok, err, reason = csv_ready, nil, nil
    if not settings.csv_path:lower():find("%.csv$") then -- 場景檔可能是別人給的，不能讓它把觀眾寫的內容存成 .bat，或改壞別的檔案
      ok, reason = false, T("file_not_csv")
    elseif not ok then
      local count, backup_error
      ok, err, count, backup_error = M.csv_prepare(settings.csv_path, not backed_up)
      status.csv_count, status.csv_new = count, ok and not count or nil
      if ok and not backed_up then
        backed_up, status.backup_error = true, backup_error and M.file_error(backup_error) or nil
        if backup_error then log(LOG_WARNING, "could not back up the CSV file, Windows error " .. backup_error) end
      end
    end
    if ok and #rows > 0 then
      local text = table.concat(rows)
      ok, err = M.csv_append(settings.csv_path, text)
      if ok then status.csv_count, status.csv_new = (status.csv_count or 0) + select(2, M.csv_upgrade(text)), nil end
    end
    csv_ready, csv_err = ok and true or false, err
    if ok then
      rows = {}
      C.DeleteFileW(wide(UNSAVED_FILE))
    else
      rows_retry_at, reason = now() + 3, reason or M.file_error(err)
    end
    status.csv_error = reason
    if reason ~= csv_logged then
      log(ok and LOG_INFO or LOG_WARNING, ok and "the CSV file can be written now"
        or "can't write the CSV file: " .. (err and "Windows error " .. err or "its name doesn't end in .csv"))
      csv_logged = reason
    end
  end

  -- 選了別的檔案（chosen），或設定頁剛畫好（檔案可能被別的程式改過）：重新檢查一次
  local function check_csv(chosen)
    if chosen then backed_up, status.backup_error = false, nil end
    csv_ready, rows_retry_at = false, 0
    flush_rows()
  end

  -- 檔案被別的程式改過，例如在 Excel 刪掉幾則，也要重新檢查，設定頁上的則數才會對
  local csv_stamp, watch_at = nil, 0
  local function watch_csv()
    if S.shown == 0 or not csv_ready or now() < watch_at then return end
    watch_at = now() + 2
    local stamp = M.file_stamp(settings.csv_path)
    if stamp == csv_stamp then return end
    csv_stamp = stamp
    check_csv()
  end

  local copier -- 問要不要複製 CSV 的對話框，path 是在問哪個檔案
  local ask_copy = false
  local function use_csv(changed)
    check_csv(changed)
    ask_copy = M.csv_needs_copy(settings.csv_path, csv_err)
  end

  local function copy_tick()
    if copier and copier.path ~= settings.csv_path then dismiss(copier) end -- 改選了別的檔案，不用問了
    if copier and join(copier, 0) then
      local path = copier.path
      copier = nil
      if pressed("copied") and path == settings.csv_path then
        settings.csv_path = read_box(S, "copy")
        status.csv_from, status.csv_to = path, settings.csv_path -- OBS 存的設定要由設定頁那邊改
        use_csv(true)
        if S.shown ~= 0 then S.shown = 1 end -- 欄位裡的路徑也要換掉
        log(LOG_INFO, "the CSV file is not writable, now using a copy")
      end
    end
    if ask_copy and copier then
      if copier.path == settings.csv_path and box_of(copier) then ask_copy = false end -- 已經在問這個檔案了
    elseif ask_copy then
      ask_copy = false
      write_box(S, "copy", settings.csv_path)
      copier = spawn("copy", S, SOURCE)
      copier.path = settings.csv_path
    end
  end

  ---- 剪輯與回覆 ----

  local channel = "" -- 正在讀的頻道
  local broadcaster = {} -- { id, name }：id 來自聊天室，name 是顯示名稱

  local function streamer_name()
    if not broadcaster.name and auth and broadcaster.id then
      local http_status, body = api("GET", "/users", { query = { id = broadcaster.id } })
      if http_status == 200 and body.data and body.data[1] then broadcaster.name = body.data[1].display_name end
    end
    return broadcaster.name or channel
  end

  -- 頻道不是連結的帳號（例如用機器人帳號）：使用者按過「允許」才能用這個帳號在那裡剪輯、發言。
  -- 頻道存在場景檔裡，場景檔可能是別人給的；允許過哪個頻道則存在授權檔
  local function may_act()
    return auth and broadcaster.id and (broadcaster.id == auth.user_id or broadcaster.id == auth.allowed) and true or false
  end

  local function create_clip(title)
    local length = M.clip_length(settings.clip_seconds, S.stream_started > 0 and now() - S.stream_started or nil)
    if not length then
      status.clip_error = T("clip_too_early")
      log(LOG_WARNING, "clip not created: " .. TEXT.en.clip_too_early)
      return
    end
    local query = { broadcaster_id = broadcaster.id, title = title, duration = length }
    local http_status, body, reason = api("POST", "/clips", { query = query })
    if http_status == 400 then -- 標題沒過 Twitch 的用詞審查：改用預設標題再剪一次，不要因為標題少一支剪輯
      query.title = nil
      http_status, body, reason = api("POST", "/clips", { query = query })
    end
    local clip = http_status == 202 and body.data and body.data[1]
    if clip then
      status.clip_error = nil
      return "https://www.twitch.tv/" .. channel .. "/clip/" .. clip.id
    end
    log(LOG_WARNING, "clip not created: " .. (TEXT.en["clip_" .. tostring(http_status)] or reason or body.message or "HTTP " .. tostring(http_status)))
    status.clip_error = (TEXT.en["clip_" .. tostring(http_status)] and T("clip_" .. http_status)) or reason or body.message or ("HTTP " .. tostring(http_status))
  end

  -- 處理過的訊息。自己送出的回覆也算：範本如果以指令開頭，不能把回覆又當成名言
  local seen_messages = {}
  local function send_reply(text)
    if not auth or text == "" then return end
    local http_status, body, reason = api("POST", "/chat/messages", {
      json = M.json_encode({ broadcaster_id = broadcaster.id, sender_id = auth.user_id, message = text }),
    })
    local sent = http_status == 200 and body.data and body.data[1]
    if sent and sent.is_sent then
      seen_messages[sent.message_id or ""] = true
      status.reply_error = nil
      return
    end
    status.reply_error = sent and sent.drop_reason and sent.drop_reason.message or reason or body.message or ("HTTP " .. tostring(http_status))
    log(LOG_WARNING, "chat reply not sent: " .. status.reply_error)
  end

  ---- 要不要記 ----

  local live, live_checked = nil, -1000 -- live：有沒有開台，nil 是不知道
  local live_auth, live_id -- 上次是用哪個授權、問哪個頻道。換了就要馬上重問
  local function check_live(max_age)
    if auth == live_auth and broadcaster.id == live_id and now() - live_checked <= max_age then return end
    live_auth, live_id, live_checked = auth, broadcaster.id, now()
    if auth then
      local http_status, body = api("GET", "/streams", { query = { user_id = broadcaster.id } })
      if http_status == 200 and body.data then live = body.data[1] ~= nil else live = nil end
    elseif status.auth == "expired" then
      live = nil -- 失效後問不到，名言還是要記
    else
      live = false
    end
  end

  -- 只有確定沒開台才不記。這個 OBS 正在開播就一定算；不然問 Twitch，它剛開台時會慢一兩分鐘才知道
  local function is_live()
    if S.streaming ~= 0 then live = true return true end
    check_live(live and 60 or 5)
    return live ~= false
  end

  local function live_tick()
    if settings.allow_offline or not broadcaster.id then
      status.not_live = nil
      return
    end
    if S.streaming ~= 0 then
      live, live_checked = true, -1000 -- 停播之後馬上重新確認
    else
      check_live(60)
    end
    status.not_live = live == false or nil
  end

  -- 冷卻時間用訊息送出的時間算：前一則還在等 Twitch 剪輯時，後面的會晚一點才處理到
  local last_quote_at
  local function in_cooldown(sent_at)
    return last_quote_at and sent_at - last_quote_at < settings.cooldown
  end

  local function on_quote(user, quote)
    local time = os.time()
    local clip = ""
    if settings.clip and may_act() then
      local ok, result = pcall(create_clip, quote)
      if ok then clip = result or "" else log(LOG_WARNING, "clip failed: " .. tostring(result)) end
    end
    -- 不管剪輯成不成，名言一定要存
    rows[#rows + 1] = M.csv_row(os.date("%Y-%m-%d %H:%M:%S", time), user, M.csv_text(quote), clip)
    status.count, status.last = status.count + 1, M.utf8_sub(quote, 40)
    rows_retry_at = 0
    flush_rows()
    if #rows > 0 then M.write_file(UNSAVED_FILE, table.concat(rows)) end -- 寫不進去：先放旁邊，OBS 當掉也不會不見
    publish()
    if settings.reply and may_act() then
      send_reply(M.reply_text(settings.template, {
        quote = quote, date = os.date("%Y/%m/%d", time), streamer_name = streamer_name(), clip_url = clip,
      }))
    end
  end

  ---- 聊天室 ----
  -- 連結帳號後用那個帳號讀。沒有連結、授權失效、那個帳號進不去，就改成匿名讀，名言照樣記得到

  local chat = { handle = nil, buffer = "", retry_at = 0, delay = 1, heard_at = 0 }
  local previous -- 換身分時的舊連線。留到新的接上才關，中間的名言才不會漏掉
  local refused_token, refused_channel -- 登入被拒絕的 token；帳號進不去的頻道

  -- 現在應該用哪個帳號讀；nil 是匿名
  local function identity()
    if not auth or not auth.login or auth.access == refused_token then return nil end
    if refused_channel == channel .. " " .. auth.login then return nil end
    return auth.login
  end

  local buf, got = ffi.new("char[16384]"), ffi.new("size_t[1]")

  local function chat_send(line, conn)
    line = line .. "\r\n"
    local sent, give_up = 0, now() + 5
    while sent < #line do
      local rc = curl.curl_easy_send((conn or chat).handle, ffi.cast("const char *", line) + sent, #line - sent, got)
      if rc == 0 then sent = sent + tonumber(got[0]) end
      if sent < #line then
        assert((rc == 0 or rc == E_AGAIN) and now() < give_up, "could not send")
        C.Sleep(10)
      end
    end
  end

  local chat_logged -- 重連一直失敗時，一樣的原因只記一次
  local function log_chat(text)
    if text ~= chat_logged then log(LOG_WARNING, text) end
    chat_logged = text
  end

  local function drop_previous()
    if previous then curl.curl_easy_cleanup(previous.handle) end
    previous = nil
  end

  local function chat_close(state, wait)
    if chat.handle then curl.curl_easy_cleanup(chat.handle) end
    chat.handle, chat.buffer, chat.joined = nil, "", false
    chat.retry_at = now() + (wait or chat.delay)
    if not wait then chat.delay = math.min(chat.delay * 2, 60) end
    status.chat = state
  end

  local function chat_open()
    if status.chat ~= "offline" and status.chat ~= "not_found" then status.chat = "connecting" end -- 重連時照舊，不要一直變來變去
    publish()
    chat.handle = curl.curl_easy_init()
    common_options(chat.handle, URL.irc)
    setopt(chat.handle, O.CONNECT_ONLY, 1)
    setopt(chat.handle, O.SSL_ENABLE_ALPN, 0)
    local rc = curl.curl_easy_perform(chat.handle)
    if rc ~= 0 then
      log_chat("could not connect to chat: " .. ffi.string(curl.curl_easy_strerror(rc)))
      return chat_close("offline")
    end
    chat.heard_at, chat.opened_at, chat.pinged, chat.answered = now(), now(), false, false
    chat.identity = identity()
    chat_send("CAP REQ :twitch.tv/tags twitch.tv/commands")
    if chat.identity then
      chat.token = auth.access
      chat_send("PASS oauth:" .. chat.token)
      chat_send("NICK " .. chat.identity)
    else
      chat_send("NICK justinfan" .. math.random(10000, 99999))
    end
    chat_send("JOIN #" .. channel)
  end

  -- 用了指令卻沒有記。原因一樣的一分鐘最多記一次，免得有人洗指令。不記觀眾是誰、說了什麼
  local ignored = {} -- 原因 → { 上次記錄的時間, 在那之後又有幾次 }
  local function log_ignored(why)
    local last = ignored[why] or { -1000, 0 }
    if now() - last[1] < 60 then
      last[2] = last[2] + 1
      return
    end
    log(LOG_INFO, "ignored a command: " .. why .. (last[2] > 0 and " (" .. last[2] .. " more since the last time this was logged)" or ""))
    ignored[why] = { now(), 0 }
  end

  local function on_line(line, conn)
    local m = M.parse_irc(line)
    if m.command == "PRIVMSG" then
      local quote, id = m.nick and M.match_command(m.text, settings.command), m.tags.id
      if not quote or id and seen_messages[id] then return end
      if id then seen_messages[id] = true end
      local source, sent_at = m.tags["source-room-id"], (tonumber(m.tags["tmi-sent-ts"]) or os.time() * 1000) / 1000
      -- 聯播聊天室（Shared Chat）會把別台的訊息也送過來，那是別台的名言
      if source and source ~= "" and source ~= m.tags["room-id"] then return log_ignored("sent in another channel (Shared Chat)") end
      if not M.may_use(m.tags, settings) then return log_ignored("the viewer's role isn't checked") end
      if in_cooldown(sent_at) then return log_ignored("still in the cooldown") end
      if not settings.allow_offline and not is_live() then return log_ignored("the channel isn't live") end
      last_quote_at = sent_at
      on_quote(m.nick, quote)
    elseif m.command == "PING" then
      chat_send("PONG :" .. m.text, conn)
    elseif conn ~= chat then
      return -- 舊連線只剩收訊息
    elseif m.command == "ROOMSTATE" and not chat.joined then
      chat.joined, chat.delay, chat_logged = true, 1, nil
      status.chat = "connected"
      if broadcaster.id ~= m.tags["room-id"] then broadcaster = { id = m.tags["room-id"] } end
      log(LOG_INFO, "recording chat #" .. channel .. (chat.identity and " as " .. chat.identity or " anonymously"))
    elseif m.command == "RECONNECT" then
      chat_close("connecting", 1)
    elseif m.command == "NOTICE" and not chat.joined and (m.text:find("^Login") or m.text:find("^Improperly")) then
      if chat.identity then refused_token = chat.token end -- 改成匿名讀，換到新的 token 再試
      chat_close("connecting")
    end
  end

  -- 把收到的都處理掉。連線斷了回傳 false
  local function receive(conn)
    for _ = 1, 50 do
      local rc = curl.curl_easy_recv(conn.handle, buf, 16384, got)
      if rc == E_AGAIN then break end
      if rc ~= 0 or got[0] == 0 then return false end
      conn.heard_at, conn.pinged, conn.answered = now(), false, true
      -- 先把整行的拿出來再處理：處理到一半出錯也不會重複處理同一行
      local lines, rest = {}, 1
      conn.buffer = conn.buffer .. ffi.string(buf, got[0])
      for line, after in conn.buffer:gmatch("([^\r\n]*)\r?\n()") do lines[#lines + 1], rest = line, after end
      conn.buffer = conn.buffer:sub(rest)
      for _, line in ipairs(lines) do
        on_line(line, conn)
        if not conn.handle or S.stop ~= 0 then return true end
      end
    end
    return true
  end

  local function chat_tick()
    local want = settings.channel ~= "" and settings.channel or account or ""
    if want ~= channel then
      channel, broadcaster, chat.delay = want, {}, 1
      status.channel = want
      drop_previous()
      chat_close("connecting", 0)
    end
    if channel == "" or channel:find("[^%w_]") then
      status.chat = channel == "" and "no_channel" or "not_found"
      return
    end
    if chat.joined and not previous and chat.identity ~= identity() then
      previous = { handle = chat.handle, buffer = chat.buffer }
      chat.handle = nil
      chat_close("connecting", 0)
    end
    if previous and (not receive(previous) or chat.joined) then drop_previous() end
    if not chat.handle then
      if now() >= chat.retry_at then chat_open() end
      return
    end

    if not receive(chat) then
      log_chat("lost the connection to chat, reconnecting")
      return chat_close("offline")
    end
    if not chat.handle or S.stop ~= 0 then return end

    -- 電腦睡醒、網路換線時連線可能已經死了卻沒有通知：太久沒聲音就問一聲，沒有回應就重連
    local quiet, ping_after = now() - chat.heard_at, TEST.ping_after or 60
    if quiet > ping_after * 1.25 then
      log(LOG_WARNING, "chat stopped responding, reconnecting")
      chat_close("offline")
    elseif quiet > ping_after and not chat.pinged then
      chat.pinged = true
      chat_send("PING :quotes-to-csv")
    elseif not chat.joined and now() - chat.opened_at > 10 then
      if chat.answered and chat.identity then -- 可能是這個帳號被頻道封鎖：匿名再試一次
        refused_channel = channel .. " " .. chat.identity
        log_chat("could not join #" .. channel .. " as " .. chat.identity .. ", trying anonymously")
        chat_close("connecting", 0)
      elseif chat.answered then
        log_chat("could not find the channel #" .. channel)
        chat_close("not_found", 60)
      else
        log_chat("chat did not answer")
        chat_close("offline")
      end
    end
  end

  ---- 自動更新 ----
  -- 只換掉硬碟上的檔案，正在跑的不動，所以直播中不會受影響；下次開 OBS 才會用新的

  local update_at, installed = now() + (TEST.update_after or 30), VERSION
  local function update_tick()
    if not settings.auto_update or now() < update_at then return end
    local http_status, source = http("GET", URL.update, { download = true })
    update_at = now() + (http_status and 86400 or 3600)
    local version = http_status == 200 and M.newer_version(source, installed, TEST.update_key or UPDATE_KEY)
    if not version then
      if http_status == 200 and not M.signed_by(source, TEST.update_key or UPDATE_KEY) then
        log(LOG_WARNING, "the downloaded update is not signed by the author, ignored")
      end
      return
    end
    -- 上一版留著，新版有問題時可以換回來
    local ok, err = M.write_file(DIR .. "\\previous-version.lua", M.read_file(settings.script_file) or "")
    if ok then ok, err = M.write_file(settings.script_file, source) end
    status.update_version = version
    status.update_error = not ok and M.file_error(err) or nil
    if ok then installed = version end
    log(ok and LOG_INFO or LOG_WARNING, "update to " .. version .. (ok and " installed" or " failed, Windows error " .. tostring(err)))
  end

  ---- 主迴圈 ----

  local seen, applied, changed_at = 0, 0, 0
  local function take_settings()
    if S.settings_rev ~= seen then seen, changed_at = S.settings_rev, now() end
    if seen == applied then return end
    local new = M.json_decode(read_box(S, "settings"))
    local picked = new.picks ~= (settings.picks or 0) -- 在「CSV 檔案」選了檔案，可能和原本的一樣
    if new.csv_path == status.csv_from and not picked then
      new.csv_path = status.csv_to -- 剛換成複製的那一份，OBS 存的設定還沒跟上
    else
      status.csv_from, status.csv_to = nil, nil
    end
    local changed = settings.csv_path and new.csv_path ~= settings.csv_path
    -- 用打的欄位，等停下來再套用，免得頻道名稱打到一半就去連
    local typed = new.channel ~= settings.channel or new.command ~= settings.command or new.template ~= settings.template
    if applied ~= 0 and typed and not changed and not picked and now() - changed_at < 1 then return end
    settings, applied = new, seen
    if changed or picked then use_csv(changed) end
    status.nobody = not (new.who_viewer or new.who_subscriber or new.who_vip or new.who_moderator or new.who_broadcaster) or nil
  end

  local function take_buttons()
    -- 順序不能換：正在忙的時候，「取消」和接著按的「連結」會在同一輪處理
    if pressed("logout") then logout() end
    if pressed("decline") and not auth then set_auth("declined") end
    if pressed("cancel") and login then finish_login("cancelled") end
    if pressed("login") then start_login(handled.login) end
    if pressed("connect") then wanted = "connect" end
    if pressed("allow") and auth and broadcaster.id then
      auth.allowed = broadcaster.id
      set_auth("ok", auth)
    end
    status.foreign = auth and auth.user_id and broadcaster.id and not may_act() and (settings.clip or settings.reply) and channel or nil
    if pressed("look") then check_csv() end
  end

  local function auth_tick()
    if login and now() >= login.poll_at then poll_login() end
    if auth and not login and now() >= auth_check_at then check_auth() end
    if auth_save_at and now() >= auth_save_at then set_auth(status.auth, auth) end
    if dialog and now() < dismiss_until then dismiss(dialog, WAITING_TITLE) end
  end

  local complained = {}
  local function guard(name, step)
    local ok, err = pcall(step)
    if ok then return end
    if now() > (complained[err] or 0) then log(LOG_WARNING, name .. " failed: " .. tostring(err)) end
    complained[err] = now() + 60 -- 同樣的錯誤一分鐘最多記一次
    if name == "chat" then chat_close("offline") end
  end

  -- 同時開兩個 OBS 時只有一個負責記錄，不然每則會存兩次，續期也會互相搶
  local mutex = C.CreateMutexW(nil, 0, wide("Local\\obs-quotes-to-csv" .. (TEST.instance or "")))
  local function is_only_instance()
    local result = C.WaitForSingleObject(mutex, 0)
    return result == 0 or result == 0x80
  end
  local waiting_logged = false
  while S.stop == 0 and not is_only_instance() do
    if not waiting_logged then log(LOG_INFO, "another OBS is already recording, standing by") end
    waiting_logged = true
    status.chat = "standby"
    publish()
    C.Sleep(500)
    pressed("connect") -- 待命時不能連結。先消掉，免得接手後突然跳出視窗
    guard("refresh", refresh_tick)
  end

  if S.stop == 0 then
    guard("authorization", load_auth)
    local unsaved = M.read_file(UNSAVED_FILE) -- 上次關閉時沒寫成的
    if unsaved and unsaved ~= "" then rows[1] = unsaved end
  end
  math.randomseed(os.time())
  while S.stop == 0 do
    guard("settings", take_settings)
    guard("buttons", take_buttons)
    guard("dialog", dialog_tick)
    guard("copying", copy_tick)
    guard("authorization", auth_tick)
    guard("chat", chat_tick)
    guard("saving", flush_rows)
    guard("watching", watch_csv)
    guard("live", live_tick)
    guard("update", update_tick)
    guard("status", publish)
    guard("refresh", refresh_tick)
    C.Sleep(100)
  end

  if chat.handle then curl.curl_easy_cleanup(chat.handle) end
  drop_previous()
  if auth_save_at then guard("authorization", function() set_auth(status.auth, auth) end) end
  rows_retry_at = 0
  guard("saving", flush_rows)
  if #rows > 0 then M.write_file(UNSAVED_FILE, table.concat(rows)) end
  if refresher and not join(refresher, 300) then
    -- 它在等介面執行緒，介面執行緒在等我們結束，等下去 OBS 會停住。讓它自己做完：
    -- 它還會用到 S 和 LuaJIT，所以 S 不釋放，LuaJIT 的 DLL 也固定住，關 OBS 時才不會當掉
    S.stop = 2
    C.GetModuleHandleExW(5, ffi.cast("const void *", C.lua_close), ffi.new("void *[1]"))
  end
  for _, thread in pairs({ dialog, copier }) do -- 可能只有其中一個
    repeat dismiss(thread) until join(thread, 100)
  end
  curl.curl_easy_cleanup(easy)
  C.ReleaseMutex(mutex)
  C.CloseHandle(mutex)
end

if ROLE then
  local S = ffi.cast("qc_shared *", SHARED_PTR)
  local body = ({ worker = run_worker, refresh = run_refresh, connect = run_connect, expired = run_expired, copy = run_copy })[ROLE]
  THREAD_ENTRY = ffi.cast("qc_thread_fn", function() -- 全域變數：執行緒結束前不能被回收
    local ok, err = xpcall(function() body(S) end, debug.traceback)
    if not ok then log(LOG_WARNING, ROLE .. " ended unexpectedly: " .. tostring(err)) end
    return 0
  end)
  return tonumber(ffi.cast("intptr_t", THREAD_ENTRY))
end

--------------------------------------------------------------------------------
-- 沒有參數：OBS 的設定頁（工具 → 腳本）
--------------------------------------------------------------------------------

local obs = obslua
local SCRIPT_FILE = debug.getinfo(1, "S").source:gsub("^@", "")
local S, worker
local script_settings -- OBS 存的設定。只能在介面執行緒改
local picks = 0 -- 使用者選過幾次 CSV。選到同一個檔案，路徑不會變

-- OBS 放設定檔和場景檔的資料夾，結尾是 basic。OBS 沒有開放給 Lua，直接呼叫
local function basic_folder()
  local profile = ffi.load("obs-frontend-api").obs_frontend_get_current_profile_path()
  local folder = ffi.string(profile):gsub("[/\\]profiles[/\\].*$", "")
  ffi.load("obs").bfree(profile)
  return folder
end

-- OBS 的腳本是跟著「場景群組」存的：切到沒加這個腳本的群組，它就不會啟動
local function collections_without_script()
  local names = obs.obs_frontend_get_scene_collections() or {}
  if #names < 2 then return {} end
  local dir = basic_folder() .. "/scenes/"
  local file_name, current, missing = SCRIPT_FILE:match("[^/\\]+$"), obs.obs_frontend_get_current_scene_collection(), {}
  local handle = obs.os_opendir(dir)
  while handle do
    local entry = obs.os_readdir(handle)
    if not entry then break end
    if entry.d_name:find("%.json$") then
      local text = M.read_file(dir .. entry.d_name) or ""
      if not text:find("/" .. file_name, 1, true) then -- 檔名出現在裡面，就是已經加過這個腳本
        local ok, data = pcall(M.json_decode, text)
        if ok and type(data) == "table" and data.name and data.name ~= current then missing[#missing + 1] = data.name end
      end
    end
  end
  if handle then obs.os_closedir(handle) end
  return missing
end

local ROLES = { "who_viewer", "who_subscriber", "who_vip", "who_moderator", "who_broadcaster" }

-- status_lines 加上只有設定頁這邊才知道的
local function page_lines(status)
  local lines = status_lines(status)
  local function warn(text) lines[#lines + 1] = { "▲", text } end
  if SCRIPT_FILE:lower():find("[/\\]downloads[/\\]") then
    warn(T("in_downloads"))
  end
  local ok, missing = pcall(collections_without_script)
  if not ok then
    log(LOG_WARNING, "could not check scene collections: " .. tostring(missing))
  elseif #missing > 0 then
    warn(T("collections", { names = table.concat(missing, T("comma")) }))
  end
  return lines
end

-- OBS 的記錄檔裡和這支腳本有關的，舊的在前面。OBS 會留最近幾次的，所以重開之後還看得到上次出了什麼事
local MAX_LOG_LINES = 150
local function recent_log()
  local folder, names, found = basic_folder():gsub("[/\\]basic$", "") .. "\\logs\\", {}, ffi.new("qc_find_data")
  local h = C.FindFirstFileW(wide(folder .. "*.txt"), found)
  if h ~= ffi.cast("void *", -1) then
    repeat names[#names + 1] = narrow(found.name) until C.FindNextFileW(h, found) == 0
    C.FindClose(h)
  end
  table.sort(names) -- 檔名是開 OBS 的時間
  local parts, left = {}, MAX_LOG_LINES
  for i = #names, 1, -1 do
    local lines = M.log_lines(M.read_file(folder .. names[i], 2^20) or "", left)
    if #lines > 0 then table.insert(parts, 1, names[i] .. "\n" .. table.concat(lines, "\n")) end
    left = left - #lines
    if left <= 0 then break end
  end
  return #parts > 0 and table.concat(parts, "\n\n") or "no log"
end

-- 給使用者貼到信裡的。不能有名言內容、觀眾是誰、token
local function report()
  local status = S and read_status(S) or { chat = "starting", auth = "none", count = 0 }
  status.last = nil
  local windows = ffi.new("uint32_t[69]", 276) -- 第一格是大小
  ffi.load("ntdll").RtlGetVersion(windows)
  local out = { T("report_form"), "",
    TITLE .. " " .. VERSION,
    ("OBS %s, Windows %d (%d), %s"):format(obs.obs_get_version_string(), windows[3] >= 22000 and 11 or windows[1], windows[3], obs.obs_get_locale()),
    os.date("%Y-%m-%d %H:%M:%S"), "" }
  local function add(line) out[#out + 1] = line end
  for _, line in ipairs(page_lines(status)) do add(line[1] .. " " .. line[2]) end
  local csv = csv_line(status)
  if csv then add(csv[1] .. " " .. csv[2]) end
  add("")
  local function value(name, get) add(T(name) .. " = " .. tostring(get(script_settings, name))) end
  local function box(name, label) add((obs.obs_data_get_bool(script_settings, name) and "[x] " or "[ ] ") .. T(label or name)) end
  for _, name in ipairs({ "channel", "command", "csv_path" }) do value(name, obs.obs_data_get_string) end
  value("cooldown", obs.obs_data_get_int)
  box("allow_offline")
  for _, role in ipairs(ROLES) do box(role) end
  box("clip", "group_clip")
  value("clip_seconds", obs.obs_data_get_int)
  box("reply", "group_reply")
  value("template", obs.obs_data_get_string)
  box("auto_update")
  add("")
  local ok, lines = pcall(recent_log)
  add(ok and lines or "could not read the log: " .. tostring(lines))
  return M.hide_user(table.concat(out, "\n"), known_folder(PROFILE) or "") .. "\n"
end

local function copy_text(text)
  if TEST.clipboard then return M.write_file(TEST.clipboard, text) end -- 測試不能動到使用者的剪貼簿
  text = wide((text:gsub("\n", "\r\n")))
  local owner = C.CreateWindowExW(0, wide("Static"), nil, 0, 0, 0, 0, 0, ffi.cast("void *", -3), nil, nil, nil) -- 看不見的視窗。沒有的話，Windows 不收
  local opened, copied = false, false
  for _ = 1, 10 do -- 別的程式可能剛好在用
    opened = C.OpenClipboard(owner) ~= 0
    if opened then break end
    C.Sleep(50)
  end
  if opened then
    C.EmptyClipboard()
    local memory = C.GlobalAlloc(2, ffi.sizeof(text)) -- 交給 Windows 之後就是它的，不用釋放
    ffi.copy(C.GlobalLock(memory), text, ffi.sizeof(text))
    C.GlobalUnlock(memory)
    copied = C.SetClipboardData(13, memory) ~= nil -- CF_UNICODETEXT
    if not copied then C.GlobalFree(memory) end
    C.CloseClipboard()
  end
  C.DestroyWindow(owner)
  return copied
end

local function send_settings(settings)
  if not S then return end
  local function text(name) return M.utf8_sub(obs.obs_data_get_string(settings, name), 1000) end -- 太長會放不進共用記憶體
  local all = {
    channel = M.clean_channel(text("channel")),
    command = M.trim(text("command")),
    csv_path = text("csv_path"),
    picks = picks,
    cooldown = obs.obs_data_get_int(settings, "cooldown"),
    allow_offline = obs.obs_data_get_bool(settings, "allow_offline"),
    clip = obs.obs_data_get_bool(settings, "clip"),
    clip_seconds = obs.obs_data_get_int(settings, "clip_seconds"),
    reply = obs.obs_data_get_bool(settings, "reply"),
    template = text("template"),
    auto_update = obs.obs_data_get_bool(settings, "auto_update"),
    script_file = SCRIPT_FILE,
    lang = LANG,
  }
  for _, role in ipairs(ROLES) do all[role] = obs.obs_data_get_bool(settings, role) end
  write_box(S, "settings", M.json_encode(all))
  S.settings_rev = S.settings_rev + 1
end

-- CSV 複製到別的資料夾之後，OBS 存的設定也要跟著改
local function follow_copy(status)
  if not status.csv_to or obs.obs_data_get_string(script_settings, "csv_path") ~= status.csv_from then return end
  obs.obs_data_set_string(script_settings, "csv_path", status.csv_to)
  send_settings(script_settings)
end

local function refresh_page(props, just_pressed)
  local status = S and read_status(S) or { chat = "starting", auth = "none", count = 0 }
  if just_pressed then status.login = "waiting" end -- worker 還沒開始連結，先畫成連結中
  follow_copy(status)
  obs.obs_property_set_description(obs.obs_properties_get(props, "status"), html(page_lines(status)))
  local linked, connect = status.auth == "ok", obs.obs_properties_get(props, "connect")
  obs.obs_property_set_description(connect, T(linked and "switch_account" or "connect"))
  obs.obs_property_set_visible(connect, status.chat ~= "standby")
  obs.obs_property_set_visible(obs.obs_properties_get(props, "disconnect"), linked)
  local allow = obs.obs_properties_get(props, "allow")
  obs.obs_property_set_description(allow, T("allow", { channel = status.foreign or "" }))
  obs.obs_property_set_visible(allow, status.foreign ~= nil)
  local csv, line = obs.obs_properties_get(props, "csv_status"), csv_line(status)
  obs.obs_property_set_description(csv, line and html({ line }) or "")
  obs.obs_property_set_visible(csv, line ~= nil)
  if S then S.shown = page_mark(status) end
  return true
end

function script_description()
  return "<b>" .. TITLE .. "</b> " .. VERSION .. "<br>" .. T("about")
end

function script_defaults(settings)
  local documents = known_folder(DOCUMENTS)
  if documents then obs.obs_data_set_default_string(settings, "csv_path", (documents:gsub("\\", "/")) .. "/quotes.csv") end
  obs.obs_data_set_default_string(settings, "command", T("default_command"))
  for _, role in ipairs(ROLES) do obs.obs_data_set_default_bool(settings, role, true) end
  obs.obs_data_set_default_bool(settings, "clip", true)
  obs.obs_data_set_default_int(settings, "clip_seconds", 60)
  obs.obs_data_set_default_bool(settings, "reply", true)
  obs.obs_data_set_default_string(settings, "template", T("default_template"))
  obs.obs_data_set_default_bool(settings, "auto_update", true)
end

-- 設定裡有同名的值，OBS 就會顯示那個，不顯示我們的文字。設定存在場景檔裡，別人可以放假的說明和連結，所以先清掉
local function add_info(props, name, text)
  obs.obs_data_erase(script_settings, name)
  obs.obs_properties_add_text(props, name, text, obs.OBS_TEXT_INFO)
end

-- 說明文字，一行一段。擠在同一段裡，超過三行 OBS 就會把整個視窗撐寬，螢幕小的人放不下
local function add_help(props, name)
  local n = 0
  for line in T(name):gmatch("[^\n]+") do
    n = n + 1
    add_info(props, name .. n, line)
  end
end

function script_properties()
  -- 主視窗只能在這裡問 OBS。視窗還沒建立時，OBS 的這個函式會當場建立一個，在別的執行緒就會讓 OBS 卡住或當掉
  if S then S.main_window = ffi.load("obs-frontend-api").obs_frontend_get_main_window_handle() end
  local page = obs.obs_properties_create()
  add_info(page, "status", "")
  obs.obs_properties_add_button(page, "connect", T("connect"), function(props)
    if S then press(S, "connect") end
    return refresh_page(props, true)
  end)
  local function press_and_wait(button, field)
    return function(props)
      local before = S and read_status(S)[field]
      if S then press(S, button) end
      for _ = 1, 60 do
        if not S or read_status(S)[field] ~= before then break end
        C.Sleep(50)
      end
      return refresh_page(props)
    end
  end
  obs.obs_properties_add_button(page, "allow", T("allow", { channel = "" }), press_and_wait("allow", "foreign"))
  obs.obs_properties_add_button(page, "disconnect", T("disconnect"), press_and_wait("logout", "auth"))

  local record = obs.obs_properties_create()
  obs.obs_properties_add_text(record, "channel", T("channel"), obs.OBS_TEXT_DEFAULT)
  add_help(record, "channel_help")
  obs.obs_properties_add_text(record, "command", T("command"), obs.OBS_TEXT_DEFAULT)
  local path = obs.obs_properties_add_path(record, "csv_path", T("csv_path"), obs.OBS_PATH_FILE_SAVE, "CSV (*.csv)", nil)
  obs.obs_property_set_modified_callback(path, function()
    picks = picks + 1
    send_settings(script_settings) -- 不用 OBS 傳來的那份：30.2 加入或重新載入腳本時，那份是空白的
    return false
  end)
  add_info(record, "csv_status", "")
  add_help(record, "csv_help")
  obs.obs_properties_add_int(record, "cooldown", T("cooldown"), 0, 3600, 1)
  obs.obs_properties_add_bool(record, "allow_offline", T("allow_offline"))
  add_help(record, "record_help")
  obs.obs_properties_add_group(page, "record", T("group_record"), obs.OBS_GROUP_NORMAL, record)

  local who = obs.obs_properties_create()
  for _, role in ipairs(ROLES) do obs.obs_properties_add_bool(who, role, T(role)) end
  add_help(who, "who_help")
  obs.obs_properties_add_group(page, "who", T("group_who"), obs.OBS_GROUP_NORMAL, who)

  local clip = obs.obs_properties_create()
  obs.obs_properties_add_int_slider(clip, "clip_seconds", T("clip_seconds"), 5, 60, 1)
  obs.obs_properties_add_group(page, "clip", T("group_clip"), obs.OBS_GROUP_CHECKABLE, clip)

  local reply = obs.obs_properties_create()
  obs.obs_properties_add_text(reply, "template", T("template"), obs.OBS_TEXT_DEFAULT)
  add_help(reply, "template_help")
  obs.obs_properties_add_group(page, "reply", T("group_reply"), obs.OBS_GROUP_CHECKABLE, reply)
  obs.obs_properties_add_bool(page, "auto_update", T("auto_update"))

  local help = obs.obs_properties_create()
  obs.obs_properties_add_button(help, "copy_report", T("copy_report"), function(props)
    local ok, copied = pcall(function() return copy_text(report()) end)
    if not ok then log(LOG_WARNING, "could not collect the diagnostic info: " .. tostring(copied)) end
    local line = ok and copied and { "●", T("report_copied") } or { "▲", T("report_failed") }
    obs.obs_property_set_description(obs.obs_properties_get(props, "report_help1"), html({ line }))
    return true
  end)
  add_help(help, "report_help")
  obs.obs_properties_add_group(page, "report", T("group_report"), obs.OBS_GROUP_NORMAL, help)

  -- 使用者平常不用按，所以放在最下面。不能拿掉或藏起來：run_refresh 靠按它來重畫，沒畫出來的按鈕按不到
  obs.obs_properties_add_button(page, "refresh", T("refresh"), function(props)
    if S and is_blocked(S) then return false end -- 使用者按不到，是 run_refresh 正要按時剛好開了「瀏覽」
    if S then press(S, "look") end
    return refresh_page(props)
  end)

  if S then press(S, "look") end
  refresh_page(page)
  return page
end

function script_update(settings) send_settings(settings) end

function script_save() -- 設定頁沒有開著的話，在這裡才改得到
  if S then follow_copy(read_status(S)) end
end

local function on_event(event)
  if not S then return end
  if event == obs.OBS_FRONTEND_EVENT_STREAMING_STARTED then
    S.streaming, S.stream_started = 1, tonumber(C.GetTickCount64()) / 1000
  elseif event == obs.OBS_FRONTEND_EVENT_STREAMING_STOPPED then
    S.streaming, S.stream_started = 0, 0
  end
end

function script_load(settings)
  script_settings = settings
  -- 預設值跟著 OBS 的語言走。先存下來，之後換語言時指令才不會跟著變
  for _, name in ipairs({ "command", "template" }) do
    obs.obs_data_set_string(settings, name, obs.obs_data_get_string(settings, name))
  end
  S = ffi.cast("qc_shared *", C.HeapAlloc(C.GetProcessHeap(), 8, ffi.sizeof("qc_shared")))
  write_box(S, "status", M.json_encode({ chat = "starting", auth = "none", count = 0 }))
  send_settings(settings)
  if obs.obs_frontend_streaming_active() then S.streaming = 1 end -- 開播到一半才載入
  obs.obs_frontend_add_event_callback(on_event)
  worker = spawn("worker", S, assert(M.read_file(SCRIPT_FILE)))
end

function script_unload()
  if not worker then return end
  S.stop = 1
  -- 正常一秒內就結束。真的卡住就放著不收，也不要在它還在跑的時候把記憶體拆掉
  if join(worker, 15000) and S.stop == 1 then C.HeapFree(C.GetProcessHeap(), 0, S) end
  S, worker = nil, nil
end
