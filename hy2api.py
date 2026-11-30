#!/usr/bin/env python3
# hy2api — key API for hy2tui / CyberVPN on a Hysteria2 server.
# S o c i o C y b e r n e e r i n g   I n c .  ·  GPL-3.0
#
#   hy2api.py serve      the API (systemd: hy2api.service), 127.0.0.1 only;
#                        the outside world reaches it through Hysteria's
#                        masquerade on TCP 80/443 (same certificate as the VPN)
#   hy2ctl <command>     admin CLI (talks to the running API)
#
# API compatible with hy2tui (src/api.rs):
#   POST /api/create-client    X-API-Key  {"email": "<id>", "days": 0}
#   POST /api/recreate-client  X-API-Key  {"email": "<id>"}
#   -> {"success": true, "hysteria2_url": "hysteria2://…", …}
#
# Pure standard library: runs on Python 3.9 (Debian 11) and newer.

import json
import os
import random
import re
import secrets
import shutil
import signal
import string
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, quote, urlsplit

VERSION = "1.0.0"
CONF_PATH = os.environ.get("HY2API_CONFIG", "/etc/hy2api/config.json")
LIB_DIR = os.environ.get("HY2API_LIB", "/usr/local/lib/hy2api")

DEFAULTS = {
    "listen": "127.0.0.1:8787",
    "domain": "",
    "sni": "",
    "port": 443,                  # Hysteria UDP port
    "hop_range": "20000-30000",   # UDP ports redirected to `port` (nftables)
    "hop_in_url": False,          # give clients the range (port hopping) instead of one port
    "obfs_password": "",          # salamander; empty = plain QUIC (looks like HTTP/3)
    "insecure": False,            # self-signed certificate (no Let's Encrypt)
    "pin_sha256": "",
    "api_key": "",                # for clients (hy2tui / CyberVPN): create / recreate only
    "api_keys_extra": [],         # more client keys (e.g. an old one still built into apps)
    "admin_key": "",              # for hy2ctl: everything
    "auth_path": "/hy2/auth",
    "stats_url": "http://127.0.0.1:9999",
    "stats_secret": "",
    "data_dir": "/var/lib/hy2api",
    "www_dir": "/var/lib/hy2api/www",
    "acme_dir": "/var/lib/hy2api/acme",
    "api_over_http": False,       # answer the API on plain http too (only for self-signed setups)
    "rate_per_hour": 30,          # create/recreate per IP per hour (client key)
    "renew_interval": 10,         # seconds between re-creates of one id (client key)
    "max_clients": 5000,
    "prune_days": 90,             # API clients unused this long are removed (0 = never)
    "url_name": "SocioCyberneering",
}

DEBUG = bool(os.environ.get("HY2API_DEBUG"))
EMAIL_RE = re.compile(r"^[A-Za-z0-9@._+\-]{1,64}$")
TOKEN_RE = re.compile(r"^[A-Za-z0-9_\-]{8,256}$")
PW_CHARS = string.ascii_letters + string.digits
RNG = random.SystemRandom()


def now():
    return int(time.time())


def log(*a):
    print(*a, flush=True)


def load_conf(path=CONF_PATH):
    with open(path) as f:
        raw = json.load(f)
    conf = dict(DEFAULTS)
    conf.update(raw)
    return conf


def hop_bounds(conf):
    m = re.match(r"^\s*(\d+)\s*-\s*(\d+)\s*$", str(conf.get("hop_range") or ""))
    if not m:
        return 0, 0
    lo, hi = int(m.group(1)), int(m.group(2))
    if not (1 <= lo <= hi <= 65535):
        return 0, 0
    return lo, hi


def build_url(conf, email, c, hop=False):
    """hysteria2:// link in the same shape the old 3x-ui keys had."""
    host = conf["domain"]
    hostpart = "[%s]" % host if ":" in host else host
    lo, hi = hop_bounds(conf)
    ports = "%d-%d" % (lo, hi) if (hop and lo) else str(c["port"])
    q = []
    if conf.get("obfs_password"):
        q += [("obfs", "salamander"), ("obfs-password", conf["obfs_password"])]
    q.append(("sni", conf.get("sni") or host))
    if conf.get("insecure"):
        q.append(("insecure", "1"))
    if conf.get("pin_sha256"):
        q.append(("pinSHA256", conf["pin_sha256"]))
    q.append(("alpn", "h3"))
    query = "&".join("%s=%s" % (k, quote(str(v), safe="")) for k, v in q)
    if c.get("source") == "api":
        name = "cybervpn-%s" % email          # hy2tui shows it as "SocioCyberneering (auto key)"
    else:
        name = "%s %s" % (conf.get("url_name") or "hy2", c.get("name") or email)
    return "hysteria2://%s@%s:%s?%s#%s" % (quote(c["password"], safe=""), hostpart, ports, query, quote(name, safe=""))


