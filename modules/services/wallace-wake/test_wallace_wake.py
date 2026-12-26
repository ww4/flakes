import asyncio
import unittest

import wallace_wake as ww


async def ask(port: int, request: bytes) -> bytes:
    r, w = await asyncio.open_connection("127.0.0.1", port)
    w.write(request)
    await w.drain()
    data = await asyncio.wait_for(r.read(), 5)
    w.close()
    return data


def port_of(server: asyncio.Server) -> int:
    return server.sockets[0].getsockname()[1]


class Fake(ww.Waker):
    """A wallace that wakes `after` packets have been sent (None = never)."""

    def __init__(self, after: int | None = 0) -> None:
        super().__init__("127.0.0.1", "d8:bb:c1:0d:19:c7", "127.0.0.1", 1)
        self.after, self.sent = after, 0
        self.told: list[str] = []

    def tell(self, path: str) -> None:
        self.told.append(path)

    async def awake(self) -> bool:
        return self.after is not None and self.sent >= self.after

    def send(self) -> None:
        self.sent += 1


class Packet(unittest.TestCase):
    def test_magic_packet(self) -> None:
        p = ww.magic_packet("d8:bb:c1:0d:19:c7")
        self.assertEqual(len(p), 102)
        self.assertEqual(p[:12].hex(), "ffffffffffffd8bbc10d19c7")

    def test_gates(self) -> None:
        self.assertEqual(ww.parse_gates("3013:3003:ping,3014:3000:person,1:2"),
                         [(3013, 3003, "ping"), (3014, 3000, "person"), (1, 2, "")])
        with self.assertRaises(ValueError):
            ww.parse_gates("1:2:pong")


