"""Home Assistant registries (floors, labels, areas, devices, entity IDs) and core
settings (elevation, units, time zone, ...) vs the spec in home-assistant-registry.json.
See home-assistant-registry.nix for the why; this file is the how.

Subcommands
  reconcile  converge HA on the spec. Runs after every HA start.
  watch      follow HA's registry events; when the UI has drifted from the spec
             on main, open/update ONE PR that rewrites the JSON to match the UI.
  fmt        print (or --check) the canonical form of a spec file.

The JSON is always written by dumps() below: sorted keys, 2-space indent,
trailing newline. The committed file must be byte-identical to that form (the
Nix build checks it), so the watcher's rewrites are minimal diffs.

Reconcile semantics: a three-way merge, like `kubectl apply`. For each field
it compares the spec, the spec it LAST applied (--state), and HA's live value:
  live == spec                        nothing to do
  missing in HA (floor/label/area)    create it
  live empty, spec has a value        fill it (rebuild case)
  spec changed since last applied     spec wins: apply it (a merged edit)
  otherwise                           DRIFT: the UI changed it. UI wins; logged,
                                      left alone, and the watcher turns it into a PR
  --enforce                           spec wins everywhere (use after REJECTING a
                                      drift PR)
Items that were in the last-applied spec and are gone from the spec (a merged
removal) are deleted from HA: floors, labels and areas only, never devices.
Anything in HA that the spec never named is left alone.

Exit status (reconcile)
  0  converged, or drift only (drift is not an error)
  1  a real API error, or the token was rejected
  2  HA never accepted a connection within --wait seconds
"""

from __future__ import annotations

import argparse
import asyncio
import base64
import copy
import difflib
import json
import os
import re
import sys
import time
from typing import Any

import aiohttp

Json = dict[str, Any]

SPEC_PATH = "modules/services/home-assistant-registry.json"
BRANCH = "ha-registry-drift"
PR_TITLE = "home-assistant: registry drift from the UI"
# Devices the watcher adopts into the spec when Chris names one or puts it in a
# room in the UI. Everything else (HA's own service devices, Google Translate,
# met.no, the Sun, ...) is ignored.
TRACKED_DOMAINS = {"govee_ble", "esphome", "refoss", "bluetooth"}
EVENTS = (
    "area_registry_updated",
    "floor_registry_updated",
    "label_registry_updated",
    "device_registry_updated",
    "entity_registry_updated",
    "core_config_updated",
)
# HA core settings (Settings -> System -> General) kept in the spec's "core"
# section. Deliberately NOT latitude, longitude or the home zone radius: this
# repo is PUBLIC (Forgejo private=false, mirrored to GitHub), so the house's
# coordinates must never be written into it, and onboarding asks for the
# location again on a from-scratch rebuild anyway. external_url IS tracked
# (https://ha.rosemaryacres.com, already public in DNS and this repo):
# notifications, the companion app and share links use it. internal_url is
# NOT: unset, HA works out its own LAN address, and a hardcoded one would be
# the house's LAN IP in a public repo. location_name is not tracked either.
CORE_KEYS = ("country", "currency", "elevation", "external_url", "language", "time_zone", "unit_system")
ATTRIBUTION = (
    "🤖 Generated with [Claude Code](https://claude.com/claude-code)\n\n"
    "https://claude.ai/code/session_01CkdefDG4xoWAE43FccNS1J"
)


def log(msg: str) -> None:
    print(msg, flush=True)


def dumps(spec: Json) -> str:
    return json.dumps(spec, sort_keys=True, indent=2, ensure_ascii=False) + "\n"


class ApiError(Exception):
    pass


class AuthError(ApiError):
    pass


# ---------------------------------------------------------------- HA websocket


class Ws:
    def __init__(self, ws: aiohttp.ClientWebSocketResponse) -> None:
        self.ws = ws
        self.n = 0

    async def call(self, type_: str, **kw: Any) -> Any:
        self.n += 1
        await self.ws.send_json({"id": self.n, "type": type_, **kw})
        while True:
            m = await self.ws.receive_json()
            if m.get("id") == self.n:
                if not m.get("success"):
                    raise ApiError(f"{type_} {json.dumps(kw)}: {m.get('error')}")
                return m.get("result")


