"""wallace-power: sleep this machine when nobody needs it, and run Steam on call.

One root daemon, because every part of it needs root and shares one question,
"is this box in use?":

  * samples activity every SAMPLE_S seconds and suspends IDLE_MIN minutes
    after a person last used the box, or JOB_GRACE_MIN after the last job
    ended, whichever is later
  * stops the Steam session once it has sat with no game and no input for the
    same time, or as soon as Steam itself has exited
  * on Super+G, or on request from this machine or gromit, opens Steam, or
    closes it and goes to sleep if it is already open

A wake counts as a person's (someone pressed a key) unless gromit says it woke
the box for a job. So a box woken for a build goes back to sleep right after it,
and a box someone was using still gets the full wait.

What counts is in `people()` and `work()`. A signal that cannot be read counts
as work, so a fault here costs electricity rather than a killed job.

Config via environment: POWER_IDLE_MIN, POWER_JOB_GRACE_MIN,
POWER_PORT, POWER_NIC, POWER_ALLOW (comma-separated client addresses; loopback is always allowed).
"""

from __future__ import annotations

import glob
import json
import logging
import os
import select
import struct
import subprocess
import sys
import threading
import time
from dataclasses import asdict, dataclass, field
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

log = logging.getLogger("wallace-power")

SAMPLE_S = 30.0
# Typing counts as use only while it is happening; the idle countdown starts
# from the last sample that saw it.
FRESH_S = 2 * SAMPLE_S
# Idle here is ~0.1 % of the 24 threads (measured 2026-12-25, Steam open), so
# 3 % is about three quarters of one core: any real job, never background noise.
CPU_BUSY = 0.03
# Downloads, copies and game streams. The house radio is ~0.024 MB/s.
NET_BUSY_BPS = 500_000
STEAM_START_GRACE_S = 60.0

FIRST_LOGIN_UID, FIRST_BUILD_UID = 1000, 30000

STEAM_UNIT = "greetd.service"
CONSOLE_UNIT = "getty@tty1.service"

EVENT = struct.Struct("llHHi")
EV_KEY, EV_REL, EV_ABS = 1, 2, 3
KEY_G = 34
KEY_META = (125, 126)


@dataclass
class Sample:
    """One look at the machine. None = could not read it."""

    cpu: float | None = 0.0
    net_bps: float | None = 0.0
    game: bool | None = False
    radio: bool = False
    jobs: list[str] | None = field(default_factory=list)
    inhibitors: list[str] | None = field(default_factory=list)
    input_age_s: float = 1e9
    terminal_age_s: float = 1e9


def people(s: Sample) -> list[str]:
    """Signs of a person using the box right now."""
    out: list[str] = []
    if s.game:
        out.append("game running")
    if s.radio:
        out.append("house radio")
    if s.input_age_s < FRESH_S:
        out.append("keyboard or mouse")
    if s.terminal_age_s < FRESH_S:
        out.append("terminal in use")
    return out


def work(s: Sample) -> list[str]:
    """Jobs running right now, whoever they are for."""
    out: list[str] = []
    for name in ("cpu", "net_bps", "game", "jobs", "inhibitors"):
        if getattr(s, name) is None:
            out.append(f"cannot read {name}")
    if s.cpu is not None and s.cpu >= CPU_BUSY:
        out.append(f"cpu {s.cpu:.0%}")
    if s.net_bps is not None and s.net_bps >= NET_BUSY_BPS:
        out.append(f"network {s.net_bps / 1e6:.1f} MB/s")
    out += s.jobs or []
    out += [f"inhibitor: {i}" for i in s.inhibitors or []]
    return out


def steam_idle(s: Sample, window_s: float) -> bool:
    """Steam may be closed: no game, no download, nobody at the controls."""
    return (s.game is False and s.input_age_s >= window_s
            and s.net_bps is not None and s.net_bps < NET_BUSY_BPS)


