"""Regression tests for the public cumulative download chart."""
from datetime import datetime, timedelta, timezone
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch
from xml.etree import ElementTree as ET

from scripts.installer_trend import FIRST, history, observe, render, write_chart


START = datetime(2026, 12, 18, 7, 37, 19, tzinfo=timezone.utc)


class InstallerTrendTest(unittest.TestCase):
    def test_backfill_and_round_trip_do_not_change_badge(self):
        with TemporaryDirectory() as temp:
            folder = Path(temp)
            ledger = folder / "downloads.json"
            ledger.write_text('{"total": 67}')
            log = f"{int(START.timestamp())} abc123\n"
            with patch("scripts.installer_trend.subprocess.check_output",
                       side_effect=[log, b'{"total":65}']):
                write_chart(folder, START + timedelta(hours=1), "FETCH_HEAD")
            path = folder / "history.csv"
            self.assertEqual(history(path, None), [FIRST, (START, 65), (START + timedelta(hours=1), 67)])
            original = {p.name: p.read_bytes() for p in folder.iterdir()}
            write_chart(folder, START + timedelta(hours=2))
            self.assertEqual(original, {p.name: p.read_bytes() for p in folder.iterdir()})
            self.assertEqual(ledger.read_text(), '{"total": 67}')
            svg = ET.parse(folder / "downloads.svg")
            self.assertEqual(svg.findtext("{*}title"), "ESPA · GitHub installer downloads · 67 total")

    def test_flat_days_use_beijing_midnight(self):
        points = [(START, 65)]
        observe(points, START.replace(hour=15, minute=59), 65)
        observe(points, START.replace(hour=16, minute=0), 65)
        self.assertEqual(len(points), 2)
        self.assertEqual(points[-1][1], 65)

    def test_reject_bad_readings_and_damaged_history(self):
        for time, value in [(START, 64), (FIRST[0], 66), (START, -1), (START, True)]:
            with self.assertRaises(ValueError):
                observe([(START, 65)], time, value)
        with TemporaryDirectory() as temp:
            path = Path(temp) / "history.csv"
            path.write_text("timestamp_utc,total\n")
            with self.assertRaises(ValueError):
                history(path, None)

    def test_real_time_spacing_and_single_observation(self):
        for points in [[(START, 65)], [(START, 65), (START + timedelta(days=1), 65)]]:
            ET.fromstring(render(points))
        points = [(START + timedelta(hours=h), 65 + h) for h in (0, 1, 4)]
        svg = ET.fromstring(render(points))
        xs = [float(node.get("cx")) for node in svg.findall("{*}circle")]
        self.assertAlmostEqual((xs[1] - xs[0]) / (xs[-1] - xs[0]), .25, places=3)

    def test_long_history_has_bounded_size_and_keeps_endpoints(self):
        series = [(START + timedelta(hours=i), 65 + 1000*i) for i in range(10000)]
        svg = render(series)
        self.assertLess(len(svg), 40000)
        root = ET.fromstring(svg)
        self.assertIn("9,999,065", root.findtext("{*}title"))
        self.assertEqual(len(root.findall("{*}circle")), 2)