async def connect(session: aiohttp.ClientSession, url: str, token: str, wait: float) -> aiohttp.ClientWebSocketResponse:
    """Retry until HA accepts auth. A rejected token is fatal at once; anything
    that looks like "HA is still starting" is retried until the deadline."""
    deadline = time.monotonic() + wait
    last = ""
    while True:
        try:
            ws = await session.ws_connect(url, timeout=aiohttp.ClientWSTimeout(ws_close=10), heartbeat=30)
            hello = await ws.receive_json(timeout=30)
            if hello.get("type") != "auth_required":
                raise ConnectionError(f"unexpected greeting {hello.get('type')}")
            await ws.send_json({"type": "auth", "access_token": token})
            r = await ws.receive_json(timeout=30)
            if r.get("type") == "auth_ok":
                return ws
            await ws.close()
            raise AuthError(f"auth rejected: {r.get('type')} {r.get('message', '')}")
        except ApiError:
            raise
        except (OSError, aiohttp.ClientError, asyncio.TimeoutError, ConnectionError, TypeError, ValueError) as e:
            last = f"{type(e).__name__}: {e}"
        if time.monotonic() >= deadline:
            raise TimeoutError(f"HA not ready after {wait:.0f}s ({last})")
        await asyncio.sleep(5)


async def snapshot(ws: Ws) -> Json:
    return {
        "floors": await ws.call("config/floor_registry/list"),
        "labels": await ws.call("config/label_registry/list"),
        "areas": await ws.call("config/area_registry/list"),
        "devices": await ws.call("config/device_registry/list"),
        "entities": await ws.call("config/entity_registry/list"),
        "entries": await ws.call("config_entries/get"),
        "config": await ws.call("get_config"),
    }


def live_core(cfg: Json) -> Json:
    """The tracked core keys from get_config. get_config reports the unit
    system as a dict of units; config/core/update takes its NAME."""
    out = {k: cfg.get(k) for k in CORE_KEYS if k != "unit_system"}
    temp = (cfg.get("unit_system") or {}).get("temperature")
    out["unit_system"] = "us_customary" if temp == "°F" else "metric" if temp == "°C" else None
    return out


def dev_macs(d: Json) -> list[str]:
    """MACs a device is known by: Bluetooth address first, then network MAC."""
    conns = d.get("connections") or []
    bt = [c[1].upper() for c in conns if c[0] == "bluetooth"]
    net = [c[1].upper() for c in conns if c[0] == "mac"]
    return bt + net


def find_device(devices: list[Json], mac: str) -> Json | None:
    mac = mac.upper()
    return next((d for d in devices if mac in dev_macs(d)), None)


def device_entities(entities: list[Json], dev: Json, mac: str) -> list[tuple[Json, str]]:
    """(entity, key) for each entity whose unique_id is "<MAC>-<key>" (govee_ble's
    scheme). Integrations with other unique_id schemes yield nothing, so their
    entity IDs are simply not managed."""
    out = []
    for e in entities:
        if e.get("device_id") != dev["id"]:
            continue
        uid: str = e.get("unique_id") or ""
        if uid.upper().startswith(mac.upper() + "-"):
            out.append((e, uid[len(mac) + 1 :].lower()))
    return out


def live_prefix(ents: list[tuple[Json, str]]) -> str | None:
    """The common <prefix> if every managed entity is <domain>.<prefix>_<key>."""
    prefixes = set()
    for e, key in ents:
        obj = e["entity_id"].split(".", 1)[1]
        if not obj.endswith("_" + key):
            return None
        prefixes.add(obj[: -len(key) - 1])
    return prefixes.pop() if len(prefixes) == 1 else None


# ---------------------------------------------------------------- reconcile


def empty(v: Any) -> bool:
    return v is None or v == "" or v == []


def decide(spec_v: Any, last_v: Any, live_v: Any, enforce: bool) -> str:
    """ok | apply | drift, for one scalar field."""
    if live_v == spec_v:
        return "ok"
    if enforce or empty(live_v) or spec_v != last_v:
        return "apply"
    return "drift"


def plan_labels(spec_s: set[str], last_s: set[str], live_s: set[str], enforce: bool) -> tuple[set[str] | None, bool]:
    """(new label set or None if unchanged, drift?). Labels are not "filled":
    an area with its labels cleared in the UI is drift, not a gap."""
    if live_s == spec_s:
        return None, False
    if enforce:
        return spec_s, False
    new = (live_s | (spec_s - last_s)) - (last_s - spec_s)
    return (new if new != live_s else None), new != spec_s


