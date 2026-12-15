"""blpost receiver: Chris's command output lands here instead of in the chat.

A step-by-step handoff ends its command block with a pipe to curl:

    { ...the step's commands... } 2>&1 | tee /dev/stderr \
      | curl -sS -m 30 --data-binary @- http://100.82.117.116:8796/p/k7f3q9xm4w

Chris still sees the output (tee), and the thread reads it with `blpost show`
instead of waiting for a paste. Off-network, curl fails and he pastes as before.

TRUST MODEL
  * A ticket is minted by the agent (`blpost new`) for ONE step: 10 random
    characters, valid for a few hours and a capped number of posts. It names
    the step, so output can't land under the wrong one. It is a write-only
    capability: it reads nothing back, and the server answers every bad,
    expired or full ticket the same way.
  * The firewall (blpost.nix) admits the tailnet only, and systemd's
    IPAddressAllow repeats that in the kernel for this process alone. The
    LAN address never worked from the office PC (2026-12-01), so every
    client posts to this host's Tailscale IP. The ticket is the authentication; the source list
    is the fence around who can even try.
  * Posted text is DATA. It comes from routers, Windows boxes and logs, and it
    ends up in a model's context. The event line carries only fields this
    server produced or charset-filtered; the body is read with `blpost show`,
    never acted on as instructions.
  * Secrets: obvious ones (PEM private keys, key=value pairs whose key names a
    password/secret/token/PSK, bearer headers, well-known token shapes) are
    replaced before anything touches disk, and the reply tells Chris how many.
    That is a seat belt, not a guarantee: the handoff still says not to post
    secrets, and `blpost purge` deletes a ticket's output.

STORAGE (local to this host only; nothing is sent anywhere)
  $BLPOST_DIR/tickets/<ticket>.json   written by the agent
  $BLPOST_DIR/posts/<ticket>/NNN.txt  one file per post, redacted
  $BLPOST_DIR/posts/<ticket>/NNN.json metadata
  $BLPOST_DIR/posts/events.log        one line per post, for `blpost wait`
"""

import datetime
import http.server
import json
import os
import re
import socketserver
import sys
import threading
import time

PORT = int(os.environ.get("BLPOST_PORT", "8796"))
BIND = os.environ.get("BLPOST_BIND", "0.0.0.0")
DIR = os.environ["BLPOST_DIR"]
TICKETS = os.path.join(DIR, "tickets")
POSTS = os.path.join(DIR, "posts")
EVENTS = os.path.join(POSTS, "events.log")
MAX_BYTES = int(os.environ.get("BLPOST_MAX_BYTES", str(4 * 1024 * 1024)))
HARD_MAX_POSTS = 50

TICKET_RE = re.compile(r"^[a-z2-9]{10}$")
PATH_RE = re.compile(r"^/p/([a-z2-9]{10})(?:\?(.*))?$")

# --- abuse limits ------------------------------------------------------------
# A source that misses on tickets 20 times in 10 minutes is refused for the
# rest of that window. 50 bits of ticket against 20 guesses is not a contest;
# this keeps a scanner from filling the journal.
FAIL_WINDOW = 600
FAIL_LIMIT = 20
_fails = {}
_lock = threading.Lock()


def too_many_failures(ip):
    now = time.time()
    with _lock:
        hits = [t for t in _fails.get(ip, []) if now - t < FAIL_WINDOW]
        _fails[ip] = hits
        return len(hits) >= FAIL_LIMIT


def note_failure(ip):
    with _lock:
        _fails.setdefault(ip, []).append(time.time())


# --- text handling -----------------------------------------------------------
ANSI = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b\][^\x07]*(?:\x07|\x1b\\)")

PEM = re.compile(
    r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?-----END [A-Z0-9 ]*PRIVATE KEY-----",
    re.S,
)
# key = value / key: value / key="value", where the key names a secret.
# RouterOS (`password=`, `wpa2-pre-shared-key=`, `authentication-key=`),
# env files, JSON, YAML and Windows `Key : Value` listings all fit this shape.
SECRET_KEYS = (
    r"pass(?:word|wd|phrase)?|pwd|secret|client[_-]?secret|token|"
    r"api[_-]?key|apikey|access[_-]?key|private[_-]?key|"
    r"pre-shared-key|psk|wpa2?-pre-shared-key|authentication-key|auth[_-]?key|"
    r"shared[_-]?secret|radius[_-]?secret|snmp[_-]?community|community[_-]?string|"
    r"credential|cookie|session[_-]?id"
)
KV = re.compile(
    r"""(?ix)
    (?P<key>["']?[\w.-]*(?:""" + SECRET_KEYS + r""")[\w.-]*["']?)
    (?P<sep>\s*[:=]\s*)
    (?P<val>"[^"\n]*"|'[^'\n]*'|[^\s,;}\]]+)
    """
)
BEARER = re.compile(r"(?i)\b(authorization\s*:\s*(?:bearer|basic|token)\s+)\S+")
SHAPES = re.compile(
    r"\b(?:"
    r"eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{5,}"  # JWT
    r"|AKIA[0-9A-Z]{16}"                                           # AWS key id
    r"|gh[pousr]_[A-Za-z0-9]{30,}"                                 # GitHub
    r"|glpat-[A-Za-z0-9_-]{20,}"                                   # GitLab
    r"|sk-[A-Za-z0-9_-]{20,}"                                      # OpenAI/Anthropic-style
    r"|xox[abposr]-[A-Za-z0-9-]{10,}"                              # Slack
    r"|tskey-[A-Za-z0-9-]{10,}"                                    # Tailscale
    r")"
)
EMPTYISH = re.compile(r'^(?:""|\'\'|\*+|<.*>|\(?none\)?|null|n/?a|-|\[redacted.*\])$', re.I)


