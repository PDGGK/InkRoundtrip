#!/usr/bin/env python3
"""InkRoundtrip server (Python standard library only).

    python3 server.py                 # this computer only: http://127.0.0.1:8765, data in ./data
    python3 server.py --lan           # also reachable from an iPad on the same network
    python3 server.py --port 8765 --data ./data

Pairing: on first start the server writes a random pairing code to <data>/.token and
prints it. Every request except the board page itself must send it in the
X-Board-Token header (dashes and case are ignored); otherwise 401. Ten wrong codes
from one address within a minute give 429 until that minute is over (a request with no
code at all is not counted). A browser request whose Origin does not match the Host it
was sent to is refused (403). The code travels in plain HTTP: it stops other devices and
web pages from using the server, not someone capturing traffic on the network.

Routes
  GET  /                    board.html
  GET  /api/pages           ["p001", "p002", ...]  (newest last)
  POST /api/pages           create next page -> {"id": "p003"}
  GET  /api/ink/<id>        strokes JSON (404 if the page has never been saved)
  POST /api/ink/<id>        {"strokes": [...], "png": "data:image/png;base64,...",
                             "pk": "<base64>" (optional, iPad app's PKDrawing data),
                             "clientID", "clientRevision", "requestID" (optional, iPad app)}
                            -> data/<id>.json + data/<id>.png. The PNG must be a complete,
                            valid 1400x2000 PNG, else 400 and nothing is written.
                            Every accepted write bumps the page's "rev" (returned in the ACK).
                            A page that has "pk" (written by the iPad app) cannot be
                            overwritten by a save without "pk" (the web board): 409.
                            iPad app writes carry a stable clientID, a per-page clientRevision
                            that only grows, and one requestID per request body:
                              - same clientID + same requestID again -> the original ACK,
                                nothing written (a retry of a request that already landed);
                              - same clientID + clientRevision <= the stored one -> 409
                                {"stale": true, "clientRevision": <stored>} (an old request that
                                arrived late must never replace newer ink);
                            saves without these fields (the web board) work exactly as before.
  GET  /ink/<id>.png        the student's PNG (white background), for viewing
  GET  /overlay/<id>.png    data/<id>-overlay.png if present, else 404 (no-store).
                            Header X-Ink-Rev = the page "rev" the annotations were made
                            for ("inkRev" in data/<id>-overlay.json, written by annotate.py).

Only clients from 127.0.0.0/8, 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 (and
link-local, IPv6 loopback, and 100.64.0.0/10 as used by Tailscale) are served; everyone
else gets 403. This is on top of the
pairing code, not instead of it.
"""

import argparse
import base64
import binascii
import hmac
import ipaddress
import json
import os
import re
import secrets
import socket
import struct
import sys
import tempfile
import threading
import time
import zlib
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
BOARD_HTML = os.path.join(HERE, "board.html")

# Fixed logical page size. PNG pixel coordinates == canvas logical coordinates.
PAGE_W, PAGE_H = 1400, 2000

DEFAULT_ALLOWED = ["127.0.0.0/8", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16",
                   "100.64.0.0/10", "::1/128", "fe80::/10"]
ALLOWED_NETS = [ipaddress.ip_network(n) for n in DEFAULT_ALLOWED]

PAGE_ID_RE = re.compile(r"^p(\d{3,6})$")
MAX_BODY = 40 * 1024 * 1024  # 40 MB is far above a real page
MAX_DRAIN = 2 * 1024 * 1024  # body read and dropped before a 401, so the client sees the reply
BODY_TIMEOUT = 30.0          # seconds a client may take to send a request body
PNG_SIG = b"\x89PNG\r\n\x1a\n"
DATA_URL_PREFIX = "data:image/png;base64,"

DATA_DIR = os.path.join(HERE, "data")
LOCK = threading.Lock()

# ---- pairing code -------------------------------------------------------------
TOKEN_ALPHABET = "ABCDEFGHJKMNPQRSTVWXYZ23456789"  # no 0/O, 1/I/L, U
TOKEN_LEN = 8                                       # ~39 bits; with the rate limit below
TOKEN = None                                        # set in main()
FAIL_LIMIT, FAIL_WINDOW = 10, 60.0                  # wrong codes per address per minute
FAILS = {}                                          # ip -> (count, window start)
FAILS_LOCK = threading.Lock()
PUBLIC_PATHS = ("/", "/board.html", "/index.html", "/favicon.ico",
                "/apple-touch-icon.png", "/apple-touch-icon-precomposed.png")  # Safari asks; 404 is fine