async def reconcile(ws: Ws, spec: Json, last: Json, dry: bool, enforce: bool) -> tuple[int, int]:
    changes = drifts = 0

    def change(msg: str) -> None:
        nonlocal changes
        changes += 1
        log(("would " if dry else "") + msg)

    def drift(msg: str) -> None:
        nonlocal drifts
        drifts += 1
        log(f"drift (UI wins, left alone): {msg}")

    # ---- core settings (elevation, units, time zone, ...; never the location)
    cfg = await ws.call("get_config")
    if spec.get("core") and cfg.get("config_source") == "yaml":
        # configuration.yaml's `homeassistant:` block would own these, and HA
        # refuses UI/API edits then. home-assistant.nix keeps it empty on purpose.
        log("note: HA's core config is YAML-owned; the spec's core section is not applied")
    elif spec.get("core"):
        live = live_core(cfg)
        was = last.get("core", {})
        upd = {}
        for k, v in spec["core"].items():
            act = decide(v, was.get(k), live.get(k), enforce)
            if act == "apply":
                upd[k] = v
            elif act == "drift":
                drift(f"core {k}: spec {v!r}, HA {live.get(k)!r}")
        if upd:
            change(f"update core config: {upd}")
            if not dry:
                await ws.call("config/core/update", **upd)

    # ---- floors (keyed by floor_id)
    floors = {f["floor_id"]: f for f in await ws.call("config/floor_registry/list")}
    for fid, want in spec["floors"].items():
        have = floors.get(fid)
        if have is None:
            change(f"create floor {fid} ({want['name']}, level {want.get('level')})")
            if not dry:
                r = await ws.call("config/floor_registry/create", name=want["name"], level=want.get("level"))
                if r["floor_id"] != fid:
                    raise ApiError(f"floor {want['name']!r} was created as {r['floor_id']!r}, spec says {fid!r}")
            continue
        was = last["floors"].get(fid, {})
        upd: Json = {}
        for k in ("name", "level"):
            act = decide(want.get(k), was.get(k), have.get(k), enforce)
            if act == "apply":
                upd[k] = want.get(k)
            elif act == "drift":
                drift(f"floor {fid} {k}: spec {want.get(k)!r}, HA {have.get(k)!r}")
        if upd:
            change(f"update floor {fid}: {upd}")
            if not dry:
                await ws.call("config/floor_registry/update", floor_id=fid, **upd)
    for fid in sorted(set(last["floors"]) - set(spec["floors"])):
        if fid in floors:
            change(f"delete floor {fid} (removed from the spec)")
            if not dry:
                await ws.call("config/floor_registry/delete", floor_id=fid)

    # ---- labels (keyed by name)
    labels = {l["name"]: l for l in await ws.call("config/label_registry/list")}
    label_ids: dict[str, str] = {n: l["label_id"] for n, l in labels.items()}
    for name, want in spec["labels"].items():
        have = labels.get(name)
        if have is None:
            change(f"create label {name!r}")
            if not dry:
                r = await ws.call("config/label_registry/create", name=name, **want)
                label_ids[name] = r["label_id"]
            continue
        was = last["labels"].get(name, {})
        upd = {}
        for k, v in want.items():
            act = decide(v, was.get(k), have.get(k), enforce)
            if act == "apply":
                upd[k] = v
            elif act == "drift":
                drift(f"label {name!r} {k}: spec {v!r}, HA {have.get(k)!r}")
        if upd:
            change(f"update label {name!r}: {upd}")
            if not dry:
                await ws.call("config/label_registry/update", label_id=have["label_id"], **upd)
    for name in sorted(set(last["labels"]) - set(spec["labels"])):
        if name in labels:
            change(f"delete label {name!r} (removed from the spec)")
            if not dry:
                await ws.call("config/label_registry/delete", label_id=labels[name]["label_id"])
    label_names = {lid: n for n, lid in label_ids.items()}

    # ---- areas (matched by NAME; HA's area_id is a slug fixed at creation)
    areas = {a["name"]: a for a in await ws.call("config/area_registry/list")}
    area_ids: dict[str, str] = {n: a["area_id"] for n, a in areas.items()}
    for name, want in spec["areas"].items():
        floor = want.get("floor")
        icon = want.get("icon")
        want_labels = set(want.get("labels", []))
        have = areas.get(name)
        if have is None:
            change(f"create area {name!r} floor={floor} icon={icon} labels={sorted(want_labels)}")
            if not dry:
                kw: Json = {"name": name, "labels": [label_ids.get(l, f"<new:{l}>") for l in sorted(want_labels)]}
                if floor:  # HA rejects floor_id=None on create
                    kw["floor_id"] = floor
                if icon:
                    kw["icon"] = icon
                r = await ws.call("config/area_registry/create", **kw)
                area_ids[name] = r["area_id"]
            continue
        was = last["areas"].get(name, {})
        upd = {}
        act = decide(floor, was.get("floor"), have.get("floor_id"), enforce)
        if act == "apply":
            upd["floor_id"] = floor
        elif act == "drift":
            drift(f"area {name!r} floor: spec {floor!r}, HA {have.get('floor_id')!r}")
        if icon:  # no icon in the spec = no opinion
            act = decide(icon, was.get("icon"), have.get("icon"), enforce)
            if act == "apply":
                upd["icon"] = icon
            elif act == "drift":
                drift(f"area {name!r} icon: spec {icon!r}, HA {have.get('icon')!r}")
        live_l = {label_names.get(i, i) for i in have.get("labels") or []}
        new_l, dr = plan_labels(want_labels, set(was.get("labels", [])), live_l, enforce)
        if new_l is not None:
            upd["labels"] = sorted(label_ids.get(l, l) for l in new_l)
        if dr:
            drift(f"area {name!r} labels: spec {sorted(want_labels)}, HA {sorted(live_l)}")
        if upd:
            change(f"update area {name!r}: {upd}")
            if not dry:
                await ws.call("config/area_registry/update", area_id=have["area_id"], **upd)
    for name in sorted(set(last["areas"]) - set(spec["areas"])):
        if name in areas:
            change(f"delete area {name!r} (removed from the spec)")
            if not dry:
                await ws.call("config/area_registry/delete", area_id=areas[name]["area_id"])
    extra = sorted(set(areas) - set(spec["areas"]) - set(last["areas"]))
    if extra:
        log(f"note: areas in HA but not in the spec (the watcher will propose them): {extra}")
    area_names = {aid: n for n, aid in area_ids.items()}

    # ---- devices + their entity IDs (matched by MAC)
    devices = await ws.call("config/device_registry/list")
    entities = await ws.call("config/entity_registry/list")
    for key, want in spec["devices"].items():
        mac = want["mac"].upper()
        dev = find_device(devices, mac)
        if dev is None:
            log(f"skip device {key} ({mac}): not paired in HA yet")
            continue
        was = last["devices"].get(key, {})
        fresh = dev.get("name_by_user") is None  # never named: a new pairing
        upd = {}
        if want.get("name"):
            act = decide(want["name"], was.get("name"), dev.get("name_by_user"), enforce)
            if act == "apply":
                upd["name_by_user"] = want["name"]
            elif act == "drift":
                drift(f"device {key} name: spec {want['name']!r}, HA {dev.get('name_by_user')!r}")
        if want.get("area"):
            live_area = area_names.get(dev.get("area_id") or "")
            act = decide(want["area"], was.get("area"), live_area, enforce)
            if act == "apply":
                aid = area_ids.get(want["area"])
                if aid is None and not dry:
                    raise ApiError(f"device {key}: area {want['area']!r} does not exist")
                upd["area_id"] = aid
            elif act == "drift":
                drift(f"device {key} area: spec {want['area']!r}, HA {live_area!r}")
        if upd:
            change(f"update device {key}: {upd}")
            if not dry:
                await ws.call("config/device_registry/update", device_id=dev["id"], **upd)
        prefix = want.get("entityPrefix")
        if not prefix:
            continue
        for e, k in device_entities(entities, dev, mac):
            target = f"{e['entity_id'].split('.', 1)[0]}.{prefix}_{k}"
            if e["entity_id"] == target:
                continue
            if enforce or fresh or prefix != was.get("entityPrefix"):
                change(f"rename entity {e['entity_id']} -> {target}")
                if not dry:
                    await ws.call("config/entity_registry/update", entity_id=e["entity_id"], new_entity_id=target)
            else:
                drift(f"device {key} entity {e['entity_id']}: spec wants {target}")
    return changes, drifts