def processes() -> list[tuple[str, str]]:
    """(comm, cmdline) of every process."""
    out = []
    for pid in filter(str.isdigit, os.listdir("/proc")):
        try:
            with open(f"/proc/{pid}/comm") as fh:
                comm = fh.read().strip()
            with open(f"/proc/{pid}/cmdline", "rb") as fh:
                cmd = fh.read().replace(b"\0", b" ").decode(errors="replace")
        except (FileNotFoundError, ProcessLookupError):
            continue  # it exited while we were looking
        out.append((comm, cmd))
    return out


def is_game(cmd: str) -> bool:
    """Steam wraps every game it launches in `reaper SteamLaunch AppId=N`."""
    return "SteamLaunch" in cmd and "AppId=" in cmd


JOBS = {
    # An open builder connection matters even while it is not using CPU: gromit
    # may be copying inputs, or between two builds.
    "nix build": lambda c, a: ("nix-daemon" in a and "--stdio" in a) or "nix-store --serve" in a,
    "file copy": lambda c, a: c in ("rsync", "scp", "sftp-server"),
    "switching system": lambda c, a: "switch-to-configuration" in a,
}


def is_radio(comm: str, cmd: str) -> bool:
    return comm == "ffmpeg" and "House radio" in cmd


def find_jobs(procs: list[tuple[str, str]]) -> list[str]:
    return [name for name, test in JOBS.items() if any(test(c, a) for c, a in procs)]


def run(*cmd: str, timeout: float = 60) -> subprocess.CompletedProcess[str]:
    return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, check=False)


def block_inhibitors() -> list[str]:
    r = run("systemd-inhibit", "--list", "--json=short", timeout=10)
    r.check_returncode()
    return [f"{i['who']} ({i['why']})" for i in json.loads(r.stdout or "[]")
            if i["mode"].startswith("block") and {"sleep", "idle"} & set(i["what"].split(":"))]


def is_human_input(path: str) -> bool:
    """False for the case's power and sleep buttons.

    The kernel sends an input event from "Power Button" every time the box
    wakes, whatever woke it (seen 2026-12-25), so counting it would make every
    wake look like a person.
    """
    try:
        with open(f"/sys/class/input/{os.path.basename(path)}/device/name") as fh:
            return fh.read().strip() not in ("Power Button", "Sleep Button")
    except OSError:
        return True


def active(unit: str) -> bool:
    return run("systemctl", "is-active", "--quiet", unit, timeout=10).returncode == 0


def suspended_s() -> float:
    """Total time this boot has spent asleep."""
    return time.clock_gettime(time.CLOCK_BOOTTIME) - time.clock_gettime(time.CLOCK_MONOTONIC)


