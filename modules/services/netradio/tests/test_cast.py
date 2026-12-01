import json
import logging
import threading
import unittest
import urllib.error
import urllib.request
from http.server import ThreadingHTTPServer
from types import SimpleNamespace

from netradio import cast

logging.disable(logging.CRITICAL)

BASE = "http://192.168.1.10/radio"


class FakeMedia:
    def __init__(self, cc):
        self.cc = cc
        self.status = SimpleNamespace(content_id=None, player_state="UNKNOWN")
        self.played: list[tuple] = []

    def play_media(self, url, content_type, **kw):
        self.played.append((url, content_type, kw))
        self.cc.status.app_id = cast.DEFAULT_MEDIA_RECEIVER
        self.status.content_id = url
        self.status.player_state = "PLAYING"

    def block_until_active(self, timeout=None):
        pass


class FakeCast:
    """Only the surface cast.py touches, shaped like pychromecast 14's
    Chromecast: `status` is None until the device has answered."""

    def __init__(self, up: bool = True):
        self.status = SimpleNamespace(volume_level=0.3, volume_muted=False, app_id=None,
                                      display_name=None, is_stand_by=False) if up else None
        self.media_controller = FakeMedia(self)
        self.quits = 0
        self.name = "Kitchen speaker"

    @property
    def app_id(self):
        return self.status.app_id if self.status else None

    @property
    def app_display_name(self):
        return self.status.display_name if self.status else None

    def quit_app(self):
        self.quits += 1
        self.status.app_id = None
        self.media_controller.status = SimpleNamespace(content_id=None, player_state="IDLE")

    def set_volume(self, v):
        self.status.volume_level = v

    def set_volume_muted(self, m):
        self.status.volume_muted = m


def device(fake: FakeCast, **kw) -> cast.CastDevice:
    return cast.CastDevice("kitchen", "192.168.1.70", BASE, connect=lambda h, p: fake, **kw)


class CastDeviceTest(unittest.TestCase):
    def test_play_hands_the_device_our_lan_url(self):
        fake = FakeCast()
        d = device(fake)
        d.play("bluegrass")
        url, ctype, kw = fake.media_controller.played[-1]
        self.assertEqual(url, "http://192.168.1.10/radio/bluegrass.mp3")
        self.assertEqual(ctype, "audio/mpeg")
        self.assertEqual(kw["stream_type"], "LIVE")
        st = d.state()
        self.assertTrue(st["playing"])
        self.assertEqual(st["mount"], "bluegrass")
        self.assertEqual(st["volume"], 30)

    def test_unreachable_is_reported_not_raised(self):
        d = device(FakeCast(up=False))
        st = d.state()
        self.assertFalse(st["playing"])
        self.assertEqual(st["error"], "unreachable")
        with self.assertRaises(RuntimeError):
            d.play("bluegrass")

    def test_connect_failure_is_reported(self):
        def boom(h, p):
            raise OSError("no route to host")
        d = cast.CastDevice("kitchen", "192.168.1.70", BASE, connect=boom)
        self.assertIn("unreachable", d.state()["error"])

    def test_someone_elses_cast_is_not_ours(self):
        fake = FakeCast()
        fake.status.app_id, fake.status.display_name = "Spotify-ID", "Spotify"
        d = device(fake)
        st = d.state()
        self.assertEqual(st["mount"], "")
        self.assertFalse(st["playing"])
        self.assertEqual(st["app"], "Spotify")
        d.stop()
        self.assertEqual(fake.quits, 0, "stop must not end another app's session")

    def test_default_receiver_playing_a_foreign_url_is_not_claimed(self):
        fake = FakeCast()
        fake.status.app_id = cast.DEFAULT_MEDIA_RECEIVER
        fake.media_controller.status = SimpleNamespace(content_id="https://example.com/x.mp3",
                                                       player_state="PLAYING")
        d = device(fake)
        self.assertEqual(d.state()["mount"], "")
        d.stop()
        self.assertEqual(fake.quits, 0)

    def test_stop_ends_our_session(self):
        fake = FakeCast()
        d = device(fake)
        d.play("rain")
        d.stop()
        self.assertEqual(fake.quits, 1)
        self.assertFalse(d.state()["playing"])

    def test_volume_is_capped_and_steps(self):
        fake = FakeCast()
        d = device(fake, max_volume=60)
        d.volume(level=95)
        self.assertEqual(d.state()["volume"], 60)
        d.volume(step=-15)
        self.assertEqual(d.state()["volume"], 45)
        d.volume(level=-5)
        self.assertEqual(d.state()["volume"], 0)

    def test_mute(self):
        fake = FakeCast()
        d = device(fake)
        d.mute(True)
        self.assertTrue(d.state()["muted"])
        d.mute(False)
        self.assertFalse(d.state()["muted"])

    def test_parse_device(self):
        self.assertEqual(cast.parse_device("kitchen=192.168.1.70"), ("kitchen", "192.168.1.70", 8009))
        self.assertEqual(cast.parse_device("k=10.0.0.2:8010"), ("k", "10.0.0.2", 8010))
        with self.assertRaises(Exception):
            cast.parse_device("nope")


class HandlerTest(unittest.TestCase):
    """The HTTP contract the page and the device registry rely on."""

    def setUp(self):
        self.fake = FakeCast()
        self.devices = {"kitchen": device(self.fake)}
        self.srv = ThreadingHTTPServer(("127.0.0.1", 0), cast.make_handler(self.devices))
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()
        self.base = f"http://127.0.0.1:{self.srv.server_address[1]}"

    def tearDown(self):
        self.srv.shutdown()
        self.srv.server_close()

    def req(self, method, path, body=None):
        data = json.dumps(body).encode() if body is not None else None
        r = urllib.request.Request(self.base + path, data=data, method=method,
                                   headers={"Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(r, timeout=5) as resp:
                return resp.status, json.loads(resp.read())
        except urllib.error.HTTPError as e:
            return e.code, json.loads(e.read())

    def test_verbs(self):
        self.assertEqual(self.req("GET", "/kitchen/state")[0], 200)
        code, st = self.req("POST", "/kitchen/play", {"mount": "bluegrass"})
        self.assertEqual(code, 200)
        self.assertEqual(st["mount"], "bluegrass")
        code, st = self.req("POST", "/kitchen/volume", {"level": 25})
        self.assertEqual(st["volume"], 25)
        code, st = self.req("POST", "/kitchen/mute", {"on": True})
        self.assertTrue(st["muted"])
        code, st = self.req("POST", "/kitchen/stop", {})
        self.assertEqual((code, st["playing"]), (200, False))

    def test_bad_mount_and_unknown_device(self):
        self.assertEqual(self.req("POST", "/kitchen/play", {"mount": "../etc"})[0], 400)
        self.assertEqual(self.req("GET", "/nope/state")[0], 404)
        self.assertEqual(self.req("POST", "/kitchen/volume", {})[0], 400)

    def test_unreachable_device_answers_503(self):
        self.devices["kitchen"] = device(FakeCast(up=False))
        self.assertEqual(self.req("POST", "/kitchen/play", {"mount": "rain"})[0], 503)
        code, st = self.req("GET", "/kitchen/state")
        self.assertEqual((code, st["error"]), (200, "unreachable"))


if __name__ == "__main__":
    unittest.main()
