"""`netradio cast` — Google Cast speakers (a Chromecast Audio) as playback endpoints.

Speaks the same verbs as `netradio speaker` (GET state, POST play / stop /
volume / mute), one Cast device per path prefix:

    GET  /<id>/state
    POST /<id>/play    {"mount": "bluegrass"}
    POST /<id>/stop
    POST /<id>/volume  {"level": 40} | {"step": 5}
    POST /<id>/mute    {"on": true}

so each one is a `homelab.netradio.devices.<id>` entry with endpoint
`http://127.0.0.1:<port>/<id>`, and the page drives it like the speakers.

How a station reaches the speaker: this service is a Cast SENDER (the side
pychromecast implements; there is no open Cast receiver). It hands the
device's built-in Default Media Receiver a plain URL, and the DEVICE fetches
the stream itself. So the URL must be one the device can reach and resolve
on its own:

  * Chromecasts ask Google's resolvers, not the LAN's, so the vTuner names
    Blocky hands out mean nothing to them — the URL uses the LAN address.
  * No login: the page's own vhost is access-gated and a speaker cannot sign
    in. The module serves /radio/ on plain HTTP at that address for this.

Devices are addressed by IP (reserve one in the router), not discovered:
discovery is mDNS, which needs multicast through this box's firewall and
finds a device by a name somebody can change in the Google Home app.
pychromecast keeps reconnecting by itself while a device is off or asleep;
until it answers, /state reports `error: "unreachable"`.
"""
from __future__ import annotations

import argparse
import json
import logging
import signal
import sys
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any, Callable
from urllib.parse import urlparse

from netradio.conventions import is_mount

log = logging.getLogger("netradio.cast")

# The Default Media Receiver: the player every Cast device has built in, which
# plays a URL it is handed. Ours is the only sender that uses it for MP3 here,
# but Chrome's tab casting and plenty of apps use it too — so a mount is only
# claimed when the URL playing is one of OURS.
DEFAULT_MEDIA_RECEIVER = "CC1AD845"
PLAYING_STATES = ("PLAYING", "BUFFERING")


def _connect_pychromecast(host: str, port: int) -> Any:
    """The real connection. Imported here so the tests (and every other
    netradio command) never load pychromecast and its zeroconf stack."""
    import pychromecast
    cc = pychromecast.get_chromecast_from_host((host, port, None, None, None),
                                               tries=None, retry_wait=5, timeout=10)
    cc.wait(timeout=10)       # returns on time even if the device never answers
    return cc


