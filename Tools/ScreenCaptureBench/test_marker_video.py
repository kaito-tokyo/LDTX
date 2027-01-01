# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
# SPDX-License-Identifier: Apache-2.0

import csv
from pathlib import Path
import tempfile
import unittest
from unittest import mock

import numpy as np

import marker_video as bench


class MarkerVideoTests(unittest.TestCase):
    def test_checks_inverse_row_and_luma_contrast(self):
        ids = np.array([1, 2, 1800, 3600, 0, 4095, 4, 8])
        bits = 255 * ((ids[:, None] >> np.arange(12)) & 1)
        rows = np.stack((bits, 255 - bits), axis=1)
        rows[6, 1, 1] = rows[6, 0, 1]
        rows[7, 0, 0] = 120
        data = rows.astype(np.uint8).repeat(4, axis=1).repeat(4, axis=2).tobytes()
        np.testing.assert_array_equal(bench.decode_cells(data), [1, 2, 1800, 3600, 0, 0, 0, 0])

    def test_does_not_repair_out_of_order_or_unreadable_ids(self):
        for seq in ([1, 0, 2], [3, 2], [2, 3400], [90, 1890], []):
            with self.subTest(seq=seq), self.assertRaises(ValueError):
                bench.unwrap(seq)

    def test_wrap_skips_and_repeats(self):
        np.testing.assert_array_equal(
            bench.unwrap([3598, 3600, 3600, 2, 3]), [3598, 3600, 3600, 3602, 3603]
        )

    def test_window_is_half_open_and_clips_holds(self):
        pts = np.array([0, 1, 3, 4, 5, 6, 7]) / 10
        stats = bench.window_stats(np.array([1, 2, 2, 4, 5, 5, 6]), pts, 0.05, 0.6)
        self.assertEqual(stats["frames"], 4)
        self.assertEqual(stats["repeated"], 1)
        self.assertEqual(stats["longest_run"], 2)
        self.assertAlmostEqual(stats["longest_hold_ms"], 300)
        self.assertAlmostEqual(stats["max_pts_step_ms"], 200)

    def test_rejects_incomplete_time_windows(self):
        for pts in ([0, 0.01], [0, 0, 1], [0.02, 0.5, 1]):
            with self.subTest(pts=pts), self.assertRaises(ValueError):
                bench.window_stats(np.arange(len(pts)), np.array(pts), 0, 1)

    def test_complete_clock_with_missing_and_repeated_picture(self):
        ids = np.arange(1, 181)
        ids[90] = 90
        with (
            mock.patch.object(bench, "read_numbers", return_value=ids),
            mock.patch.object(
                bench, "packet_times", return_value=(np.arange(180), np.ones(180), 1 / 60)
            ),
        ):
            stats = bench.summarize("unused", bench.REGION, 1, 1)
        self.assertEqual(stats["frames"], 60)
        self.assertAlmostEqual(stats["fps"], 60)
        self.assertEqual(stats["distinct_fps"], 59)
        self.assertEqual(stats["missing_ids"], 1)
        self.assertEqual(stats["repeated"], 1)
        self.assertEqual(stats["packet_discontinuities"], 0)

    def test_slow_source_with_continuous_output_and_wrapped_markers(self):
        ids = np.repeat(np.arange(1, 2 * bench.PERIOD + 1, 2), 2)
        codes = (ids - 1) % bench.PERIOD + 1
        samples = (np.arange(len(ids)), np.ones(len(ids)), 1 / 60)
        with (
            mock.patch.object(bench, "read_numbers", return_value=codes),
            mock.patch.object(bench, "packet_times", return_value=samples),
        ):
            stats = bench.summarize("unused", bench.REGION, 45, 30)
        self.assertAlmostEqual(stats["fps"], 60)
        self.assertEqual(stats["distinct_fps"], 30)
        self.assertEqual(stats["missing_ids"], 900)
        self.assertEqual(stats["longest_run"], 2)
        self.assertEqual(stats["packet_discontinuities"], 0)

    def test_reports_first_unreadable_span_in_presentation_time(self):
        codes = np.arange(1, 181)
        codes[:5] = 0  # Empty pre-roll is allowed.
        codes[60:83] = 0
        codes[110] = 0
        codes[-5:] = 0
        samples = (np.arange(180) + 30, np.ones(180), 1 / 60)
        with (
            mock.patch.object(bench, "read_numbers", return_value=codes),
            mock.patch.object(bench, "packet_times", return_value=samples),
            self.assertRaisesRegex(
                ValueError, r"24 unreadable markers.*PTS 1\.500000 s covers 23 frames \(383\.333 ms\)"
            ),
        ):
            bench.summarize("unused", bench.REGION, 1, 1)

    def test_csv_splits_the_final_window_without_counting_outside_ids(self):
        ids = np.arange(1, 3601)
        ids[2000] = 2000
        with (
            tempfile.TemporaryDirectory() as folder,
            mock.patch.object(bench, "read_numbers", return_value=ids),
            mock.patch.object(
                bench, "packet_times", return_value=(np.arange(3600), np.ones(3600), 1 / 60)
            ),
        ):
            path = Path(folder) / "test.csv"
            bench.summarize("unused", bench.REGION, 2, 40, path)
            with path.open() as handle:
                first, last = csv.DictReader(handle)
            self.assertEqual(first["frames"], "1800")
            self.assertEqual(first["missing_ids"], "0")
            self.assertEqual(first["distinct_fps"], "60.0")
            self.assertEqual(last["frames"], "600")
            self.assertEqual(last["missing_ids"], "1")
            self.assertEqual(last["distinct_fps"], "59.9")
            with self.assertRaises(FileExistsError):
                bench.summarize("unused", bench.REGION, 2, 40, path)


if __name__ == "__main__":
    unittest.main()
