"""Run at build time: python -m unittest test_flood_outlook"""
import json
import unittest
from datetime import date, timedelta
from pathlib import Path

import flood_outlook as f

MODEL = json.loads((Path(__file__).parent / "model.json").read_text())
DAY = date(2025, 3, 1)


def run(rain_ahead: float) -> list[float]:
    flow = {g: {DAY - timedelta(days=k): 5.0 for k in range(2)} for g in f.GAUGES}
    ohio = {DAY - timedelta(days=k): 30.0 for k in range(3)}
    wet = {DAY - timedelta(days=k): .1 for k in range(130)}
    return f.predict(MODEL, DAY, flow, ohio, wet, wet, [rain_ahead] * 7, [rain_ahead] * 7)


class Outlook(unittest.TestCase):
    def test_rain_drives_the_river(self):
        self.assertLess(max(run(0)), 20)
        self.assertGreater(max(run(1.0)), 36)

    def test_rain_codes(self):
        self.assertEqual([f.parse_rain(x) for x in ("0.49", "T", "M", "0.50A", "S")], [.49, 0.0, None, None, None])

    def test_two_models_start_it_and_two_calm_days_end_it(self):
        event, s = f.decide({}, {"a": 40, "b": 20, "c": 20, "d": 20}, 36, 2)
        self.assertIsNone(event)
        event, s = f.decide(s, {"a": 40, "b": 37, "c": 20, "d": 20}, 36, 2)
        self.assertEqual(event, "start")
        event, s = f.decide(s, {"a": 41, "b": 37, "c": 20, "d": 20}, 36, 2)
        self.assertIsNone(event)
        event, s = f.decide(s, {"a": 50, "b": 48, "c": 44, "d": 30}, 36, 2)
        self.assertEqual(event, "worse")
        calm = {"a": 12, "b": 12, "c": 12, "d": 12}
        event, s = f.decide(s, calm, 36, 2)
        self.assertIsNone(event)
        event, s = f.decide(s, calm, 36, 2)
        self.assertEqual((event, s), ("over", {"active": False}))

    def test_turning_bad_is_told_even_without_a_big_rise(self):
        _, s = f.decide({}, {"a": 50, "b": 50, "c": 40}, 36, 2, 51)
        event, s = f.decide(s, {"a": 52, "b": 52, "c": 40}, 36, 2, 51)
        self.assertEqual(event, "worse")
        event, _ = f.decide(s, {"a": 53, "b": 52, "c": 40}, 36, 2, 51)
        self.assertIsNone(event)

    def test_message(self):
        out = {"gfs_seamless": [10, 20, 37, 40, 41, 30, 20], "gem_seamless": [10, 10, 10, 10, 38, 39, 10],
               "icon_seamless": [10] * 7}
        title, body = f.message("start", DAY, out, 36, 51, 2, 12.4)
        self.assertIn("Official forecast: 12 ft", body)
        self.assertTrue(title.isascii())  # it travels in an HTTP header
        self.assertIn("2 of 3 weather models", body)
        self.assertIn("Tuesday, March 4", body)
        self.assertNotIn("bad", title)

    def test_summary(self):
        now = 1743600000.0  # Wed, Apr 2, 2025

        def say(river: float, crest: float | None, *peaks: float, age: float = 3600) -> tuple[str, str]:
            rivers = {"updated": 1, "gauges": {"LPTK2": {
                "observed": [[now - 900, river]],
                "forecast": [] if crest is None else [[now - 9000, 60.0], [now + 3 * 86400, crest]]}}}
            runs = [{"time": now - age, "first_day": "2025-04-02",
                     "models": {n: {"stage": [9, 9, p]} for n, p in zip("ABCD", peaks)}}]
            r = f.summarize(rivers, runs, now)
            return r["level"], r["text"]

        self.assertEqual(say(9, 10, 9, 9, 9, 9), ("ok", "No flood in sight for the next 7 days"))
        self.assertEqual(say(9, 10, 40, 9, 9, 9)[0], "watch")
        self.assertEqual(say(9, 10, 40, 39, 9, 9), (
            "warn", "A flood is possible: 2 of 4 models reach the road, as early as Fri, Apr 4"))
        self.assertEqual(say(9, 43.5, 40, 39, 9, 9), (
            "warn", "Flood coming: 43.5 ft on Sat, Apr 5, reaching the basement"))
        self.assertEqual(say(9, 52, 9, 9, 9, 9)[0], "bad")
        self.assertEqual(say(9, 20, 52, 53, 9, 9), ("bad", "This could be bad: 2 of 4 models reach upstairs"))
        self.assertEqual(say(9, 38, 52, 53, 9, 9), (
            "bad", "Flood coming, and it could be bad: 2 of 4 models reach upstairs"))
        self.assertEqual(say(38, 36.5, 9, 9, 9, 9), ("warn", "Flooding now: river at 38.0 ft, not forecast to rise"))
        self.assertIn("forecast 42.0 ft on Sat", say(38, 42, 9, 9, 9, 9)[1])
        # Old or missing forecasts must never read as "no flood".
        self.assertEqual(say(9, 10, 9, 9, 9, 9, age=86400)[0], "unknown")
        self.assertEqual(say(9, None, 9, 9, 9, 9)[0], "unknown")
        self.assertEqual(f.summarize({}, [], now)["level"], "unknown")

    def test_message_flags_a_bad_one(self):
        out = {n: [10, 20, 52, 54, 50, 40, 30] for n in ("gfs_seamless", "gem_seamless")} | {"icon_seamless": [10] * 7}
        title, body = f.message("start", DAY, out, 36, 51, 2)
        self.assertTrue(title.startswith("This could be bad"))
        self.assertIn("2 of them reach 51 ft", body)


if __name__ == "__main__":
    unittest.main()