# ---------------------------------------------------------------- Hysteria

def hy_call(conf, method, path, body=None, timeout=3):
    """Hysteria's traffic stats API (online, traffic, kick)."""
    url = conf["stats_url"].rstrip("/") + path
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method,
                                 headers={"Authorization": conf.get("stats_secret", ""),
                                          "Content-Type": "application/json"})
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    with opener.open(req, timeout=timeout) as r:
        raw = r.read()
    return json.loads(raw) if raw.strip() else {}


def session_id(email, c):
    """Hysteria id of a key: email#generation. Hysteria's kick is lazy — it
    fires on the next traffic of that id — so a fresh key must never share
    the id of the key it replaced."""
    return "%s#%d" % (email, int(c.get("gen") or 0))


def email_of(sid):
    return sid.rsplit("#", 1)[0] if "#" in sid else sid


def hy_kick(conf, ids):
    try:
        hy_call(conf, "POST", "/kick", list(ids))
    except Exception as e:  # the server may be restarting; the old password is gone anyway
        log("kick failed: %s" % e)


# ------------------------------------------------------------------ state

class State:
    def __init__(self, conf):
        self.conf = conf
        self.lock = threading.RLock()
        self.save_lock = threading.Lock()
        self.path = os.path.join(conf["data_dir"], "clients.json")
        self.clients = {}
        self.by_pw = {}
        self.dirty = False
        self.load()

    def load(self):
        try:
            with open(self.path) as f:
                self.clients = json.load(f).get("clients", {})
        except FileNotFoundError:
            self.clients = {}
        self.by_pw = {c["password"]: e for e, c in self.clients.items()}

    def save(self):
        with self.lock:
            data = json.dumps({"version": 1, "clients": self.clients}, indent=1, sort_keys=True)
            self.dirty = False
        with self.save_lock:
            tmp = self.path + ".tmp"
            with open(tmp, "w") as f:
                f.write(data)
                f.flush()
                os.fsync(f.fileno())
            os.chmod(tmp, 0o600)
            os.replace(tmp, self.path)

    def _password(self):
        while True:
            pw = "".join(RNG.choice(PW_CHARS) for _ in range(24))
            if pw not in self.by_pw:
                return pw

    def _port(self, avoid=None):
        lo, hi = hop_bounds(self.conf)
        if not lo:
            return int(self.conf["port"])
        used = {c.get("port") for c in self.clients.values()}
        p = RNG.randint(lo, hi)
        for _ in range(64):
            if p != avoid and p not in used:
                break
            p = RNG.randint(lo, hi)
        return p

    def create(self, email, days=0, source="api", name=None):
        with self.lock:
            if email in self.clients:
                return None, "client exists"
            if len(self.clients) >= int(self.conf["max_clients"]):
                return None, "server is full"
            t = now()
            c = {
                "password": self._password(),
                "port": self._port(),
                "created": t,
                "renewed": t,
                "expires": t + days * 86400 if days > 0 else 0,
                "enabled": True,
                "source": source,
                "last_seen": 0,
                "last_ip": "",
                "gen": 1,
            }
            if name:
                c["name"] = name
            self.clients[email] = c
            self.by_pw[c["password"]] = email
            self.dirty = True
            out = dict(c)
        self.save()
        return out, None

    def recreate(self, email, source="api"):
        """New password + new port. Creates the client when it is missing."""
        with self.lock:
            c = self.clients.get(email)
            if c is None:
                pass
            else:
                old_sid = session_id(email, c)
                self.by_pw.pop(c["password"], None)
                c["password"] = self._password()
                c["port"] = self._port(avoid=c.get("port"))
                c["renewed"] = now()
                c["gen"] = int(c.get("gen") or 0) + 1
                self.by_pw[c["password"]] = email
                self.dirty = True
                out = dict(c)
        if c is None:
            return self.create(email, 0, source)
        self.save()
        hy_kick(self.conf, [old_sid])  # drop the old session: the old password is dead now
        return out, None

    def delete(self, email):
        with self.lock:
            c = self.clients.pop(email, None)
            if c is None:
                return False
            self.by_pw.pop(c["password"], None)
            self.dirty = True
        self.save()
        hy_kick(self.conf, [session_id(email, c)])
        return True

    def update(self, email, enabled=None, days=None):
        with self.lock:
            c = self.clients.get(email)
            if c is None:
                return None
            if enabled is not None:
                c["enabled"] = bool(enabled)
            if days is not None:
                c["expires"] = now() + days * 86400 if days > 0 else 0
            self.dirty = True
            out = dict(c)
        self.save()
        if enabled is False:
            hy_kick(self.conf, [session_id(email, out)])
        return out

    def get(self, email):
        with self.lock:
            c = self.clients.get(email)
            return dict(c) if c else None

    def auth(self, pw, addr):
        with self.lock:
            email = self.by_pw.get(pw)
            if email is None:
                return None
            c = self.clients[email]
            if not c.get("enabled", True):
                return None
            if c.get("expires") and now() > c["expires"]:
                return None
            c["last_seen"] = now()
            c["last_ip"] = addr.rsplit(":", 1)[0].strip("[]")
            self.dirty = True
            return session_id(email, c)

    def prune(self):
        days = int(self.conf.get("prune_days") or 0)
        if days <= 0:
            return 0
        limit = now() - days * 86400
        gone = []
        with self.lock:
            for e, c in list(self.clients.items()):
                last = max(c.get("last_seen") or 0, c.get("renewed") or 0, c.get("created") or 0)
                if c.get("source") == "api" and last < limit:
                    self.by_pw.pop(c["password"], None)
                    del self.clients[e]
                    gone.append(e)
            if gone:
                self.dirty = True
        if gone:
            self.save()
            log("pruned %d unused client(s)" % len(gone))
        return len(gone)


