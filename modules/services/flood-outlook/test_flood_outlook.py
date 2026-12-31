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

    def test_message_flags_a_bad_one(self):
        out = {n: [10, 20, 52, 54, 50, 40, 30] for n in ("gfs_seamless", "gem_seamless")} | {"icon_seamless": [10] * 7}
        title, body = f.message("start", DAY, out, 36, 51, 2)
        self.assertTrue(title.startswith("This could be bad"))
        self.assertIn("2 of them reach 51 ft", body)


if __name__ == "__main__":
    unittest.main()