class CastDevice:
    def __init__(self, ident: str, host: str, stream_base: str, port: int = 8009,
                 wake: str = "", max_volume: int = 100,
                 connect: Callable[[str, int], Any] = _connect_pychromecast):
        self.id = ident
        self.host = host
        self.port = port
        self.stream_base = stream_base.rstrip("/")
        self.wake_url = wake.rstrip("/")
        self.cap = max(0, min(100, max_volume))
        self._connect = connect
        self._cc: Any = None
        self.lock = threading.RLock()
        self.mount = ""          # what WE last asked it to play
        self.error = ""

    # ---- the connection ----------------------------------------------------
    def cc(self) -> Any:
        """The Chromecast object, created once. pychromecast's socket thread
        owns reconnecting after that, so a device unplugged and plugged back
        in comes back without this service restarting."""
        with self.lock:
            if self._cc is None:
                self._cc = self._connect(self.host, self.port)
            return self._cc

    def reachable(self) -> bool:
        try:
            cc = self.cc()
        except Exception as e:
            self.error = f"unreachable ({e})"
            return False
        if getattr(cc, "status", None) is None:
            self.error = "unreachable"
            return False
        return True

    def _need(self) -> Any:
        if not self.reachable():
            raise RuntimeError(f"{self.id} is unreachable at {self.host}")
        return self.cc()

    # ---- verbs ---------------------------------------------------------------
    def url(self, mount: str) -> str:
        return f"{self.stream_base}/{mount}.mp3"

    def wake(self, mount: str, wait: float = 25.0) -> bool:
        """Start the station's encoder before the device asks for it. The
        nginx path wakes it too (auth_request), but a Cast receiver gives up
        on a slow first byte and reports IDLE with nothing to say why; waking
        first means its request lands on a mount that already exists. Same
        door, and the same patience, as `netradio speaker`."""
        if not self.wake_url:
            return True
        req = urllib.request.Request(self.wake_url + "/wake",
                                     headers={"X-Original-URI": f"/radio/{mount}.mp3"})
        deadline = time.monotonic() + max(0.0, wait)
        last = ""
        while True:
            try:
                urllib.request.urlopen(req, timeout=30).read()
                return True
            except Exception as e:
                last = str(e)
                if time.monotonic() >= deadline:
                    break
                time.sleep(2)
        log.warning("%s: wake for %s never answered within %.0fs (%s) — casting anyway",
                    self.id, mount, wait, last)
        return False

    def play(self, mount: str, title: str = "") -> None:
        cc = self._need()
        self.wake(mount)
        with self.lock:
            mc = cc.media_controller
            mc.play_media(self.url(mount), "audio/mpeg",
                          title=title or mount.replace("-", " ").title(),
                          stream_type="LIVE")
            mc.block_until_active(timeout=10)
            self.mount = mount
            self.error = ""
            log.info("%s: casting %s", self.id, self.url(mount))

    def stop(self) -> None:
        cc = self._need()
        with self.lock:
            # Only end the session if it is OURS. Stop on this page while
            # somebody else is casting Spotify to the same speaker would be
            # the radio reaching into their music.
            if cc.app_id == DEFAULT_MEDIA_RECEIVER and self._ours(cc):
                cc.quit_app()
            self.mount = ""

    def volume(self, level: int | None = None, step: int | None = None) -> None:
        cc = self._need()
        now = round((cc.status.volume_level or 0) * 100)
        want = level if level is not None else now + int(step or 0)
        want = max(0, min(self.cap, int(want)))
        cc.set_volume(want / 100)

    def mute(self, on: bool) -> None:
        cc = self._need()
        cc.set_volume_muted(bool(on))

    # ---- state ---------------------------------------------------------------
    def _ours(self, cc: Any) -> str:
        """The mount the device is playing, if it is one of our URLs."""
        ms = getattr(cc.media_controller, "status", None)
        cid = getattr(ms, "content_id", None) or ""
        prefix = self.stream_base + "/"
        if cid.startswith(prefix) and cid.endswith(".mp3"):
            m = cid[len(prefix):-len(".mp3")]
            return m if is_mount(m) else ""
        return ""

    def state(self) -> dict:
        if not self.reachable():
            return {"playing": False, "mount": "", "volume": None, "muted": False,
                    "error": self.error, "app": ""}
        cc = self.cc()
        st = cc.status
        mount, playing, app = "", False, ""
        if cc.app_id == DEFAULT_MEDIA_RECEIVER:
            mount = self._ours(cc)
            ms = getattr(cc.media_controller, "status", None)
            playing = bool(mount) and getattr(ms, "player_state", "") in PLAYING_STATES
        elif cc.app_id and not getattr(st, "is_stand_by", False):
            # Something else is casting to it. Say so, rather than "stopped".
            app = cc.app_display_name or "another app"
        if not mount:
            self.mount = ""
        return {"playing": playing, "mount": mount,
                "volume": round((st.volume_level or 0) * 100),
                "muted": bool(st.volume_muted), "error": "", "app": app,
                "name": getattr(cc, "name", "") or ""}


