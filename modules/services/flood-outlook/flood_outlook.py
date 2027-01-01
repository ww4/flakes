"""Early flood outlook for the Kentucky River at Lockport (LPTK2), days 1 to 7.

NWS river forecasts for this basin normally count only the next 48 hours of
rain. This adds the rain forecast for days 3 to 7 from four weather models, so
it can speak up days earlier, at the cost of accuracy. It is a "start getting
ready" signal and only ever sends a push. The phone call stays with
RiverFloodGo, which follows the official forecast and the river itself.

Two jobs share this file. "outlook" runs the river model every six hours, and
the morning run may push. "refresh" fetches the river and the official forecast
every few minutes. Both rewrite data.json, which the flood watch page reads.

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
from zoneinfo import ZoneInfo

import httpx
import numpy as np

EST = timezone(timedelta(hours=-5))  # the daily records use standard time all year
DAYS = 7
WETNESS_DAYS = 120
GAUGES = ["03282000", "03284000", "03287000", "03287500", "03289500", "03290500"]
LOCKPORT = "03290500"
CINCINNATI = "03255000"
WEATHER_MODELS = ["gfs_seamless", "icon_seamless", "gem_seamless", "ecmwf_ifs025"]
NWPS = "https://api.water.noaa.gov/nwps/v1/gauges"
LEVELS = [(36.0, "the road"), (41.0, "the creek crossing"), (43.3, "the basement"), (51.0, "upstairs")]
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


def model_weather(client: httpx.Client, points: list[list[float]], name: str) -> dict[str, dict[date, float]]:
    """Zone-average daily rain (in) and high and low temperature (F)."""
    data = fetch(client, "GET", "https://api.open-meteo.com/v1/forecast", params={
        "latitude": ",".join(str(p[0]) for p in points), "longitude": ",".join(str(p[1]) for p in points),
        "daily": "precipitation_sum,temperature_2m_min,temperature_2m_max", "timezone": "EST",
        "temperature_unit": "fahrenheit", "past_days": 7, "forecast_days": 9, "models": name})
    out: dict[str, dict[date, float]] = {}
    for key, field, scale in (("rain", "precipitation_sum", 1 / 25.4), ("low", "temperature_2m_min", 1),
                              ("high", "temperature_2m_max", 1)):
        acc: dict[date, list[float]] = {}
        for p in data if isinstance(data, list) else [data]:
            for d, x in zip(p["daily"]["time"], p["daily"][field]):
                if x is not None:
                    acc.setdefault(date.fromisoformat(d), []).append(x * scale)
        out[key] = {d: sum(a) / len(a) for d, a in acc.items()}
    return out


def outlook(client: httpx.Client, model: dict, issue: date) -> tuple[dict[str, list[float]], dict, list[str]]:
    flow, ohio, notes = get_rivers(client, model, issue)
    zones: dict[str, Rain] = {}
    forecasts: dict[str, dict[str, Rain]] = {}
    weather: dict[str, dict] = {}
    for zone in ("upper", "lower"):
        zones[zone], counts = station_rain(client, model["rain"][zone]["stations"], issue)
        forecasts[zone] = {}
        for name in WEATHER_MODELS:
            try:
                w = model_weather(client, model["rain"][zone]["points"], name)
                forecasts[zone][name] = w["rain"]
                weather.setdefault(name, {})[zone] = w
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
    detail = {}
    n_up, n_low = (len(model["rain"][z]["points"]) for z in ("upper", "lower"))
    for name in out:
        up, low = weather[name]["upper"], weather[name]["lower"]
        detail[name] = {
            "rain": [round((up["rain"][d] * n_up + low["rain"][d] * n_low) / (n_up + n_low), 2) for d in ahead],
            # Temperatures from the lower basin only: that is where people are.
            "low": [round(low["low"][d]) if d in low["low"] else None for d in ahead],
            "high": [round(low["high"][d]) if d in low["high"] else None for d in ahead]}
    return out, detail, notes


# ── what to say ─────────────────────────────────────────────────────────────
def decide(state: dict, peaks: dict[str, float], threshold: float, agree: int,
           bad: float = math.inf) -> tuple[str | None, dict]:
    """Returns (event, new state). Events: start, worse, over, or None."""
    over = sum(p >= threshold for p in peaks.values())
    serious = sum(p >= bad for p in peaks.values()) >= agree
    typical = float(np.median(list(peaks.values())))
    if over >= agree:
        fresh = {"active": True, "told": typical, "bad": serious, "quiet": 0}
        if not state.get("active"):
            return "start", fresh
        if typical >= state["told"] + 4 or (serious and not state.get("bad")):
            return "worse", fresh
        return None, {**state, "quiet": 0}
    if state.get("active"):
        if state.get("quiet", 0) >= 1:  # two calm days in a row
            return "over", {"active": False}
        return None, {**state, "quiet": state.get("quiet", 0) + 1}
    return None, {"active": False}


def message(event: str, issue: date, out: dict[str, list[float]], threshold: float,
            bad: float, agree: int, official: float | None = None) -> tuple[str, str]:
    peaks = {n: max(s) for n, s in out.items()}
    if event == "over":
        return "Early flood outlook has eased", (
            f"Fewer than two weather models now bring Lockport to {threshold:.0f} ft in the next 7 days. "
            "Check the official forecast before standing down.")
    hits = {n: s for n, s in out.items() if max(s) >= threshold}
    first = min(issue + timedelta(days=1 + next(i for i, v in enumerate(s) if v >= threshold)) for s in hits.values())
    serious = sum(p >= bad for p in peaks.values())
    if serious >= agree:
        title = "This could be bad: early flood outlook"
    elif event == "start":
        title = "Early flood outlook: start getting ready"
    else:
        title = "Early flood outlook is getting worse"
    each = ", ".join(f"{NAMES[n]} {p:.0f}" for n, p in peaks.items())
    return title, (
        f"{len(hits)} of {len(out)} weather models bring Lockport to {threshold:.0f} ft or more, "
        f"as early as {first:%A, %B} {first.day}.\n"
        f"Highest level in 7 days, ft: {each}\n"
        f"Official forecast: {f'{official:.0f} ft' if official is not None else 'not available'}\n"
        + (f"{serious} of them reach {bad:.0f} ft, upstairs level. Nearly half of these turn out smaller.\n"
           if serious >= agree else "")
        + "Early guesses, can be 10 ft off. Tap to see all of it.")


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


# ── the flood watch page ────────────────────────────────────────────────────
def load(path: Path, default):
    return json.loads(path.read_text()) if path.exists() else default


def save(path: Path, value) -> None:
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(value, separators=(",", ":"), allow_nan=False))
    tmp.chmod(0o644)
    tmp.replace(path)


def series(block: dict | None, every: int) -> list[list[float]]:
    """[[unix seconds, stage ft], ...], keeping about one point per `every` seconds."""
    out: list[list[float]] = []
    for p in (block or {}).get("data") or []:
        t = int(datetime.fromisoformat(p["validTime"].replace("Z", "+00:00")).timestamp())
        if p["primary"] > -900 and (not out or t - out[-1][0] >= every):
            out.append([t, round(p["primary"], 2)])
    return out


def refresh_rivers(client: httpx.Client, old: dict) -> dict:
    """River levels and official forecasts. A gauge that fails keeps its last good copy."""
    gauges = dict(old.get("gauges", {}))
    for g in ("LPTK2", "GSTK2", "CCNO1"):
        try:
            d = fetch(client, "GET", f"{NWPS}/{g}/stageflow")
        except DataError as e:
            print(f"note: {e}", file=sys.stderr)
            continue
        observed, forecast = series(d.get("observed"), 3500), series(d.get("forecast"), 0)
        latest = series({"data": (d.get("observed") or {}).get("data", [])[-1:]}, 0)
        if not observed:
            continue
        if latest and latest[0][0] > observed[-1][0]:
            observed += latest
        issued = (d.get("forecast") or {}).get("issuedTime", "")
        gauges[g] = {"observed": observed, "forecast": forecast, "issued": issued if forecast else None}
    past = old.get("official_history", [])
    now = gauges.get("LPTK2", {})
    if now.get("forecast") and (not past or past[-1]["issued"] != now["issued"]):
        t, crest = max(now["forecast"], key=lambda p: p[1])
        past = (past + [{"issued": now["issued"], "crest": crest, "at": t}])[-60:]
    return {"updated": int(time.time()), "gauges": gauges, "official_history": past}


def summarize(rivers: dict, runs: list[dict], now: float) -> dict:
    """The one-line verdict. The flood page, the homepage tile and the homepage
    banner all print this, so they can never disagree. Level is ok, watch (one
    model out on its own), warn, bad or unknown; the banner shows warn and bad."""
    def label(d: date | datetime) -> str:
        return f"{d:%a, %b} {d.day}"

    def reach(v: float) -> str:
        return [name for level, name in LEVELS if v >= level][-1]

    gauge = rivers.get("gauges", {}).get("LPTK2", {})
    observed = gauge.get("observed") or []
    river = observed[-1][1] if observed else 0.0
    ahead = [p for p in gauge.get("forecast") or [] if p[0] >= now]
    at, crest = max(ahead, key=lambda p: p[1]) if ahead else (0, 0.0)
    run = runs[-1] if runs and now - runs[-1]["time"] < 20 * 3600 else None
    stages = {n: m["stage"] for n, m in run["models"].items()} if run else {}
    n36, n51 = (sum(max(s) >= h for s in stages.values()) for h in (36, 51))
    rising = f"{crest:.1f} ft on {label(datetime.fromtimestamp(at, ZoneInfo('America/New_York')))}, reaching " \
             f"{reach(crest)}" if crest >= 36 and crest > river else ""

    if n51 >= 2 and river < 51 and crest < 51:
        certain = "Flood coming, and it" if rising or river >= 36 else "This"
        level, text = "bad", f"{certain} could be bad: {n51} of {len(stages)} models reach upstairs"
    elif river >= 36:
        level = "bad" if max(river, crest) >= 51 or n51 >= 2 else "warn"
        text = f"Flooding now: river at {river:.1f} ft, " + (f"forecast {rising}" if rising else "not forecast to rise")
    elif rising:
        level, text = "bad" if crest >= 51 or n51 >= 2 else "warn", f"Flood coming: {rising}"
    elif n36 >= 2:
        first = date.fromisoformat(run["first_day"]) + timedelta(
            days=min(next(i for i, v in enumerate(s) if v >= 36) for s in stages.values() if max(s) >= 36))
        level, text = "warn", f"A flood is possible: {n36} of {len(stages)} models reach the road, as early as {label(first)}"
    elif n36:
        level, text = "watch", f"One of {len(stages)} models shows a flood. The others don't."
    elif stages and ahead:
        level, text = "ok", "No flood in sight for the next 7 days"
    elif stages:
        level, text = "unknown", "No flood in the weather models. The official forecast is missing."
    elif ahead:
        level, text = "unknown", "No flood in the official forecast. The weather models are out of date."
    else:
        level, text = "unknown", "No current flood forecast"
    parts = ([f"official {crest:.0f}"] if ahead else []) + [f"{n} {max(s):.0f}" for n, s in stages.items()]
    return {"level": level, "text": text, "detail": "Highest forecast, ft: " + ", ".join(parts) if parts else "",
            "updated": rivers.get("updated", 0)}


def publish(directory: Path, rivers: dict, runs: list[dict]) -> None:
    web = directory / "web"
    web.mkdir(exist_ok=True)
    web.chmod(0o755)
    summary = summarize(rivers, runs, time.time())
    save(web / "data.json", {**rivers, "runs": runs, "summary": summary})
    save(web / "summary.json", summary)


def refresh(directory: Path) -> int:
    old = load(directory / "rivers.json", {})
    with httpx.Client(timeout=30) as client:
        rivers = refresh_rivers(client, old)
    save(directory / "rivers.json", rivers)
    publish(directory, rivers, load(directory / "runs.json", []))
    return 0


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("job", choices=["outlook", "refresh"], nargs="?", default="outlook")
    ap.add_argument("--dry-run", action="store_true", help="print the outlook; send and save nothing")
    args = ap.parse_args()
    env = os.environ
    if args.job == "refresh":
        return refresh(Path(env["STATE_DIRECTORY"]))
    model = json.loads(Path(env["FLOOD_OUTLOOK_MODEL"]).read_text())
    threshold, agree = float(env.get("THRESHOLD_FT", "36")), int(env.get("MODELS_AGREE", "2"))
    bad = float(env.get("BAD_FT", "51"))
    issue = datetime.now(EST).date() - timedelta(days=1)
    try:
        with httpx.Client(timeout=90, headers={"User-Agent": "river-outlook/1.0"}) as client:
            out, detail, notes = outlook(client, model, issue)
    except DataError as e:
        print(f"no outlook today: {e}", file=sys.stderr)
        return 1
    for n in notes:
        print("note:", n)
    for n, s in out.items():
        print(f"{NAMES[n]:6} peak {max(s):5.1f} ft  by day {[round(v, 1) for v in s]}")
    if args.dry_run:
        return 0

    directory = Path(env["STATE_DIRECTORY"])
    runs = load(directory / "runs.json", [])
    runs = (runs + [{"time": int(time.time()), "first_day": str(issue + timedelta(days=1)), "notes": notes,
                     "models": {NAMES[n]: {"stage": [round(v, 1) for v in s], **detail[n]} for n, s in out.items()}}])[-60:]
    save(directory / "runs.json", runs)
    publish(directory, load(directory / "rivers.json", {}), runs)
    write_metrics(Path(env["METRICS_FILE"]), out, threshold)

    # Only the morning run decides. That is the schedule the replay tested, and
    # it keeps "two calm days" meaning days. It is also outside quiet hours.
    if not 7 <= datetime.now().hour < 12:
        return 0
    state_file = directory / "state.json"
    state = load(state_file, {})
    today = str(date.today())
    if state.get("decided") == today:
        return 0
    event, new = decide(state, {n: max(s) for n, s in out.items()}, threshold, agree, bad)
    if event:
        history = load(directory / "rivers.json", {}).get("official_history", [])
        title, body = message(event, issue, out, threshold, bad, agree, history[-1]["crest"] if history else None)
        httpx.post(f"{env['NTFY_SERVER']}/{env['NTFY_TOPIC']}", content=body.encode(), timeout=15, headers={
            "Title": title, "Priority": "3" if event == "over" else "4", "Tags": "ocean",
            "Click": env["PAGE_URL"]}).raise_for_status()
        print(f"sent: {title}")
    save(state_file, {**new, "decided": today})
    return 0


if __name__ == "__main__":
    sys.exit(main())