# ---------------------------------------------------------------- derive (watch)


def slug(s: str) -> str:
    return re.sub(r"[^a-z0-9]+", "-", s.lower()).strip("-")


def derive(base: Json, snap: Json) -> tuple[Json, list[str]]:
    """The spec as it should read, given HA's live state. UI wins, except where
    the live value is empty and the reconcile would fill it from the spec."""
    notes: list[str] = []
    live_area_names = {a["name"] for a in snap["areas"]}
    missing = [n for n in base["areas"] if n not in live_area_names]
    if base["areas"] and len(missing) * 2 > len(base["areas"]):
        notes.append(
            f"{len(missing)} of {len(base['areas'])} spec areas are missing from HA: looks like a fresh "
            "or unreconciled HA, so nothing is proposed"
        )
        return copy.deepcopy(base), notes

    out: Json = {"floors": {}, "labels": {}, "areas": {}, "devices": {}}

    if "core" in base:
        live = live_core(snap["config"])
        out["core"] = {k: (live.get(k) if not empty(live.get(k)) else base["core"].get(k)) for k in CORE_KEYS}

    for f in snap["floors"]:
        b = base["floors"].get(f["floor_id"], {})
        lvl = f.get("level") if f.get("level") is not None else b.get("level")
        out["floors"][f["floor_id"]] = {"name": f["name"], "level": lvl}

    label_names: dict[str, str] = {}
    for l in snap["labels"]:
        label_names[l["label_id"]] = l["name"]
        b = base["labels"].get(l["name"], {})
        e: Json = {}
        for k in ("icon", "color"):
            v = l.get(k) if not empty(l.get(k)) else b.get(k)
            if v is not None:
                e[k] = v
        out["labels"][l["name"]] = e

    area_names: dict[str, str] = {}
    for a in snap["areas"]:
        area_names[a["area_id"]] = a["name"]
        b = base["areas"].get(a["name"], {})
        e = {"floor": a.get("floor_id") if a.get("floor_id") else b.get("floor")}
        icon = a.get("icon") or b.get("icon")
        if icon:
            e["icon"] = icon
        lbl = sorted(label_names.get(i, i) for i in a.get("labels") or [])
        if lbl:
            e["labels"] = lbl
        out["areas"][a["name"]] = e

    domains = {c["entry_id"]: c["domain"] for c in snap["entries"]}
    claimed: set[str] = set()
    for key, b in base["devices"].items():
        dev = find_device(snap["devices"], b["mac"])
        if dev is None:
            out["devices"][key] = copy.deepcopy(b)  # not paired (yet): keep as is
            continue
        claimed.add(dev["id"])
        e = copy.deepcopy(b)
        if dev.get("name_by_user"):
            e["name"] = dev["name_by_user"]
        if dev.get("area_id") in area_names:
            e["area"] = area_names[dev["area_id"]]
        if b.get("entityPrefix"):
            ents = device_entities(snap["entities"], dev, b["mac"])
            p = live_prefix(ents)
            if p:
                e["entityPrefix"] = p
            elif ents:
                notes.append(f"device {key}: entity IDs follow no single prefix; keeping {b['entityPrefix']!r}")
        out["devices"][key] = e

    for dev in snap["devices"]:
        if dev["id"] in claimed or dev.get("disabled_by"):
            continue
        doms = {domains.get(c) for c in dev.get("config_entries") or []}
        macs = dev_macs(dev)
        if not (doms & TRACKED_DOMAINS) or not macs:
            continue
        if not (dev.get("name_by_user") or dev.get("area_id")):
            continue  # untouched in the UI: not adopted
        e = {"mac": macs[0]}
        if dev.get("name_by_user"):
            e["name"] = dev["name_by_user"]
        area = area_names.get(dev.get("area_id") or "")
        if area:
            e["area"] = area
        p = live_prefix(device_entities(snap["entities"], dev, macs[0]))
        if p:
            e["entityPrefix"] = p
        k = slug(f"{area or ''} {dev.get('name_by_user') or dev.get('name') or macs[0]}") or slug(macs[0])
        while k in out["devices"]:
            k += "-" + slug(macs[0][-5:])
        out["devices"][k] = e

    for section in ("floors", "labels", "areas"):
        for k in base[section]:
            if k not in out[section]:
                notes.append(f"{section[:-1]} {k!r} is gone from HA: proposing its removal")
    return out, notes