def make_handler(devices: dict[str, CastDevice]):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt, *args):
            log.debug(fmt, *args)

        def _reply(self, code: int, body: dict) -> None:
            raw = json.dumps(body).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(raw)

        def _json(self) -> dict:
            n = int(self.headers.get("Content-Length") or 0)
            if not n:
                return {}
            try:
                body = json.loads(self.rfile.read(n))
                return body if isinstance(body, dict) else {}
            except ValueError:
                return {}

        def _route(self) -> tuple[CastDevice | None, str]:
            parts = urlparse(self.path).path.strip("/").split("/", 1)
            dev = devices.get(parts[0])
            return dev, (parts[1] if len(parts) > 1 else "")

        def do_GET(self):
            dev, verb = self._route()
            if dev is None:
                return self._reply(404, {"error": "no such device"})
            if verb in ("state", ""):
                return self._reply(200, dev.state())
            self._reply(404, {"error": "not found"})

        def do_POST(self):
            dev, verb = self._route()
            body = self._json()
            if dev is None:
                return self._reply(404, {"error": "no such device"})
            try:
                if verb == "play":
                    mount = str(body.get("mount") or "")
                    if not is_mount(mount):
                        return self._reply(400, {"error": "mount must be a station mount"})
                    dev.play(mount, str(body.get("title") or ""))
                elif verb == "stop":
                    dev.stop()
                elif verb == "volume":
                    if "level" in body:
                        dev.volume(level=int(body["level"]))
                    elif "step" in body:
                        dev.volume(step=int(body["step"]))
                    else:
                        return self._reply(400, {"error": "level or step required"})
                elif verb == "mute":
                    dev.mute(bool(body.get("on")))
                else:
                    return self._reply(404, {"error": "not found"})
            except RuntimeError as e:
                return self._reply(503, {"error": str(e)})
            except Exception as e:
                log.exception("%s %s failed", dev.id, verb)
                return self._reply(500, {"error": str(e)})
            # A Cast status update lands a beat after the command returns.
            time.sleep(0.3)
            self._reply(200, dev.state())

    return Handler


def parse_device(spec: str) -> tuple[str, str, int]:
    """`kitchen=192.168.1.70` or `kitchen=192.168.1.70:8009`."""
    ident, sep, addr = spec.partition("=")
    if not sep or not ident or not addr:
        raise argparse.ArgumentTypeError(f"--device wants id=host[:port], got {spec!r}")
    host, _, port = addr.partition(":")
    return ident, host, int(port or 8009)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--listen", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=8016)
    ap.add_argument("--device", action="append", type=parse_device, default=[],
                    help="id=host[:port], repeatable — one per Cast device")
    ap.add_argument("--stream-base", required=True,
                    help="the /radio/ URL the DEVICE fetches, e.g. http://192.168.1.10/radio")
    ap.add_argument("--wake", default="", help="the wake service, e.g. http://127.0.0.1:8011")
    ap.add_argument("--max-volume", type=int, default=100,
                    help="a ceiling no request can exceed")
    ap.add_argument("-v", "--verbose", action="store_true")
    args = ap.parse_args(argv)
    logging.basicConfig(level=logging.DEBUG if args.verbose else logging.INFO,
                        format="%(levelname)s %(message)s", stream=sys.stdout)
    if not args.device:
        ap.error("at least one --device")

    devices = {i: CastDevice(i, h, args.stream_base, port=p, wake=args.wake, max_volume=args.max_volume)
               for i, h, p in args.device}
    # Connect in the background: a device that is unplugged must not hold up
    # the HTTP side, which has to answer "unreachable" rather than hang.
    for d in devices.values():
        threading.Thread(target=d.reachable, daemon=True).start()

    srv = ThreadingHTTPServer((args.listen, args.port), make_handler(devices))
    # Serve on a thread and wait here — see speaker.main for why the obvious
    # shape deadlocks on SIGTERM.
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    stop = threading.Event()
    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, lambda *_: stop.set())
    log.info("cast on %s:%d for %s", args.listen, args.port,
             ", ".join(f"{d.id}={d.host}" for d in devices.values()))
    try:
        while not stop.wait(0.5):
            pass
    except KeyboardInterrupt:
        pass
    srv.shutdown()
    srv.server_close()
    for d in devices.values():
        try:
            if d._cc is not None:
                d._cc.disconnect(timeout=2)
        except Exception:
            pass
    return 0
