"""假的 Twitch：授權、Helix、IRC，行為照官方文件。給 tests/ 用。"""
import json
import secrets
import socket
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

CLIENT_ID = "test-client"
SCOPES = ["chat:read", "clips:edit", "user:write:chat"]


class Server(ThreadingHTTPServer):
    daemon_threads = True

    def handle_error(self, request, client_address):
        if not isinstance(sys.exc_info()[1], ConnectionError):  # 腳本結束時會直接切斷連線，不是錯誤
            super().handle_error(request, client_address)


class Twitch:
    def __init__(self):
        self.users = {"streamer": ("1000", "小明台"), "other": ("2000", "Other")}
        self.access, self.refresh, self.devices = {}, {}, {}
        self.token_life = 14400
        self.live, self.clips_allowed, self.bad_titles = True, True, set()
        self.clips, self.messages, self.requests, self.revoked = [], [], [], []
        self.hang = threading.Event()  # 設起來：HTTP 收到請求後不回應
        self.down = False  # True：HTTP 一律 503
        self.anonymous_ok, self.chat_up = True, True
        self.chatters, self.logins, self.pongs, self.dropped = [], [], [], set()
        self.update = None  # 自動更新下載到的內容；None 是 404
        self.banned = set()  # 被頻道封鎖的帳號：登入得了，但進不了聊天室
        self.mute = False  # True：連線還在，但聊天室什麼都不回

        twitch = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *_):
                pass

            def handle_any(self):
                length = int(self.headers.get("Content-Length") or 0)
                body = self.rfile.read(length).decode("utf-8")
                url = urlsplit(self.path)
                query = {k: v[0] for k, v in parse_qs(url.query).items()}
                twitch.requests.append((self.command, url.path, query, body))
                while twitch.hang.is_set():
                    time.sleep(0.05)
                if url.path == "/update.lua":
                    data = (twitch.update or "").encode("utf-8")
                    self.send_response(200 if twitch.update else 404)
                    self.send_header("Content-Length", str(len(data)))
                    self.end_headers()
                    return self.wfile.write(data)
                status, reply = (503, {}) if twitch.down else twitch.answer(self.command, url.path, query, body, self.headers)
                data = json.dumps(reply, ensure_ascii=False).encode("utf-8")
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            do_GET = do_POST = handle_any

        self.http = Server(("127.0.0.1", 0), Handler)
        threading.Thread(target=self.http.serve_forever, daemon=True).start()
        self.irc = socket.create_server(("127.0.0.1", 0))
        threading.Thread(target=self._accept, daemon=True).start()

    def endpoints(self):
        base = "http://127.0.0.1:%d" % self.http.server_address[1]
        return {
            "id": base + "/oauth2",
            "api": base + "/helix",
            "update": base + "/update.lua",
            "irc": "http://127.0.0.1:%d" % self.irc.getsockname()[1],
            "client_id": CLIENT_ID,
        }

    # ---- 授權 ----

    def grant(self, login):
        access, refresh = secrets.token_hex(15), secrets.token_hex(25)
        self.access[access] = (login, time.time() + self.token_life)
        self.refresh[refresh] = login
        return {"access_token": access, "refresh_token": refresh, "expires_in": self.token_life,
                "scope": SCOPES, "token_type": "bearer"}

    def expire_access(self):
        self.access.clear()

    def revoke_everything(self):  # 改密碼、在 Twitch 解除連結、超過 30 天
        self.access.clear()
        self.refresh.clear()

    def is_live(self, user_id):  # live 可以是 True、False，或有開台的那幾個人
        return user_id in self.live if isinstance(self.live, set) else self.live

    def approve(self, login="streamer"):
        for device in self.devices.values():
            device["login"] = login

    def owner(self, headers, scheme):
        kind, _, token = (headers.get("Authorization") or "").partition(" ")
        login, until = self.access.get(token, (None, 0))
        return (token, login, until) if kind == scheme and login and until > time.time() else None

    def answer(self, method, path, query, body, headers):
        if path.startswith("/oauth2/"):
            return self.oauth(method, path[8:], {k: v[0] for k, v in parse_qs(body).items()}, headers)
        who = self.owner(headers, "Bearer")
        if not who or headers.get("Client-Id") != CLIENT_ID:
            return 401, {"error": "Unauthorized", "status": 401, "message": "Invalid OAuth token"}
        return self.helix(method, path[6:], query, body, who[1])

    def oauth(self, method, action, form, headers):
        if action == "validate":
            who = self.owner(headers, "OAuth")
            if not who:
                return 401, {"status": 401, "message": "invalid access token"}
            return 200, {"client_id": CLIENT_ID, "login": who[1], "scopes": SCOPES, "user_id": self.users[who[1]][0],
                         "expires_in": int(who[2] - time.time())}
        if form.get("client_id") != CLIENT_ID:
            return 400, {"status": 400, "message": "invalid client"}
        if action == "device":
            code = secrets.token_hex(20)
            user_code = secrets.token_hex(4).upper()
            self.devices[code] = {"user_code": user_code, "login": None}
            return 200, {"device_code": code, "expires_in": 1800, "interval": 1, "user_code": user_code,
                         "verification_uri": "https://www.twitch.tv/activate?public=true&device-code=" + user_code}
        if action == "revoke":
            self.revoked.append(form["token"])
            return 200, {}
        if form.get("grant_type") == "refresh_token":
            login = self.refresh.pop(form["refresh_token"], None)  # 只能用一次
            return (200, self.grant(login)) if login else (400, {"status": 400, "message": "Invalid refresh token"})
        device = self.devices.get(form.get("device_code"))
        if not device:
            return 400, {"status": 400, "message": "invalid device code"}
        if not device["login"]:
            return 400, {"status": 400, "message": "authorization_pending"}
        del self.devices[form["device_code"]]
        return 200, self.grant(device["login"])

    # ---- Helix ----

    def helix(self, method, path, query, body, login):
        if (method, path) == ("GET", "/users"):
            for name, (user_id, display) in self.users.items():
                if user_id == query.get("id"):
                    return 200, {"data": [{"id": user_id, "login": name, "display_name": display}]}
            return 200, {"data": []}
        if (method, path) == ("GET", "/streams"):
            return 200, {"data": [{"user_id": query["user_id"], "type": "live"}] if self.is_live(query["user_id"]) else []}
        if (method, path) == ("POST", "/clips"):
            if not self.is_live(query["broadcaster_id"]):
                return 404, {"error": "Not Found", "status": 404, "message": "Clipping is not possible for an offline channel."}
            if not self.clips_allowed:
                return 403, {"error": "Forbidden", "status": 403, "message": "User does not have permissions to Clip on the channel."}
            if query.get("title") in self.bad_titles:
                return 400, {"error": "Bad Request", "status": 400, "message": "title did not pass AutoMod"}
            self.clips.append(query)
            slug = "Clip%d-abc_DEF" % len(self.clips)
            return 202, {"data": [{"id": slug, "edit_url": "https://clips.twitch.tv/%s/edit" % slug}]}
        if (method, path) == ("POST", "/chat/messages"):
            message = json.loads(body)
            if message["sender_id"] != self.users[login][0]:
                return 401, {"error": "Unauthorized", "status": 401, "message": "sender mismatch"}
            message["id"] = secrets.token_hex(8)
            self.messages.append(message)
            self.say(login, message["message"], message["id"])
            return 200, {"data": [{"message_id": message["id"], "is_sent": True}]}
        return 404, {}

    # ---- IRC ----

    def _accept(self):
        while True:
            conn, _ = self.irc.accept()
            if self.chat_up:
                threading.Thread(target=self._serve, args=(conn,), daemon=True).start()
            else:
                conn.close()

    def _serve(self, conn):
        nick, password, pending, lines = "", "", b"", []
        send = lambda line: conn.sendall((line + "\r\n").encode("utf-8"))
        # 斷線一定由這個執行緒自己關：別的執行緒正在讀的時候去關，Windows 偶爾不會通知對方
        conn.settimeout(0.05)
        try:
            while conn not in self.dropped:
                if not lines:
                    try:
                        data = conn.recv(4096)
                    except TimeoutError:
                        continue
                    if not data:
                        break
                    *lines, pending = (pending + data).split(b"\r\n")
                    continue
                command, _, rest = lines.pop(0).decode("utf-8").partition(" ")
                if self.mute:
                    continue
                if command == "CAP":
                    send(":tmi.twitch.tv CAP * ACK :twitch.tv/tags twitch.tv/commands")
                elif command == "PASS":
                    password = rest
                elif command == "NICK":
                    nick = rest
                    self.logins.append((nick, bool(password)))
                    if nick.startswith("justinfan") and not self.anonymous_ok:
                        send(":tmi.twitch.tv NOTICE * :Login authentication failed")
                        break
                    if password and self.access.get(password.removeprefix("oauth:"), (None, 0))[1] < time.time():
                        send(":tmi.twitch.tv NOTICE * :Login authentication failed")
                        break
                    send(":tmi.twitch.tv 001 %s :Welcome, GLHF!" % nick)
                elif command == "JOIN":
                    channel = rest.lstrip("#")
                    if nick in self.banned:
                        send("@msg-id=msg_banned :tmi.twitch.tv NOTICE #%s :You are permanently banned from talking in %s." % (channel, channel))
                    elif channel in self.users:
                        send(":%s!%s@%s.tmi.twitch.tv JOIN #%s" % (nick, nick, nick, channel))
                        # 故意切成兩半送：收的那邊要自己把一行接回來
                        half = "@emote-only=0;followers-only=-1;r9k=0;room-id=%s;slow=0;subs-only=0 :tmi.twi" % self.users[channel][0]
                        conn.sendall(half.encode())
                        time.sleep(0.15)
                        send("tch.tv ROOMSTATE #%s" % channel)
                        self.chatters.append((channel, conn))
                elif command == "PING":
                    send(":tmi.twitch.tv PONG tmi.twitch.tv " + rest)
                elif command == "PONG":
                    self.pongs.append(rest)
        except OSError:
            pass
        conn.close()
        self.chatters = [(channel, c) for channel, c in self.chatters if c is not conn]

    def raw(self, line):
        for _, conn in list(self.chatters):
            try:
                conn.sendall((line + "\r\n").encode("utf-8"))
            except OSError:
                pass

    ROLES = {"": "badges=;mod=0;subscriber=0;", "subscriber": "badges=subscriber/12;mod=0;subscriber=1;", "vip": "badges=vip/1;mod=0;subscriber=0;vip=1;",
             "moderator": "badges=moderator/1;mod=1;subscriber=0;", "broadcaster": "badges=broadcaster/1,subscriber/0;mod=0;subscriber=1;"}

    def say(self, user, text, message_id=None, channel="streamer", source=None, sent_at=None, role=""):
        room = self.users[channel][0]
        tags = "badge-info=;" + self.ROLES[role] + "color=#FF0000;display-name=%s;emotes=;id=%s;room-id=%s;tmi-sent-ts=%d;" % (
            self.users.get(user, ("", user))[1], message_id or secrets.token_hex(8), room, (sent_at or time.time()) * 1000)
        if source:
            tags += "source-id=%s;source-room-id=%s;" % (secrets.token_hex(8), source)
        self.raw("@%suser-id=42;user-type= :%s!%s@%s.tmi.twitch.tv PRIVMSG #%s :%s" % (tags, user, user, user, channel, text))

    def nobody(self):
        """沒有人連著了。Windows 偶爾不會把本機連線的斷線通知送到（約 1%，跟腳本無關），所以送一行過去試"""
        self.raw("PING :anyone")
        return not self.chatters

    def drop_chat(self):
        self.dropped.update(conn for _, conn in self.chatters)
        self.chatters.clear()