class Power:
    def __init__(self, idle_min: float, grace_min: float, nic: str) -> None:
        self.window_s = idle_min * 60
        self.grace_s = grace_min * 60
        self.nic = nic
        now = time.monotonic()
        self.last_input = now
        self.last_person = now
        self.last_job = now
        # The last wake, and who had last used the box before it.
        self.woke_at = now
        self.person_before_wake = now
        self.retry_at = 0.0
        self.sleep_now = False
        self.deaf_until = 0.0
        self.awake_until = 0.0
        self.steam_seen = now
        self.steam_was_on = False
        self.slept = suspended_s()
        self.why: list[str] = ["just started"]
        self.sample = Sample()
        self._cpu: tuple[int, int] | None = None
        self._net: tuple[float, int] | None = None
        self._fds: dict[str, int] = {}
        self._meta: set[int] = set()
        self._steam_lock = threading.Lock()
        self._clock_lock = threading.RLock()

    # ── input ────────────────────────────────────────────────────────────────

    def scan_inputs(self) -> None:
        """Pick up devices that appeared since (gamepads, Remote Play's virtual ones)."""
        for path in glob.glob("/dev/input/event*"):
            if path not in self._fds and is_human_input(path):
                try:
                    self._fds[path] = os.open(path, os.O_RDONLY | os.O_NONBLOCK)
                except OSError as exc:
                    log.warning("cannot open %s: %s", path, exc)

    def watch_inputs(self, seconds: float) -> None:
        end = time.monotonic() + seconds
        while (left := end - time.monotonic()) > 0 and not self.sleep_now:
            # At most a second, so that a request to sleep is noticed promptly.
            ready, _, _ = select.select(list(self._fds.values()), [], [], min(left, 1))
            for fd in ready:
                try:
                    data = os.read(fd, EVENT.size * 64)
                except BlockingIOError:
                    continue
                except OSError:  # unplugged
                    os.close(fd)
                    self._fds = {p: f for p, f in self._fds.items() if f != fd}
                    continue
                if self.on_events(fd, data):
                    self.toggle()

    def on_events(self, fd: int, data: bytes) -> bool:
        """Note the activity; True when Super+G was pressed."""
        hotkey = False
        for off in range(0, len(data) - EVENT.size + 1, EVENT.size):
            _, _, etype, code, value = EVENT.unpack_from(data, off)
            now = time.monotonic()
            if etype in (EV_KEY, EV_REL, EV_ABS) and now >= self.deaf_until:
                if now - self.last_input > 300:
                    log.info("input again, from %s", next((p for p, f in self._fds.items() if f == fd), "?"))
                self.last_input = now
            if etype != EV_KEY:
                continue
            if code in KEY_META:
                (self._meta.add if value else self._meta.discard)(fd)
            elif code == KEY_G and value == 1 and fd in self._meta:
                hotkey = True
        return hotkey

    # ── sampling ─────────────────────────────────────────────────────────────

    def read_cpu(self) -> float:
        with open("/proc/stat") as fh:
            v = [int(x) for x in fh.readline().split()[1:9]]
        total, idle = sum(v), v[3] + v[4]
        prev, self._cpu = self._cpu, (total, idle)
        if prev is None or total == prev[0]:
            return 0.0
        return 1 - (idle - prev[1]) / (total - prev[0])

    def read_net(self) -> float:
        base = f"/sys/class/net/{self.nic}/statistics"
        total = 0
        for way in ("rx_bytes", "tx_bytes"):
            with open(f"{base}/{way}") as fh:
                total += int(fh.read())
        now = time.monotonic()
        prev, self._net = self._net, (now, total)
        return 0.0 if prev is None else max(0, total - prev[1]) / max(now - prev[0], 0.1)

    @staticmethod
    def terminal_age() -> float:
        """Seconds since a login terminal was typed in or printed to.

        Nix gives every build a terminal too, owned by a build user (uid 30001
        and up); those are not people.
        """
        ages = [1e9]
        now = time.time()
        for path in glob.glob("/dev/pts/[0-9]*"):
            try:
                st = os.stat(path)
            except FileNotFoundError:
                continue
            if FIRST_LOGIN_UID <= st.st_uid < FIRST_BUILD_UID:
                ages.append(now - max(st.st_atime, st.st_mtime))
        return min(ages)

    def take_sample(self) -> Sample:
        def attempt(what: str, fn):  # type: ignore[no-untyped-def]
            try:
                return fn()
            except Exception as exc:  # noqa: BLE001 - unreadable must mean "in use"
                log.warning("cannot read %s: %s", what, exc)
                return None

        procs = attempt("processes", processes)
        return Sample(
            cpu=attempt("cpu", self.read_cpu),
            net_bps=attempt("network", self.read_net),
            game=None if procs is None else any(is_game(a) for _, a in procs),
            radio=any(is_radio(c, a) for c, a in procs or []),
            jobs=None if procs is None else find_jobs(procs),
            inhibitors=attempt("inhibitors", block_inhibitors),
            input_age_s=time.monotonic() - self.last_input,
            terminal_age_s=self.terminal_age(),
        )

    # ── Steam ────────────────────────────────────────────────────────────────

    def steam(self, on: bool) -> bool:
        with self._steam_lock:
            if on:
                self.last_person = self.last_input = self.steam_seen = time.monotonic()
                self.sleep_now, self.deaf_until = False, 0.0
                if active(STEAM_UNIT):
                    return True
                log.info("starting Steam")
                r = run("systemctl", "start", STEAM_UNIT)
            else:
                log.info("stopping Steam")
                r = run("systemctl", "stop", STEAM_UNIT)
                # The session owned tty1; leave a login prompt, not a black screen.
                run("systemctl", "start", CONSOLE_UNIT)
            if r.returncode:
                log.error("systemctl: %s", r.stderr.strip())
            return r.returncode == 0

    def toggle(self) -> None:
        if active(STEAM_UNIT):
            self.finish()
        else:
            self.steam(True)

    def finish(self) -> bool:
        """The person is done: close Steam, then sleep as soon as no job needs us.

        Refused while a game is running, because closing Steam would kill it and
        lose whatever was not saved.
        """
        procs = processes()
        if any(is_game(a) for _, a in procs):
            log.info("a game is running: not closing Steam")
            return False
        if active(STEAM_UNIT):
            self.steam(False)
        busy = work(self.sample)
        now = time.monotonic()
        with self._clock_lock:
            # Forget the person, and do not take the keys being let go of for a
            # new one.
            self.last_person = now - self.window_s
            self.last_input = min(self.last_input, now - FRESH_S)
            self.deaf_until = now + 10
            self.awake_until = 0.0
        # A job keeps the box up until it ends, then its usual grace applies.
        self.sleep_now = not busy
        log.info("done for now: %s", "waiting for " + ", ".join(busy) if busy else "going to sleep")
        return True

    def tend_steam(self) -> None:
        if not active(STEAM_UNIT):
            self.steam_was_on = False
            if not active(CONSOLE_UNIT):
                run("systemctl", "start", CONSOLE_UNIT)
            return
        now = time.monotonic()
        if not self.steam_was_on:
            self.steam_was_on, self.steam_seen = True, now
        if any(c.startswith("gamescope") for c, _ in processes()):
            self.steam_seen = now
        if now - self.steam_seen > STEAM_START_GRACE_S:
            log.info("Steam has exited")
            self.steam(False)
        elif steam_idle(self.sample, self.window_s):
            log.info("Steam has been idle for %.0f min", self.window_s / 60)
            self.steam(False)

    # ── sleep ────────────────────────────────────────────────────────────────

    def suspend(self) -> bool:
        before = suspended_s()
        log.info("going to sleep")
        r = run("systemctl", "suspend")
        if r.returncode:
            log.error("suspend refused: %s", r.stderr.strip())
            return False
        # Returns once queued. The machine then stops, and the gap between the
        # two clocks says whether it really slept.
        for _ in range(60):
            time.sleep(1)
            if suspended_s() - before > 1:
                return True
        log.error("asked to suspend, but the machine never slept")
        return False

    def note_wake(self) -> None:
        with self._clock_lock:
            slept = suspended_s()
            if slept - self.slept > 1:
                log.info("woke after %.0f min asleep", (slept - self.slept) / 60)
                self.person_before_wake = self.last_person
                self.woke_at = self.last_person = self.last_job = time.monotonic()
                self._cpu = self._net = None
            self.slept = slept

    def woken_for_job(self) -> None:
        """gromit woke the box for a job: do not credit that wake to a person."""
        with self._clock_lock:
            self.note_wake()  # this can arrive before the main loop has noticed
            self.last_job = time.monotonic()
            # Anyone who has used it since the wake still counts.
            if self.last_person == self.woke_at:
                self.last_person = self.person_before_wake
                log.info("woken for a job")

    def person_here(self) -> None:
        with self._clock_lock:
            self.note_wake()
            self.last_person = time.monotonic()

    def sleep_at(self) -> float:
        return max(self.last_person + self.window_s, self.last_job + self.grace_s, self.retry_at)

    def step(self) -> None:
        self.note_wake()
        if self.sleep_now:
            self.sleep_now = False
            # Jobs only: CPU use right now is Steam closing.
            if not find_jobs(processes()) and self.suspend():
                self.note_wake()
                return
        self.scan_inputs()
        self.sample = self.take_sample()
        who, what = people(self.sample), work(self.sample)
        now = time.monotonic()
        if now < self.awake_until:
            what.append(f"held awake {(self.awake_until - now) / 60:.0f} min more")
        self.why = who + what
        with self._clock_lock:
            if who:
                self.last_person = now
            if what:
                self.last_job = now
        self.tend_steam()
        if now >= self.sleep_at():
            if self.suspend():
                self.note_wake()
            else:
                self.retry_at = time.monotonic() + self.window_s

    def status(self) -> dict[str, object]:
        now = time.monotonic()
        return {
            "in_use": self.why,
            "sleeps_in_min": round(max(0.0, self.sleep_at() - now) / 60, 1),
            "steam": active(STEAM_UNIT),
            "sample": asdict(self.sample),
        }


