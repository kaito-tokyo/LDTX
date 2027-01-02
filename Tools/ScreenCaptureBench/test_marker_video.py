# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
# SPDX-License-Identifier: Apache-2.0

import csv
from fractions import Fraction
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
        pts = np.array([0, 1, 3, 4, 5, 6, 7])
        stats = bench.window_stats(
            np.array([1, 2, 2, 4, 5, 5, 6]), pts, Fraction(1, 2), 6, Fraction(1, 10), last_duration=1
        )
        self.assertEqual(stats["frames"], 4)
        self.assertEqual(stats["repeated"], 1)
        self.assertEqual(stats["longest_run"], 2)
        self.assertAlmostEqual(stats["longest_hold_ms"], 300)
        self.assertAlmostEqual(stats["max_pts_step_ms"], 200)

    def test_rejects_incomplete_time_windows(self):
        for pts in ([0, 1], [0, 0, 100], [2, 50, 100]):
            with self.subTest(pts=pts), self.assertRaises(ValueError):
                bench.window_stats(
                    np.arange(len(pts)), np.array(pts), 0, 100, Fraction(1, 100), last_duration=1
                )

    def test_last_readable_frame_must_cover_the_end_of_the_window(self):
        for padding in (0, 2):
            codes = np.pad(np.arange(1, 3601), (0, padding))
            pts = np.arange(len(codes)) * 1000
            durations = np.full_like(pts, 1000)
            packets = (pts, durations, Fraction(1, 60000))
            with (
                self.subTest(padding=padding),
                mock.patch.object(bench, "read_numbers", return_value=codes),
                mock.patch.object(bench, "packet_times", return_value=packets),
            ):
                stats = bench.summarize("unused", bench.REGION, 0, 60)
                self.assertEqual(stats["frames"], 3600)
                self.assertAlmostEqual(stats["longest_hold_ms"], 1000 / 60)
                durations[3599] -= 1
                with self.assertRaisesRegex(ValueError, "does not span"):
                    bench.summarize("unused", bench.REGION, 0, 60)

    def test_default_window_excludes_repeat_at_end_after_two_extra_opening_frames(self):
        ids = np.arange(1, 60 * 481 + 1)
        ids[60 * 480] = ids[60 * 480 - 1]
        codes = np.r_[1, 1, (ids - 1) % bench.PERIOD + 1]
        pts = np.arange(len(codes))
        with (
            tempfile.TemporaryDirectory() as folder,
            mock.patch.object(bench, "read_numbers", return_value=codes),
            mock.patch.object(
                bench, "packet_times", return_value=(pts, np.ones_like(pts), Fraction(1, 60))
            ),
        ):
            path = Path(folder) / "windows.csv"
            stats = bench.summarize("unused", bench.REGION, 120, 360, path)
            with path.open() as handle:
                blocks = list(csv.DictReader(handle))
        self.assertEqual(stats["frames"], 21600)
        self.assertEqual(stats["repeated"], 0)
        self.assertEqual(stats["missing_ids"], 0)
        self.assertEqual([int(row["frames"]) for row in blocks], [1800] * 12)
        self.assertEqual(sum(int(row["repeated"]) for row in blocks), 0)

    def test_fractional_tick_bounds_share_no_frames_or_packet_gaps(self):
        # At 60000/1001 fps the inferred origin follows the first packet by
        # 1/1001 tick. A large initial PTS would lose that fraction in seconds.
        pts = np.arange(1900) + 2**54
        durations = np.ones_like(pts)
        durations[[1797, 1798]] = 2
        packets = (pts, durations, Fraction(1001, 60000))
        with (
            tempfile.TemporaryDirectory() as folder,
            mock.patch.object(bench, "read_numbers", return_value=np.arange(1, len(pts) + 1)),
            mock.patch.object(bench, "packet_times", return_value=packets),
        ):
            path = Path(folder) / "windows.csv"
            stats = bench.summarize("unused", bench.REGION, 0, 31, path)
            with path.open() as handle:
                blocks = list(csv.DictReader(handle))
        self.assertEqual(stats["frames"], 1858)
        self.assertAlmostEqual(stats["fps"], 60000 / 1001)
        self.assertAlmostEqual(stats["longest_hold_ms"], 1001 / 60)
        self.assertEqual([int(row["frames"]) for row in blocks], [1798, 60])
        self.assertEqual([int(row["packet_discontinuities"]) for row in blocks], [1, 1])

    def test_complete_clock_with_missing_and_repeated_picture(self):
        ids = np.arange(1, 181)
        ids[90] = 90
        with (
            mock.patch.object(bench, "read_numbers", return_value=ids),
            mock.patch.object(
                bench, "packet_times", return_value=(np.arange(180), np.ones(180), Fraction(1, 60))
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
        samples = (np.arange(len(ids)), np.ones(len(ids)), Fraction(1, 60))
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
        samples = (np.arange(180) + 30, np.ones(180), Fraction(1, 60))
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
                bench, "packet_times", return_value=(np.arange(3600), np.ones(3600), Fraction(1, 60))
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
