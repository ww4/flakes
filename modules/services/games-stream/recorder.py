"""Keeps the last 20 minutes of each game's sound, to find what pops.

TEMPORARY diagnostic, on Chris's OK of 2026-12-29. Records only what a game
plays (the monitor of its own sound output), never a microphone. Not recorded
while a game is frozen. One FLAC file a minute, named by its start time:

  /rec/<game>/2026-12-29_17-52-03.flac
  /rec/<game>/notes.log   per file: length, peak, clipped samples, machine load

Usage: recorder.py DIR ZONE FILES_PER_GAME MAX_BYTES (parec and flac on PATH).
Runs at idle priority, so it loses its own recording before it takes time from a
game. Started by launcher.py, and shares nothing else with it.
"""
import array
import os
import signal
import subprocess
import sys
import threading
import time
from pathlib import Path

DIR, KEEP, MAX = Path(sys.argv[1]), int(sys.argv[3]), int(sys.argv[4])
os.environ["TZ"] = sys.argv[2]
time.tzset()
RATE = 48000
SECOND = RATE * 4  # 16 bit, two channels


def games():
    """{game: (its PULSE_SERVER, frozen?)} for every running game."""
    out = {}
    for p in Path("/proc").glob("[0-9]*"):
        try:
            env = dict(x.split(b"=", 1) for x in (p / "environ").read_bytes().split(b"\0") if b"=" in x)
            if env.get(b"GAMES_ROLE") != b"game" or b"PULSE_SERVER" not in env:
                continue
            state = (p / "stat").read_text().rpartition(")")[2].split()[0]
        except OSError:
            continue
        gid = env[b"GAMES_ID"].decode()
        out[gid] = (env[b"PULSE_SERVER"].decode(), state == "T" or out.get(gid, ("", False))[1])
    return out


def trim(d):
    for f in sorted(d.glob("*.flac"))[:-KEEP]:
        f.unlink()
    every = sorted(DIR.glob("*/*.flac"), key=lambda f: f.name)
    size = sum(f.stat().st_size for f in every)
    while size > MAX and every:
        f = every.pop(0)
        size -= f.stat().st_size
        f.unlink()


def load():
    try:
        psi = Path("/proc/pressure/cpu").read_text().split()[2]  # avg60 of "some"
    except (OSError, IndexError):
        psi = "avg60=?"
    return f"load {os.getloadavg()[0]:.1f} cpu-wait {psi}"


class Recorder(threading.Thread):
    def __init__(self, gid, server):
        super().__init__(daemon=True)
        self.d = DIR / gid
        self.d.mkdir(exist_ok=True)
        # A long latency: the sound arrives twice a second, not 100 times.
        self.src = subprocess.Popen(
            ["parec", "--device=output.monitor", "--raw", "--format=s16le", f"--rate={RATE}",
             "--channels=2", "--latency-msec=500", "--client-name=recorder"],
            stdout=subprocess.PIPE, env=dict(os.environ, PULSE_SERVER=server))
        self.start()

    def run(self):
        while self.minute():
            trim(self.d)
        self.src.wait()

    def minute(self):
        b = self.src.stdout.read(SECOND)
        if not b:
            return False
        name = time.strftime("%Y-%m-%d_%H-%M-%S", time.localtime(time.time() - 1))
        enc = subprocess.Popen(
            ["flac", "-1", "--silent", "--force-raw-format", "--endian=little", "--sign=signed", "--channels=2",
             "--bps=16", f"--sample-rate={RATE}", "-", "-o", str(self.d / f"{name}.flac")], stdin=subprocess.PIPE)
        n = clipped = peak = 0
        loud = []
        while b:
            enc.stdin.write(b)
            a = array.array("h", b[:len(b) // 2 * 2])
            c = a.count(32767) + a.count(-32768)
            if c:
                loud.append(f"{n}s:{c}")
            clipped += c
            peak = max(peak, max(a), -min(a))
            n += 1
            if n == 60:
                break
            b = self.src.stdout.read(SECOND)
        enc.stdin.close()
        enc.wait()
        with (self.d / "notes.log").open("a") as f:
            f.write(f"{name} {n}s peak {peak / 32768:.3f} clipped {clipped} {load()} {' '.join(loud)}\n")
        return bool(b)

    def stop(self):
        self.src.terminate()


def main():
    os.umask(0o027)
    os.sched_setscheduler(0, os.SCHED_IDLE, os.sched_param(0))
    os.nice(19)

    def quit_(*_):
        raise SystemExit

    signal.signal(signal.SIGTERM, quit_)
    running = {}
    try:
        while True:
            now = {g: s for g, (s, frozen) in games().items() if not frozen}
            for g, r in list(running.items()):
                if g not in now or not r.is_alive():
                    r.stop()
                    del running[g]
            for g, s in now.items():
                if g not in running:
                    running[g] = Recorder(g, s)
            time.sleep(2)
    finally:
        for r in running.values():
            r.stop()
        for r in running.values():
            r.join(3)


main()