class Rate:
    def __init__(self):
        self.lock = threading.Lock()
        self.hits = {}

    def allow(self, key, limit, window=3600.0):
        t = time.monotonic()
        with self.lock:
            q = [x for x in self.hits.get(key, ()) if t - x < window]
            ok = len(q) < limit
            if ok:
                q.append(t)
            self.hits[key] = q
            return ok

    def gc(self, window=3600.0):
        t = time.monotonic()
        with self.lock:
            for k in list(self.hits):
                if not any(t - x < window for x in self.hits[k]):
                    del self.hits[k]


class App:
    def __init__(self, conf):
        self.conf = conf
        self.state = State(conf)
        self.rate = Rate()
        self.renewed = {}
        self.renew_lock = threading.Lock()

    def role(self, key):
        if not key:
            return None
        if self.conf.get("admin_key") and secrets.compare_digest(key, self.conf["admin_key"]):
            return "admin"
        for k in [self.conf.get("api_key")] + list(self.conf.get("api_keys_extra") or []):
            if k and secrets.compare_digest(key, k):
                return "client"
        return None

    def renew_allowed(self, email):
        gap = float(self.conf.get("renew_interval") or 0)
        t = time.monotonic()
        with self.renew_lock:
            last = self.renewed.get(email)
            if last is not None and t - last < gap:
                return False
            self.renewed[email] = t
            if len(self.renewed) > 10000:
                self.renewed = {e: x for e, x in self.renewed.items() if t - x < gap}
            return True

    def client_json(self, email, c, msg):
        out = {
            "success": True,
            "msg": msg,
            "email": email,
            "password": c["password"],
            "port": c["port"],
            "hysteria2_url": build_url(self.conf, email, c, hop=bool(self.conf.get("hop_in_url"))),
            "expires": c.get("expires", 0),
            "enabled": c.get("enabled", True),
        }
        if hop_bounds(self.conf)[0]:
            out["hysteria2_url_hop"] = build_url(self.conf, email, c, hop=True)
            out["hysteria2_url_single"] = build_url(self.conf, email, c, hop=False)
        return out

    def housekeeping(self):
        last_prune = 0.0
        while True:
            time.sleep(20)
            try:
                if self.state.dirty:
                    self.state.save()
                self.rate.gc()
                if time.monotonic() - last_prune > 6 * 3600:
                    last_prune = time.monotonic()
                    self.state.prune()
            except Exception as e:
                log("housekeeping: %s" % e)


# ------------------------------------------------------------------- HTTP

CTYPES = {".html": "text/html; charset=utf-8", ".css": "text/css", ".js": "application/javascript",
          ".png": "image/png", ".jpg": "image/jpeg", ".svg": "image/svg+xml", ".ico": "image/x-icon",
          ".txt": "text/plain; charset=utf-8", ".json": "application/json", ".webp": "image/webp"}

PAGE_404 = (b"<html>\r\n<head><title>404 Not Found</title></head>\r\n<body>\r\n<center><h1>404 Not Found</h1>"
            b"</center>\r\n<hr><center>nginx</center>\r\n</body>\r\n</html>\r\n")
PAGE_405 = (b"<html>\r\n<head><title>405 Not Allowed</title></head>\r\n<body>\r\n<center><h1>405 Not Allowed</h1>"
            b"</center>\r\n<hr><center>nginx</center>\r\n</body>\r\n</html>\r\n")


