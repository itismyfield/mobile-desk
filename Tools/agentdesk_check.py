import argparse
import base64
import hashlib
import json
import os
import re
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit

ROOT = Path(__file__).resolve().parents[1]
GUILD, CATEGORY, FORUM, OWNER, DIRECT = "9000", "9001", "9002", "9003", "9004"
CHANNELS = {"alpha": "9005", "beta": "9006"}
BOTS = {"provider": "9010", "command": "9011", "notify": "9012"}
DECISION = "Which color?"
DIRECT_DECISION = "Which private color?"
DEVICE_ORIGIN = "https://mobile.example.com"
DEVICE_SOURCES = (
    "AgentCardSurface", "CardInbox", "CrateDeviceIdentity", "TunnelProtocol", "SharedWidgetStore", "Chat/ChatCards",
    "Chat/ChatModel", "Chat/ChatModelConnection", "Chat/ChatNavigation", "Chat/ChatScroll", "Chat/ChatTimeline",
    "Chat/Conversation", "Chat/Conversations", "Chat/ConversationSending")
FIRST_EPHEMERAL_PORT = 49152
DARWIN_USER_TEMP_DIR = 65537
READY_SECONDS = 180
FINISH_SECONDS = 1200
PATH_SETTINGS = ("HOME", "TMPDIR", "AGENTDESK_ROOT_DIR", "AGENTDESK_CONFIG", "MOBILE_CALL_BRIDGE_STATE_DIR",
                 "MOBILE_CALL_BRIDGE_ADK_CONFIG", "CHECK_OWNER_SESSION", "CHECK_RESTART", "CHECK_SIGNALS", "AGENTDESK_WATCH_MAIL_COMMAND")
ADDRESS_SETTINGS = {
    "DATABASE_URL": "postgres", "AGENTDESK_DISCORD_API_BASE_URL": "discord",
    "MOBILE_CALL_BRIDGE_ADK_URL": "agentdesk", "MOBILE_CALL_BRIDGE_DEVICE_STATUS_BASE_URL": "agentdesk",
    "MOBILE_CALL_BRIDGE_PUBLIC_ORIGIN": "device", "MOBILE_CALL_BRIDGE_DEVICE_BIND": "device",
    "MOBILE_CALL_BRIDGE_OWNER_BIND": "owner",
}
AGENT = r'''
import json, re, sys, time, uuid

session = str(uuid.uuid4())

def send(message):
    print(json.dumps({"jsonrpc": "2.0", **message}), flush=True)

for line in sys.stdin:
    request = json.loads(line)
    if "id" not in request or "method" not in request:
        continue
    method, result = request["method"], {}
    if method == "initialize":
        result = {"protocolVersion": 1, "agentCapabilities": {},
                  "agentInfo": {"name": "@agentclientprotocol/claude-agent-acp", "version": "0.0.0"}}
    elif method == "session/new":
        mode = "bypassPermissions"
        result = {"sessionId": session, "configOptions": [
            {"id": "mode", "type": "select", "currentValue": mode, "options": [{"value": mode}]}]}
    elif method == "session/prompt":
        text = " ".join(part.get("text", "") for part in request["params"]["prompt"])
        marker = (re.findall(r"marker-[a-z]+", text) or ["nothing"])[-1]
        if marker == "marker-slow":
            time.sleep(4)
        send({"method": "session/update", "params": {"sessionId": session, "update": {
            "sessionUpdate": "agent_message_chunk",
            "content": {"type": "text", "text": "synthetic answer to " + marker}}}})
        result = {"stopReason": "end_turn", "usage": {"inputTokens": 1, "outputTokens": 1, "totalTokens": 2}}
    send({"id": request["id"], "result": result})
'''


