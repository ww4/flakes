"""house-dashboard: the page and its three read-only JSON feeds.

  /api/now    the latest watts, temperatures and states
  /api/day    the last 24 h in 5-minute steps, plus energy since midnight;
              with ?date=YYYY-MM-DD, that whole day from midnight to midnight
  /api/month  daily utility kWh from owen-usage, this year and last
  /api/months the same by calendar month, as far back as the portal goes
  /api/used   ?month=YYYY-MM: energy by appliance over that month
  /api/lights which lights are on, for Home Assistant (default.nix)

Everything comes from Prometheus (Home Assistant's exporter, scraped every
15 s) and owen-usage's JSON, both on loopback. No Home Assistant token, and
nothing here can control a device. No timers: Prometheus is only queried when
somebody has the page open, or Home Assistant asks for the lights, and answers
are cached between viewers.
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
from datetime import date, datetime, timedelta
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


# What shares the clamp on breaker R12: watts and reactive power (var). Chris
# switched each one off and on by itself on 2026-12-24 while it was read every
# 5 s. The kitchen and master ceiling lights are the same four-bulb fixture, so
# neither number tells them apart: 1.6 W is less than a dim bathroom light adds.
# Chris's rule decides: when in doubt it is the kitchen, which is on most of the
# time; the master's is rarely used. So the master's on with the kitchen's off is
# priced as unlikely, and by itself it can be shown as the kitchen's. On top of
# the kitchen's it is still clear.
LOADS: dict[str, tuple[float, float]] = {
    "sink": (21.4, 2.1), "kitchen": (16.5, 10.0), "bedroom": (18.1, 8.0), "fan": (22.9, 5.7),
    # bathroom: over the tub (on a dimmer), two lights in the fan, three bulbs over the sink
    "tub": (9.0, 0.5), "toilet": (11.3, 0.0), "vanity": (8.2, 0.0), "night": (2.2, 0.0),
    "tub dimmed": (4.5, 0.5),  # stands for anything from 1.5 to 7.5 W
}
BATHROOM = ("tub", "toilet", "vanity", "night", "tub dimmed")
BASE = 1.0  # left over with all of them accounted for: 0.5 settled, 1.7 just after a switch
NAMES = list(LOADS)
KITCHEN, MASTER = (1 << NAMES.index(n) for n in ("kitchen", "bedroom"))
DIM = 1 << NAMES.index("tub dimmed")
# What a switch costs. Chris: rather one light than several at once, and rather a
# dim bathroom and bedroom and a bright kitchen.
FLIP = [{"tub dimmed": 5.0, "sink": 2.0, "kitchen": 2.0, "night": 2.0, "fan": 2.3}.get(n, 2.5) for n in NAMES]
AT_ONCE = 1.5  # on top, for each switch after the first in the same moment
STATES = [n for n in range(2 ** len(NAMES)) if not (n & DIM and n >> NAMES.index("tub") & 1)]
TOTALS = {n: tuple(sum(LOADS[k][x] for i, k in enumerate(NAMES) if n >> i & 1) for x in (0, 1)) for n in STATES}


def stretches(entity: str, start: int, end: int) -> list[list[float]]:
    """The 15 s readings as [from, to, mean watts, readings], split where they step."""
    found = prom("query_range", query=f'homeassistant_sensor_power_w{{entity="{entity}"}}', start=start, end=end, step=15)
    runs: list[list[float]] = []
    for ts, v in found[0]["values"] if found else []:
        t, w = int(ts), float(v)
        if runs and abs(w - runs[-1][2]) < 0.8 and t - runs[-1][1] <= 60:
            r = runs[-1]
            r[1], r[2], r[3] = t, r[2] + (w - r[2]) / (r[3] + 1), r[3] + 1
        else:
            runs.append([t, t, w, 1])
    return runs


# The other lighting circuit, L5: seven identical LED cans on clamp B5, switched
# one group at a time by Chris on 2026-12-24. Two in the laundry room (24.9 W),
# three in the dining room on a dimmer (38.4 W, about 15 as usually set, 7.6 at
# the lowest), two in the mudroom (25.9 W). The two pairs can't be told apart, so
# Chris's rule decides: one pair is the laundry room, which is on nearly all
# day, and a second pair on top of it is the mudroom.
CANS = {"laundry": 24.9, "mudroom": 25.9, "dining": 38.4}
DIMMER = [0.0] + [6.4 + 1.6 * i for i in range(20)] + [CANS["dining"]]
CAN_STATES = [(pairs, d) for pairs in (0, 1, 2) for d in DIMMER]


def can_lights(start: int, end: int) -> list[tuple[int, int, dict[str, float]]]:
    """(from, to, {room: watts}), oldest first. Like lights(): the cheapest
    story over the stretch, because a dimmer can also land on a pair's 25 W."""
    def move(a: tuple[int, float], b: tuple[int, float]) -> float:
        c = 3.0 * abs(a[0] - b[0])
        if a[0] == b[0] and a[1] and b[1] and abs(a[1] - b[1]) < 2.5:
            c += 0.2 if a[1] != b[1] else 0.0  # the dimmed cans drift by a watt or so by themselves
        elif a[1] != b[1]:
            c += 2.5 + (2.0 if 22 < b[1] < 29 or 22 < abs(a[1] - b[1]) < 29 else 0.0)
        return c

    def fit(s: tuple[int, float], w: float, readings: float) -> float:
        want = (0, CANS["laundry"], CANS["laundry"] + CANS["mudroom"])[s[0]] + s[1]
        off = max(0.0, abs(w - want) - 0.8) / 0.7
        return min(off ** 2, 16 if readings == 1 else 60) * min(readings, 4) / 2

    runs = stretches("sensor.north_lights_power", start, end)
    moves = {b: [(a, move(a, b)) for a in CAN_STATES] for b in CAN_STATES} if runs else {}
    # At the start of the stretch the laundry room is likelier on than off.
    cost, back = {s: min(move((0, 0.0), s) + 1.0, move((1, 0.0), s)) for s in CAN_STATES}, []
    for _, _, w, readings in runs:
        came = {b: min(moves[b], key=lambda x: cost[x[0]] + x[1]) for b in CAN_STATES}
        cost = {b: cost[a] + c + fit(b, w, readings) for b, (a, c) in came.items()}
        back.append(came)
    s, states = min(cost, key=cost.__getitem__), []
    for came in reversed(back):
        states.append(s)
        s = came[s][0]
    out = []
    for (a, z, w, _), (pairs, d) in zip(runs, reversed(states)):
        on = {room: CANS[room] for room in ("laundry", "mudroom")[:pairs]}
        if d:
            on["dining"] = round(max(3.0, min(CANS["dining"], w - sum(on.values()))), 1)
        out.append((int(a), int(z), on))
    return out


