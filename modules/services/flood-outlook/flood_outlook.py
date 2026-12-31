"""Early flood outlook for the Kentucky River at Lockport (LPTK2), days 1 to 7.

NWS river forecasts for this basin normally count only the next 48 hours of
rain. This adds the rain forecast for days 3 to 7 from four weather models, so
it can speak up days earlier, at the cost of accuracy. It is a "start getting
ready" signal and only ever sends a push. The phone call stays with
RiverFloodGo, which follows the official forecast and the river itself.

The river model (model.json) is ridge regression on basin rain, upstream flow,
soil wetness and the Ohio at Cincinnati, fitted on daily records since 1940.
"""
from __future__ import annotations

import argparse
import json
import math
import os
import sys
import time
from datetime import date, datetime, timedelta, timezone
from pathlib import Path

import httpx
import numpy as np

EST = timezone(timedelta(hours=-5))  # the daily records use standard time all year
DAYS = 7
WETNESS_DAYS = 120
GAUGES = ["03282000", "03284000", "03287000", "03287500", "03289500", "03290500"]
LOCKPORT = "03290500"
CINCINNATI = "03255000"
WEATHER_MODELS = ["gfs_seamless", "icon_seamless", "gem_seamless", "ecmwf_ifs025"]
NAMES = {"gfs_seamless": "GFS", "icon_seamless": "ICON", "gem_seamless": "GEM", "ecmwf_ifs025": "ECMWF"}

Rain = dict[date, float]


class DataError(RuntimeError):
    """An input is missing, so no outlook can be made."""


# ── river model ─────────────────────────────────────────────────────────────
def season(day: date) -> float:
    return (1 + math.cos(2 * math.pi * (day.timetuple().tm_yday - 45) / 365.25)) / 2


def runoff_terms(rain: float, wetness: float, sea: float) -> list[float]:
    return [
        rain,
        rain * sea,
        rain * min(max(wetness / 3, 0), 2) * (.3 + .7 * sea),
        max(rain - 1, 0) * (.3 + .7 * sea),
    ]


def wetness_series(rain: Rain, end: date) -> dict[date, float]:
    total, out = 0.0, {}
    for k in range(WETNESS_DAYS, -1, -1):
        day = end - timedelta(days=k)
        total = total * .92 + rain.get(day, 0.0)
        out[day] = total
    return out


def apply(coef: dict, x: list[float]) -> float:
    scaled = (np.array(x) - np.array(coef["mean"])) / np.array(coef["scale"])
    scaled[0] = 1
    return float(scaled @ np.array(coef["beta"]))


def predict(model: dict, issue: date, flow: dict[str, dict[date, float]], ohio: dict[date, float],
            upper: Rain, lower: Rain, upper_fc: list[float], lower_fc: list[float]) -> list[float]:
    """Highest daily stage (ft) at Lockport for each of the next 7 days."""
    sea = season(issue)
    wet_u, wet_l = wetness_series(upper, issue), wetness_series(lower, issue)

    def back(k: int) -> date:
        return issue - timedelta(days=k)

    base = [1.0]
    for g in GAUGES:
        base += [flow[g][issue], flow[g][issue] - flow[g][back(1)]]
    now = flow[LOCKPORT][issue]
    base += [max(now - 40, 0), sea, wet_u[issue] * sea, wet_l[issue] * sea]
    for k in range(4):
        base += runoff_terms(upper.get(back(k), 0.0), wet_u[back(k + 1)], sea)
        base += runoff_terms(lower.get(back(k), 0.0), wet_l[back(k + 1)], sea)

    stages, previous, x = [], now, list(base)
    wu, wl = wet_u[issue], wet_l[issue]
    for h in range(1, DAYS + 1):
        ru, rl = upper_fc[h - 1], lower_fc[h - 1]
        x += runoff_terms(ru, wu, sea) + runoff_terms(rl, wl, sea)
        wu, wl = wu * .92 + ru, wl * .92 + rl
        q = max(apply(model["flow"][h - 1], x), 1.0)
        c = apply(model["ohio"][h - 1], [
            1.0, ohio[issue], ohio[issue] - ohio[back(1)], ohio[issue] - ohio[back(2)],
            lower.get(issue, 0.0), lower.get(back(1), 0.0), lower.get(back(2), 0.0),
            sum(lower_fc[:h]), upper.get(issue, 0.0) + upper.get(back(1), 0.0)])
        stages.append(apply(model["stage"], [
            1.0, q, q * q, max(0.0, c - 41), max(0.0, c - 52), math.sqrt(q), previous - q]))
        previous = q
    return stages


# ── live data ───────────────────────────────────────────────────────────────
def fetch(client: httpx.Client, method: str, url: str, **kw) -> dict | list:
    for attempt in range(4):
        try:
            r = client.request(method, url, **kw)
            r.raise_for_status()
            return r.json()
        except (httpx.HTTPError, ValueError) as e:
            if attempt == 3:
                raise DataError(f"{url}: {e!r}") from e
            time.sleep(15 * (attempt + 1))
    raise AssertionError("unreachable")


