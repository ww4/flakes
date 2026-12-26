import unittest
from unittest import mock

import wallace_power as wp

W = 1800.0


def ev(etype: int, code: int, value: int) -> bytes:
    return wp.EVENT.pack(0, 0, etype, code, value)


class Signals(unittest.TestCase):
    def test_quiet_box_is_not_in_use(self) -> None:
        s = wp.Sample(cpu=0.002, net_bps=24_000)
        self.assertEqual((wp.people(s), wp.work(s)), ([], []))

    def test_people(self) -> None:
        for s in (wp.Sample(game=True), wp.Sample(radio=True),
                  wp.Sample(input_age_s=5), wp.Sample(terminal_age_s=5)):
            self.assertEqual((len(wp.people(s)), wp.work(s)), (1, []), s)

    def test_work(self) -> None:
        for s in (wp.Sample(cpu=0.05), wp.Sample(net_bps=2e6),
                  wp.Sample(jobs=["nix build"]), wp.Sample(inhibitors=["x"])):
            self.assertEqual((wp.people(s), len(wp.work(s))), ([], 1), s)

    def test_unreadable_counts_as_work(self) -> None:
        for name in ("cpu", "net_bps", "game", "jobs", "inhibitors"):
            self.assertTrue(wp.work(wp.Sample(**{name: None})), name)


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
        self.assertTrue(wp.is_radio("ffmpeg", "ffmpeg -i u -f pulse House radio (all)"))


class Input(unittest.TestCase):
    def setUp(self) -> None:
        self.p = wp.Power(30, 3, "lo")
        self.p.last_input = 0.0

    def test_super_g(self) -> None:
        self.assertFalse(self.p.on_events(3, ev(1, 34, 1) + ev(1, 34, 0)))
        self.assertFalse(self.p.on_events(3, ev(1, 125, 1)))
        self.assertTrue(self.p.on_events(3, ev(1, 34, 1)))
        self.p.on_events(3, ev(1, 125, 0))
        self.assertFalse(self.p.on_events(3, ev(1, 34, 1)))

    def test_power_button_is_not_a_person(self) -> None:
        for name, human in (("Power Button\n", False), ("Logitech K400 Plus\n", True)):
            with mock.patch("builtins.open", mock.mock_open(read_data=name)):
                self.assertEqual(wp.is_human_input("/dev/input/event4"), human)

    def test_only_real_events_count_as_input(self) -> None:
        self.p.on_events(3, ev(0, 0, 0))
        self.assertEqual(self.p.last_input, 0.0)
        self.p.on_events(3, ev(2, 0, 1))
        self.assertGreater(self.p.last_input, 0.0)


class Terminals(unittest.TestCase):
    def age(self, uid: int) -> float:
        st = mock.Mock(st_uid=uid, st_atime=wp.time.time() - 5, st_mtime=0)
        with mock.patch.object(wp.glob, "glob", lambda _: ["/dev/pts/0"]), \
             mock.patch.object(wp.os, "stat", lambda _: st):
            return wp.Power.terminal_age()

    def test_build_terminals_are_not_people(self) -> None:
        self.assertLess(self.age(1000), 60)
        for uid in (0, 30001):
            self.assertGreater(self.age(uid), 1e8)