class Discord(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self):
        super().__init__(("127.0.0.1", 0), DiscordRequest)
        self.lock = threading.Lock()
        self.last_id = 10_000
        self.messages = {}
        self.threads = {}
        self.gateways = {}
        self.unknown = []
        permissions = "2248473465835073"
        self.guild = {
            "id": GUILD, "name": "check", "owner_id": OWNER, "verification_level": 0, "features": [], "emojis": [],
            "stickers": [], "default_message_notifications": 0, "explicit_content_filter": 0, "mfa_level": 0,
            "system_channel_flags": 0, "premium_tier": 0, "preferred_locale": "ko", "nsfw_level": 0,
            "premium_progress_bar_enabled": False, "permissions": permissions, "owner": False,
            "roles": [{"id": GUILD, "name": "@everyone", "permissions": permissions, "color": 0,
                       "colors": {"primary_color": 0}, "hoist": False, "position": 0, "managed": False,
                       "mentionable": False}]}
        kinds = [(CATEGORY, 4, "category", None), (FORUM, 15, "decisions", CATEGORY)]
        kinds += [(channel, 0, name, CATEGORY) for name, channel in CHANNELS.items()]
        self.channels = {
            channel: {"id": channel, "type": kind, "guild_id": GUILD, "name": name, "parent_id": parent,
                      "position": position, "permission_overwrites": [], "available_tags": []}
            for position, (channel, kind, name, parent) in enumerate(kinds)}
        del self.channels[CATEGORY]["parent_id"]

    def handle_error(self, request, client_address):
        if not isinstance(sys.exc_info()[1], OSError):
            super().handle_error(request, client_address)

    def new_id(self):
        with self.lock:
            self.last_id += 1
            milliseconds = int(time.time() * 1000) - 1420070400000
            return str((milliseconds << 22) + self.last_id)

    def post(self, channel, author, body, message_id=None):
        message = {
            "id": message_id or self.new_id(), "channel_id": channel, "author": author, "type": 0,
            "timestamp": now(), "edited_timestamp": None, "tts": False, "mention_everyone": False, "mentions": [],
            "mention_roles": [], "attachments": [], "pinned": False, "content": body.get("content") or "",
            "embeds": body.get("embeds") or [], "components": body.get("components") or [],
            "flags": body.get("flags") or 0}
        if body.get("nonce") is not None:
            message["nonce"] = body["nonce"]
        self.messages.setdefault(channel, {})[message["id"]] = message
        return message

    def open_thread(self, forum, author, body):
        thread = self.new_id()
        self.threads[thread] = {
            "id": thread, "type": 11, "guild_id": GUILD, "name": body["name"], "parent_id": forum,
            "owner_id": author["id"], "message_count": 0, "member_count": 1, "rate_limit_per_user": 0,
            "thread_metadata": {"archived": False, "auto_archive_duration": 1440, "archive_timestamp": now(),
                                "locked": False, "create_timestamp": now()}}
        return {**self.threads[thread], "message": self.post(thread, author, body.get("message", {}), thread)}

    def press(self, button, message):
        application = message["author"]["id"]
        owner = {"id": OWNER, "username": "owner", "discriminator": "0", "avatar": None, "global_name": None}
        event = {
            "id": self.new_id(), "application_id": application, "type": 3, "token": "interaction", "version": 1,
            "channel_id": DIRECT, "channel": {"id": DIRECT, "type": 1, "recipients": [owner]}, "user": owner,
            "message": message, "locale": "ko", "entitlements": [], "authorizing_integration_owners": {},
            "attachment_size_limit": 0, "context": 1, "data": {"custom_id": button, "component_type": 2}}
        self.gateways[application].send_event(
            {"op": 0, "t": "INTERACTION_CREATE", "s": 2, "d": event})