class Handler(BaseHTTPRequestHandler):
    server_version = "nginx"
    sys_version = ""
    protocol_version = "HTTP/1.1"
    timeout = 30

    def log_message(self, fmt, *args):
        if DEBUG:
            log("%s %s" % (self.client_ip(), fmt % args))

    @property
    def app(self):
        return self.server.app

    # -- helpers
    def proxied(self):
        return self.headers.get("X-Forwarded-For") is not None

    def client_ip(self):
        ip = self.client_address[0]
        xff = self.headers.get("X-Forwarded-For")
        if xff and ip in ("127.0.0.1", "::1", "::ffff:127.0.0.1"):
            ip = xff.split(",")[-1].strip()
        return ip

    def send_bytes(self, code, body, ctype, headers=None):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def send_json(self, code, obj):
        self.send_bytes(code, json.dumps(obj, ensure_ascii=False).encode(), "application/json; charset=utf-8",
                        {"Cache-Control": "no-store"})

    def read_raw(self):
        """The whole request body, read before any answer: an unread body would
        be taken as the start of the next request on this keep-alive connection."""
        if "chunked" in self.headers.get("Transfer-Encoding", "").lower():
            raw = b""
            while True:
                size = int(self.rfile.readline(64).split(b";")[0].strip() or b"0", 16)
                if size == 0:
                    while self.rfile.readline(1024).strip():  # trailers
                        pass
                    break
                raw += self.rfile.read(size)
                self.rfile.readline(8)
                if len(raw) > 65536:
                    raise ValueError("body too large")
        else:
            n = int(self.headers.get("Content-Length") or 0)
            if n < 0 or n > 65536:
                raise ValueError("body too large")
            raw = self.rfile.read(n) if n else b""
        return raw

    def read_body(self):
        raw = self.raw
        if not raw.strip():
            return {}
        ctype = self.headers.get("Content-Type", "")
        if "application/x-www-form-urlencoded" in ctype:
            return {k: v[-1] for k, v in parse_qs(raw.decode("utf-8", "replace")).items()}
        v = json.loads(raw.decode("utf-8", "replace"))
        return v if isinstance(v, dict) else {}

    # -- methods
    def do_GET(self):
        self.route()

    def do_HEAD(self):
        self.route()

    def do_POST(self):
        self.route()

    def do_PUT(self):
        self.close_connection = True
        self.send_bytes(405, PAGE_405, "text/html", {"Connection": "close"})

    do_DELETE = do_PATCH = do_OPTIONS = do_PUT

    def route(self):
        try:
            try:
                self.raw = self.read_raw()
            except (ValueError, OSError):
                self.close_connection = True
                return self.send_bytes(413, b"", "text/html", {"Connection": "close"})
            path = urlsplit(self.path).path
            if self.command == "POST" and path == self.app.conf["auth_path"] and not self.proxied():
                return self.hy_auth()
            if path.startswith("/api/"):
                return self.api(path)
            if path.startswith("/.well-known/acme-challenge/"):
                return self.acme(path)
            return self.site(path)
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception as e:
            log("error %s %s: %r" % (self.command, self.path[:80], e))
            try:
                self.send_json(500, {"success": False, "msg": "internal error"})
            except Exception:
                pass

    # -- Hysteria's auth callback (127.0.0.1 only, secret path)
    def hy_auth(self):
        try:
            body = self.read_body()
        except Exception:
            body = {}
        sid = self.app.state.auth(str(body.get("auth", "")), str(body.get("addr", "")))
        self.send_json(200, {"ok": bool(sid), "id": sid or ""})

    # -- Let's Encrypt (webroot)
    def acme(self, path):
        tok = path.rsplit("/", 1)[-1]
        f = os.path.join(self.app.conf["acme_dir"], ".well-known", "acme-challenge", tok)
        if self.command in ("GET", "HEAD") and TOKEN_RE.match(tok) and os.path.isfile(f):
            with open(f, "rb") as fh:
                return self.send_bytes(200, fh.read(), "text/plain")
        return self.send_bytes(404, PAGE_404, "text/html")

    # -- the decoy web site
    def site(self, path):
        if self.headers.get("X-Forwarded-Proto") == "http":
            host = (self.headers.get("X-Forwarded-Host") or self.headers.get("Host") or self.app.conf["domain"])
            host = host.split(":")[0] if not host.startswith("[") else host
            return self.send_bytes(301, b"", "text/html", {"Location": "https://%s%s" % (host, self.path)})
        if self.command not in ("GET", "HEAD"):
            return self.send_bytes(405, PAGE_405, "text/html")
        root = os.path.realpath(self.app.conf["www_dir"])
        rel = path.lstrip("/") or "index.html"
        if rel.endswith("/"):
            rel += "index.html"
        f = os.path.realpath(os.path.join(root, rel))
        if f.startswith(root + os.sep) and os.path.isfile(f):
            with open(f, "rb") as fh:
                body = fh.read()
            ctype = CTYPES.get(os.path.splitext(f)[1].lower(), "application/octet-stream")
            return self.send_bytes(200, body, ctype, {"Cache-Control": "public, max-age=3600"})
        return self.send_bytes(404, PAGE_404, "text/html")

    # -- the key API
    def api(self, path):
        app, conf = self.app, self.app.conf
        if self.headers.get("X-Forwarded-Proto") == "http" and not conf.get("api_over_http"):
            return self.send_json(403, {"success": False, "msg": "use https"})
        key = self.headers.get("X-API-Key") or ""
        if not key and self.headers.get("Authorization", "").startswith("Bearer "):
            key = self.headers["Authorization"][7:].strip()
        role = app.role(key)
        if role is None:
            return self.send_json(403, {"success": False, "msg": "unauthorized"})
        name = path[len("/api/"):].strip("/")
        body = {}
        if self.command == "POST":
            try:
                body = self.read_body()
            except Exception:
                return self.send_json(400, {"success": False, "msg": "bad request body"})
        email = str(body.get("email") or body.get("id") or "").strip()
        ip = self.client_ip()

        def need_email():
            if not EMAIL_RE.match(email):
                self.send_json(400, {"success": False, "msg": "bad email/id (A-Z a-z 0-9 @ . _ + -, up to 64)"})
                return False
            return True

        if name == "health":
            return self.send_json(200, {"success": True, "version": VERSION})

        if name == "create-client" and self.command == "POST":
            if not need_email():
                return
            try:
                days = max(0, min(36500, int(body.get("days") or 0)))
            except (TypeError, ValueError):
                days = 0
            if role == "client" and not app.rate.allow(ip, int(conf["rate_per_hour"])):
                return self.send_json(429, {"success": False, "msg": "too many requests, try later"})
            source = "api" if role == "client" else str(body.get("source") or "cli")
            c, err = app.state.create(email, days, source, name=(body.get("name") if role == "admin" else None))
            if err:
                return self.send_json(409, {"success": False, "msg": err, "error": err})
            log("created %s (%s) from %s" % (email, source, ip))
            return self.send_json(200, app.client_json(email, c, "client created"))

        if name == "recreate-client" and self.command == "POST":
            if not need_email():
                return
            if role == "client":
                if not app.renew_allowed(email):
                    return self.send_json(429, {"success": False, "msg": "too soon, try again in a few seconds"})
                if not app.rate.allow(ip, int(conf["rate_per_hour"])):
                    return self.send_json(429, {"success": False, "msg": "too many requests, try later"})
            c, err = app.state.recreate(email, "api" if role == "client" else "cli")
            if err:
                return self.send_json(409, {"success": False, "msg": err, "error": err})
            log("re-created %s from %s (port %s)" % (email, ip, c["port"]))
            return self.send_json(200, app.client_json(email, c, "client re-created"))

        if role != "admin":
            return self.send_json(403, {"success": False, "msg": "admin key required"})

        # ---- admin only
        if name == "clients":
            online, traffic = {}, {}
            try:
                for sid, n in hy_call(conf, "GET", "/online").items():
                    online[email_of(sid)] = online.get(email_of(sid), 0) + int(n or 0)
            except Exception:
                pass
            try:
                for sid, t in hy_call(conf, "GET", "/traffic").items():
                    a = traffic.setdefault(email_of(sid), {"tx": 0, "rx": 0})
                    a["tx"] += int(t.get("tx") or 0)
                    a["rx"] += int(t.get("rx") or 0)
            except Exception:
                pass
            with app.state.lock:
                items = [(e, dict(c)) for e, c in app.state.clients.items()]
            out = []
            for e, c in sorted(items, key=lambda x: -(x[1].get("last_seen") or 0)):
                t = traffic.get(e) or {}
                c.pop("password", None)
                c.update(email=e, online=int(online.get(e) or 0), tx=int(t.get("tx") or 0), rx=int(t.get("rx") or 0))
                out.append(c)
            return self.send_json(200, {"success": True, "clients": out, "total": len(out)})
        if name == "get-client" and self.command == "POST":
            if not need_email():
                return
            c = app.state.get(email)
            if c is None:
                return self.send_json(404, {"success": False, "msg": "no such client"})
            return self.send_json(200, app.client_json(email, c, "ok"))
        if name == "delete-client" and self.command == "POST":
            if not need_email():
                return
            ok = app.state.delete(email)
            if ok:
                log("deleted %s" % email)
            return self.send_json(200 if ok else 404, {"success": ok, "msg": "deleted" if ok else "no such client"})
        if name == "set-client" and self.command == "POST":
            if not need_email():
                return
            days = body.get("days")
            c = app.state.update(email, enabled=body.get("enabled"), days=int(days) if days is not None else None)
            if c is None:
                return self.send_json(404, {"success": False, "msg": "no such client"})
            return self.send_json(200, app.client_json(email, c, "updated"))
        if name == "status":
            try:
                online = {email_of(sid) for sid in hy_call(conf, "GET", "/online")}
                hy_ok = True
            except Exception:
                online, hy_ok = set(), False
            with app.state.lock:
                n = len(app.state.clients)
            return self.send_json(200, {"success": True, "version": VERSION, "clients": n,
                                        "online": len(online), "hysteria": hy_ok, "domain": conf["domain"],
                                        "hop_range": conf.get("hop_range"), "hop_in_url": conf.get("hop_in_url"),
                                        "obfs": bool(conf.get("obfs_password")), "insecure": conf.get("insecure")})
        if name == "prune" and self.command == "POST":
            return self.send_json(200, {"success": True, "removed": app.state.prune()})
        return self.send_json(404, {"success": False, "msg": "unknown API call"})