class Net(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self) -> None:
        self.seen: list[bytes] = []

        async def backend(r: asyncio.StreamReader, w: asyncio.StreamWriter) -> None:
            try:
                head = await r.readuntil(b"\r\n\r\n")
            except asyncio.IncompleteReadError:  # a bare connection check
                w.close()
                return
            body = await r.readexactly(5) if b"POST" in head else b""
            self.seen.append(head + body)
            await asyncio.sleep(0.05)
            w.write(b"HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nyes")
            await w.drain()
            w.close()

        self.backend = await asyncio.start_server(backend, "127.0.0.1", 0)

    async def asyncTearDown(self) -> None:
        self.backend.close()

    async def gate(self, waker: ww.Waker, kind: str = "ping") -> int:
        s = await asyncio.start_server(ww.gate(waker, port_of(self.backend), kind), "127.0.0.1", 0)
        self.addCleanup(s.close)
        return port_of(s)

    async def test_ping_never_wakes(self) -> None:
        w = Fake(after=1)
        out = await ask(await self.gate(w), b"GET /ping HTTP/1.1\r\n\r\n")
        self.assertIn(b"200 OK", out)
        self.assertTrue(out.endswith(b"pong"))
        self.assertEqual((w.sent, self.seen), (0, []))

    async def test_request_wakes_and_is_relayed_whole(self) -> None:
        w = Fake(after=1)
        out = await ask(await self.gate(w), b"POST /predict HTTP/1.1\r\n\r\nhello")
        self.assertTrue(out.endswith(b"yes"))
        self.assertEqual(w.sent, 1)
        self.assertEqual(self.seen, [b"POST /predict HTTP/1.1\r\n\r\nhello"])
        self.assertEqual(w.told, ["/woken-for-job"])

    async def test_job_on_an_awake_box_says_nothing(self) -> None:
        w = Fake()
        await ask(await self.gate(w), b"POST /predict HTTP/1.1\r\n\r\nhello")
        self.assertEqual(w.told, [])

    async def test_chat_is_a_person_whether_or_not_it_woke_the_box(self) -> None:
        for after in (0, 1):
            w = Fake(after)
            await ask(await self.gate(w, "person"), b"GET / HTTP/1.1\r\n\r\n")
            self.assertEqual(w.told, ["/person"])

    async def test_failed_wake_answers_503_then_fails_fast(self) -> None:
        ww.WAKE_TIMEOUT_S, old = 0.01, ww.WAKE_TIMEOUT_S
        self.addCleanup(setattr, ww, "WAKE_TIMEOUT_S", old)
        w = Fake(after=None)
        port = await self.gate(w)
        self.assertIn(b" 503 ", await ask(port, b"POST /predict HTTP/1.1\r\n\r\n"))
        self.assertEqual(w.sent, 1)
        self.assertIn(b" 503 ", await ask(port, b"POST /predict HTTP/1.1\r\n\r\n"))
        self.assertEqual(w.sent, 1)
        self.assertIn(b" 503 ", await ask(port, b"GET /ping HTTP/1.1\r\n\r\n"))

    async def test_callers_share_one_wake(self) -> None:
        w = Fake(after=1)
        self.assertEqual(await asyncio.gather(*(w.wake("x") for _ in range(5))), [True] * 5)
        self.assertEqual(w.sent, 1)

    async def test_done_and_status_do_not_wake(self) -> None:
        w = Fake(after=1)
        self.assertEqual((await ww.route(w, "POST", "/done"))[0], 200)
        self.assertEqual((await ww.route(w, "GET", "/status"))[1], {"awake": False, "steam": False})
        self.assertEqual(w.sent, 0)

    async def test_status_reports_steam(self) -> None:
        async def power(r: asyncio.StreamReader, wr: asyncio.StreamWriter) -> None:
            await r.readuntil(b"\r\n\r\n")
            wr.write(b'HTTP/1.0 200 OK\r\nContent-Type: application/json\r\n\r\n{"steam": true}')
            await wr.drain()
            wr.close()

        s = await asyncio.start_server(power, "127.0.0.1", 0)
        self.addCleanup(s.close)
        w = Fake()
        w.power_port = port_of(s)
        self.assertEqual(await ww.route(w, "GET", "/status"), (200, {"awake": True, "steam": True}))

    async def test_steam_on_wakes_then_calls(self) -> None:
        w = Fake(after=1)

        async def power(r: asyncio.StreamReader, wr: asyncio.StreamWriter) -> None:
            try:
                self.seen.append(await r.readuntil(b"\r\n\r\n"))
                wr.write(b"HTTP/1.0 200 OK\r\n\r\n")
                await wr.drain()
            except asyncio.IncompleteReadError:
                pass
            wr.close()

        s = await asyncio.start_server(power, "127.0.0.1", 0)
        self.addCleanup(s.close)
        w.power_port = port_of(s)
        self.assertEqual(await ww.route(w, "POST", "/steam/on"),
                         (200, {"steam": "on", "ok": True}))
        self.assertTrue(self.seen[-1].startswith(b"POST /steam/on "))
        self.assertIn(b"X-Homelab", self.seen[-1])
        self.assertEqual(w.told, [])  # a person asked, so not a job

    async def test_notice_is_retried_until_it_lands(self) -> None:
        answers = [b"HTTP/1.0 500 no\r\n\r\n", b"HTTP/1.0 200 OK\r\n\r\n"]
        done = asyncio.Event()

        async def power(r: asyncio.StreamReader, wr: asyncio.StreamWriter) -> None:
            self.seen.append((await r.readuntil(b"\r\n\r\n")).split(b" HTTP")[0])
            wr.write(answers.pop(0))
            await wr.drain()
            wr.close()
            if not answers:
                done.set()

        s = await asyncio.start_server(power, "127.0.0.1", 0)
        self.addCleanup(s.close)
        real = ww.Waker("127.0.0.1", "d8:bb:c1:0d:19:c7", "127.0.0.1", port_of(s))
        real.tell("/woken-for-job")
        await asyncio.wait_for(done.wait(), 5)
        self.assertEqual(self.seen, [b"POST /woken-for-job"] * 2)


if __name__ == "__main__":
    unittest.main()
