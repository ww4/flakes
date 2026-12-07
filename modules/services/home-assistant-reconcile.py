"""Converge Home Assistant's registries (floors, labels, areas, devices, entity IDs)
on the declarative spec rendered by home-assistant-registry.nix.

Add and update only. It NEVER deletes or renames away anything the spec does not
name: an area made in the UI and absent from the spec is reported and left alone.

Exit status:
  0  converged (or, with --dry, the plan was printed)
  1  a real API error: HA refused a change, a floor came back with an unexpected
     id, the token was rejected. These must surface as a failed unit.
  2  HA never accepted a connection within --wait seconds. Also a failed unit,
     but by then the deploy that started us has long finished (see the module).
"""

from __future__ import annotations

import argparse
import asyncio
import json
import sys
import time
from typing import Any

import aiohttp

Json = dict[str, Any]


def log(msg: str) -> None:
    print(msg, flush=True)


class ApiError(Exception):
    pass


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
            ws = await session.ws_connect(url, timeout=aiohttp.ClientWSTimeout(ws_close=10))
            hello = await ws.receive_json(timeout=30)
            if hello.get("type") != "auth_required":
                raise ConnectionError(f"unexpected greeting {hello.get('type')}")
            await ws.send_json({"type": "auth", "access_token": token})
            r = await ws.receive_json(timeout=30)
            if r.get("type") == "auth_ok":
                return ws
            await ws.close()
            raise ApiError(f"auth rejected: {r.get('type')} {r.get('message', '')}")
        except ApiError:
            raise
        except (OSError, aiohttp.ClientError, asyncio.TimeoutError, ConnectionError, TypeError, ValueError) as e:
            last = f"{type(e).__name__}: {e}"
        if time.monotonic() >= deadline:
            raise TimeoutError(f"HA not ready after {wait:.0f}s ({last})")
        await asyncio.sleep(5)


async def reconcile(ws: Ws, spec: Json, dry: bool) -> int:
    changes = 0

    def change(msg: str) -> None:
        nonlocal changes
        changes += 1
        log(("would " if dry else "") + msg)

    # floors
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
        upd = {k: want[k] for k in ("name", "level") if k in want and have.get(k) != want[k]}
        if upd:
            change(f"update floor {fid}: {upd}")
            if not dry:
                await ws.call("config/floor_registry/update", floor_id=fid, **upd)

    # labels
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
        upd = {k: v for k, v in want.items() if have.get(k) != v}
        if upd:
            change(f"update label {name!r}: {upd}")
            if not dry:
                await ws.call("config/label_registry/update", label_id=have["label_id"], **upd)

    # areas (matched by NAME; HA's area_id is a slug fixed at creation)
    areas = {a["name"]: a for a in await ws.call("config/area_registry/list")}
    area_ids: dict[str, str] = {n: a["area_id"] for n, a in areas.items()}
    for name, want in spec["areas"].items():
        floor = want.get("floor")
        icon = want.get("icon")
        lids = [label_ids.get(l, f"<new:{l}>") for l in want.get("labels", [])]
        have = areas.get(name)
        if have is None:
            change(f"create area {name!r} floor={floor} icon={icon} labels={want.get('labels', [])}")
            if not dry:
                kw: Json = {"name": name, "labels": lids}
                if floor:  # HA rejects floor_id=None on create
                    kw["floor_id"] = floor
                if icon:
                    kw["icon"] = icon
                r = await ws.call("config/area_registry/create", **kw)
                area_ids[name] = r["area_id"]
            continue
        cur = sorted(have.get("labels") or [])
        new = sorted(set(cur) | set(lids))  # union: labels added in the UI stay
        upd: Json = {}
        if have.get("floor_id") != floor:
            upd["floor_id"] = floor
        if new != cur:
            upd["labels"] = new
        if icon and have.get("icon") != icon:  # no icon in the spec = leave the UI's alone
            upd["icon"] = icon
        if upd:
            change(f"update area {name!r}: {upd} (was floor={have.get('floor_id')} icon={have.get('icon')} labels={cur})")
            if not dry:
                await ws.call("config/area_registry/update", area_id=have["area_id"], **upd)
    extra = sorted(set(areas) - set(spec["areas"]))
    if extra:
        log(f"note: areas in HA but not in the spec (left alone): {extra}")

    # devices + their entity IDs
    devices = await ws.call("config/device_registry/list")
    entities = await ws.call("config/entity_registry/list")
    for key, want in spec["devices"].items():
        mac = want["mac"].upper()
        dev = next(
            (d for d in devices if any(c[0] == "bluetooth" and c[1].upper() == mac for c in d.get("connections") or [])),
            None,
        )
        if dev is None:
            log(f"skip device {key} ({mac}): not paired in HA yet")
            continue
        aid = area_ids.get(want["area"]) if want.get("area") else None
        if want.get("area") and aid is None and not dry:
            raise ApiError(f"device {key}: area {want['area']!r} does not exist")
        upd: Json = {}
        if want.get("name") and dev.get("name_by_user") != want["name"]:
            upd["name_by_user"] = want["name"]
        if want.get("area") and dev.get("area_id") != (aid or f"<new:{want['area']}>"):
            upd["area_id"] = aid
        if upd:
            change(f"update device {key}: {upd}")
            if not dry:
                await ws.call("config/device_registry/update", device_id=dev["id"], **upd)
        prefix = want.get("entityPrefix")
        if not prefix:
            continue
        for e in entities:
            if e.get("device_id") != dev["id"]:
                continue
            uid: str = e.get("unique_id") or ""
            if not uid.upper().startswith(mac + "-"):
                continue
            suffix = uid[len(mac) + 1 :].lower()
            target = f"{e['entity_id'].split('.', 1)[0]}.{prefix}_{suffix}"
            if e["entity_id"] != target:
                change(f"rename entity {e['entity_id']} -> {target}")
                if not dry:
                    await ws.call("config/entity_registry/update", entity_id=e["entity_id"], new_entity_id=target)
    return changes


async def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--spec", required=True)
    ap.add_argument("--token-file", required=True)
    ap.add_argument("--url", default="ws://127.0.0.1:8124/api/websocket")
    ap.add_argument("--wait", type=float, default=600)
    ap.add_argument("--dry", action="store_true")
    a = ap.parse_args()
    with open(a.spec) as f:
        spec: Json = json.load(f)
    with open(a.token_file) as f:
        token = f.read().strip()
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
            n = await reconcile(Ws(raw), spec, a.dry)
        except ApiError as e:
            log(f"error: {e}")
            return 1
        finally:
            await raw.close()
    log(f"{'dry run: ' if a.dry else ''}{n} change(s){'' if n else ', already converged'}")
    return 0


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))