def normalize_token(t):
    return "".join(ch for ch in (t or "").upper() if ch.isascii() and ch.isalnum())


def load_or_create_token(data_dir, rotate=False):
    """The pairing code kept in <data>/.token (created with mode 0600 on first use)."""
    path = os.path.join(data_dir, ".token")
    if not rotate:
        try:
            with open(path, encoding="ascii") as f:
                t = normalize_token(f.read())
            if len(t) >= TOKEN_LEN:
                return t
        except (OSError, UnicodeDecodeError):
            pass
    t = "".join(secrets.choice(TOKEN_ALPHABET) for _ in range(TOKEN_LEN))
    part = path + ".part"
    try:
        os.unlink(part)
    except FileNotFoundError:
        pass
    fd = os.open(part, os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0), 0o600)
    with os.fdopen(fd, "w", encoding="ascii") as f:
        f.write(t + "\n")
    replace_file(part, path)
    return t


def tighten_permissions(data_dir):
    """Pages and the pairing code are private: data dir 0700, .token 0600."""
    for p, mode in ((data_dir, 0o700), (os.path.join(data_dir, ".token"), 0o600)):
        try:
            if not os.path.islink(p):
                os.chmod(p, mode)
        except OSError:
            pass


def pretty_token(t):
    return t[:4] + "-" + t[4:] if len(t) == 8 else t


def token_ok(sent):
    return TOKEN is not None and hmac.compare_digest(normalize_token(sent).encode(), TOKEN.encode())


def too_many_failures(ip, record=False):
    now = time.monotonic()
    with FAILS_LOCK:
        if len(FAILS) > 1024:  # drop finished windows so the table cannot grow without bound
            for k in [k for k, (_, s) in FAILS.items() if now - s > FAIL_WINDOW]:
                del FAILS[k]
        count, start = FAILS.get(ip, (0, now))
        if now - start > FAIL_WINDOW:
            count, start = 0, now
        if record:
            count += 1
        if count:
            FAILS[ip] = (count, start)
        else:
            FAILS.pop(ip, None)
        return count >= FAIL_LIMIT


def origin_matches_host(origin, host):
    """False only for a browser request sent from another site (Origin present and different)."""
    if not origin:
        return True
    if origin == "null" or "://" not in origin:
        return False
    return origin.split("://", 1)[1].rstrip("/").lower() == (host or "").lower()


def ip_allowed(ip_str, nets=None):
    """True if ip_str is inside one of the allowed private/loopback networks."""
    nets = ALLOWED_NETS if nets is None else nets
    try:
        ip = ipaddress.ip_address(ip_str.split("%", 1)[0])
    except ValueError:
        return False
    if ip.version == 6 and ip.ipv4_mapped is not None:
        ip = ip.ipv4_mapped
    return any(ip.version == n.version and ip in n for n in nets)


def valid_page_id(pid):
    return bool(PAGE_ID_RE.match(pid or ""))


def list_pages():
    nums = set()
    for name in os.listdir(DATA_DIR):
        m = re.match(r"^p(\d{3,6})\.json$", name)
        if m:
            nums.add(int(m.group(1)))
    return ["p%03d" % n for n in sorted(nums)]


def replace_file(src, dst):
    """os.replace, retried briefly on Windows, where it fails while another process
    (annotate.py or the agent reading a page) has dst open."""
    for attempt in range(40):
        try:
            os.replace(src, dst)
            return
        except PermissionError:
            if os.name != "nt" or attempt == 39:
                raise
            time.sleep(0.05)


def atomic_write(path, data):
    """Write bytes to path via a temp file in the same dir + os.replace."""
    d = os.path.dirname(path)
    fd, tmp = tempfile.mkstemp(prefix=".tmp-", suffix=".part", dir=d)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        replace_file(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def png_size(png):
    if len(png) >= 24 and png[:8] == PNG_SIG and png[12:16] == b"IHDR":
        return struct.unpack(">II", png[16:24])
    return None


PNG_CHANNELS = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}


