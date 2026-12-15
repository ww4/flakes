"""A Bluetooth LE proxy for Home Assistant that runs on an ordinary Linux PC.

Home Assistant only takes remote Bluetooth listeners that speak the ESPHome
native API, the protocol an ESP32 running ESPHome's `bluetooth_proxy` speaks.
This program speaks the small part of that protocol a passive proxy needs, so
HA adopts the PC through its ESPHome integration as if it were one more ESP32
proxy. HA then merges what every proxy hears and uses whichever receiver hears
each device best; the existing integrations (govee_ble, etc.) see no difference.

What it does:
  - scans with BlueZ over D-Bus (through bleak), so bluetoothd keeps running
    and the desktop's own Bluetooth still works;
  - rebuilds each advertisement's raw AD structures from what BlueZ reports
    and forwards them in BluetoothLERawAdvertisementsResponse batches.

What it does NOT do: active connections (GATT), pairing, or encryption.
Plaintext API, so only the addresses in --allow may connect; everyone else is
dropped at accept time. Keep the port firewalled to the HA host as well.

Protocol reference: aioesphomeapi (api_pb2 + core.MESSAGE_TYPE_TO_PROTO). The
plaintext frame is 0x00, varint(payload length), varint(message type),
payload.
"""

from __future__ import annotations

import argparse
import asyncio
import logging
import socket
import time
import uuid as uuidlib

from aioesphomeapi import api_pb2 as pb
from aioesphomeapi.core import MESSAGE_TYPE_TO_PROTO
from bleak import BleakScanner
from bleak.backends.device import BLEDevice
from bleak.backends.scanner import AdvertisementData

log = logging.getLogger("ble-proxy")

TYPE_OF = {cls: num for num, cls in MESSAGE_TYPE_TO_PROTO.items()}

# What we claim to be. ESPHome API 1.12; an esphome_version at or above HA's
# STABLE_BLE_VERSION (2026.5.1 in HA 2026.11) so HA doesn't raise its
# "update your proxy firmware" repair for us.
API_MAJOR, API_MINOR = 1, 12
ESPHOME_VERSION = "2026.11.0"
FEATURE_PASSIVE_SCAN = 1 << 0
FEATURE_RAW_ADVERTISEMENTS = 1 << 5
SUBSCRIBE_RAW = 1 << 0

BATCH_INTERVAL = 0.2   # seconds between advertisement batches
BATCH_MAX = 16         # advertisements per message (ESPHome sends up to 16)
BASE_UUID_TAIL = "-0000-1000-8000-00805f9b34fb"


# ---------------------------------------------------------------- framing


def varint(n: int) -> bytes:
    out = bytearray()
    while True:
        b = n & 0x7F
        n >>= 7
        if n:
            out.append(b | 0x80)
        else:
            out.append(b)
            return bytes(out)


async def read_varint(reader: asyncio.StreamReader) -> int:
    shift = result = 0
    while True:
        b = (await reader.readexactly(1))[0]
        result |= (b & 0x7F) << shift
        if not b & 0x80:
            return result
        shift += 7
        if shift > 35:
            raise ValueError("varint too long")


def frame(msg) -> bytes:
    payload = msg.SerializeToString()
    return b"\x00" + varint(len(payload)) + varint(TYPE_OF[type(msg)]) + payload


# ------------------------------------------------------ advertisement bytes


def ad(kind: int, payload: bytes) -> bytes:
    if len(payload) > 254:
        payload = payload[:254]
    return bytes([len(payload) + 1, kind]) + payload


def short_uuid(u: str) -> bytes | None:
    """16-bit UUID bytes (little-endian) if u is on the Bluetooth base UUID."""
    u = u.lower()
    if u.startswith("0000") and u.endswith(BASE_UUID_TAIL):
        return int(u[4:8], 16).to_bytes(2, "little")
    return None


