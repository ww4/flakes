"""house-dashboard: the page and its three read-only JSON feeds.

  /api/now    the latest watts, temperatures and states
  /api/day    the last 24 h in 5-minute steps, plus energy since midnight
  /api/month  daily utility kWh from owen-usage, this year and last

Everything comes from Prometheus (Home Assistant's exporter, scraped every
15 s) and owen-usage's JSON, both on loopback. No Home Assistant token, and
nothing here can control a device. No timers: Prometheus is only queried when
somebody has the page open, and answers are cached between viewers.
"""
from __future__ import annotations

import gzip
import json
import logging
import mimetypes
import os
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from collections.abc import Callable
from datetime import datetime, timedelta
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any
from zoneinfo import ZoneInfo

PORT = int(os.environ.get("HOUSE_DASHBOARD_PORT", "9211"))
WEB = Path(os.environ["HOUSE_DASHBOARD_WEB"]).resolve()
PROM = os.environ.get("HOUSE_DASHBOARD_PROMETHEUS", "http://127.0.0.1:9090")
OWEN = os.environ.get("HOUSE_DASHBOARD_OWEN", "http://127.0.0.1:9208")
ROKU = os.environ.get("HOUSE_DASHBOARD_ROKU", "http://127.0.0.1:8793")
RATE = float(os.environ.get("HOUSE_DASHBOARD_RATE", "0.124"))
STEP = 300
# Named, not the process's TZ: with no zone files in reach TZ silently means
# UTC, and "today" then starts at 7 PM. ZoneInfo raises at startup instead.
ZONE = ZoneInfo(os.environ.get("HOUSE_DASHBOARD_ZONE", "America/New_York"))

log = logging.getLogger("house-dashboard")
Json = dict[str, Any]


def fetch(url: str, timeout: float = 15) -> Any:
    with urllib.request.urlopen(url, timeout=timeout) as r:
        return json.load(r)


def prom(path: str, **params: str | int) -> list[Json]:
    body = fetch(f"{PROM}/api/v1/{path}?{urllib.parse.urlencode(params)}")
    if body.get("status") != "success":
        raise RuntimeError(f"prometheus: {body.get('error')}")
    return body["data"]["result"]


def short(metric: Json, suffix: str) -> str:
    """sensor.living_room_minisplit_power -> living_room_minisplit"""
    return metric["entity"].split(".", 1)[1].removesuffix(suffix)


def fahrenheit(c: str | float) -> float:
    return round(float(c) * 9 / 5 + 32, 1)


POWER = 'homeassistant_sensor_power_w{entity=~".+_power"}'
TEMP = 'homeassistant_sensor_temperature_celsius{entity=~".+_thermometer_temperature"}'
MODE = 'homeassistant_climate_mode{entity="climate.living_room_mini_split"}'


def tv_playing() -> bool | None:
    """Is the Roku playing something? None if it can't be asked: the TV is
    decoration here, so a Roku off the network must not break the page."""
    try:
        return bool(fetch(f"{ROKU}/player", timeout=3).get("playing"))
    except (OSError, ValueError) as e:
        log.info("roku: %r", e)
        return None


# The stove's elements, told apart by watts. All are plain resistance, so their
# watts corrected to 240 V repeat within 1% from day to day. Measured
# 2026-12-13..24 (19 sessions): small burner 1,425-1,445, large burner
# 2,465-2,480 (100 more while cold), oven at temperature 3,247-3,259, oven
# preheating 3,685-3,754. The two small and the two large burners have NOT been
# told apart yet: "small" and "large" are drawn on the front ones, the ones
# that get used (Chris: the big one is front right).
ELEMENTS = {"small": 1440, "large": 2472, "oven": 3252, "preheat": 3715}
STOVE_SETS = [
    (sum(ELEMENTS[e.rstrip("2")] for e in c), c) for c in (
        ("small",), ("large",), ("oven",), ("preheat",), ("small", "small2"), ("small", "large"), ("oven", "small"),
        ("large", "large2"), ("preheat", "small"), ("oven", "large"), ("preheat", "large"), ("oven", "small", "large"),
        ("preheat", "small", "large"))]