def lights(start: int, end: int) -> list[tuple[int, int, dict[str, float]]]:
    """(from, to, {what is on: watts}), oldest first; the bathroom's lights are
    added up as "bathroom", because some of them are under 1 W apart.

    One reading is not always enough: the kitchen's and the bedroom's four-bulb
    lights are 1.6 W apart, and a light draws up to 1 W extra for its first
    minute. So this looks for the cheapest story over the whole stretch, where
    it costs something to be off from a level and something to flip a switch
    (a Viterbi search over every combination)."""
    runs = stretches("sensor.overhead_lights_power", start, end)
    if not runs:
        return []
    for before, r, after in zip(runs, runs[1:], runs[2:]):
        # One reading on the way from one level to the next may have caught a
        # switch halfway, so it says little (22:04 on 2026-12-24: 20, 30.6, 43 W).
        if r[3] == 1 and min(before[2], after[2]) + 1 < r[2] < max(before[2], after[2]) - 1:
            r[3] = 0.3

    # Reactive power is only stored once a minute, so short stretches have none.
    raw: dict[int, dict[str, float]] = {}
    for name in ("power_watts", "current_amps", "voltage_volts"):
        for r in prom("query_range", query=f'max by () (refoss_{name}{{port="b6"}})', start=start, end=end, step=60):
            for ts, v in r["values"]:
                raw.setdefault(int(ts), {})[name] = float(v)
    var = {t: (p["power_watts"], max(0.0, (p["current_amps"] * p["voltage_volts"]) ** 2 - p["power_watts"] ** 2) ** 0.5)
           for t, p in raw.items() if len(p) == 3}

    def fit(n: int, w: float, q: float | None, readings: float) -> float:
        want, want_q = TOTALS[n]
        off = w - BASE - want
        # A light draws up to 2 W extra for its first minutes, so a bit too much
        # is easier to believe than too little.
        off = max(0.0, abs(off) - (3.0 if n & DIM else 0.5)) / (2 if off > 0 and readings < 80 else 1)
        # one reading may have caught a switch halfway, so it counts for little
        c = min((off / 0.7) ** 2, 16 if readings <= 1 else 40) * min(readings, 4) / 2
        c += 4.0 if n & MASTER and not n & KITCHEN else 0.0
        return c + (0.0 if q is None else min(((q - want_q) / 2.5) ** 2, 10))

    # Start from the simplest explanation of the first level. The kitchen's
    # ceiling light is on most of the time, so that one comes free.
    cost, back = {n: 1.0 * (not n & KITCHEN) + sum(p for i, p in enumerate(FLIP) if n >> i & 1 and 1 << i != KITCHEN) for n in STATES}, []
    for a, z, w, readings in runs:
        qs = [q for t, (seen, q) in var.items() if a <= t <= z and abs(seen - w) < 1]
        came = {n: n for n in STATES}
        for i, price in enumerate(p + AT_ONCE for p in FLIP):  # one switch at a time covers every set of flips
            bit = 1 << i
            better = {n: n ^ bit for n in STATES if n ^ bit in cost and cost[n ^ bit] + price < cost[n]}
            cost, came = ({n: cost[better[n]] + price if n in better else cost[n] for n in STATES},
                          {n: came[better.get(n, n)] for n in STATES})
        q = sum(qs) / len(qs) if qs else None
        cost = {n: cost[n] - AT_ONCE * (came[n] != n) + fit(n, w, q, readings) for n in STATES}
        back.append(came)
    n, states = min(cost, key=cost.__getitem__), []
    for came in reversed(back):
        states.append(n)
        n = came[n]
    out = []
    for (a, z, w, _), n in zip(runs, reversed(states)):
        on = {k: LOADS[k][0] for i, k in enumerate(NAMES) if n >> i & 1}
        bath = [on.pop(k) for k in BATHROOM if k in on]
        left = round(w - BASE - sum(on.values()), 1)
        if bath and left >= 1.3:  # what is left of the reading, so a dimmed light shows as dim
            on["bathroom"] = left
        out.append((int(a), int(z), on))
    return out