def redact(text):
    count = 0

    def pem(_m):
        nonlocal count
        count += 1
        return "[REDACTED PRIVATE KEY]"

    def kv(m):
        nonlocal count
        if EMPTYISH.match(m.group("val")):
            return m.group(0)
        count += 1
        return m.group("key") + m.group("sep") + "[REDACTED]"

    def simple(m):
        nonlocal count
        count += 1
        return (m.group(1) if m.groups() else "") + "[REDACTED]"

    text = PEM.sub(pem, text)
    text = BEARER.sub(simple, text)
    text = KV.sub(kv, text)
    text = SHAPES.sub(simple, text)
    return text, count


def decode(body):
    # Windows PowerShell 5.1 can send UTF-16; everything else sends UTF-8.
    if body[:2] in (b"\xff\xfe", b"\xfe\xff") or (b"\x00" in body[:200] and len(body) > 1):
        try:
            return body.decode("utf-16")
        except UnicodeDecodeError:
            pass
    return body.decode("utf-8", "replace").lstrip("﻿")


def clean_text(text):
    text = ANSI.sub("", text).replace("\r\n", "\n").replace("\r", "\n")
    # Drop remaining control characters except tab and newline.
    return "".join(c for c in text if c in "\t\n" or c.isprintable())


def label(s, n=80):
    return "".join(c for c in s if c.isascii() and (c.isalnum() or c in " ._:/#()+-"))[:n].strip()


def load_ticket(ticket):
    try:
        with open(os.path.join(TICKETS, ticket + ".json")) as f:
            t = json.load(f)
    except (OSError, ValueError):
        return None
    if not isinstance(t, dict) or time.time() > float(t.get("expires", 0)):
        return None
    return t


def now_iso():
    return datetime.datetime.now().astimezone().isoformat(timespec="seconds")


# --- HTTP --------------------------------------------------------------------
REFUSED = (
    "blpost: not accepted (unknown, expired or full ticket).\n"
    "Paste the output into the thread instead.\n"
)


class Handler(http.server.BaseHTTPRequestHandler):
    server_version = "blpost"
    sys_version = ""
    timeout = 30

    def log_message(self, fmt, *args):
        sys.stderr.write("%s %s\n" % (self.client_address[0], fmt % args))

    def reply(self, code, text):
        data = text.encode()
        self.send_response(code)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        self.reply(404, "blpost: POST only.\n")

    do_PUT = do_DELETE = do_HEAD = do_GET

    def do_POST(self):
        ip = self.client_address[0]
        if too_many_failures(ip):
            self.reply(429, "blpost: too many bad tickets; try again later or paste.\n")
            return
        m = PATH_RE.match(self.path)
        ticket = m.group(1) if m else None
        t = load_ticket(ticket) if ticket else None
        if t is None:
            note_failure(ip)
            self.reply(404, REFUSED)
            return

        if self.headers.get("Transfer-Encoding"):
            self.reply(411, "blpost: send a Content-Length (curl --data-binary @- does).\n")
            return
        try:
            length = int(self.headers.get("Content-Length", ""))
        except ValueError:
            self.reply(411, "blpost: Content-Length required.\n")
            return
        if length > MAX_BYTES:
            self.reply(413, "blpost: over %d MiB; save it to a file and paste the part that matters.\n"
                       % (MAX_BYTES // (1024 * 1024)))
            return
        body = self.rfile.read(length) if length > 0 else b""

        params = {}
        for kv in (m.group(2) or "").split("&"):
            if "=" in kv:
                k, v = kv.split("=", 1)
                params[k] = v

        text, redactions = redact(clean_text(decode(body)))

        tdir = os.path.join(POSTS, ticket)
        with _lock:
            os.makedirs(tdir, exist_ok=True)
            n = len([f for f in os.listdir(tdir) if f.endswith(".txt")]) + 1
            if n > min(int(t.get("max_posts", 20)), HARD_MAX_POSTS):
                self.reply(409, REFUSED)
                return
            base = os.path.join(tdir, "%03d" % n)
            with open(base + ".txt", "x") as f:
                f.write(text)
            lines = text.count("\n") + (1 if text and not text.endswith("\n") else 0)
            meta = {
                "ts": now_iso(),
                "ticket": ticket,
                "n": n,
                "from": ip,
                "bytes": len(body),
                "lines": lines,
                "redactions": redactions,
                "rc": label(params.get("rc", ""), 8) or None,
                "step": label(str(t.get("step", ""))),
            }
            with open(base + ".json", "x") as f:
                json.dump(meta, f)
            with open(EVENTS, "a") as f:
                f.write("%s ticket=%s n=%d lines=%d bytes=%d redactions=%d from=%s step=%s\n" % (
                    meta["ts"], ticket, n, lines, len(body), redactions, ip, meta["step"]))

        msg = "blpost: received step \"%s\" (post %d, %d lines). Claude can read it now.\n" % (
            meta["step"], n, lines)
        if redactions:
            msg += ("blpost: %d value(s) that looked like secrets were blanked before saving.\n"
                    "        If a real secret went through anyway, tell Claude to purge this ticket.\n"
                    % redactions)
        self.reply(200, msg)


class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    allow_reuse_address = True
    daemon_threads = True


if __name__ == "__main__":
    os.makedirs(POSTS, exist_ok=True)
    with Server((BIND, PORT), Handler) as srv:
        srv.serve_forever()