def stove_elements(watts: float, volts: float) -> tuple[str, ...]:
    """Which elements draw this much. Empty when off, or when no combination is
    within 5%: a poll that caught an element switching reads a partial value."""
    if watts < 900:
        return ()
    w = watts * (120 / volts) ** 2
    total, best = min(STOVE_SETS, key=lambda c: abs(c[0] - w))
    return best if abs(total - w) <= 0.05 * total else ()


def stove(start: int, end: int, bucket: int) -> list[dict[str, float]]:
    """Share of the time each element was on, per bucket. The thermostat and the
    burner knobs switch the elements every 15-60 s, so this needs the raw 15 s
    readings, not averages."""
    def points(query: str, step: int) -> dict[int, float]:
        out: dict[int, float] = {}
        for t in range(start, end + 1, 86400):  # Prometheus caps a query at 11,000 points
            for r in prom("query_range", query=query, start=t, end=min(t + 86400 - step, end), step=step):
                out.update((int(ts), float(v)) for ts, v in r["values"])
        return out
    watts = points('homeassistant_sensor_power_w{entity="sensor.stove_power"}', 15)
    volts = points('refoss_voltage_volts{circuit="stove"}', 60)
    seen = {t: stove_elements(w, volts.get(start + (t - start) // 60 * 60) or 121.0) for t, w in watts.items()}
    out: list[dict[str, float]] = [{} for _ in range((end - start) // bucket + 1)]
    for t, on in seen.items():
        if on == ("small", "large"):
            # 3,912 W is close to a cold preheat (3,715 and up to 3,850). With
            # the oven in use and neither burner seen alone, it is the preheat.
            near = {seen.get(t + d) for d in range(-120, 121, 15)}
            if near & {("oven",), ("preheat",)} and not near & {("small",), ("large",)}:
                on = ("preheat",)
        for e in on:
            b = out[(t - start) // bucket]
            b[e] = round(b.get(e, 0) + 15 / bucket, 3)
    return out


# The overhead lights on breaker R12 share one clamp. Chris switched each one
# off and on by itself on 2026-12-24 while it was read every 5 s, then the
# bathroom exhaust fan. "other" was on
# that circuit the same afternoon until 15:14 and has not been identified.
LIGHTS = {"sink": 21.4, "kitchen": 16.5, "bathroom": 9.0, "bedroom": 18.1, "fan": 23.0, "other": 44.5}
RARE = 1 << list(LIGHTS).index("other")  # costs more to assume: it equals the fan plus the sink light
LIGHTS_BASE = 1.2  # left over with all of them accounted for: 0.7 settled, 1.7 just after a switch
LIGHT_SETS = [(LIGHTS_BASE + sum(LIGHTS[k] for i, k in enumerate(LIGHTS) if n >> i & 1), n) for n in range(2 ** len(LIGHTS))]


def lights(start: int, end: int) -> list[tuple[int, int, tuple[str, ...]]]:
    """(from, to, lights on), oldest first.

    One level is not always enough: the kitchen's and the bedroom's four-bulb
    lights are 1.6 W apart, and a light draws up to 1 W extra for its first
    minute. So this looks for the cheapest story over the whole stretch, where
    it costs something to be off from a level and something to flip a switch
    (a small Viterbi search over the combinations)."""
    found = prom("query_range", query='homeassistant_sensor_power_w{entity="sensor.overhead_lights_power"}', start=start, end=end, step=15)
    if not found:
        return []
    runs: list[list[float]] = []  # [from, to, mean, readings]
    for ts, v in found[0]["values"]:
        t, w = int(ts), float(v)
        if runs and abs(w - runs[-1][2]) < 0.8 and t - runs[-1][1] <= 60:
            r = runs[-1]
            r[1], r[2], r[3] = t, r[2] + (w - r[2]) / (r[3] + 1), r[3] + 1
        else:
            runs.append([t, t, w, 1])
    flip = [[2.0 * (a ^ b).bit_count() + (4.0 if (a ^ b) & RARE else 0) for b in range(len(LIGHT_SETS))] for a in range(len(LIGHT_SETS))]
    cost, back = [0.0] * len(LIGHT_SETS), []
    for _, _, w, n in runs:
        came = [min(range(len(cost)), key=lambda a: cost[a] + flip[a][b]) for b in range(len(cost))]
        # one reading may have caught a switch halfway, so it counts for little
        cost = [cost[came[b]] + flip[came[b]][b] + min(((w - total) / 0.7) ** 2, 12 if n == 1 else 40) * min(n, 4) / 2 for total, b in LIGHT_SETS]
        back.append(came)
    state, states = min(range(len(cost)), key=cost.__getitem__), []
    for came in reversed(back):
        states.append(state)
        state = came[state]
    return [(int(r[0]), int(r[1]), tuple(k for i, k in enumerate(LIGHTS) if n >> i & 1)) for r, n in zip(runs, reversed(states))]


def lights_by_step(start: int, end: int, step: int) -> list[list[str]]:
    """What was on at each step of the day (what held longest in it)."""
    held: list[dict[tuple[str, ...], int]] = [{} for _ in range((end - start) // step + 1)]
    for a, z, on in lights(start, end):
        for t in range(a, z + 15, 15):
            if t <= end:
                h = held[(t - start) // step]
                h[on] = h.get(on, 0) + 1
    return [list(max(h, key=h.__getitem__)) if h else [] for h in held]


def now() -> Json:
    t = time.time()
    states = prom("query", query="homeassistant_binary_sensor_state")
    sun = {short(r["metric"], ""): float(r["value"][1])
           for r in prom("query", query='homeassistant_sensor_timestamp_seconds{entity=~"sensor.sun_next_(rising|setting)"}')}
    age = prom("query", query='time() - timestamp(homeassistant_sensor_power_w{entity="sensor.house_power"})')
    target = prom("query", query='homeassistant_climate_target_temperature_celsius{entity="climate.living_room_mini_split"}')
    mode = prom("query", query=f"{MODE} == 1")
    return {
        "t": t,
        "age": float(age[0]["value"][1]) if age else None,
        "watts": {short(r["metric"], "_power"): float(r["value"][1]) for r in prom("query", query=POWER)},
        "temps": {short(r["metric"], "_thermometer_temperature"): fahrenheit(r["value"][1]) for r in prom("query", query=TEMP)},
        "humidity": {short(r["metric"], "_thermometer_humidity"): float(r["value"][1])
                     for r in prom("query", query='homeassistant_sensor_humidity_percent{entity=~".+_thermometer_humidity"}')},
        "on": [short(r["metric"], "") for r in states if r["value"][1] == "1"],
        # The last two minutes: an element between its on cycles is still in use.
        "stove": stove(int(t) - 120, int(t), 121)[0],
        "lights": list(lit[-1][2]) if (lit := lights(int(t) - 43200, int(t))) and t - lit[-1][1] < 120 else [],
        "tv": tv_playing(),
        "setpoint": fahrenheit(target[0]["value"][1]) if target else None,
        "mode": mode[0]["metric"]["mode"] if mode else None,
        "sunrise": sun.get("sun_next_rising"),
        "sunset": sun.get("sun_next_setting"),
    }


def day() -> Json:
    end = int(time.time()) // STEP * STEP
    start = end - 86400
    n = 86400 // STEP + 1

    def series(query: str, suffix: str, conv: Callable[[str], float]) -> dict[str, list[float | None]]:
        out: dict[str, list[float | None]] = {}
        for r in prom("query_range", query=query, start=start, end=end, step=STEP):
            row: list[float | None] = [None] * n
            for ts, v in r["values"]:
                row[round((ts - start) / STEP)] = conv(v)
            out[short(r["metric"], suffix)] = row
        return out

    midnight = datetime.now(ZONE).replace(hour=0, minute=0, second=0, microsecond=0)
    since = max(60, int(time.time() - midnight.timestamp()))
    energy = {short(r["metric"], "_energy"): round(float(r["value"][1]), 3)
              for r in prom("query", query=f'increase(homeassistant_sensor_energy_kwh{{entity=~".+_energy"}}[{since}s])')}
    return {
        "start": start,
        "step": STEP,
        "midnight": midnight.timestamp(),
        "rate": RATE,
        # The mean of each 5-minute bucket, so short loads (kettle, toaster)
        # keep their true energy instead of being hit or missed.
        "watts": series(f"avg_over_time({POWER}[{STEP}s])", "_power", lambda v: round(float(v), 1)),
        "temps": series(TEMP, "_thermometer_temperature", fahrenheit),
        "stove": stove(start, end, STEP),
        "lights": lights_by_step(start, end, STEP),
        "cooling": next(iter(series(MODE.replace("}", ',mode="cool"}'), "", float).values()), None),
        "stereo": next(iter(series('homeassistant_binary_sensor_state{entity="binary_sensor.stereo_on"}', "", float).values()), None),
        "today": energy,
    }


def month() -> Json:
    rows = {r["date"]: r for r in fetch(f"{OWEN}/daily.json")}

    def kwh(d: str) -> float | None:
        r = rows.get(d)
        # The portal lists the newest day as 0 kWh with no meter reading
        # until the co-op posts it: that is "not in yet", not a zero day.
        if not r or r.get("blank") or (r["kwh"] == 0 and r.get("end_reading") is None):
            return None
        return r["kwh"]

    today = datetime.now(ZONE).date()
    days = []
    for i in range(30, 0, -1):
        d = today - timedelta(days=i)
        r = rows.get(d.isoformat()) or {}
        days.append({
            "date": d.isoformat(),
            "kwh": kwh(d.isoformat()),
            # 364 days back: the same weekday last year.
            "last_year": kwh((d - timedelta(days=364)).isoformat()),
            "temp": r.get("temp_avg_f"),
        })
    return {"rate": RATE, "days": days}


class Cache:
    """One upstream query per feed at a time; everyone else reuses its answer."""

    def __init__(self, fn: Callable[[], Json], ttl: float) -> None:
        self.fn, self.ttl = fn, ttl
        self.lock = threading.Lock()
        self.at = 0.0
        self.body = b""

    def get(self) -> bytes:
        with self.lock:
            if time.monotonic() - self.at > self.ttl or not self.body:
                self.body = json.dumps(self.fn(), separators=(",", ":")).encode()
                self.at = time.monotonic()
            return self.body


FEEDS = {"/api/now": Cache(now, 5), "/api/day": Cache(day, 60), "/api/month": Cache(month, 900)}


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def send(self, code: int, body: bytes, ctype: str) -> None:
        self.send_response(code)
        if len(body) > 1000 and "gzip" in self.headers.get("Accept-Encoding", "") and "woff" not in ctype:
            body = gzip.compress(body, 5)
            self.send_header("Content-Encoding", "gzip")
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        # Store files carry a 1970 mtime, which browsers would cache for years.
        self.send_header("Cache-Control", "no-cache")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def do_GET(self) -> None:
        path = urllib.parse.urlsplit(self.path).path
        if path in FEEDS:
            try:
                self.send(200, FEEDS[path].get(), "application/json")
            except (OSError, RuntimeError, KeyError, ValueError) as e:
                log.error("%s: %r", path, e)
                self.send(502, json.dumps({"error": f"{type(e).__name__}: {e}"}).encode(), "application/json")
            return
        f = (WEB / ("index.html" if path == "/" else path.lstrip("/"))).absolute()
        if ".." in path or f.parent != WEB or not f.is_file():
            self.send(404, b"not found\n", "text/plain")
            return
        self.send(200, f.read_bytes(), mimetypes.guess_type(f.name)[0] or "application/octet-stream")

    do_HEAD = do_GET

    def log_message(self, format: str, *args: Any) -> None:
        pass


if __name__ == "__main__":
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(message)s")
    mimetypes.add_type("font/woff2", ".woff2")
    mimetypes.add_type("text/javascript", ".js")
    log.info("listening on 127.0.0.1:%d", PORT)
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