def describe(base: Json, new: Json) -> list[str]:
    """Human-readable change list for the PR body."""
    lines: list[str] = []
    bc, nc = base.get("core", {}), new.get("core", {})
    for k in sorted(set(bc) | set(nc)):
        if bc.get(k) != nc.get(k):
            lines.append(f"- core **{k}**: `{json.dumps(bc.get(k), ensure_ascii=False)}` → `{json.dumps(nc.get(k), ensure_ascii=False)}`")
    for section in ("floors", "labels", "areas", "devices"):
        noun = section[:-1]
        b, n = base.get(section, {}), new.get(section, {})
        for k in sorted(set(n) - set(b)):
            attrs = ", ".join(f"{a} {json.dumps(v, ensure_ascii=False)}" for a, v in sorted(n[k].items()))
            lines.append(f"- new {noun} **{k}** ({attrs})")
        for k in sorted(set(b) - set(n)):
            lines.append(f"- removed {noun} **{k}** (deleted in the UI)")
        for k in sorted(set(b) & set(n)):
            for a in sorted(set(b[k]) | set(n[k])):
                if b[k].get(a) != n[k].get(a):
                    lines.append(f"- {noun} **{k}**: {a} `{json.dumps(b[k].get(a), ensure_ascii=False)}` → `{json.dumps(n[k].get(a), ensure_ascii=False)}`")
    return lines