class Server(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True
    request_queue_size = 128


def serve():
    conf = load_conf()
    os.makedirs(conf["data_dir"], exist_ok=True)
    app = App(conf)
    host, port = conf["listen"].rsplit(":", 1)
    srv = Server((host.strip("[]"), int(port)), Handler)
    srv.app = app

    def on_hup(*_):
        try:
            new = load_conf()
            conf.clear()
            conf.update(new)
            log("config reloaded")
        except Exception as e:
            log("reload failed: %s" % e)

    def on_term(*_):
        threading.Thread(target=srv.shutdown, daemon=True).start()

    signal.signal(signal.SIGHUP, on_hup)
    signal.signal(signal.SIGTERM, on_term)
    signal.signal(signal.SIGINT, on_term)
    threading.Thread(target=app.housekeeping, daemon=True).start()
    log("hy2api %s on %s — %d client(s), domain %s" % (VERSION, conf["listen"], len(app.state.clients), conf["domain"]))
    try:
        srv.serve_forever(poll_interval=0.5)
    finally:
        app.state.save()
        log("stopped")


# -------------------------------------------------------------------- CLI

TTY = sys.stdout.isatty()


def col(code, s):
    return "\033[%sm%s\033[0m" % (code, s) if TTY else s


SKY = lambda s: col("38;5;117", s)
OK = lambda s: col("38;5;114", s)
BAD = lambda s: col("38;5;203", s)
DIM = lambda s: col("2", s)
B = lambda s: col("1", s)
BRAND = "S o c i o C y b e r n e e r i n g   I n c ."


def admin(method, path, body=None):
    conf = load_conf()
    url = "http://%s%s" % (conf["listen"], path)
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method,
                                 headers={"X-API-Key": conf["admin_key"], "Content-Type": "application/json"})
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    try:
        with opener.open(req, timeout=10) as r:
            return json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        try:
            return json.loads(e.read() or b"{}")
        except Exception:
            return {"success": False, "msg": "HTTP %s" % e.code}
    except OSError as e:
        die("API не отвечает (%s). Проверь: systemctl status hy2api" % e)


