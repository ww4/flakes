"""The launcher behind games.rosemaryacres.com.

Serves the page of game buttons, starts a streaming session per game when one is
opened, freezes a game nobody is watching, and closes it after a few idle hours.
Runs inside the games-stream container as its only entry point. Settings come
from the JSON file named on the command line (see default.nix).
"""
import html
import json
import os
import re
import signal
import socket
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import unquote

CFG = json.loads(Path(sys.argv[1]).read_text())
GAMES = {i: CFG["games"][i] for i in CFG["order"]}
FILES = Path(CFG["files"])
WEB = Path(CFG["web"])
RUN = Path("/tmp/games")
FREEZE_AFTER = CFG["freezeAfter"]
STOP_AFTER = CFG["stopAfter"]


def log(*a):
    print(time.strftime("%H:%M:%S"), *a, flush=True)


def session_pids(gid, only_game=False):
    """Processes of one session. Every one inherits GAMES_ID; the program and its
    synthesizer also have GAMES_ROLE=game, which the streamer does not."""
    want = [f"GAMES_ID={gid}".encode()] + ([b"GAMES_ROLE=game"] if only_game else [])
    out = []
    for p in Path("/proc").glob("[0-9]*"):
        try:
            env = (p / "environ").read_bytes().split(b"\0")
        except OSError:
            continue
        if all(w in env for w in want):
            out.append(int(p.name))
    return out


def send(pids, sig):
    for pid in pids:
        try:
            os.kill(pid, sig)
        except ProcessLookupError:
            pass


def viewers():
    """Open connections per local port."""
    n = {}
    for f in ("/proc/net/tcp", "/proc/net/tcp6"):
        try:
            lines = Path(f).read_text().splitlines()[1:]
        except OSError:
            continue
        for line in lines:
            c = line.split()
            if c[3] == "01":
                port = int(c[1].rsplit(":", 1)[1], 16)
                n[port] = n.get(port, 0) + 1
    return n


class Session:
    def __init__(self, gid):
        self.gid = gid
        self.g = GAMES[gid]
        self.lock = threading.RLock()
        self.proc = None
        self.up = False
        self.frozen = False
        self.last_seen = 0.0
        self.why = ""

    def marker(self, name):
        return RUN / f"{self.gid}.{name}"

    def state(self):
        if self.proc is None:
            return "stopped"
        if self.up:
            return "ready"
        return "starting" if os.path.isdir(self.g["prefix"]) else "installing"

    def start(self):
        with self.lock:
            self.last_seen = time.time()
            if self.proc:
                return
            for m in ("installed", "done"):
                self.marker(m).unlink(missing_ok=True)
            self.why = ""
            self.up = self.frozen = False
            env = dict(os.environ, GAMES_ID=self.gid, GAMES_RUN=str(RUN))
            cmd = [CFG["selkies"], "session", f"--session={self.g['session']}",
                   f"--port={self.g['port']}", f"--subfolder=/play/{self.gid}",
                   f"--ui-title={self.g['name']}", *CFG["flags"]]
            log("start", self.gid)
            self.proc = subprocess.Popen(cmd, env=env, start_new_session=True)

    def stop(self, why):
        with self.lock:
            if not self.proc:
                return
            log("stop", self.gid, why)
            pids = session_pids(self.gid)
            send(pids, signal.SIGCONT)
            send(pids, signal.SIGTERM)
            end = time.time() + 6
            while time.time() < end and session_pids(self.gid):
                self.proc.poll()
                time.sleep(0.2)
            send(session_pids(self.gid), signal.SIGKILL)
            self.proc.wait()
            self.proc = None
            self.up = self.frozen = False
            self.why = why

    def tick(self, count, now):
        with self.lock:
            if not self.proc:
                return
            if self.marker("done").exists():
                return self.stop("exit")
            if self.proc.poll() is not None:
                return self.stop("crash")
            if not self.up:
                if self.marker("installed").exists():
                    with socket.socket() as s:
                        s.settimeout(1)
                        self.up = s.connect_ex(("127.0.0.1", self.g["port"])) == 0
                    self.last_seen = now
                return
            if count:
                self.last_seen = now
                if self.frozen:
                    log("resume", self.gid)
                    send(session_pids(self.gid, True), signal.SIGCONT)
                    self.frozen = False
            elif now - self.last_seen > STOP_AFTER:
                self.stop("idle")
            elif now - self.last_seen > FREEZE_AFTER and not self.frozen:
                log("freeze", self.gid)
                send(session_pids(self.gid, True), signal.SIGSTOP)
                self.frozen = True