def no_autolink(s: str) -> str:
    # Forgejo turns "#12" into an /issues/ link that 404s for a PR.
    return re.sub(r"#(?=\d)", "# ", s)


# ---------------------------------------------------------------- Forgejo


class Forge:
    def __init__(self, session: aiohttp.ClientSession, api: str, token: str, repo: str) -> None:
        self.s, self.api, self.repo = session, api.rstrip("/"), repo
        self.h = {"Authorization": f"token {token}", "Accept": "application/json"}

    async def req(self, method: str, path: str, ok: tuple[int, ...] = (200, 201, 204), **kw: Any) -> tuple[int, Any]:
        url = f"{self.api}/repos/{self.repo}{path}"
        async with self.s.request(method, url, headers=self.h, timeout=aiohttp.ClientTimeout(total=60), **kw) as r:
            body = await r.text()
            data = json.loads(body) if body and r.content_type == "application/json" else body
            if r.status not in ok:
                raise ApiError(f"forgejo {method} {path} -> {r.status}: {str(data)[:300]}")
            return r.status, data

    async def file(self, ref: str) -> tuple[str, str] | None:
        st, d = await self.req("GET", f"/contents/{SPEC_PATH}", ok=(200, 404), params={"ref": ref})
        if st == 404:
            return None
        return base64.b64decode(d["content"]).decode(), d["sha"]

    async def open_pr(self) -> Json | None:
        _, prs = await self.req("GET", "/pulls", params={"state": "open", "limit": "50"})
        return next((p for p in prs if p["head"]["ref"] == BRANCH), None)

    async def branch_exists(self) -> bool:
        st, _ = await self.req("GET", f"/branches/{BRANCH}", ok=(200, 404))
        return st == 200

    async def sync(self, base_text: str, new_text: str, body: str) -> None:
        pr = await self.open_pr()
        if new_text == base_text:
            if pr:
                await self.req("POST", f"/issues/{pr['number']}/comments",
                               json={"body": "HA matches main again; nothing to merge. Closing."})
                await self.req("PATCH", f"/pulls/{pr['number']}", json={"state": "closed"})
                log(f"closed {pr['html_url']}: HA matches main again")
            if await self.branch_exists():
                await self.req("DELETE", f"/branches/{BRANCH}", ok=(204, 404))
            return
        if not pr and await self.branch_exists():
            # leftover from a closed PR: start clean from main
            await self.req("DELETE", f"/branches/{BRANCH}", ok=(204, 404))
        if not await self.branch_exists():
            await self.req("POST", "/branches", json={"new_branch_name": BRANCH, "old_ref_name": "main"})
        elif pr:
            try:  # bring the branch up to main so the PR stays mergeable
                await self.req("POST", f"/pulls/{pr['number']}/update", params={"style": "merge"}, ok=(200, 204, 409, 422))
            except ApiError as e:
                log(f"warning: could not update the drift branch from main: {e}")
        cur = await self.file(BRANCH)
        if cur is None or cur[0] != new_text:
            payload: Json = {
                "branch": BRANCH,
                "content": base64.b64encode(new_text.encode()).decode(),
                "message": no_autolink(f"{PR_TITLE}\n\n{body.split(chr(10) + chr(10) + '🤖')[0]}"),
            }
            if cur is None:
                await self.req("POST", f"/contents/{SPEC_PATH}", json=payload)
            else:
                payload["sha"] = cur[1]
                await self.req("PUT", f"/contents/{SPEC_PATH}", json=payload)
        if pr:
            await self.req("PATCH", f"/pulls/{pr['number']}", json={"body": body})
            log(f"updated {pr['html_url']}")
        else:
            _, d = await self.req("POST", "/pulls", json={"title": PR_TITLE, "head": BRANCH, "base": "main", "body": body})
            log(f"opened {d['html_url']}")


