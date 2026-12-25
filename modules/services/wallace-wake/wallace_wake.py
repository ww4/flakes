"""wallace-wake: let callers on this machine use wallace while it sleeps.

wallace suspends when idle (hosts/wallace/power). This wakes it with a magic
packet when something here needs it, and holds the caller until it answers.

  gates     127.0.0.1:<port> -> wallace:<port>. A connection wakes wallace, then
            is relayed byte for byte.
  control   POST /wake        wake it; answers once it is up (503 if it is not)
            POST /steam/on    wake it, then start Steam there
            POST /steam/off   stop Steam there; never wakes it
            GET  /status      {"awake": bool}; never wakes it

Immich asks GET /ping every 30 s to decide whether its ML server is healthy.
Waking wallace for that would mean it never slept, so a gate marked `ping`
answers it here.

After a failed wake (powered off, or running Windows) callers are refused
straight away for COOLDOWN_S unless wallace answers by itself, so a build or a
photo job is not held up for a minute each time.

Config via environment: WAKE_HOST, WAKE_MAC, WAKE_BROADCAST, WAKE_POWER_PORT,
WAKE_CONTROL_PORT, WAKE_GATES ("listen:target[:ping],...").
"""

from __future__ import annotations

import asyncio
import json
import logging
import os
import socket
import sys
import time

log = logging.getLogger("wallace-wake")

PROBE_PORT = 22
PROBE_TIMEOUT_S = 1.5
WAKE_TIMEOUT_S = 60.0
COOLDOWN_S = 300.0
# SSH answers a moment before the containers' published ports do.
SERVICE_TIMEOUT_S = 30.0


def magic_packet(mac: str) -> bytes:
    raw = bytes.fromhex(mac.replace(":", ""))
    if len(raw) != 6:
        raise ValueError(f"not a MAC address: {mac}")
    return b"\xff" * 6 + raw * 16


class Waker:
    def __init__(self, host: str, mac: str, broadcast: str) -> None:
        self.host = host
        self.packet = magic_packet(mac)
        self.broadcast = broadcast
        self.failed_at: float | None = None
        self._lock = asyncio.Lock()

    async def connect(self, port: int, timeout: float = PROBE_TIMEOUT_S
                      ) -> tuple[asyncio.StreamReader, asyncio.StreamWriter]:
        return await asyncio.wait_for(asyncio.open_connection(self.host, port), timeout)

    async def awake(self) -> bool:
        try:
            _, w = await self.connect(PROBE_PORT)
        except (OSError, asyncio.TimeoutError):
            return False
        w.close()
        return True

    def send(self) -> None:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
            s.sendto(self.packet, (self.broadcast, 9))

    def cooling(self) -> bool:
        return self.failed_at is not None and time.monotonic() - self.failed_at < COOLDOWN_S

    async def wake(self, why: str) -> bool:
        if await self.awake():
            self.failed_at = None
            return True
        async with self._lock:  # one wake at a time; the others share its result
            if self.cooling():
                return False
            log.info("waking wallace for %s", why)
            start = time.monotonic()
            while time.monotonic() - start < WAKE_TIMEOUT_S:
                try:
                    self.send()
                except OSError as exc:
                    log.warning("cannot send the wake packet: %s", exc)
                if await self.awake():
                    log.info("awake after %.0f s", time.monotonic() - start)
                    self.failed_at = None
                    return True
                await asyncio.sleep(1)
            log.warning("no answer in %.0f s; not trying again for %.0f s",
                        WAKE_TIMEOUT_S, COOLDOWN_S)
            self.failed_at = time.monotonic()
            return False

    async def reach(self, port: int, why: str
                    ) -> tuple[asyncio.StreamReader, asyncio.StreamWriter] | None:
        """A connection to a service on wallace, waking it if need be."""
        if not await self.wake(why):
            return None
        deadline = time.monotonic() + SERVICE_TIMEOUT_S
        while True:
            try:
                return await self.connect(port)
            except (OSError, asyncio.TimeoutError) as exc:
                if time.monotonic() > deadline:
                    log.warning("wallace is up but port %d is not: %r", port, exc)
                    return None
                await asyncio.sleep(1)


def response(code: int, text: str, body: str, ctype: str = "text/plain") -> bytes:
    return (f"HTTP/1.1 {code} {text}\r\nContent-Type: {ctype}\r\n"
            f"Content-Length: {len(body.encode())}\r\nConnection: close\r\n\r\n{body}").encode()


UNAVAILABLE = response(503, "Service Unavailable", "wallace is not answering\n")


async def pump(src: asyncio.StreamReader, dst: asyncio.StreamWriter) -> None:
    while data := await src.read(65536):
        dst.write(data)
        await dst.drain()
    if dst.can_write_eof():
        dst.write_eof()


async def relay(a: tuple[asyncio.StreamReader, asyncio.StreamWriter],
                b: tuple[asyncio.StreamReader, asyncio.StreamWriter]) -> None:
    """Both ways until the server side is done, or either side breaks."""
    up = asyncio.create_task(pump(a[0], b[1]))
    down = asyncio.create_task(pump(b[0], a[1]))
    try:
        done, _ = await asyncio.wait({up, down}, return_when=asyncio.FIRST_COMPLETED)
        # The client finishing its request is not the end: the answer may still
        # be on its way.
        if up in done and up.exception() is None:
            await asyncio.wait({down})
    finally:
        for t in (up, down):
            t.cancel()
        await asyncio.gather(up, down, return_exceptions=True)