def check_png(png, want=(PAGE_W, PAGE_H)):
    """Structural check of a page PNG with the standard library only.

    Walks every chunk (length, CRC), requires IHDR first and IEND last, requires the
    page size, and inflates the image data to check it has exactly the bytes the header
    promises. Returns None if the PNG is usable, else a short reason.
    """
    if len(png) < 8 or png[:8] != PNG_SIG:
        return "not a PNG"
    pos, ihdr, idat, ended = 8, None, [], False
    while pos + 12 <= len(png):
        n = struct.unpack(">I", png[pos:pos + 4])[0]
        ctype = png[pos + 4:pos + 8]
        end = pos + 12 + n
        if end > len(png):
            return "truncated PNG"
        data = png[pos + 8:pos + 8 + n]
        if zlib.crc32(ctype + data) & 0xffffffff != struct.unpack(">I", png[end - 4:end])[0]:
            return "PNG chunk %r has a bad CRC" % ctype.decode("latin-1")
        if ihdr is None:
            if ctype != b"IHDR" or n != 13:
                return "PNG does not start with IHDR"
            ihdr = struct.unpack(">IIBBBBB", data)
        elif ctype == b"IDAT":
            idat.append(data)
        elif ctype == b"IEND":
            ended = True
            break
        pos = end
    if ihdr is None or not idat or not ended:
        return "incomplete PNG"
    w, h, depth, color, comp, filt, interlace = ihdr
    if (w, h) != tuple(want):
        return "png is %dx%d, expected %dx%d" % (w, h, want[0], want[1])
    channels = PNG_CHANNELS.get(color)
    if channels is None or depth not in (1, 2, 4, 8, 16) or comp != 0 or filt != 0 or interlace > 1:
        return "unsupported PNG format"
    stride = (w * channels * depth + 7) // 8
    expected = h * (1 + stride)
    limit = expected if interlace == 0 else expected * 2
    try:
        d = zlib.decompressobj()
        raw = d.decompress(b"".join(idat), limit + 1)
    except zlib.error:
        return "PNG image data is corrupt"
    if len(raw) > limit or d.unconsumed_tail:
        return "PNG image data is too long"
    if not d.eof:
        return "PNG image data is incomplete"
    if interlace == 0:
        if len(raw) != expected:
            return "PNG image data is %d bytes, expected %d" % (len(raw), expected)
        # Every scanline starts with a filter type byte 0..4.
        if max(raw[0::1 + stride]) > 4:
            return "PNG scanline has an unknown filter type"
    return None


def create_page():
    with LOCK:
        pages = list_pages()
        n = int(pages[-1][1:]) + 1 if pages else 1
        pid = "p%03d" % n
        doc = {"id": pid, "w": PAGE_W, "h": PAGE_H, "strokes": [], "rev": 0,
               "updated": time.strftime("%Y-%m-%dT%H:%M:%S")}
        atomic_write(os.path.join(DATA_DIR, pid + ".json"),
                     json.dumps(doc, ensure_ascii=False).encode("utf-8"))
        return pid


def is_int(v):
    return isinstance(v, int) and not isinstance(v, bool)


def read_page_doc(pid):
    """The stored page JSON as a dict ({} if missing or unreadable, as before: it is overwritten)."""
    try:
        with open(os.path.join(DATA_DIR, pid + ".json"), encoding="utf-8") as f:
            doc = json.load(f)
        return doc if isinstance(doc, dict) else {}
    except (OSError, ValueError):
        return {}


def overlay_ink_rev(pid):
    """Page rev the annotations were made for (annotate.py writes it), or None."""
    try:
        with open(os.path.join(DATA_DIR, pid + "-overlay.json"), encoding="utf-8") as f:
            doc = json.load(f)
    except (OSError, ValueError):
        return None
    v = doc.get("inkRev") if isinstance(doc, dict) else None
    return v if is_int(v) and v >= 0 else None