# ---------------------------------------------------------------- watch


def pr_body(changes: list[str], notes: list[str]) -> str:
    parts = [
        "Changes made in Home Assistant's UI that the registry spec on main does not have yet. "
        "Opened by `home-assistant-registry-watch` on gromit, which rewrote "
        f"`{SPEC_PATH}` from HA's live registries.",
        "",
        *changes,
    ]
    if notes:
        parts += ["", "Notes:", *[f"- {n}" for n in notes]]
    parts += [
        "",
        "Merge = the repo records what HA already looks like (no change in HA). "
        "Close it instead = the UI change is unwanted; then run the reconcile with `--enforce` "
        "to put the spec's values back.",
        "",
        ATTRIBUTION,
    ]
    return no_autolink("\n".join(parts))


async def check(a: argparse.Namespace, s: aiohttp.ClientSession, token: str, forge: Forge | None) -> None:
    deployed = json.load(open(a.spec))
    if a.base:
        base_text = open(a.base).read()
    else:
        assert forge
        got = await forge.file("main")
        if got is None:
            raise ApiError(f"{SPEC_PATH} not found on main")
        base_text = got[0]
    base = json.loads(base_text)
    if base != deployed:
        log("main's spec differs from the deployed one (deploy pending?); skipping this check")
        return
    raw = await connect(s, a.url, token, 120)
    try:
        snap = await snapshot(Ws(raw))
    finally:
        await raw.close()
    new, notes = derive(base, snap)
    new_text = dumps(new)
    for n in notes:
        log(f"note: {n}")
    changes = describe(base, new)
    body = pr_body(changes, notes)
    if a.no_push:
        if new_text == base_text:
            log("no drift: HA matches the spec; no PR")
        else:
            sys.stdout.writelines(difflib.unified_diff(
                base_text.splitlines(True), new_text.splitlines(True), "main/" + SPEC_PATH, "proposed/" + SPEC_PATH))
            log("---- PR body ----")
            log(body)
        return
    assert forge
    if new_text == base_text:
        log("no drift")
    else:
        log(f"drift: {len(changes)} change(s)")
    await forge.sync(base_text, new_text, body)