def lights_by_step(start: int, end: int, step: int) -> list[dict[str, float]]:
    """What was on at each step of the day (what held longest in it)."""
    out: list[dict[str, float]] = [{} for _ in range((end - start) // step + 1)]
    for circuit in (lights, can_lights):
        held = [0] * len(out)
        best: list[dict[str, float]] = [{} for _ in out]
        for a, z, on in circuit(start, end):
            for i in range(max(0, (a - start) // step), min(len(out) - 1, (z - start) // step) + 1):
                for_s = min(z + 15, start + (i + 1) * step) - max(a, start + i * step)
                if for_s > held[i]:
                    held[i], best[i] = for_s, on
        for i, on in enumerate(best):
            out[i] = {**out[i], **on}
    return out


def lights_now(t: int, circuit: Callable[[int, int], list[tuple[int, int, dict[str, float]]]]) -> dict[str, float] | None:
    """What is on right now, or None without a reading in the last two minutes."""
    seen = circuit(t - 14400, t)
    return seen[-1][2] if seen and t - seen[-1][1] < 120 else None


def steady(entity: str, tell: Callable[[float], bool | None], start: int, end: int) -> list[tuple[int, int, bool | None]]:
    """(from, to, on) for one light on a circuit with other things. `tell` says
    on, off, or None when the reading is hidden by something bigger; then the
    state from just before counts. A level has to last two readings."""
    out: list[tuple[int, int, bool | None]] = []
    was: bool | None = None
    for a, z, w, readings in stretches(entity, start, end):
        now_on = tell(w) if readings >= 2 else None
        was = was if now_on is None else now_on
        out.append((int(a), int(z), was))
    return out


def tree_season(t: float) -> bool:
    d = datetime.fromtimestamp(t, ZONE)
    return (d.month, d.day) >= (11, 25) or (d.month, d.day) <= (1, 10)


TREE_WATTS = 220.0  # measured 2026-12-24, on no clamp: a step on the right-hand main
# Each light: where it is read, and what its reading means (2026-12-24).
STEADY: dict[str, tuple[str, Callable[[float], bool | None]]] = {
    # The vent hood's own light, 5 to 7 W on the hood's outlet, under 3 W off. The
    # fan and the griddle hide it. (app.js has the same rule for the replay.)
    "hood": ("sensor.oven_outlet_right_power", lambda w: None if w >= 30 else w >= 4),
    # The two sconces over the master bed, 3.2 W together on top of 8.7 W that
    # never goes off (the freezer's Inkbird is part of it). It was 11.6 W until
    # Chris unplugged a VCR (2.9 W) at 19:48 on 2026-12-24: anything small and
    # always on that is added or removed here moves the line between on and off.
    # The mudroom freezer (+86 W) and chargers hide them.
    "sconces": ("sensor.master_bath_outlets_power", lambda w: None if w >= 15 else w >= 10.3),
    # The Christmas tree, 220 W. That side's other unclamped things are 10 to 60 W;
    # the toaster and the kettle go far past it.
    "tree": ("sensor.right_leg_unexplained_power", lambda w: True if 180 <= w <= 420 else False if w < 140 else None),
}


def steady_now(t: int, key: str) -> bool | None:
    if key == "tree" and not tree_season(t):
        return None
    seen = steady(*STEADY[key], t - 14400, t)
    return seen[-1][2] if seen and t - seen[-1][1] < 120 else None


def steady_by_step(start: int, end: int, step: int, key: str) -> list[float]:
    """Share of each step that it was on; empty if that wasn't measured then."""
    out = [0.0] * ((end - start) // step + 1)
    runs = [] if key == "tree" and not tree_season(start) else steady(*STEADY[key], start, end)
    if not runs:
        return []
    for a, z, on in runs:
        if on:
            for i in range(max(0, (a - start) // step), min(len(out) - 1, (z - start) // step) + 1):
                out[i] += max(0, min(z + 15, start + (i + 1) * step) - max(a, start + i * step)) / step
    # the last step has only just begun: what is on now, not a sliver of it
    out[-1] = 1.0 if runs[-1][2] else 0.0
    return [min(1.0, x) for x in out]


def light_states() -> Json:
    """True, False, or None when it can't be told (Home Assistant shows that as
    unavailable, so a dead clamp never reads as "all lights off")."""
    t = int(time.time())
    over, cans = lights_now(t, lights), lights_now(t, can_lights)
    return {
        **{k: None if over is None else k in over for k in ("sink", "kitchen", "bedroom", "bathroom", "fan")},
        **{k: None if cans is None else k in cans for k in ("laundry", "dining", "mudroom")},
        **{k: steady_now(t, k) for k in STEADY},
    }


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
        "watts": {**{short(r["metric"], "_power"): float(r["value"][1]) for r in prom("query", query=POWER)},
                  "christmas_tree": TREE_WATTS if steady_now(int(t), "tree") else 0.0},
        "temps": {short(r["metric"], "_thermometer_temperature"): fahrenheit(r["value"][1]) for r in prom("query", query=TEMP)},
        "humidity": {short(r["metric"], "_thermometer_humidity"): float(r["value"][1])
                     for r in prom("query", query='homeassistant_sensor_humidity_percent{entity=~".+_thermometer_humidity"}')},
        "on": [short(r["metric"], "") for r in states if r["value"][1] == "1"],
        # The last two minutes: an element between its on cycles is still in use.
        "stove": stove(int(t) - 120, int(t), 121)[0],
        "lights": {**(lights_now(int(t), lights) or {}), **(lights_now(int(t), can_lights) or {}),
                   **({"sconces": 3.2} if steady_now(int(t), "sconces") else {})},
        "tv": tv_playing(),
        "setpoint": fahrenheit(target[0]["value"][1]) if target else None,
        "mode": mode[0]["metric"]["mode"] if mode else None,
        "sunrise": sun.get("sun_next_rising"),
        "sunset": sun.get("sun_next_setting"),
    }


def when(text: str) -> float:
    return datetime.fromisoformat(text).replace(tzinfo=ZONE).timestamp()


# Clamps that measured something else before: (old name, from, until, what it was).
MOVED = [
    ("spare_clamp", when("2026-12-12T23:50"), when("2026-12-13T18:53"), "camper"),
    ("camper", when("2026-12-14T21:00"), when("2026-12-20T09:33"), "camper"),
    ("camper", when("2026-12-20T09:35"), when("2026-12-24T14:00"), "garage_heat_tape"),
]
# The line between sconces on and off (see STEADY) only holds since a VCR on the
# same clamp was unplugged.
SCONCES_SINCE = when("2026-12-24T19:48")


# The recognized lights that add up to each room's row on the page (scene.js, "lamps").
ROOM_LIGHTS = {
    "kitchen_lights": ("sink", "kitchen"), "dining_lights": ("dining",), "laundry_lights": ("laundry",),
    "mudroom_lights": ("mudroom",), "master_lights": ("bedroom",), "bathroom_lights": ("bathroom", "fan"),
}
# The hood and an electric griddle share one outlet. The hood never passes about
# 220 W; the griddle pulls about 1.5 kW. (app.js has the same line for the live view.)
GRIDDLE = 400


def day(of: date | None = None) -> Json:
    if of:
        start, end = (int(datetime(d.year, d.month, d.day, tzinfo=ZONE).timestamp()) for d in (of, of + timedelta(days=1)))
        midnight = float(start)
    else:
        end = int(time.time()) // STEP * STEP
        start = end - 86400
        midnight = datetime.now(ZONE).replace(hour=0, minute=0, second=0, microsecond=0).timestamp()
    n = (end - start) // STEP + 1  # 289, except on the two days the clocks change
    times = [start + i * STEP for i in range(n)]

    def series(query: str, suffix: str, conv: Callable[[str], float]) -> dict[str, list[float | None]]:
        out: dict[str, list[float | None]] = {}
        for r in prom("query_range", query=query, start=start, end=end, step=STEP):
            row: list[float | None] = [None] * n
            for ts, v in r["values"]:
                row[round((ts - start) / STEP)] = conv(v)
            out[short(r["metric"], suffix)] = row
        return out

    # The mean of each 5-minute bucket, so short loads (kettle, toaster) keep
    # their true energy instead of being hit or missed.
    watts = series(f"avg_over_time({POWER}[{STEP}s])", "_power", lambda v: round(float(v), 1))
    for name, row in watts.items():
        # A clamp on backwards read negative until 2026-12-24.
        if name != "unmonitored" and not name.endswith("_unexplained") and any(v is not None and v < -20 for v in row):
            row[:] = [None if v is None else abs(v) for v in row]
    was = {name: watts.pop(name) for name in ("camper",) if name in watts}
    for name, since, until, what in MOVED:
        old = was.get(name) or watts.get(name)
        if old and start < until and end > since:
            row = watts.setdefault(what, [None] * n)
            row[:] = [o if o is not None and since <= t < until else v for t, o, v in zip(times, old, row)]
    lit, sconces, tree = lights_by_step(start, end, STEP), steady_by_step(start, end, STEP, "sconces"), steady_by_step(start, end, STEP, "tree")
    for i, share in enumerate(sconces):
        if share > 0.5 and times[i] >= SCONCES_SINCE:
            lit[i]["sconces"] = 3.2
    if any(lit):
        for name, lamps in ROOM_LIGHTS.items():
            watts[name] = [round(sum(on.get(k, 0.0) for k in lamps), 1) for on in lit]
    outlet = watts.get("oven_outlet_right")
    if outlet:
        watts["griddle"] = [None if v is None else v if v > GRIDDLE else 0.0 for v in outlet]
        outlet[:] = [None if v is None else 0.0 if v > GRIDDLE else v for v in outlet]
    if tree:
        watts["christmas_tree"] = [round(x * TREE_WATTS, 1) for x in tree]
    sun = {short(r["metric"], ""): float(r["value"][1])
           for r in prom("query", query='homeassistant_sensor_timestamp_seconds{entity=~"sensor.sun_next_(rising|setting)"}', time=start)}
    return {
        "start": start,
        "step": STEP,
        "midnight": midnight,
        "rate": RATE,
        "watts": watts,
        "temps": series(TEMP, "_thermometer_temperature", fahrenheit),
        "stove": stove(start, end, STEP),
        "lights": lit if any(lit) else None,  # None: no clamp on the lights yet
        "cooling": next(iter(series(MODE.replace("}", ',mode="cool"}'), "", float).values()), None),
        "stereo": next(iter(series('homeassistant_binary_sensor_state{entity="binary_sensor.stereo_on"}', "", float).values()), None),
        # Added up from the watts. increase() on Home Assistant's energy counters
        # takes any dip for a reset: 779 kWh after the power blip of 2026-12-26.
        "today": {name: round(sum(v or 0 for t, v in zip(times, row) if t > midnight) * STEP / 3.6e6, 3) for name, row in watts.items()},
        "sunrise": sun.get("sun_next_rising"),
        "sunset": sun.get("sun_next_setting"),
    }


def meter() -> dict[date, Json]:
    return {date.fromisoformat(r["date"]): r for r in fetch(f"{OWEN}/daily.json")}


def posted(r: Json | None) -> float | None:
    # The portal lists the newest day as 0 kWh with no meter reading until the
    # co-op posts it: that is "not in yet", not a zero day.
    if not r or r.get("blank") or (r["kwh"] == 0 and r.get("end_reading") is None):
        return None
    return r["kwh"]


def by_clamps(first: date) -> dict[date, tuple[float, float]]:
    """{day: (readings, kWh)} of the whole house from the clamps, up to yesterday."""
    today = datetime.now(ZONE).date()
    midnight = int(datetime(today.year, today.month, today.day, tzinfo=ZONE).timestamp())

    def daily(fn: str) -> dict[date, float]:
        """A 24 h window ending at each midnight, by the day it covers."""
        found = prom("query_range", query=f'{fn}(homeassistant_sensor_power_w{{entity="sensor.house_power"}}[1d])',
                     start=midnight - ((today - first).days - 1) * 86400, end=midnight, step=86400)
        return {datetime.fromtimestamp(ts - 43200, ZONE).date(): float(v) for ts, v in (found[0]["values"] if found else [])}

    readings, total = daily("count_over_time"), daily("sum_over_time")
    return {d: (n, total.get(d, 0.0) * 15 / 3.6e6) for d, n in readings.items()}


HALF_A_DAY = 2880  # 15 s readings: fewer than this and the day can't be shown


def prices() -> Callable[[date], float]:
    """Dollars per kWh on a day: all-in from the bill that covers it, or RATE
    while there is no such bill."""
    bills = []
    try:
        for b in fetch(f"{OWEN}/bills.json"):
            if b.get("from") and b.get("to") and b.get("cents_per_kwh_all_in"):
                bills.append((date.fromisoformat(b["from"]), date.fromisoformat(b["to"]), b["cents_per_kwh_all_in"] / 100))
    except (OSError, ValueError) as e:
        log.info("bills: %r", e)
    return lambda d: next((c for a, z, c in bills if a < d <= z), RATE)


def month() -> Json:
    rows, today = meter(), datetime.now(ZONE).date()
    clamps = by_clamps(today - timedelta(days=30))
    days = []
    for i in range(30, 0, -1):
        d = today - timedelta(days=i)
        n, kwh = clamps.get(d, (0, None))
        days.append({
            "date": d.isoformat(),
            "kwh": posted(rows.get(d)),
            # 364 days back: the same weekday last year.
            "last_year": posted(rows.get(d - timedelta(days=364))),
            "temp": (rows.get(d) or {}).get("temp_avg_f"),
            # Can that day be replayed, and what the clamps add up to while the
            # meter's figure isn't in.
            "detail": n > HALF_A_DAY,
            "clamps": None if kwh is None else round(kwh, 1),
        })
    return {"rate": RATE, "days": days}


def year_before(d: date) -> date | None:
    return None if (d.month, d.day) == (2, 29) else d.replace(year=d.year - 1)


def months() -> Json:
    rows, price, today = meter(), prices(), datetime.now(ZONE).date()
    detail = {d.strftime("%Y-%m") for d, (n, _) in by_clamps(today - timedelta(days=1200)).items() if n > HALF_A_DAY}
    out: dict[str, Json] = {}
    for d in sorted(rows):
        kwh = posted(rows[d])
        if kwh is None:
            continue
        m = out.setdefault(d.strftime("%Y-%m"), {"kwh": 0.0, "cost": 0.0, "days": 0, "last_year": 0.0, "compared": 0})
        m["kwh"] += kwh
        m["cost"] += kwh * price(d)
        m["days"] += 1
        # Only days both years have, so a month in progress compares fairly.
        before = year_before(d)
        was = posted(rows.get(before)) if before else None
        if was is not None:
            m["last_year"] += was
            m["compared"] += 1
    now = today.strftime("%Y-%m")
    out.setdefault(now, {"kwh": 0.0, "cost": 0.0, "days": 0, "last_year": 0.0, "compared": 0})
    return {"months": [{
        "month": k, "kwh": round(m["kwh"]), "cost": round(m["cost"], 2), "days": m["days"],
        "last_year": round(m["last_year"]) if m["compared"] >= max(1, m["days"] - 1) else None,
        "detail": k in detail or k == now,
    } for k, m in sorted(out.items())]}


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


class PastDays:
    """Past days don't change, so each is worked out once. Most recently used last."""

    def __init__(self, keep: int = 40) -> None:
        self.keep, self.lock, self.bodies = keep, threading.Lock(), dict[date, bytes]()
        self.energy: dict[date, dict[str, float]] = {}  # small, so kept for every day

    def get(self, of: date) -> bytes:
        with self.lock:
            body = self.bodies.pop(of, None)
            if not body:
                fresh = day(of)
                self.energy[of] = fresh["today"]
                body = json.dumps(fresh, separators=(",", ":")).encode()
            self.bodies[of] = body
            if len(self.bodies) > self.keep:
                del self.bodies[next(iter(self.bodies))]
            return body


    def used(self, of: date) -> dict[str, float]:
        if of not in self.energy:
            self.get(of)
        return self.energy[of]


PAST = PastDays()


def used(first: date) -> Json:
    """Energy by appliance over the month starting on `first`, for the days the
    clamps were in; and what the meter says about the days before that."""
    today = datetime.now(ZONE).date()
    past_end = (first + timedelta(days=31)).replace(day=1)
    measured = sorted(d for d, (n, _) in by_clamps(first).items() if first <= d < past_end and n > HALF_A_DAY)
    total: dict[str, float] = {}
    days = [PAST.used(d) for d in measured]
    if first <= today < past_end:
        days.append(json.loads(FEEDS["/api/day"].get())["today"])
        measured.append(today)
    for energy in days:
        for name, kwh in energy.items():
            total[name] = total.get(name, 0.0) + kwh
    price, rows = prices(), meter()
    before = [(d, k) for d, r in rows.items() if first <= d < past_end and measured and d < measured[0] and (k := posted(r)) is not None]
    return {
        "month": first.strftime("%Y-%m"),
        "kwh": {k: round(v, 3) for k, v in total.items()},
        "rate": round(sum(map(price, measured)) / len(measured), 4) if measured else RATE,
        "from": measured[0].isoformat() if measured else None,
        "to": measured[-1].isoformat() if measured else None,
        "before": {"kwh": round(sum(k for _, k in before)), "cost": round(sum(k * price(d) for d, k in before), 2)} if before else None,
    }


def warm() -> None:
    """Work out this month's days once at startup, so the first look is quick."""
    try:
        used(datetime.now(ZONE).date().replace(day=1))
    except (OSError, RuntimeError, KeyError, ValueError) as e:
        log.warning("warming up: %r", e)


FEEDS = {"/api/now": Cache(now, 5), "/api/day": Cache(day, 60), "/api/month": Cache(month, 900), "/api/months": Cache(months, 900), "/api/lights": Cache(light_states, 10)}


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
        url = urllib.parse.urlsplit(self.path)
        path, query = url.path, urllib.parse.parse_qs(url.query)
        asked = query.get("date")
        if path == "/api/used":
            try:
                first = date.fromisoformat(query.get("month", [""])[0] + "-01")
                if not date(2026, 12, 1) <= first <= datetime.now(ZONE).date():
                    raise ValueError(first)
            except ValueError:
                self.send(400, b'{"error":"month must be YYYY-MM, from 2026-12 on"}', "application/json")
                return
            try:
                self.send(200, json.dumps(used(first), separators=(",", ":")).encode(), "application/json")
            except (OSError, RuntimeError, KeyError, ValueError) as e:
                log.error("%s: %r", path, e)
                self.send(502, json.dumps({"error": f"{type(e).__name__}: {e}"}).encode(), "application/json")
            return
        if path in FEEDS:
            try:
                if path == "/api/day" and asked:
                    try:
                        of = date.fromisoformat(asked[0])
                    except ValueError:
                        of = None
                    today = datetime.now(ZONE).date()
                    if of is None or not today - timedelta(days=366) < of < today:
                        self.send(400, b'{"error":"date must be a past day, YYYY-MM-DD"}', "application/json")
                        return
                    self.send(200, PAST.get(of), "application/json")
                    return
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
    threading.Thread(target=warm, daemon=True).start()
    log.info("listening on 127.0.0.1:%d", PORT)
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