def daily_means(values: list[dict], scale: float) -> dict[date, float]:
    acc: dict[date, list[float]] = {}
    for v in values:
        x = float(v["value"])
        if x > -999:
            acc.setdefault(datetime.fromisoformat(v["dateTime"]).astimezone(EST).date(), []).append(x * scale)
    return {d: sum(a) / len(a) for d, a in acc.items() if len(a) >= 6}


def get_rivers(client: httpx.Client, model: dict, issue: date) -> tuple[dict, dict, list[str]]:
    data = fetch(client, "GET", "https://waterservices.usgs.gov/nwis/iv/", params={
        "format": "json", "sites": ",".join(GAUGES + [CINCINNATI]), "parameterCd": "00060,00065",
        "startDT": f"{issue - timedelta(days=4)}T00:00-05:00", "endDT": f"{issue}T23:59-05:00"})
    flow: dict[str, dict[date, float]] = {g: {} for g in GAUGES}
    ohio: dict[date, float] = {}
    for s in data["value"]["timeSeries"]:
        site, code = s["sourceInfo"]["siteCode"][0]["value"], s["variable"]["variableCode"][0]["value"]
        values = [v for block in s["values"] for v in block["value"]]
        if site == CINCINNATI and code == "00065":
            ohio = daily_means(values, 1)
        elif site in flow and code == "00060":
            flow[site] = daily_means(values, .001)

    notes, need = [], [issue, issue - timedelta(days=1)]
    broken = [g for g in GAUGES if any(d not in flow[g] for d in need)]
    if len(broken) > 2:
        raise DataError(f"no recent flow at {len(broken)} of {len(GAUGES)} gauges: {', '.join(broken)}")
    for g in broken:  # a flooded gauge often drops out; stand in its best-matched neighbour
        for other, ratio in model["stand_in"][g]:
            if other not in broken:
                flow[g] = {d: flow[other][d] * ratio for d in need}
                notes.append(f"flow at {g} estimated from {other}")
                break
    if any(issue - timedelta(days=k) not in ohio for k in range(3)):
        raise DataError("no recent stage for the Ohio at Cincinnati")
    return flow, ohio, notes


def parse_rain(text: str) -> float | None:
    if text == "T":
        return 0.0
    try:
        return float(text)
    except ValueError:  # "M" is missing; "0.50A" and "S" are multi-day totals
        return None


def station_rain(client: httpx.Client, stations: list[str], issue: date) -> tuple[Rain, dict[date, int]]:
    start = issue - timedelta(days=WETNESS_DAYS)
    data = fetch(client, "POST", "https://data.rcc-acis.org/MultiStnData", json={
        "sids": ",".join(stations), "sdate": str(start), "edate": str(issue),
        "elems": [{"name": "pcpn"}], "meta": ["name"]})
    if "data" not in data:
        raise DataError(f"rain gauges: {data.get('error', 'no data')}")
    acc: dict[date, list[float]] = {}
    for s in data["data"]:
        for k, row in enumerate(s["data"]):
            x = parse_rain(row[0])
            if x is not None:
                acc.setdefault(start + timedelta(days=k), []).append(x)
    return {d: sum(a) / len(a) for d, a in acc.items()}, {d: len(a) for d, a in acc.items()}


def model_rain(client: httpx.Client, points: list[list[float]], name: str) -> dict[date, float]:
    data = fetch(client, "GET", "https://api.open-meteo.com/v1/forecast", params={
        "latitude": ",".join(str(p[0]) for p in points), "longitude": ",".join(str(p[1]) for p in points),
        "daily": "precipitation_sum", "timezone": "EST", "past_days": 7, "forecast_days": 9, "models": name})
    acc: dict[date, list[float]] = {}
    for p in data if isinstance(data, list) else [data]:
        for d, x in zip(p["daily"]["time"], p["daily"]["precipitation_sum"]):
            if x is not None:
                acc.setdefault(date.fromisoformat(d), []).append(x / 25.4)
    return {d: sum(a) / len(a) for d, a in acc.items()}


def outlook(client: httpx.Client, model: dict, issue: date) -> tuple[dict[str, list[float]], list[str]]:
    flow, ohio, notes = get_rivers(client, model, issue)
    zones, forecasts = {}, {}
    for zone in ("upper", "lower"):
        zones[zone], counts = station_rain(client, model["rain"][zone]["stations"], issue)
        forecasts[zone] = {}
        for name in WEATHER_MODELS:
            try:
                forecasts[zone][name] = model_rain(client, model["rain"][zone]["points"], name)
            except DataError as e:
                notes.append(f"{NAMES[name]} missing: {e}")
        # Yesterday's gauge reports can be late. Fill thin days from the weather models.
        for k in range(7):
            d = issue - timedelta(days=k)
            if counts.get(d, 0) < 2:
                have = [f[d] for f in forecasts[zone].values() if d in f]
                if have:
                    zones[zone][d] = sum(have) / len(have)
                    notes.append(f"{zone} basin rain for {d} taken from weather models")
                elif d not in zones[zone]:
                    raise DataError(f"no {zone} basin rain for {d}")
    ahead = [issue + timedelta(days=k) for k in range(1, DAYS + 1)]
    out = {}
    for name in WEATHER_MODELS:
        u, lo = forecasts["upper"].get(name, {}), forecasts["lower"].get(name, {})
        if all(d in u and d in lo for d in ahead):
            out[name] = predict(model, issue, flow, ohio, zones["upper"], zones["lower"],
                                [u[d] for d in ahead], [lo[d] for d in ahead])
    if len(out) < 3:
        raise DataError(f"only {len(out)} of {len(WEATHER_MODELS)} weather models available; {notes}")
    return out, notes