async def read_head(r: asyncio.StreamReader) -> bytes:
    """The request up to its blank line; b"" if nothing useful arrived."""
    try:
        return await asyncio.wait_for(r.readuntil(b"\r\n\r\n"), 15)
    except (asyncio.IncompleteReadError, asyncio.LimitOverrunError, asyncio.TimeoutError):
        return b""


async def close(w: asyncio.StreamWriter) -> None:
    w.close()
    try:
        await w.wait_closed()
    except OSError:
        pass


def gate(waker: Waker, target: int, answer_ping: bool):  # type: ignore[no-untyped-def]
    async def serve(r: asyncio.StreamReader, w: asyncio.StreamWriter) -> None:
        try:
            head = await read_head(r)
            if not head:
                return
            line = head.split(b"\r\n", 1)[0].decode("latin-1")
            if answer_ping and line.startswith("GET /ping "):
                w.write(UNAVAILABLE if waker.cooling() else response(200, "OK", "pong"))
                await w.drain()
                return
            up = await waker.reach(target, f"port {target}: {line.split('?')[0]}")
            if up is None:
                w.write(UNAVAILABLE)
                await w.drain()
                return
            try:
                up[1].write(head)
                await up[1].drain()
                await relay((r, w), up)
            finally:
                await close(up[1])
        except OSError as exc:
            log.info("port %d: connection ended: %s", target, exc)
        finally:
            await close(w)
    return serve


async def power_call(waker: Waker, port: int, path: str) -> bool:
    """POST to wallace's own power daemon."""
    conn = await waker.connect(port, 5)
    try:
        conn[1].write((f"POST {path} HTTP/1.1\r\nHost: wallace\r\nX-Homelab: 1\r\n"
                       "Content-Length: 0\r\nConnection: close\r\n\r\n").encode())
        await conn[1].drain()
        status = await asyncio.wait_for(conn[0].readline(), 75)
        return b" 200 " in status
    finally:
        await close(conn[1])


async def route(waker: Waker, power_port: int, method: str, path: str) -> tuple[int, dict[str, object]]:
    if (method, path) == ("GET", "/status"):
        return 200, {"awake": await waker.awake()}
    if (method, path) == ("POST", "/wake"):
        up = await waker.wake("a request on this box")
        return (200 if up else 503), {"awake": up}
    if (method, path) == ("POST", "/steam/on"):
        # A person pressed a button: try even if a recent wake failed.
        waker.failed_at = None
        conn = await waker.reach(power_port, "Steam")
        if conn is None:
            return 503, {"error": "wallace is not answering"}
        await close(conn[1])
        done = await power_call(waker, power_port, path)
        return (200 if done else 502), {"steam": "on", "ok": done}
    if (method, path) == ("POST", "/steam/off"):
        if not await waker.awake():
            return 200, {"steam": "off", "ok": True}
        done = await power_call(waker, power_port, path)
        return (200 if done else 502), {"steam": "off", "ok": done}
    return 404, {"error": "no such path"}


def control(waker: Waker, power_port: int):  # type: ignore[no-untyped-def]
    async def serve(r: asyncio.StreamReader, w: asyncio.StreamWriter) -> None:
        try:
            parts = (await read_head(r)).split(b"\r\n", 1)[0].decode("latin-1").split()
            if len(parts) != 3:
                return
            try:
                code, body = await route(waker, power_port, parts[0], parts[1])
            except (OSError, asyncio.TimeoutError) as exc:
                log.warning("%s %s failed: %r", parts[0], parts[1], exc)
                code, body = 502, {"error": "wallace stopped answering"}
            w.write(response(code, "OK" if code == 200 else "Error", json.dumps(body), "application/json"))
            await w.drain()
        except OSError:
            pass  # the caller hung up
        finally:
            await close(w)
    return serve


def parse_gates(spec: str) -> list[tuple[int, int, bool]]:
    out = []
    for item in filter(None, spec.split(",")):
        listen, target, *flags = item.split(":")
        if flags not in ([], ["ping"]):
            raise ValueError(f"bad gate: {item}")
        out.append((int(listen), int(target), bool(flags)))
    return out


async def main() -> None:
    logging.basicConfig(level=logging.INFO, format="%(message)s", stream=sys.stderr)
    env = os.environ
    waker = Waker(env["WAKE_HOST"], env["WAKE_MAC"], env["WAKE_BROADCAST"])
    servers = [await asyncio.start_server(control(waker, int(env["WAKE_POWER_PORT"])),
                                          "127.0.0.1", int(env["WAKE_CONTROL_PORT"]))]
    for listen, target, ping in parse_gates(env["WAKE_GATES"]):
        servers.append(await asyncio.start_server(gate(waker, target, ping), "127.0.0.1", listen))
    log.info("ready")
    await asyncio.gather(*(s.serve_forever() for s in servers))


if __name__ == "__main__":
    asyncio.run(main())