class Loop(unittest.TestCase):
    """step() against a pretend clock and machine. Times are minutes."""

    def setUp(self) -> None:
        self.now, self.asleep = 1e6, 0.0
        self.sample = lambda minute: wp.Sample()
        self.slept_at: list[float] = []
        for name, fake in (("time.monotonic", lambda: self.now), ("suspended_s", lambda: self.asleep)):
            patch = mock.patch.object(wp.time if "." in name else wp, name.split(".")[-1], fake)
            patch.start()
            self.addCleanup(patch.stop)
        self.p = wp.Power(30, 3, "lo")
        self.p.scan_inputs = self.p.tend_steam = lambda: None  # type: ignore[method-assign]
        self.p.take_sample = lambda: self.sample(self.minute())  # type: ignore[method-assign]
        self.p.suspend = self.fall_asleep  # type: ignore[method-assign]

    def minute(self) -> float:
        return (self.now - 1e6) / 60

    def fall_asleep(self) -> bool:
        self.slept_at.append(self.minute())
        self.asleep += 600
        return True

    def run_until_sleep(self, limit: float = 200) -> float:
        n, end = len(self.slept_at), self.minute() + limit
        while len(self.slept_at) == n:
            self.assertLess(self.minute(), end, "never slept")
            self.p.step()
            self.now += wp.SAMPLE_S
        return self.slept_at[-1]

    def test_person_gets_the_full_wait_and_only_once(self) -> None:
        self.sample = lambda m: wp.Sample(input_age_s=(m - 10) * 60 if m >= 10 else 0)
        self.assertAlmostEqual(self.run_until_sleep(), 41, delta=1)

    def test_job_wake_sleeps_soon_after_the_job(self) -> None:
        woke = self.run_until_sleep()
        self.p.woken_for_job()
        self.sample = lambda m: wp.Sample(jobs=["nix build"] if m < woke + 9 else [])
        self.assertAlmostEqual(self.run_until_sleep() - woke, 12, delta=1)

    def test_keyboard_wake_gets_the_full_wait(self) -> None:
        woke = self.run_until_sleep()
        self.assertAlmostEqual(self.run_until_sleep() - woke, 30, delta=1)

    def test_person_during_a_job_wake_gets_the_full_wait(self) -> None:
        woke = self.run_until_sleep()
        self.p.woken_for_job()
        self.sample = lambda m: wp.Sample(input_age_s=0 if m < woke + 2 else 1e9)
        self.assertAlmostEqual(self.run_until_sleep() - woke, 32, delta=1)

    def test_a_chat_is_a_person_even_if_the_job_notice_comes_second(self) -> None:
        woke = self.run_until_sleep()
        self.p.note_wake()
        self.now += 5
        self.p.person_here()
        self.now += 5
        self.p.woken_for_job()
        self.assertAlmostEqual(self.run_until_sleep() - woke, 30, delta=1)

    def test_job_does_not_cut_a_person_short(self) -> None:
        self.p.woken_for_job()  # it was already awake
        self.sample = lambda m: wp.Sample(jobs=["nix build"] if m < 5 else [])
        self.p.person_here()
        self.assertAlmostEqual(self.run_until_sleep(), 30, delta=1)

    def finish(self, steam: bool = True, procs: tuple = ()) -> tuple[bool, list[bool]]:
        calls: list[bool] = []
        self.p.steam = lambda on: bool(calls.append(on)) or True  # type: ignore[method-assign]
        with mock.patch.object(wp, "active", lambda unit: steam), \
             mock.patch.object(wp, "processes", lambda: list(procs)):
            done = self.p.finish()
            if done:
                self.p.step()
        return done, calls

    def test_done_sleeps_at_once(self) -> None:
        self.p.person_here()
        self.assertEqual(self.finish(), (True, [False]))
        self.assertEqual(len(self.slept_at), 1)

    def test_done_waits_for_a_job(self) -> None:
        self.p.person_here()
        self.sample = lambda m: wp.Sample(jobs=["nix build"] if m < 8 else [])
        self.p.step()
        self.finish()
        self.assertEqual(self.slept_at, [])
        self.assertAlmostEqual(self.run_until_sleep(), 11, delta=1)

    def test_done_never_kills_a_game(self) -> None:
        game = ("reaper", "reaper SteamLaunch AppId=285160 -- x")
        self.assertEqual(self.finish(procs=(game,)), (False, []))
        self.assertEqual(self.slept_at, [])

    def test_letting_go_of_the_keys_is_not_a_person(self) -> None:
        self.p.deaf_until = self.now + 10
        self.p.last_input = 0.0
        self.p.on_events(3, ev(1, 34, 0))
        self.assertEqual(self.p.last_input, 0.0)
        self.now += 11
        self.p.on_events(3, ev(1, 34, 0))
        self.assertEqual(self.p.last_input, self.now)

    def test_hold(self) -> None:
        self.p.awake_until = self.now + 120 * 60
        self.assertAlmostEqual(self.run_until_sleep(), 123, delta=1)

    def test_refused_sleep_waits_before_trying_again(self) -> None:
        tries: list[float] = []
        self.p.suspend = lambda: bool(tries.append(self.minute()))  # type: ignore[method-assign]
        for _ in range(130):
            self.p.step()
            self.now += wp.SAMPLE_S
        self.assertEqual(len(tries), 2)


if __name__ == "__main__":
    unittest.main()