def handler(power: Power, allowed: set[str]) -> type[BaseHTTPRequestHandler]:
    class Handler(BaseHTTPRequestHandler):
        def reply(self, code: int, body: dict[str, object]) -> None:
            data = json.dumps(body).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def ok(self) -> bool:
            # The header keeps a web page open in a browser here from calling
            # this: a cross-site request carrying it needs a preflight, which
            # this server does not answer.
            if self.client_address[0] not in allowed:
                self.reply(403, {"error": "not allowed from here"})
            elif self.command == "POST" and not self.headers.get("X-Homelab"):
                self.reply(403, {"error": "missing X-Homelab header"})
            else:
                return True
            return False

        def do_GET(self) -> None:
            if self.ok():
                if self.path == "/status":
                    self.reply(200, power.status())
                else:
                    self.reply(404, {"error": "no such path"})

        def do_POST(self) -> None:
            if not self.ok():
                return
            what = self.path.strip("/").split("/")
            if what in (["steam", "on"], ["steam", "off"]):
                done = power.steam(what[1] == "on")
                self.reply(200 if done else 500, {"steam": what[1], "ok": done})
            elif len(what) == 2 and what[0] == "awake" and what[1].isdigit():
                minutes = int(what[1])
                power.awake_until = time.monotonic() + minutes * 60
                self.reply(200, {"awake_min": minutes})
            elif what == ["done"]:
                done = power.finish()
                self.reply(200 if done else 409,
                           {"ok": done} if done else {"error": "a game is running"})
            elif what == ["woken-for-job"]:
                power.woken_for_job()
                self.reply(200, {"ok": True})
            elif what == ["person"]:
                power.person_here()
                self.reply(200, {"ok": True})
            elif what == ["sleep"]:
                # Reply first: the connection does not survive the suspend.
                self.reply(200, {"sleeping": True})
                threading.Thread(target=power.suspend, daemon=True).start()
            else:
                self.reply(404, {"error": "no such path"})

        def log_message(self, fmt: str, *args: object) -> None:
            if self.command != "GET":
                log.info("%s %s", self.client_address[0], fmt % args)

    return Handler


def main() -> int:
    logging.basicConfig(level=logging.INFO, format="%(message)s", stream=sys.stderr)
    power = Power(float(os.environ["POWER_IDLE_MIN"]), float(os.environ["POWER_JOB_GRACE_MIN"]),
                  os.environ["POWER_NIC"])
    allowed = {"127.0.0.1"} | set(filter(None, os.environ.get("POWER_ALLOW", "").split(",")))
    server = ThreadingHTTPServer(("0.0.0.0", int(os.environ["POWER_PORT"])), handler(power, allowed))
    threading.Thread(target=server.serve_forever, daemon=True).start()
    log.info("sleeping %g min after a person, %g min after a job",
             power.window_s / 60, power.grace_s / 60)
    while True:
        power.step()
        power.watch_inputs(SAMPLE_S)


if __name__ == "__main__":
    raise SystemExit(main())