async def watch(a: argparse.Namespace) -> int:
    token = open(a.token_file).read().strip()
    async with aiohttp.ClientSession() as s:
        forge = None
        if not (a.no_push and a.base):
            forge = Forge(s, a.forge_api, open(a.forge_token_file).read().strip(), a.repo)
        if a.once:
            await check(a, s, token, forge)
            return 0
        backoff = 5.0
        dirty, last_event = True, time.monotonic()  # one check after startup too
        while True:
            try:
                raw = await connect(s, a.url, token, 300)
                ws = Ws(raw)
                for ev in EVENTS:
                    await ws.call("subscribe_events", event_type=ev)
                log(f"watching {len(EVENTS)} registry event types")
                backoff = 5.0
                while True:
                    due = last_event + a.debounce - time.monotonic() if dirty else 3600
                    if dirty and due <= 0:
                        try:
                            await check(a, s, token, forge)
                            dirty = False
                        except AuthError:
                            raise
                        except Exception as e:  # network, Forgejo, HA hiccup: retry after another quiet period
                            log(f"check failed, will retry: {type(e).__name__}: {e}")
                            last_event = time.monotonic()
                        continue
                    try:
                        # An outer deadline, NOT receive(timeout=...): aiohttp
                        # restarts that timeout every time a heartbeat PONG
                        # arrives (every 30 s), so a debounce longer than the
                        # heartbeat never ran out and no check ever ran.
                        m = await asyncio.wait_for(raw.receive(), timeout=max(1.0, due))
                    except asyncio.TimeoutError:
                        continue
                    if m.type != aiohttp.WSMsgType.TEXT:
                        raise ConnectionError(f"websocket {m.type.name}")
                    if json.loads(m.data).get("type") == "event":
                        dirty, last_event = True, time.monotonic()
            except AuthError as e:
                log(f"error: {e}")
                return 1
            except Exception as e:
                log(f"connection lost ({type(e).__name__}: {e}); retrying in {backoff:.0f}s")
                await asyncio.sleep(backoff)
                backoff = min(backoff * 2, 300)
                dirty, last_event = True, time.monotonic()


# ---------------------------------------------------------------- main


async def run_reconcile(a: argparse.Namespace) -> int:
    spec: Json = json.load(open(a.spec))
    last: Json = spec
    if a.state and os.path.exists(a.state):
        last = json.load(open(a.state))
    for section in ("core", "floors", "labels", "areas", "devices"):
        last.setdefault(section, {})
    token = open(a.token_file).read().strip()
    if not token:
        log("error: token file is empty")
        return 1
    async with aiohttp.ClientSession() as s:
        try:
            raw = await connect(s, a.url, token, a.wait)
        except TimeoutError as e:
            log(f"error: {e}")
            return 2
        except ApiError as e:
            log(f"error: {e}")
            return 1
        try:
            n, d = await reconcile(Ws(raw), spec, last, a.dry, a.enforce)
        except ApiError as e:
            log(f"error: {e}")
            return 1
        finally:
            await raw.close()
    if a.state and not a.dry:
        tmp = a.state + ".tmp"
        with open(tmp, "w") as f:
            f.write(dumps(spec))
        os.replace(tmp, a.state)
    log(f"{'dry run: ' if a.dry else ''}{n} change(s), {d} drift(s)"
        + ("" if n or d else ", already converged")
        + (" (drift is left for the watcher's PR)" if d else ""))
    return 0


def main() -> int:
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--spec", required=True, help="the deployed spec JSON")
    common.add_argument("--token-file", required=True)
    common.add_argument("--url", default="ws://127.0.0.1:8123/api/websocket")

    r = sub.add_parser("reconcile", parents=[common])
    r.add_argument("--wait", type=float, default=600)
    r.add_argument("--state", help="last-applied spec (three-way merge); none = treat the spec as last applied")
    r.add_argument("--dry", action="store_true")
    r.add_argument("--enforce", action="store_true", help="spec wins over the UI everywhere")

    w = sub.add_parser("watch", parents=[common])
    w.add_argument("--forge-api", default="http://127.0.0.1:3002/api/v1")
    w.add_argument("--forge-token-file")
    w.add_argument("--repo", default="ww4/flakes")
    w.add_argument("--debounce", type=float, default=600)
    w.add_argument("--base", help="read main's spec from this file instead of Forgejo (testing)")
    w.add_argument("--no-push", action="store_true", help="print the diff and PR body; touch nothing")
    w.add_argument("--once", action="store_true", help="one check now, then exit")

    f = sub.add_parser("fmt")
    f.add_argument("file")
    f.add_argument("--check", action="store_true")

    a = ap.parse_args()
    if a.cmd == "fmt":
        text = open(a.file).read()
        canon = dumps(json.loads(text))
        if a.check:
            if text != canon:
                log(f"{a.file} is not in canonical form; rewrite it with: fmt {a.file} > tmp && mv tmp {a.file}")
                return 1
            return 0
        sys.stdout.write(canon)
        return 0
    if a.cmd == "reconcile":
        return asyncio.run(run_reconcile(a))
    if not a.no_push and not a.forge_token_file:
        ap.error("watch needs --forge-token-file unless --no-push")
    return asyncio.run(watch(a))


if __name__ == "__main__":
    sys.exit(main())