class Handler(BaseHTTPRequestHandler):
    server_version = "InkRoundtrip/0.1"
    protocol_version = "HTTP/1.1"
    timeout = 30  # seconds a connection may sit idle or half-sent

    # ---- access control -------------------------------------------------
    def parse_request(self):
        if not super().parse_request():
            return False
        if not ip_allowed(self.client_address[0]):
            self.close_connection = True
            self.send_error(HTTPStatus.FORBIDDEN, "Forbidden")
            return False
        if not origin_matches_host(self.headers.get("Origin"), self.headers.get("Host")):
            self.close_connection = True
            self.send_error(HTTPStatus.FORBIDDEN, "Cross-site request refused")
            return False
        path = self.path.split("?", 1)[0].split("#", 1)[0]
        if self.command in ("GET", "HEAD") and path in PUBLIC_PATHS:
            return True
        ip = self.client_address[0]
        if too_many_failures(ip):
            self.close_connection = True
            self.send_error(HTTPStatus.TOO_MANY_REQUESTS, "Too many wrong pairing codes; wait a minute")
            return False
        sent = self.headers.get("X-Board-Token")
        if not token_ok(sent):
            if sent:  # a request with no code at all (e.g. an <img> on some web page) is not counted
                too_many_failures(ip, record=True)
            self.drain_body()
            self.close_connection = True
            body = b'{"error": "pairing code required"}'
            self.send_response(401)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("Connection", "close")
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(body)
            return False
        return True

    # ---- helpers --------------------------------------------------------
    def drain_body(self):
        """Read and drop a small request body, so a client still sending it gets the reply."""
        try:
            n = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            return
        if 0 < n <= MAX_DRAIN:
            try:
                self.connection.settimeout(5.0)
                self.rfile.read(n)
            except OSError:
                pass

    def log_message(self, fmt, *args):
        path = getattr(self, "path", "") or ""
        line = fmt % args
        # Overlay polling runs every few seconds per board: log only real deliveries and refusals.
        if path.startswith("/overlay/") and not any(c in line for c in (" 200 ", " 401 ", " 403 ", " 429 ")):
            return
        sys.stderr.write("%s %s %s\n" % (time.strftime("%H:%M:%S"), self.client_address[0], line))

    def send_bytes(self, code, body, ctype, extra=None):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def send_json(self, code, obj):
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_bytes(code, body, "application/json; charset=utf-8")

    def not_found(self):
        self.send_json(404, {"error": "not found"})

    def read_body(self):
        try:
            n = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            n = -1
        if n < 0 or n > MAX_BODY:
            self.close_connection = True
            self.send_json(413, {"error": "body too large or bad length"})
            return None
        if not n:
            return b""
        old_timeout = self.connection.gettimeout()
        try:
            self.connection.settimeout(BODY_TIMEOUT)
            raw = self.rfile.read(n)
        except OSError:  # includes TimeoutError: nothing is written
            self.close_connection = True
            try:
                self.send_json(408, {"error": "incomplete request body"})
            except OSError:
                pass
            return None
        finally:
            try:
                self.connection.settimeout(old_timeout)
            except OSError:
                pass
        if len(raw) != n:  # the client closed before sending everything it announced
            self.close_connection = True
            try:
                self.send_json(400, {"error": "truncated request body"})
            except OSError:
                pass
            return None
        return raw

    def route_path(self):
        return self.path.split("?", 1)[0].split("#", 1)[0]

    # ---- GET / HEAD -----------------------------------------------------
    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        path = self.route_path()

        if path in ("/", "/board.html", "/index.html"):
            try:
                with open(BOARD_HTML, "rb") as f:
                    body = f.read()
            except OSError:
                return self.send_json(500, {"error": "board.html missing"})
            return self.send_bytes(200, body, "text/html; charset=utf-8")

        if path == "/api/pages":
            return self.send_json(200, list_pages())

        m = re.match(r"^/api/ink/([^/]+)$", path)
        if m:
            pid = m.group(1)
            if not valid_page_id(pid):
                return self.send_json(400, {"error": "bad page id"})
            fp = os.path.join(DATA_DIR, pid + ".json")
            try:
                with open(fp, "rb") as f:
                    body = f.read()
            except FileNotFoundError:
                return self.not_found()
            return self.send_bytes(200, body, "application/json; charset=utf-8")

        m = re.match(r"^/(overlay|ink)/([^/]+)\.png$", path)
        if m:
            kind, pid = m.group(1), m.group(2)
            if not valid_page_id(pid):
                return self.send_json(400, {"error": "bad page id"})
            name = pid + ("-overlay.png" if kind == "overlay" else ".png")
            fp = os.path.join(DATA_DIR, name)
            extra = {}
            if kind == "overlay":
                ink_rev = overlay_ink_rev(pid)
                if ink_rev is not None:
                    extra["X-Ink-Rev"] = str(ink_rev)
            try:
                with open(fp, "rb") as f:
                    st = os.fstat(f.fileno())
                    etag = '"%x-%x"' % (st.st_mtime_ns, st.st_size)
                    if self.headers.get("If-None-Match") == etag:
                        self.send_response(304)
                        self.send_header("ETag", etag)
                        self.send_header("Cache-Control", "no-store")
                        self.send_header("Content-Length", "0")
                        for k, v in extra.items():
                            self.send_header(k, v)
                        self.end_headers()
                        return
                    body = f.read()
            except FileNotFoundError:
                return self.not_found()
            extra["ETag"] = etag
            return self.send_bytes(200, body, "image/png", extra)

        if path == "/favicon.ico":
            return self.send_bytes(204, b"", "image/x-icon")

        return self.not_found()

    # ---- POST -----------------------------------------------------------
    def do_POST(self):
        path = self.route_path()

        if path == "/api/pages":
            if self.read_body() is None:  # drain any body; None = bad length, 413 already sent
                return
            pid = create_page()
            return self.send_json(201, {"id": pid, "pages": list_pages()})

        m = re.match(r"^/api/ink/([^/]+)$", path)
        if m:
            pid = m.group(1)
            if not valid_page_id(pid):
                return self.send_json(400, {"error": "bad page id"})
            raw = self.read_body()
            if raw is None:
                return
            try:
                doc = json.loads(raw.decode("utf-8"))
            except (UnicodeDecodeError, ValueError):
                return self.send_json(400, {"error": "invalid JSON"})
            if not isinstance(doc, dict) or not isinstance(doc.get("strokes"), list):
                return self.send_json(400, {"error": "need {strokes:[...], png:...}"})
            png_b = None
            png = doc.get("png")
            if png is not None:
                if not isinstance(png, str) or not png.startswith(DATA_URL_PREFIX):
                    return self.send_json(400, {"error": "png must be a data:image/png;base64 URL"})
                try:
                    png_b = base64.b64decode(png[len(DATA_URL_PREFIX):], validate=True)
                except (binascii.Error, ValueError):
                    return self.send_json(400, {"error": "bad base64"})
                bad = check_png(png_b)
                if bad:
                    return self.send_json(400, {"error": bad})
            pk = doc.get("pk")
            if pk is not None:
                if not isinstance(pk, str):
                    return self.send_json(400, {"error": "pk must be a base64 string"})
                try:
                    base64.b64decode(pk, validate=True)
                except (binascii.Error, ValueError):
                    return self.send_json(400, {"error": "bad pk base64"})
            # Optional write identity (iPad app). All three or none.
            keys = ("clientID", "clientRevision", "requestID")
            given = [k in doc for k in keys]
            client_id = client_rev = request_id = None
            if any(given):
                client_id, client_rev, request_id = (doc.get(k) for k in keys)
                if not (all(given)
                        and isinstance(client_id, str) and 0 < len(client_id) <= 100
                        and is_int(client_rev) and client_rev >= 0
                        and isinstance(request_id, str) and 0 < len(request_id) <= 100):
                    return self.send_json(400, {"error": "clientID, clientRevision, requestID must come together"})
            size = png_size(png_b) if png_b else None
            with LOCK:
                previous = read_page_doc(pid)
                prev_rev = previous.get("rev")
                prev_rev = prev_rev if is_int(prev_rev) and prev_rev >= 0 else 0
                if previous.get("pk") is not None and pk is None:
                    return self.send_json(409, {
                        "error": "this page was written on the iPad app; the web board can only view it",
                        "readOnly": True, "rev": prev_rev})
                clients = previous.get("clients")
                clients = dict(clients) if isinstance(clients, dict) else {}
                if client_id is not None:
                    seen = clients.get(client_id)
                    if isinstance(seen, dict) and is_int(seen.get("clientRevision")):
                        if seen.get("requestID") == request_id:
                            # A retry of a request that already landed: same answer, no write.
                            resp = {"ok": True, "id": pid, "duplicate": True,
                                    "rev": seen.get("rev", prev_rev),
                                    "clientRevision": seen["clientRevision"],
                                    "requestID": request_id}
                            return self.send_json(200, resp)
                        if client_rev <= seen["clientRevision"]:
                            return self.send_json(409, {
                                "error": "stale revision", "stale": True,
                                "clientRevision": seen["clientRevision"], "rev": prev_rev})
                rev = prev_rev + 1
                out = {"id": pid, "w": PAGE_W, "h": PAGE_H,
                       "strokes": doc["strokes"], "rev": rev,
                       "updated": time.strftime("%Y-%m-%dT%H:%M:%S")}
                if pk is not None:
                    out["pk"] = pk
                if client_id is not None:
                    clients[client_id] = {"clientRevision": client_rev,
                                          "requestID": request_id, "rev": rev}
                if clients:
                    out["clients"] = clients
                if png_b is not None:
                    atomic_write(os.path.join(DATA_DIR, pid + ".png"), png_b)
                atomic_write(os.path.join(DATA_DIR, pid + ".json"),
                             json.dumps(out, ensure_ascii=False,
                                        separators=(",", ":")).encode("utf-8"))
            resp = {"ok": True, "id": pid, "strokes": len(doc["strokes"]),
                    "updated": out["updated"], "rev": rev}
            if client_id is not None:
                resp["clientRevision"] = client_rev
                resp["requestID"] = request_id
            if size:
                resp["png_size"] = list(size)
            return self.send_json(200, resp)

        return self.not_found()