# ── what to say ─────────────────────────────────────────────────────────────
def decide(state: dict, peaks: dict[str, float], threshold: float, agree: int) -> tuple[str | None, dict]:
    """Returns (event, new state). Events: start, worse, over, or None."""
    over = sum(p >= threshold for p in peaks.values())
    typical = float(np.median(list(peaks.values())))
    if over >= agree:
        if not state.get("active"):
            return "start", {"active": True, "told": typical, "quiet": 0}
        if typical >= state["told"] + 4:
            return "worse", {"active": True, "told": typical, "quiet": 0}
        return None, {**state, "quiet": 0}
    if state.get("active"):
        if state.get("quiet", 0) >= 1:  # two calm days in a row
            return "over", {"active": False}
        return None, {**state, "quiet": state.get("quiet", 0) + 1}
    return None, {"active": False}


def message(event: str, issue: date, out: dict[str, list[float]], threshold: float) -> tuple[str, str]:
    peaks = {n: max(s) for n, s in out.items()}
    if event == "over":
        return "Early flood outlook has eased", (
            f"Fewer than two weather models now bring Lockport to {threshold:.0f} ft in the next 7 days. "
            "Check the official forecast before standing down.")
    hits = {n: s for n, s in out.items() if max(s) >= threshold}
    first = min(issue + timedelta(days=1 + next(i for i, v in enumerate(s) if v >= threshold)) for s in hits.values())
    title = "Early flood outlook: start getting ready" if event == "start" else "Early flood outlook is getting worse"
    each = ", ".join(f"{NAMES[n]} {p:.0f}" for n, p in peaks.items())
    return title, (
        f"{len(hits)} of {len(out)} weather models bring Lockport to {threshold:.0f} ft or more, "
        f"as early as {first:%A, %B} {first.day}.\n"
        f"Highest level in 7 days, ft: {each}\n"
        "This is an early guess and can be 10 ft off. The official forecast may not show it yet.")


def write_metrics(path: Path, out: dict[str, list[float]], threshold: float) -> None:
    lines = ["# TYPE flood_outlook_peak_ft gauge"]
    lines += [f'flood_outlook_peak_ft{{model="{NAMES[n]}"}} {max(s):.2f}' for n, s in out.items()]
    lines += ["# TYPE flood_outlook_models_over gauge",
              f"flood_outlook_models_over {sum(max(s) >= threshold for s in out.values())}",
              "# TYPE flood_outlook_last_success_seconds gauge",
              f"flood_outlook_last_success_seconds {time.time():.0f}"]
    tmp = path.with_suffix(".tmp")
    tmp.write_text("\n".join(lines) + "\n")
    tmp.chmod(0o644)
    tmp.replace(path)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--dry-run", action="store_true", help="print the outlook; send and save nothing")
    args = ap.parse_args()
    env = os.environ
    model = json.loads(Path(env["FLOOD_OUTLOOK_MODEL"]).read_text())
    threshold, agree = float(env.get("THRESHOLD_FT", "36")), int(env.get("MODELS_AGREE", "2"))
    issue = datetime.now(EST).date() - timedelta(days=1)
    try:
        with httpx.Client(timeout=90, headers={"User-Agent": "river-outlook/1.0"}) as client:
            out, notes = outlook(client, model, issue)
    except DataError as e:
        print(f"no outlook today: {e}", file=sys.stderr)
        return 1
    for n in notes:
        print("note:", n)
    for n, s in out.items():
        print(f"{NAMES[n]:6} peak {max(s):5.1f} ft  by day {[round(v, 1) for v in s]}")
    if args.dry_run:
        return 0

    state_file = Path(env["STATE_DIRECTORY"]) / "state.json"
    state = json.loads(state_file.read_text()) if state_file.exists() else {}
    event, new = decide(state, {n: max(s) for n, s in out.items()}, threshold, agree)
    if event:
        title, body = message(event, issue, out, threshold)
        httpx.post(f"{env['NTFY_SERVER']}/{env['NTFY_TOPIC']}", content=body.encode(), timeout=15, headers={
            "Title": title, "Priority": "3" if event == "over" else "4", "Tags": "ocean",
            "Click": env["DASHBOARD_URL"]}).raise_for_status()
        print(f"sent: {title}")
    tmp = state_file.with_suffix(".tmp")
    tmp.write_text(json.dumps(new))
    tmp.replace(state_file)
    write_metrics(Path(env["METRICS_FILE"]), out, threshold)
    return 0


if __name__ == "__main__":
    sys.exit(main())
