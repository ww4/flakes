import unittest
from unittest import mock

import wallace_power as wp

W = 1800.0


def ev(etype: int, code: int, value: int) -> bytes:
    return wp.EVENT.pack(0, 0, etype, code, value)


class Reasons(unittest.TestCase):
    def test_quiet_box_is_not_in_use(self) -> None:
        self.assertEqual(wp.reasons(wp.Sample(cpu=0.002, net_bps=24_000)), [])

    def test_each_kind_of_use_counts(self) -> None:
        for s in (wp.Sample(cpu=0.05), wp.Sample(net_bps=2e6), wp.Sample(game=True),
                  wp.Sample(jobs=["nix build"]), wp.Sample(inhibitors=["x"]),
                  wp.Sample(input_age_s=5), wp.Sample(terminal_age_s=5)):
            self.assertEqual(len(wp.reasons(s)), 1, s)

    def test_unreadable_means_in_use(self) -> None:
        for name in ("cpu", "net_bps", "game", "jobs", "inhibitors"):
            self.assertTrue(wp.reasons(wp.Sample(**{name: None})), name)


class Steam(unittest.TestCase):
    def test_idle_only_without_game_input_or_download(self) -> None:
        self.assertTrue(wp.steam_idle(wp.Sample(), W))
        for s in (wp.Sample(game=True), wp.Sample(game=None), wp.Sample(input_age_s=60),
                  wp.Sample(net_bps=2e6), wp.Sample(net_bps=None)):
            self.assertFalse(wp.steam_idle(s, W), s)

    def test_game_detection(self) -> None:
        self.assertTrue(wp.is_game("/x/reaper SteamLaunch AppId=285160 -- /y/proton waitforexitandrun"))
        self.assertFalse(wp.is_game("/nix/store/z/bin/gamescopereaper -- steam -tenfoot"))


class Jobs(unittest.TestCase):
    def test_find_jobs(self) -> None:
        self.assertEqual(wp.find_jobs([("nix-daemon", "nix-daemon --stdio ")]), ["nix build"])
        self.assertEqual(wp.find_jobs([("nix-daemon", "nix-daemon --daemon ")]), [])
        self.assertEqual(wp.find_jobs([("ffmpeg", "ffmpeg -i u -f pulse House radio (all)")]), ["house radio"])


class Input(unittest.TestCase):
    def setUp(self) -> None:
        self.p = wp.Power(30, "lo")
        self.p.last_input = 0.0

    def test_super_g(self) -> None:
        self.assertFalse(self.p.on_events(3, ev(1, 34, 1) + ev(1, 34, 0)))
        self.assertFalse(self.p.on_events(3, ev(1, 125, 1)))
        self.assertTrue(self.p.on_events(3, ev(1, 34, 1)))
        self.p.on_events(3, ev(1, 125, 0))
        self.assertFalse(self.p.on_events(3, ev(1, 34, 1)))

    def test_only_real_events_count_as_input(self) -> None:
        self.p.on_events(3, ev(0, 0, 0))
        self.assertEqual(self.p.last_input, 0.0)
        self.p.on_events(3, ev(2, 0, 1))
        self.assertGreater(self.p.last_input, 0.0)


class Loop(unittest.TestCase):
    """step() with the machine stubbed out."""

    def run_step(self, sample: wp.Sample, idle_for: float, awake: float = 0) -> tuple[list[str], list[bool]]:
        p = wp.Power(30, "lo")
        slept: list[str] = []
        steam: list[bool] = []
        p.scan_inputs = lambda: None  # type: ignore[method-assign]
        p.take_sample = lambda: sample  # type: ignore[method-assign]
        p.tend_steam = lambda: None  # type: ignore[method-assign]
        p.suspend = lambda: bool(slept.append("zz")) or True  # type: ignore[method-assign]
        p.last_use -= idle_for
        if awake:
            p.awake_until = wp.time.monotonic() + awake
        p.step()
        return slept, steam

    def test_sleeps_only_after_the_window(self) -> None:
        self.assertEqual(self.run_step(wp.Sample(), 1700)[0], [])
        self.assertEqual(self.run_step(wp.Sample(), 1900)[0], ["zz"])

    def test_use_or_hold_prevents_sleep(self) -> None:
        self.assertEqual(self.run_step(wp.Sample(cpu=0.5), 1900)[0], [])
        self.assertEqual(self.run_step(wp.Sample(cpu=None), 1900)[0], [])
        self.assertEqual(self.run_step(wp.Sample(), 1900, awake=600)[0], [])

    def test_sleeps_one_window_after_the_last_key_not_two(self) -> None:
        p = wp.Power(30, "lo")
        now = [1e6]
        slept: list[float] = []
        p.scan_inputs = p.note_wake = p.tend_steam = lambda: None  # type: ignore[method-assign]
        p.take_sample = lambda: wp.Sample(input_age_s=now[0] - 1e6)  # type: ignore[method-assign]
        p.suspend = lambda: bool(slept.append(now[0] - 1e6)) or True  # type: ignore[method-assign]
        with mock.patch.object(wp.time, "monotonic", lambda: now[0]):
            while not slept and now[0] < 1e6 + 7200:
                p.step()
                now[0] += wp.SAMPLE_S
        self.assertTrue(slept)
        self.assertLessEqual(slept[0], 32 * 60)
        self.assertGreaterEqual(slept[0], 30 * 60)


if __name__ == "__main__":
    unittest.main()