class Server(ThreadingHTTPServer):
    daemon_threads = True

    def handle_error(self, request, client_address):
        # A browser dropping an idle keep-alive connection is normal; do not print a traceback.
        if isinstance(sys.exc_info()[1], (ConnectionResetError, BrokenPipeError, TimeoutError)):
            return
        super().handle_error(request, client_address)


def lan_ip():
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("192.0.2.1", 9))  # TEST-NET-1; no packet is sent for a UDP connect
        return s.getsockname()[0]
    except OSError:
        return None
    finally:
        s.close()


def main(argv=None):
    global DATA_DIR, ALLOWED_NETS, TOKEN
    ap = argparse.ArgumentParser(description="InkRoundtrip server")
    ap.add_argument("--lan", action="store_true",
                    help="listen on all interfaces so an iPad on the same network can connect")
    ap.add_argument("--host", default=None,
                    help="address to listen on (default 127.0.0.1, or 0.0.0.0 with --lan)")
    ap.add_argument("--port", type=int, default=8765)
    ap.add_argument("--new-token", action="store_true",
                    help="replace the pairing code (paired devices must enter the new one)")
    ap.add_argument("--data", default=os.path.join(HERE, "data"),
                    help="data directory (default: ./data next to server.py)")
    ap.add_argument("--allow", action="append", metavar="CIDR",
                    help="replace the allowed client networks (testing only)")
    args = ap.parse_args(argv)

    DATA_DIR = os.path.abspath(args.data)
    os.makedirs(DATA_DIR, exist_ok=True)
    if args.allow:
        ALLOWED_NETS = [ipaddress.ip_network(n, strict=False) for n in args.allow]
    TOKEN = load_or_create_token(DATA_DIR, rotate=args.new_token)
    tighten_permissions(DATA_DIR)
    host = args.host or ("0.0.0.0" if args.lan else "127.0.0.1")

    httpd = Server((host, args.port), Handler)
    print("InkRoundtrip server   data=%s" % DATA_DIR, flush=True)
    print("  Pairing code: %s" % pretty_token(TOKEN), flush=True)
    print("  This computer: http://127.0.0.1:%d/#token=%s" % (args.port, TOKEN), flush=True)
    if host in ("127.0.0.1", "::1", "localhost"):
        print("  Listening on this computer only. Restart with --lan to connect an iPad.", flush=True)
    else:
        ip = lan_ip()
        if ip:
            print("  iPad:          http://%s:%d/#token=%s" % (ip, args.port, TOKEN), flush=True)
        print("  Devices on this network can reach the port; without the pairing code they get "
              "nothing.", flush=True)
        print("  Traffic is plain HTTP, so use a network you trust.", flush=True)
    print("  Ctrl+C to stop", flush=True)
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        httpd.server_close()


if __name__ == "__main__":
    main()