def raw_from(adv: AdvertisementData) -> bytes:
    """Rebuild AD structures from BlueZ's parsed view of an advertisement."""
    out = bytearray()
    if adv.local_name:
        out += ad(0x09, adv.local_name.encode()[:29])
    if adv.tx_power is not None:
        out += ad(0x0A, (adv.tx_power & 0xFF).to_bytes(1, "little"))
    shorts, longs = bytearray(), bytearray()
    for u in adv.service_uuids:
        s = short_uuid(u)
        if s is not None:
            shorts += s
        else:
            longs += uuidlib.UUID(u).bytes[::-1]
    if shorts:
        out += ad(0x03, bytes(shorts))
    if longs:
        out += ad(0x07, bytes(longs))
    for u, data in adv.service_data.items():
        s = short_uuid(u)
        if s is not None:
            out += ad(0x16, s + bytes(data))
        else:
            out += ad(0x21, uuidlib.UUID(u).bytes[::-1] + bytes(data))
    for company, data in adv.manufacturer_data.items():
        out += ad(0xFF, company.to_bytes(2, "little") + bytes(data))
    return bytes(out)


# ------------------------------------------------------------------ proxy


class Proxy:
    def __init__(self, name: str, mac: str, allow: set[str]) -> None:
        self.name, self.mac, self.allow = name, mac, allow
        self.subscribers: set[asyncio.StreamWriter] = set()
        self.pending: dict[int, pb.BluetoothLERawAdvertisement] = {}
        self.seen = 0

    # BLE side ------------------------------------------------------------
    def on_advert(self, device: BLEDevice, adv: AdvertisementData) -> None:
        if not self.subscribers:
            return
        props = (device.details or {}).get("props", {}) if isinstance(device.details, dict) else {}
        self.pending[int(device.address.replace(":", ""), 16)] = pb.BluetoothLERawAdvertisement(
            address=int(device.address.replace(":", ""), 16),
            rssi=adv.rssi,
            address_type=1 if props.get("AddressType") == "random" else 0,
            data=raw_from(adv),
        )
        self.seen += 1

    async def flusher(self) -> None:
        while True:
            await asyncio.sleep(BATCH_INTERVAL)
            if not self.pending or not self.subscribers:
                self.pending.clear()
                continue
            advs = list(self.pending.values())
            self.pending.clear()
            frames = b"".join(
                frame(pb.BluetoothLERawAdvertisementsResponse(advertisements=advs[i:i + BATCH_MAX]))
                for i in range(0, len(advs), BATCH_MAX)
            )
            for w in list(self.subscribers):
                try:
                    w.write(frames)
                except Exception:  # connection gone; the reader loop cleans up
                    self.subscribers.discard(w)

    # API side ------------------------------------------------------------
    def device_info(self) -> pb.DeviceInfoResponse:
        return pb.DeviceInfoResponse(
            uses_password=False,
            name=self.name,
            friendly_name=self.name,
            mac_address=self.mac,
            bluetooth_mac_address=self.mac,
            esphome_version=ESPHOME_VERSION,
            compilation_time="",
            model="Linux BlueZ (ble-proxy)",
            manufacturer="ble-proxy",
            project_name="homelab.ble-proxy",
            project_version="1.0",
            legacy_bluetooth_proxy_version=1,
            bluetooth_proxy_feature_flags=FEATURE_PASSIVE_SCAN | FEATURE_RAW_ADVERTISEMENTS,
            api_encryption_supported=False,
        )

    async def handle(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        peer = writer.get_extra_info("peername")[0]
        if peer not in self.allow:
            log.warning("refused connection from %s (not in --allow)", peer)
            writer.close()
            return
        log.info("client connected from %s", peer)
        try:
            while True:
                if (await reader.readexactly(1)) != b"\x00":
                    raise ValueError("not a plaintext frame (is HA set to use encryption?)")
                length = await read_varint(reader)
                mtype = await read_varint(reader)
                body = await reader.readexactly(length)
                cls = MESSAGE_TYPE_TO_PROTO.get(mtype)
                name = cls.__name__ if cls else f"type {mtype}"
                reply = None
                if cls is pb.HelloRequest:
                    req = pb.HelloRequest.FromString(body)
                    log.info("hello from %s (API %d.%d)", req.client_info, req.api_version_major, req.api_version_minor)
                    reply = pb.HelloResponse(api_version_major=API_MAJOR, api_version_minor=API_MINOR,
                                             server_info=f"ble-proxy {self.name}", name=self.name)
                elif cls is pb.AuthenticationRequest:
                    reply = pb.AuthenticationResponse(invalid_password=False)
                elif cls is pb.DeviceInfoRequest:
                    reply = self.device_info()
                elif cls is pb.ListEntitiesRequest:
                    reply = pb.ListEntitiesDoneResponse()
                elif cls is pb.PingRequest:
                    reply = pb.PingResponse()
                elif cls is pb.DisconnectRequest:
                    writer.write(frame(pb.DisconnectResponse()))
                    await writer.drain()
                    break
                elif cls is pb.SubscribeBluetoothLEAdvertisementsRequest:
                    flags = pb.SubscribeBluetoothLEAdvertisementsRequest.FromString(body).flags
                    if not flags & SUBSCRIBE_RAW:
                        log.warning("client asked for legacy (non-raw) advertisements; only raw is supported")
                    self.subscribers.add(writer)
                    log.info("advertisement subscription started")
                elif cls is pb.UnsubscribeBluetoothLEAdvertisementsRequest:
                    self.subscribers.discard(writer)
                elif cls is pb.SubscribeBluetoothConnectionsFreeRequest:
                    reply = pb.BluetoothConnectionsFreeResponse(free=0, limit=0)
                else:
                    # State/log/service subscriptions and anything else: we have
                    # no entities, logs or services, so silence is correct.
                    log.debug("ignoring %s", name)
                if reply is not None:
                    writer.write(frame(reply))
                    await writer.drain()
        except (asyncio.IncompleteReadError, ConnectionError):
            pass
        except Exception as e:
            log.warning("dropping %s: %r", peer, e)
        finally:
            self.subscribers.discard(writer)
            writer.close()
            log.info("client %s disconnected", peer)

    async def stats(self) -> None:
        last = time.monotonic()
        while True:
            await asyncio.sleep(300)
            now = time.monotonic()
            log.info("%d advertisements forwarded in the last %.0f s to %d subscriber(s)",
                     self.seen, now - last, len(self.subscribers))
            self.seen, last = 0, now


async def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--name", default=socket.gethostname(), help="device name shown in HA")
    ap.add_argument("--mac", required=True, help="the Bluetooth adapter's MAC (unique ID in HA)")
    ap.add_argument("--adapter", default="hci0")
    ap.add_argument("--listen", default="0.0.0.0")
    ap.add_argument("--port", type=int, default=6053)
    ap.add_argument("--allow", action="append", required=True,
                    help="client IP allowed to connect (repeatable)")
    ap.add_argument("--verbose", action="store_true")
    a = ap.parse_args()
    logging.basicConfig(level=logging.DEBUG if a.verbose else logging.INFO,
                        format="%(levelname)s %(message)s")

    proxy = Proxy(a.name, a.mac.upper(), set(a.allow))
    scanner = BleakScanner(proxy.on_advert, adapter=a.adapter, scanning_mode="active")
    await scanner.start()
    server = await asyncio.start_server(proxy.handle, a.listen, a.port)
    log.info("scanning on %s; ESPHome API on %s:%d for %s", a.adapter, a.listen, a.port, ", ".join(sorted(proxy.allow)))
    async with server:
        await asyncio.gather(server.serve_forever(), proxy.flusher(), proxy.stats())


if __name__ == "__main__":
    asyncio.run(main())