class DiscordRequest(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def reply(self, status, body=None):
        data = b"" if body is None else json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def read_body(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        if self.headers.get("Content-Type", "").startswith("multipart/"):
            part = re.search(rb'name="payload_json"\r\n(?:[^\r\n]+\r\n)*\r\n(.*?)\r\n--', raw, re.S)
            raw = part[1] if part else b""
        return json.loads(raw) if raw else {}

    def bot(self, token):
        name = token.replace("Bot ", "", 1)
        return {"id": BOTS.get(name, BOTS["provider"]), "username": name, "bot": True, "discriminator": "0",
                "avatar": None, "flags": 0, "public_flags": 0, "system": False, "mfa_enabled": False}

    def handle_request(self):
        if self.headers.get("Upgrade", "").lower() == "websocket":
            return self.run_gateway()
        body = self.read_body()
        path = re.sub(r"^/api/v\d+/", "", urlsplit(self.path).path)
        status, answer = self.answer(self.command, path, body, self.bot(self.headers.get("Authorization", "")))
        if status == 404:
            self.server.unknown.append(f"{self.command} {path}")
        self.reply(status, answer)
        button = re.search(r"adk_pair:am?:[0-9a-f]+", json.dumps(body))
        if (self.command, path) == ("POST", f"channels/{DIRECT}/messages") and button:
            self.server.press(button[0], answer)

    do_GET = do_POST = do_PATCH = do_PUT = do_DELETE = handle_request

    def answer(self, method, path, body, bot):
        server = self.server
        gateway = f"ws://127.0.0.1:{server.server_port}/gateway"
        if method == "GET":
            known = {
                "gateway": {"url": gateway},
                "users/@me": bot,
                "oauth2/applications/@me": {
                    "id": bot["id"], "name": "check", "description": "", "owner": bot, "bot_public": False,
                    "bot_require_code_grant": False, "verify_key": "check", "rpc_origins": [],
                    "integration_types_config": {}},
                f"guilds/{GUILD}": server.guild,
                f"guilds/{GUILD}/threads/active": {
                    "threads": list(server.threads.values()), "members": [], "has_more": False}}
            if path in known:
                return 200, known[path]
            person = re.fullmatch(rf"(guilds/{GUILD}/members|users)/(\d+)", path)
            if person:
                user = {**bot, "id": person[2], "bot": person[2] != OWNER}
                return 200, user if person[1] == "users" else {
                    "user": user, "roles": [], "deaf": False, "mute": False, "flags": 0, "joined_at": now()}
        if path == "users/@me/channels":
            return 200, {"id": DIRECT, "type": 1, "recipients": [
                {"id": OWNER, "username": "owner", "discriminator": "0", "avatar": None}]}
        if re.fullmatch(r"applications/\d+/(guilds/\d+/)?commands", path):
            return 200, []
        if re.fullmatch(r"interactions/\d+/\w+/callback", path):
            return 204, None
        if re.fullmatch(r"webhooks/\d+/\w+/messages/@original", path):
            return 200, server.post(DIRECT, bot, body)
        target = re.fullmatch(r"channels/(\d+)(?:/(.+))?", path)
        return self.channel(method, target[1], target[2], body, bot) if target else (404, {"message": "Unknown"})

    def channel(self, method, channel, rest, body, bot):
        server = self.server
        messages = server.messages.get(channel, {})
        message = re.fullmatch(r"messages/(\d+)", rest or "")
        if not rest:
            found = server.threads.get(channel) or server.channels.get(channel)
            if found:
                if method == "PATCH":
                    found.get("thread_metadata", {}).update(
                        {key: body[key] for key in ("archived", "locked") if key in body})
                return 200, found
        elif (method, rest) == ("POST", "threads"):
            return 201, server.open_thread(channel, bot, body)
        elif (method, rest) == ("POST", "messages"):
            return 200, server.post(channel, bot, body)
        elif (method, rest) == ("GET", "messages"):
            return 200, list(reversed(list(messages.values())))[:50]
        elif rest == "typing":
            return 204, None
        elif method == "DELETE" and message and messages.pop(message[1], None):
            return 204, None
        elif message and message[1] in messages:
            if method == "PATCH":
                messages[message[1]].update(
                    {key: body[key] or empty for key, empty in (("content", ""), ("embeds", []), ("components", []))
                     if key in body})
            return 200, messages[message[1]]
        return 404, {"message": "Unknown"}

    def run_gateway(self):
        key = self.headers["Sec-WebSocket-Key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        self.send_response(101)
        self.send_header("Upgrade", "websocket")
        self.send_header("Connection", "Upgrade")
        self.send_header("Sec-WebSocket-Accept", base64.b64encode(hashlib.sha1(key.encode()).digest()).decode())
        self.end_headers()
        self.close_connection = True
        self.sending = threading.Lock()
        self.send_event({"op": 10, "d": {"heartbeat_interval": 5000}})
        while True:
            header = self.rfile.read(2)
            if len(header) < 2 or header[0] & 15 == 8:
                return
            length = header[1] & 127
            if length > 125:
                form = ">H" if length == 126 else ">Q"
                length = struct.unpack(form, self.rfile.read(struct.calcsize(form)))[0]
            mask = self.rfile.read(4)
            data = bytes(byte ^ mask[index % 4] for index, byte in enumerate(self.rfile.read(length)))
            if header[0] & 15 != 1:
                continue
            event = json.loads(data)
            if event["op"] == 1:
                self.send_event({"op": 11, "d": None})
            elif event["op"] == 2:
                bot = self.bot(event["d"]["token"])
                self.server.gateways[bot["id"]] = self
                self.send_event({"op": 0, "t": "READY", "s": 1, "d": {
                    "v": 10, "user": bot, "guilds": [{"id": GUILD, "unavailable": True}], "session_id": "check",
                    "resume_gateway_url": f"ws://127.0.0.1:{self.server.server_port}/gateway", "shard": [0, 1],
                    "application": {"id": bot["id"], "flags": 0}}})

    def send_event(self, event):
        data = json.dumps(event).encode()
        size = len(data)
        header = bytes([0x81, size]) if size < 126 else struct.pack(">BBH", 0x81, 126, size) if size < 65536 \
            else struct.pack(">BBQ", 0x81, 127, size)
        with self.sending:
            self.wfile.write(header + data)
            self.wfile.flush()


def now():
    return datetime.now(timezone.utc).isoformat()


def free_ports(names):
    held = [socket.create_server(("127.0.0.1", 0)) for _ in names]
    ports = {name: server.getsockname()[1] for name, server in zip(names, held)}
    for server in held:
        server.close()
    return ports


def write(path, text, mode=0o600):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")
    path.chmod(mode)
    return path


def refuse_outside_values(work, ports, settings, config):
    for name, port in ports.items():
        if port < FIRST_EPHEMERAL_PORT:
            raise SystemExit(f"refusing to start: {name} port {port} is not a temporary port")
    paths = {name: settings.get(name, "") for name in PATH_SETTINGS}
    paths.update({"data.dir": config["data"]["dir"], "routines.dir": config["routines"]["dir"]})
    for name, value in paths.items():
        if work not in Path(os.path.realpath(value)).parents:
            raise SystemExit(f"refusing to start: {name}={value} is outside {work}")
    addresses = {name: (settings.get(name, ""), port) for name, port in ADDRESS_SETTINGS.items()}
    addresses["server"] = ("{host}:{port}".format(**config["server"]), "agentdesk")
    for name, (value, port) in addresses.items():
        address = urlsplit(value if "://" in value else "//" + value)
        if (address.hostname, address.port) != ("127.0.0.1", ports[port]):
            raise SystemExit(f"refusing to start: {name}={value} is not the temporary {port} address")


class Check:
    def __init__(self, work):
        self.work = work
        self.started = []
        self.discord = Discord()
        self.ports = free_ports(("postgres", "agentdesk", "device", "owner"))
        self.ports["discord"] = self.discord.server_port
        ports = " ".join(f'(remote ip "localhost:{port}")' for port in self.ports.values())
        atomic_writes = os.path.realpath(os.confstr(DARWIN_USER_TEMP_DIR)) + "/TemporaryItems"
        self.sandbox = ["/usr/bin/sandbox-exec", "-p", f'''(version 1)
            (allow default)
            (deny network-outbound)
            (allow network-outbound {ports} (remote unix-socket (subpath "{work}")))
            (deny file-read* file-write* (subpath "/Users"))
            (deny file-write*)
            (allow file-write* (subpath "{work}") (subpath "{atomic_writes}") (subpath "/dev"))
            (deny process-exec (literal "/bin/launchctl"))
            (deny signal)
            (allow signal (target same-sandbox))''']
        local = {name: f"127.0.0.1:{port}" for name, port in self.ports.items()}
        self.config_path = work / "root/config/agentdesk.yaml"
        self.env = {
            "PATH": f"{work}/bin:/usr/bin:/bin", "HOME": f"{work}/home", "TMPDIR": f"{work}/tmp",
            "LANG": "C.UTF-8", "SHELL": "/bin/sh", "XDG_CONFIG_HOME": f"{work}/settings",
            "HC_SOCKET": f"{work}/hc.sock", "CLAUDE_CONFIG_DIR": f"{work}/claude",
            "DATABASE_URL": f"postgres://check@{local['postgres']}/postgres",
            "AGENTDESK_ROOT_DIR": f"{work}/root", "AGENTDESK_CONFIG": str(self.config_path),
            "AGENTDESK_CLAUDE_PATH": f"{work}/bin/claude", "AGENTDESK_INSTANCE_ID": "single-node",
            "AGENTDESK_WATCH_MAIL_COMMAND": f"{work}/bin/check-mail",
            "MOBILE_CALL_BRIDGE_FILE_WATCH_SCRIPT_REF": "watch-file.js",
            "CHECK_SIGNALS": f"{work}/signals",
            "AGENTDESK_DISCORD_API_BASE_URL": f"http://{local['discord']}",
            "MOBILE_CALL_BRIDGE_DEVICE_BIND": local["device"], "MOBILE_CALL_BRIDGE_OWNER_BIND": local["owner"],
            "MOBILE_CALL_BRIDGE_PUBLIC_ORIGIN": f"http://{local['device']}",
            "MOBILE_CALL_BRIDGE_STATE_DIR": f"{work}/bridge",
            "MOBILE_CALL_BRIDGE_ADK_CONFIG": str(self.config_path),
            "MOBILE_CALL_BRIDGE_ADK_URL": f"http://{local['agentdesk']}",
            "MOBILE_CALL_BRIDGE_DEVICE_STATUS_BASE_URL": f"http://{local['agentdesk']}",
            "CHECK_AGENTDESK_URL": f"http://{local['agentdesk']}", "CHECK_DISCORD_URL": f"http://{local['discord']}",
            "CHECK_DEVICE_ORIGIN": DEVICE_ORIGIN,
            "CHECK_BRIDGE_URL": f"http://{local['device']}", "CHECK_STORE": f"{work}/store",
            "CHECK_APPROVER": f"{work}/bin/mobile-call-bridge", "CHECK_DECISION": DECISION,
            "CHECK_DIRECT_DECISION": DIRECT_DECISION,
            "CHECK_CHANNEL": CHANNELS["alpha"], "CHECK_HIDDEN_CHANNEL": CHANNELS["beta"],
            "CHECK_OWNER_SESSION": f"{work}/bridge/owner-session-cookie", "CHECK_RESTART": f"{work}/restart",
        }
        self.config = {
            "server": {"host": "127.0.0.1", "port": self.ports["agentdesk"]},
            "database": {"enabled": True, "pool_max": 6, "foreground_reserve": 1},
            "data": {"dir": f"{work}/data"},
            "mobile": {"public_origin": DEVICE_ORIGIN, "link_required": True, "cards": True},
            "github": {"repos": [], "sync_interval_minutes": 0},
            "cluster": {"instance_id": "single-node"},
            "discord": {
                "guild_id": GUILD, "owner_id": int(OWNER),
                "decisions": {"forums_by_category": {CATEGORY: FORUM}},
                "bots": {"provider": {"provider": "claude", "token": "provider"},
                         "command": {"token": "command"}, "notify": {"token": "notify"}}},
            "agy_acp": {"enabled": True},
            "agents": [
                {"id": name, "name": name.title(), "provider": "claude", "channels": {"claude": {
                    "id": channel, "name": name, "workspace": f"{work}/agent", "prompt_file": f"{work}/prompt.md"}}}
                for name, channel in CHANNELS.items()],
            "session_hosts": {"herdr_core": {
                "default_endpoint": "local", "channels": {channel: "local" for channel in CHANNELS.values()},
                "endpoints": {"local": {"execution_node": "single-node", "socket_path": f"{work}/hc.sock"}}}},
            "routines": {"enabled": True, "tick_interval_secs": 1, "startup_grace_secs": 0,
                         "dir": f"{work}/root/routines"},
        }

    def start(self, name, command, sandbox=True, **options):
        options = {"env": self.env, "cwd": self.work, **options}
        profile = self.sandbox
        if name == "agentdesk":
            profile = [*profile[:-1], profile[-1] + """
                (allow network-outbound (remote ip "*:443") (remote unix-socket (literal "/private/var/run/mDNSResponder")))"""]
        with open(self.work / f"{name}.log", "ab") as log:
            process = subprocess.Popen(
                (profile if sandbox else []) + [str(part) for part in command], stdin=subprocess.DEVNULL,
                **{"stdout": log, "stderr": subprocess.STDOUT, **options}, start_new_session=True)
        self.started.append((name, process))
        return process

    def finish(self, name, process):
        try:
            code = process.wait(FINISH_SECONDS)
        except subprocess.TimeoutExpired:
            raise SystemExit(f"{name} did not finish in {FINISH_SECONDS} seconds")
        if code:
            raise SystemExit(f"{name} failed with exit code {code}\n{self.log_tail(self.work / f'{name}.log')}")

    def wait(self, name, process, ready, timeout=READY_SECONDS):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if process.poll() is not None:
                raise SystemExit(f"{name} stopped with exit code {process.returncode}")
            try:
                if ready():
                    print(f"ready: {name}", flush=True)
                    return
            except (OSError, ValueError, LookupError):
                pass
            time.sleep(0.1)
        raise SystemExit(f"{name} was not ready in {timeout} seconds")

    def listening(self, name):
        with socket.create_connection(("127.0.0.1", self.ports[name]), 1):
            return True

    def start_server(self):
        server = self.start("agentdesk", [self.work / "bin/agentdesk", "dcserver"])
        self.wait("agentdesk", server, lambda: self.request("GET", "/health").get("fully_recovered"))
        return server

    def start_bridge(self):
        bridge = self.start("bridge", [self.work / "bin/mobile-call-bridge"])
        self.wait("bridge", bridge, lambda: self.listening("device"))
        return bridge

    def request(self, method, path, body=None, headers=None):
        request = urllib.request.Request(
            f"http://127.0.0.1:{self.ports['agentdesk']}/api{path}", method=method,
            data=None if body is None else json.dumps(body).encode(),
            headers={"Content-Type": "application/json", **(headers or {})})
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        with opener.open(request, timeout=10) as response:
            return json.load(response)

    def log_tail(self, path, only_problems=False):
        if not path.exists():
            return ""
        lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
        if only_problems:
            lines = [re.sub(r"\x1b\[[0-9;]*m", "", line) for line in lines]
            lines = list({line.split()[2]: line for line in lines if re.match(r"\S+\s+(WARN|ERROR) \S", line)}.values())
        return "\n".join(line[:400] for line in lines[-20:])

    def build(self, agentdesk, herdr_core):
        cargo = self.start("bridge-build", [
            "cargo", "build", "--locked", "--bin", "mobile-call-bridge", "--manifest-path", ROOT / "Bridge/Cargo.toml",
            "--target-dir", ROOT / "Bridge/target"], sandbox=False, env=None, cwd=ROOT)
        swift = self.start("device-build", [
            "swiftc", "-swift-version", "6", *sorted((ROOT / "App/Bridge").glob("*.swift")),
            *(ROOT / f"App/{name}.swift" for name in DEVICE_SOURCES), ROOT / "Tools/AgentDeskCheck.swift",
            "-o", self.work / "bin/device-check"],
            sandbox=False, env=None, cwd=ROOT)
        self.finish("device-build", swift)
        self.finish("bridge-build", cargo)
        for name, source in (("agentdesk", agentdesk), ("herdr-core", herdr_core),
                             ("mobile-call-bridge", ROOT / "Bridge/target/debug/mobile-call-bridge")):
            shutil.copyfile(source, self.work / "bin" / name)
            (self.work / "bin" / name).chmod(0o700)

    def prepare(self, initdb):
        work = self.work
        write(self.config_path, json.dumps(self.config))
        write(work / "prompt.md", "Answer.")
        write(work / "agent.py", AGENT)
        (work / "signals").mkdir()
        write(work / "bin/check-mail", f'#!/bin/sh\ntest -f "{work}/signals/mail"\n', 0o700)
        write(work / "bin/gh", f'''#!/bin/sh
if test -f "{work}/signals/build"; then
    echo '{{"status":"completed","conclusion":"success"}}'
else
    echo '{{"status":"in_progress"}}'
fi
''', 0o700)
        write(work / "root/routines/watch-file.js", '''agentdesk.routines.register({
    metadata: { check: { wake_on_check: true, entrypoint: "check-file", prompt: "File found" } },
});
''')
        write(work / "root/routines/check-file", '''#!/usr/bin/python3
import json, os, sys
watch = json.load(sys.stdin)
if not os.path.isfile(watch["path"]):
    sys.exit(1)
print(watch["todo"])
''', 0o700)
        write(work / "root/acp-agents/node_modules/.bin/claude-agent-acp",
              f"#!/bin/sh\nexec /usr/bin/python3 {work}/agent.py\n", 0o700)
        write(work / "bin/claude", '#!/bin/sh\n[ "$1" = --version ] && echo "2.1.400 (Claude Code)"\nexit 0\n', 0o700)
        for bot in ("command", "notify"):
            write(work / f"root/credential/{bot}_bot_token", bot)
        (work / "root/credential").chmod(0o700)
        self.finish("initdb", self.start("initdb", [
            initdb, "-D", work / "postgres", "-U", "check", "--auth=trust", "--no-locale", "-E", "UTF8", "--no-sync"],
            sandbox=False))

    def run(self, agentdesk, herdr_core, initdb):
        work = self.work
        for folder in ("home", "tmp", "bin", "agent", "data", "root/routines", "bridge"):
            (work / folder).mkdir(parents=True, mode=0o700)
        self.build(agentdesk, herdr_core)
        refuse_outside_values(work, self.ports, self.env, self.config)
        self.prepare(initdb)
        threading.Thread(target=self.discord.serve_forever, daemon=True).start()
        postgres = self.start("postgres", [
            initdb.with_name("postgres"), "-D", work / "postgres", "-h", "127.0.0.1", "-p", self.ports["postgres"],
            "-c", "unix_socket_directories=", "-c", "fsync=off"], sandbox=False, env={**self.env, "LC_ALL": "C"})
        self.wait("postgres", postgres, lambda: self.listening("postgres"))
        terminal = self.start("herdr-core", [work / "bin/herdr-core", "serve"])
        self.wait("herdr-core", terminal, (work / "hc.sock").exists)
        server = self.start_server()
        for ref, title, place in (("private-color", DIRECT_DECISION, {"recipient": {"dm_only": "owner"}}),
                                  ("color", DECISION, {})):
            self.request("POST", "/decisions", {
                "agent_id": "alpha", "target": {"channel_id": CHANNELS["alpha"]}, "ref": ref, "title": title,
                "context": "Synthetic question.", **place, "options": [
                    {"key": "a", "label": "Red", "detail": "Use red"},
                    {"key": "b", "label": "Blue", "detail": "Use blue"}]}, {"x-agentdesk-decision-owner": "ab" * 32})
        self.wait("decision", server, lambda: self.request(
            "GET", "/decision-inbox?status=open&limit=5")["decisions"][0]["selectable"])
        self.finish("owner-login", self.start("owner-login", [
            work / "bin/mobile-call-bridge", "owner-session", "login", "--timeout-secs", str(READY_SECONDS)]))
        bridge = self.start_bridge()
        device = self.start("device-check", [work / "bin/device-check"], stdout=None, stderr=None)
        restart = Path(self.env["CHECK_RESTART"])
        self.wait("device-check restart request", device, restart.exists, FINISH_SECONDS)
        self.end([("bridge", bridge), ("agentdesk", server)])
        self.start_server()
        self.start_bridge()
        restart.unlink()
        self.finish("device-check", device)

    def explain(self):
        for title, path in (("agentdesk", self.work / "root/logs/dcserver.stdout.log"),
                            ("agentdesk output", self.work / "agentdesk.log"),
                            ("bridge", self.work / "bridge.log")):
            text = self.log_tail(path, only_problems=title == "agentdesk")
            if text:
                print(f"--- {title}\n{text}", file=sys.stderr)
        if self.discord.unknown:
            print("--- unknown Discord requests\n" + "\n".join(sorted(set(self.discord.unknown))), file=sys.stderr)

    def leftovers(self):
        listing = subprocess.run(["/bin/ps", "-axwwEo", "pid=,command="], stdout=subprocess.PIPE, check=True).stdout
        found = {}
        for line in listing.decode(errors="replace").splitlines():
            pid, _, command = line.strip().partition(" ")
            if command.startswith(f"{self.work}/") or f" HOME={self.work}/home" in command:
                found[int(pid)] = command
        return found

    def end(self, processes):
        for name, process in processes:
            if process.poll() is None:
                process.send_signal(signal.SIGINT if name == "postgres" else signal.SIGTERM)
        for _, process in processes:
            try:
                process.wait(8)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait()

    def stop(self):
        self.end(self.started[::-1])
        for kind in (signal.SIGTERM, signal.SIGKILL):
            for pid in self.leftovers():
                try:
                    os.kill(pid, kind)
                except ProcessLookupError:
                    pass
            deadline = time.monotonic() + 5
            while self.leftovers() and time.monotonic() < deadline:
                time.sleep(0.1)
        self.discord.server_close()
        left = self.leftovers()
        if left:
            raise SystemExit("processes are still running:\n" + "\n".join(f"{pid} {left[pid][:200]}" for pid in left))


def main():
    parser = argparse.ArgumentParser(
        allow_abbrev=False, description="Check the mobile API against a temporary AgentDesk server.")
    parser.add_argument("--agentdesk", required=True, type=Path, help="AgentDesk executable")
    parser.add_argument("--herdr-core", type=Path, default=shutil.which("herdr-core"),
                        help="herdr-core executable (default: the one on PATH)")
    args = parser.parse_args()
    initdb = shutil.which("initdb")
    needed = {"AgentDesk executable": args.agentdesk, "herdr-core": args.herdr_core, "PostgreSQL initdb": initdb,
              "sandbox-exec": shutil.which("/usr/bin/sandbox-exec"), "cargo": shutil.which("cargo"),
              "swiftc": shutil.which("swiftc")}
    missing = [name for name, path in needed.items() if not path or not Path(path).is_file()]
    if missing:
        raise SystemExit("missing: " + ", ".join(missing))

    for kind in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(kind, signal.default_int_handler)
    work = Path(tempfile.mkdtemp(prefix="mdc-", dir="/private/tmp"))
    check = None
    try:
        check = Check(work)
        check.run(args.agentdesk, args.herdr_core, Path(initdb).resolve())
    except (Exception, SystemExit):
        if check:
            check.explain()
        raise
    finally:
        for kind in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            signal.signal(kind, signal.SIG_IGN)
        try:
            if check:
                check.stop()
        finally:
            shutil.rmtree(work)
    print("mobile API check passed")


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(130)