def die(msg, code=1):
    print(BAD("✗ ") + msg, file=sys.stderr)
    sys.exit(code)


def write_conf(raw):
    """Root only: write /etc/hy2api/config.json keeping owner and mode."""
    st = os.stat(CONF_PATH)
    tmp = CONF_PATH + ".tmp"
    with open(tmp, "w") as f:
        json.dump(raw, f, indent=2)
        f.write("\n")
    os.chmod(tmp, st.st_mode & 0o777)
    try:
        os.chown(tmp, st.st_uid, st.st_gid)
    except PermissionError:
        pass
    os.replace(tmp, CONF_PATH)
    subprocess.run(["systemctl", "reload", "hy2api"], check=False)


def human(n):
    n = float(n or 0)
    for u in ("B", "KB", "MB", "GB", "TB"):
        if n < 1024 or u == "TB":
            return ("%.0f %s" if u == "B" else "%.1f %s") % (n, u)
        n /= 1024


def ago(t):
    if not t:
        return "никогда"
    d = now() - int(t)
    if d < 90:
        return "сейчас"
    if d < 5400:
        return "%d мин назад" % (d // 60)
    if d < 172800:
        return "%d ч назад" % (d // 3600)
    return "%d дн назад" % (d // 86400)


def show_key(r, title):
    if not r.get("success"):
        die(r.get("msg") or "ошибка")
    print()
    print(SKY("  ━━ %s ━━" % title))
    print("  " + B(r["hysteria2_url"]))
    if r.get("hysteria2_url_hop") and r["hysteria2_url_hop"] != r["hysteria2_url"]:
        print(DIM("  с прыжками портов (официальный клиент / hy2tui):"))
        print("  " + r["hysteria2_url_hop"])
    if r.get("expires"):
        print(DIM("  действует до %s" % time.strftime("%Y-%m-%d %H:%M", time.localtime(r["expires"]))))
    print()
    if TTY and shutil.which("qrencode"):
        subprocess.run(["qrencode", "-t", "ANSIUTF8", "-m", "2", r["hysteria2_url"]], check=False)


def hy2tui_snippet(conf):
    url = "https://" + (conf.get("api_domain") or conf["domain"])
    if conf.get("api_over_http"):
        url = "http://" + (conf.get("api_domain") or conf["domain"])
    print(SKY("  hy2tui: ~/.config/hy2tui/config.toml, раздел [settings]"))
    print('    api_url = "%s"' % url)
    print('    api_key = "%s"' % conf["api_key"])
    print()
    print(DIM("  одной командой на компьютере с hy2tui:"))
    print("    sed -i -e 's|^api_url = .*|api_url = \"%s\"|' -e 's|^api_key = .*|api_key = \"%s\"|' "
          "~/.config/hy2tui/config.toml && hy2tui key" % (url, conf["api_key"]))
    print()


HELP = """
  %s
  %s — Hysteria2 + API ключей для hy2tui

  Ключи
    hy2ctl list                 все ключи: онлайн, трафик, когда заходили
    hy2ctl add  ИМЯ [ДНЕЙ]      новый ключ (телефон, друг…), QR-код
    hy2ctl show ИМЯ             показать ключ и QR-код
    hy2ctl renew ИМЯ            пересоздать (новый пароль и порт)
    hy2ctl del  ИМЯ             удалить
    hy2ctl off|on ИМЯ           выключить / включить

  hy2tui / CyberVPN
    hy2ctl hy2tui               что вписать в hy2tui (api_url, api_key)
    hy2ctl apikey [new]         показать / сменить API-ключ
    hy2ctl hop on|off           прыжки портов в ключах (против «душения» порта)

  Сервер
    hy2ctl status               службы, сертификат, клиенты
    hy2ctl test                 самопроверка: туннель TCP + UDP (как Discord)
    hy2ctl logs [api]           журнал Hysteria (или API)
    hy2ctl restart              перезапуск
    hy2ctl cert                 заново получить сертификат Let's Encrypt
    hy2ctl ssh-port ПОРТ        сменить порт SSH
    hy2ctl fail2ban on|off      защита SSH от перебора
    hy2ctl update               обновить ядро Hysteria и hy2server
    hy2ctl uninstall            удалить
"""


def cli(argv):
    if os.geteuid() != 0 and argv and argv[0] not in ("help", "-h", "--help", "version"):
        die("нужен root: sudo hy2ctl %s" % " ".join(argv))
    cmd = argv[0] if argv else "help"
    a = argv[1:]

    def arg(i, what):
        if len(a) <= i:
            die("укажи %s" % what)
        return a[i]

    if cmd in ("help", "-h", "--help"):
        print(HELP % (SKY(BRAND), B("hy2ctl " + VERSION)))
    elif cmd == "version":
        print("hy2server %s" % VERSION)
    elif cmd in ("list", "ls"):
        r = admin("GET", "/api/clients")
        if not r.get("success"):
            die(r.get("msg", "ошибка"))
        cl = r["clients"]
        print()
        print(B("  %-38s %6s  %-3s %10s %10s  %-14s %s" % ("ИМЯ / ID", "ПОРТ", "", "↓ ВНИЗ", "↑ ВВЕРХ", "ЗАХОДИЛ", "")))
        for c in cl:
            dot = OK("●") if c["online"] else DIM("○")
            flags = []
            if not c.get("enabled", True):
                flags.append(BAD("выкл"))
            if c.get("expires"):
                flags.append(DIM("до " + time.strftime("%Y-%m-%d", time.localtime(c["expires"]))))
            flags.append(DIM(c.get("source", "")))
            print("  %-38s %6s  %s  %10s %10s  %-14s %s" % (
                c["email"][:38], c.get("port", ""), dot, human(c["rx"]), human(c["tx"]), ago(c.get("last_seen")),
                " ".join(flags)))
        print(DIM("\n  всего: %d, онлайн: %d   (трафик — с последнего запуска Hysteria)\n"
                  % (len(cl), sum(1 for c in cl if c["online"]))))
    elif cmd == "add":
        name = arg(0, "имя ключа, например: hy2ctl add phone")
        days = int(a[1]) if len(a) > 1 else 0
        r = admin("POST", "/api/create-client", {"email": name, "days": days, "name": name, "source": "cli"})
        show_key(r, "новый ключ: %s" % name)
    elif cmd in ("show", "link", "qr", "get"):
        name = arg(0, "имя ключа")
        show_key(admin("POST", "/api/get-client", {"email": name}), "ключ: %s" % name)
    elif cmd in ("renew", "recreate"):
        name = arg(0, "имя ключа")
        show_key(admin("POST", "/api/recreate-client", {"email": name}), "пересоздан: %s" % name)
    elif cmd in ("del", "rm", "delete"):
        name = arg(0, "имя ключа")
        r = admin("POST", "/api/delete-client", {"email": name})
        print((OK("✓ удалён: ") if r.get("success") else BAD("✗ ")) + (name if r.get("success") else r.get("msg", "")))
    elif cmd in ("on", "off"):
        name = arg(0, "имя ключа")
        r = admin("POST", "/api/set-client", {"email": name, "enabled": cmd == "on"})
        print((OK("✓ ") + name + (" включён" if cmd == "on" else " выключен")) if r.get("success") else BAD("✗ " + r.get("msg", "")))
    elif cmd == "hy2tui":
        print()
        hy2tui_snippet(load_conf())
    elif cmd == "apikey":
        with open(CONF_PATH) as f:
            raw = json.load(f)
        if a and a[0] == "new":
            raw["api_key"] = secrets.token_urlsafe(24)
            write_conf(raw)
            print(OK("\n  ✓ новый API-ключ. Старый больше не работает.\n"))
        print("  API-ключ: " + B(raw["api_key"]) + "\n")
        hy2tui_snippet(load_conf())
    elif cmd == "hop":
        with open(CONF_PATH) as f:
            raw = json.load(f)
        if not a or a[0] not in ("on", "off"):
            print("  прыжки портов в ключах: %s (диапазон %s)" % ("вкл" if raw.get("hop_in_url") else "выкл",
                                                               raw.get("hop_range") or "нет"))
            return
        raw["hop_in_url"] = a[0] == "on"
        write_conf(raw)
        print(OK("  ✓ ") + ("новые ключи — с прыжками портов %s" % raw.get("hop_range") if raw["hop_in_url"]
                           else "новые ключи — с одним портом") + DIM("  (уже выданные не меняются: hy2ctl renew ИМЯ / R в hy2tui)"))
    elif cmd == "status":
        conf = load_conf()
        print()
        print("  " + SKY(BRAND))
        for u in ("hy2-server", "hy2api", "hy2-porthop"):
            st = subprocess.run(["systemctl", "is-active", u], capture_output=True, text=True).stdout.strip()
            print("  %s %-12s %s" % (OK("●") if st == "active" else BAD("●"), u, st))
        r = admin("GET", "/api/status")
        print("  домен:     %s   (SNI = домен)" % B(conf["domain"]))
        print("  UDP-порт:  %s%s" % (conf["port"], ("   прыжки: %s" % conf["hop_range"]) if conf.get("hop_range") else ""))
        print("  маскировка: %s" % ("salamander (трафик без признаков QUIC)" if conf.get("obfs_password") else "HTTP/3 (как обычный сайт)"))
        cert = "/etc/hy2api/tls/fullchain.pem"
        if os.path.exists(cert):
            out = subprocess.run(["openssl", "x509", "-in", cert, "-noout", "-enddate", "-issuer"],
                                 capture_output=True, text=True).stdout
            end = re.search(r"notAfter=(.*)", out)
            iss = re.search(r"issuer=.*?O ?= ?([^,\n]+)", out) or re.search(r"issuer=(.*)", out)
            print("  сертификат: %s, до %s" % ("самоподписанный" if conf.get("insecure") else (iss.group(1).strip() if iss else "?"),
                                              end.group(1).strip() if end else "?"))
        if r.get("success"):
            print("  клиентов:  %d, онлайн: %d" % (r["clients"], r["online"]))
        print()
    elif cmd == "logs":
        unit = "hy2api" if a and a[0] == "api" else "hy2-server"
        os.execvp("journalctl", ["journalctl", "-u", unit, "-n", "100", "-f", "--no-hostname"])
    elif cmd == "restart":
        subprocess.run(["systemctl", "restart", "hy2api", "hy2-server"], check=False)
        print(OK("  ✓ перезапущено"))
    elif cmd in ("test", "update", "uninstall", "cert", "ssh-port", "fail2ban", "selftest"):
        os.execvp("bash", ["bash", os.path.join(LIB_DIR, "install.sh"), cmd] + a)
    else:
        print(HELP % (SKY(BRAND), B("hy2ctl " + VERSION)))
        die("неизвестная команда: %s" % cmd)


def main():
    argv = sys.argv[1:]
    if argv and argv[0] == "serve":
        return serve()
    if argv and argv[0] == "cli":
        argv = argv[1:]
    return cli(argv)


if __name__ == "__main__":
    main()