SESSIONS = {gid: Session(gid) for gid in GAMES}


def watch():
    while True:
        time.sleep(1)
        n = viewers()
        for s in SESSIONS.values():
            try:
                s.tick(n.get(s.g["port"], 0), time.time())
            except Exception as e:  # one bad session must not stop the watcher
                log("error", s.gid, repr(e))


def page(file, **sub):
    text = (WEB / file).read_text()
    for k, v in sub.items():
        text = text.replace("{{" + k + "}}", v)
    return text.encode()


def books():
    d = FILES / CFG["books"]["id"]
    return sorted(p.name for p in d.glob("*.pdf")) if d.is_dir() else []


def tile(href, gid, name, sub=""):
    ver = ""
    cover = FILES / gid / "cover.png"
    if cover.exists():
        ver = f"?{int(cover.stat().st_mtime)}"
    n = html.escape(name)
    s = f"<small>{html.escape(sub)}</small>" if sub else ""
    return (f'<a class="tile" href="{href}"><span class="pic"><img src="/cover/{gid}.png{ver}" alt=""></span>'
            f'<span class="name">{n}{s}</span></a>')


def home():
    tiles = [tile(f"/g/{gid}", gid, g["name"], g["sub"]) for gid, g in GAMES.items()
             if (FILES / gid / "cd").is_dir()]
    if books():
        b = CFG["books"]
        tiles.append(tile("/books", b["id"], b["name"], b["sub"]))
    return page("home.html", tiles="\n".join(tiles))


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def reply(self, body, kind="text/html; charset=utf-8", code=200, cache="no-store"):
        self.send_response(code)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", cache)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def file(self, path, kind, cache):
        try:
            with open(path, "rb") as f:
                self.send_response(200)
                self.send_header("Content-Type", kind)
                self.send_header("Content-Length", str(os.fstat(f.fileno()).st_size))
                self.send_header("Cache-Control", cache)
                self.end_headers()
                if self.command != "HEAD":
                    while chunk := f.read(1 << 18):
                        self.wfile.write(chunk)
        except FileNotFoundError:
            self.missing()

    def missing(self):
        self.reply(b"Not found", "text/plain", 404)

    def do_GET(self):
        path = self.path.partition("?")[0]
        if path == "/":
            return self.reply(home())
        if path == "/style.css":
            return self.file(WEB / "style.css", "text/css", "no-cache")
        if path == "/books":
            items = "\n".join(
                f'<a class="book" href="/books/{i}">{html.escape(re.sub(r" BLM 2012|[.]pdf$", "", n))}</a>'
                for i, n in enumerate(books()))
            return self.reply(page("books.html", title=html.escape(CFG["books"]["name"]), items=items))
        if m := re.fullmatch(r"/books/(\d{1,3})", path):
            have = books()
            i = int(m[1])
            if i < len(have):
                return self.file(FILES / CFG["books"]["id"] / have[i], "application/pdf", "no-cache")
        if m := re.fullmatch(r"/cover/([a-z0-9-]+)[.]png", path):
            if m[1] in GAMES or m[1] == CFG["books"]["id"]:
                return self.file(FILES / m[1] / "cover.png", "image/png", "max-age=86400")
        if (m := re.fullmatch(r"/g/([a-z0-9-]+)", path)) and m[1] in GAMES:
            return self.reply(page("game.html", id=m[1], name=html.escape(GAMES[m[1]]["name"])))
        if (m := re.fullmatch(r"/api/state/([a-z0-9-]+)", path)) and m[1] in GAMES:
            s = SESSIONS[m[1]]
            return self.reply(json.dumps({"state": s.state(), "why": s.why, "frozen": s.frozen}).encode(),
                              "application/json")
        self.missing()

    do_HEAD = do_GET

    def do_POST(self):
        m = re.fullmatch(r"/api/start/([a-z0-9-]+)", unquote(self.path))
        if m and m[1] in GAMES:
            SESSIONS[m[1]].start()
            return self.reply(b"{}", "application/json")
        self.missing()


def main():
    RUN.mkdir(exist_ok=True)

    def quit_(*_):
        raise SystemExit

    signal.signal(signal.SIGTERM, quit_)
    if CFG["record"]:
        # In no session, and without LD_* that the image sets for its own programs.
        subprocess.Popen(CFG["record"], env={"HOME": "/tmp"})
    threading.Thread(target=watch, daemon=True).start()
    try:
        ThreadingHTTPServer(("0.0.0.0", CFG["port"]), Handler).serve_forever()
    finally:
        for s in SESSIONS.values():
            s.stop("shutdown")


main()
