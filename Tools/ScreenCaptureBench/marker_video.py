# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
# SPDX-License-Identifier: Apache-2.0

"""Prepare a muted 60 fps fixture or measure visible frame numbers after recording."""

import argparse
import csv
from fractions import Fraction
import json
from math import ceil
from pathlib import Path
import subprocess

import numpy as np


RATE = 60
PERIOD = RATE * 60
REGION = (240, 960, 768, 80)


def make_fixture(source, output):
    """Encode a minute of supplied video with a luma code and its complement."""
    filters = ["fps=60", "scale=1920:1080", "setsar=1", "format=yuv420p"]
    for bit in range(12):
        x = REGION[0] + 64 * bit
        enabled = f"bitand(n+1,{1 << bit})"
        for y, test in ((960, enabled), (1000, f"not({enabled})")):
            filters.append(f"drawbox=x={x}:y={y}:w=64:h=40:c=black:t=fill")
            filters.append(f"drawbox=x={x}:y={y}:w=64:h=40:c=white:t=fill:enable='{test}'")
    subprocess.run([
        "ffmpeg", "-nostdin", "-v", "error", "-xerror", "-n", "-i", str(source),
        "-map", "0:v:0", "-an", "-vf", ",".join(filters), "-frames:v", str(PERIOD),
        "-c:v", "libx264", "-preset", "veryfast", "-crf", "16", str(output),
    ], check=True)
    numbers = read_numbers(output)
    if not np.array_equal(numbers, np.arange(1, PERIOD + 1)):
        raise ValueError("Need a full minute of video and a readable code on every frame")


def parse_region(text):
    try:
        x, y, w, h = map(int, text.split(","))
    except ValueError as exc:
        raise argparse.ArgumentTypeError("Expected x,y,width,height") from exc
    if min(x, y) < 0 or w < 48 or h < 8:
        raise argparse.ArgumentTypeError("Use a nonnegative origin and at least 48 by 8 pixels")
    return x, y, w, h


def decode_cells(data):
    """Sample the center of every block. A bad inverse row invalidates the frame."""
    blocks = np.frombuffer(data, np.uint8).reshape(-1, 2, 4, 12, 4)
    centers = blocks[:, :, 1:3, :, 1:3].mean(axis=(2, 4))
    bright = centers > 128
    values = bright[:, 0] @ (1 << np.arange(12))
    valid = (bright[:, 0] != bright[:, 1]).all(axis=1)
    valid &= (np.abs(centers - 128) >= 64).all(axis=(1, 2))
    valid &= (values > 0) & (values <= PERIOD)
    return np.where(valid, values, 0)


def read_numbers(movie, region=REGION):
    x, y, w, h = region
    command = [
        "ffmpeg", "-v", "error", "-nostdin", "-xerror", "-i", str(movie),
        "-map", "0:v:0", "-an", "-vf", f"crop={w}:{h}:{x}:{y}:exact=1,scale=48:8:flags=area",
        "-fps_mode", "passthrough", "-enc_time_base:v", "demux", "-pix_fmt", "gray",
        "-f", "rawvideo", "-",
    ]
    chunks = []
    with subprocess.Popen(command, stdout=subprocess.PIPE) as decoder:
        try:
            while data := decoder.stdout.read(48 * 8 * 2048):
                chunks.append(decode_cells(data))
        finally:
            decoder.stdout.close()
        if decoder.wait():
            raise subprocess.CalledProcessError(decoder.returncode, command)
    if not chunks:
        raise ValueError("No video frames")
    return np.concatenate(chunks)


def packet_times(movie, stream="v:0"):
    """Read packet presentation times and durations in integer media timescale units."""
    probe = ["ffprobe", "-v", "error", "-select_streams", stream, "-show_entries"]
    base = subprocess.check_output(
        [*probe, "stream=time_base", "-of", "csv=p=0", str(movie)], text=True
    ).strip()
    if not base:
        raise ValueError(f"Missing stream {stream}")
    ticks = Fraction(base)
    command = [*probe, "packet=pts,duration", "-of", "csv=p=0", str(movie)]
    with subprocess.Popen(command, stdout=subprocess.PIPE) as reader:
        try:
            packets = np.loadtxt(reader.stdout, delimiter=",", dtype=np.int64, usecols=(0, 1), ndmin=2)
        finally:
            reader.stdout.close()
        if reader.wait():
            raise subprocess.CalledProcessError(reader.returncode, command)
    if len(packets) < 2 or np.any(packets[:, 1] <= 0):
        raise ValueError(f"Missing or incomplete packets in {stream}")
    pts, duration = packets[np.argsort(packets[:, 0])].T
    if np.any(np.diff(pts) <= 0):
        raise ValueError(f"Duplicate presentation timestamp in {stream}")
    return pts, duration, ticks


def unwrap(numbers):
    """Recover a counter that wraps at 3,600. Reject unknown or ambiguous transitions."""
    values = np.asarray(numbers, dtype=np.int64)
    if values.ndim != 1 or not len(values) or np.any((values < 1) | (values > PERIOD)):
        raise ValueError("Unreadable markers or empty sequence")
    steps = np.diff(values)
    steps[steps < -PERIOD // 2] += PERIOD
    if np.any((steps < 0) | (steps >= PERIOD // 2)):
        raise ValueError("Out-of-order frames or ambiguous wrap")
    return np.cumsum(np.r_[values[0], steps])


def packet_range(pts, start, end):
    """Return the slice bounds of a half-open window in packet ticks."""
    # An integer PTS reaches a fractional bound at its ceiling.
    return np.searchsorted(pts, [ceil(start), ceil(end)])


def window_stats(ids, pts, start, end, base, *, last_duration):
    """Count runs in [start, end) in packet ticks. The bounds can be fractional."""
    if not start < end or len(ids) != len(pts) or np.any(np.diff(pts) <= 0):
        raise ValueError("Expected matching samples in presentation order")
    if int(pts[0]) > start or int(pts[-1]) + int(last_duration) < end:
        raise ValueError("Recording does not span the requested window")
    lo, hi = packet_range(pts, start, end)
    samples = ids[lo:hi]
    if len(samples) < 2:
        raise ValueError("Too few samples")
    changes = np.flatnonzero(np.diff(samples)) + 1
    runs = np.diff(np.r_[0, changes, len(samples)])
    # Only durations need floating point. Subtract the absolute PTS first.
    first = int(pts[lo])
    offsets = pts[lo:hi] - first
    boundaries = np.r_[float(start - first), offsets[changes], float(end - first)]
    # Include the tail of the preceding frame if the window starts between two frames.
    if lo > 0 and first > start and ids[lo - 1] != samples[0]:
        boundaries = np.insert(boundaries, 1, 0)
    ms_per_tick = float(base * 1000)
    return {
        "frames": int(len(samples)),
        "fps": (len(samples) - 1) / float(int(offsets[-1]) * base),
        "updates": int(len(changes)),
        "repeated": int(len(samples) - 1 - len(changes)),
        "longest_run": int(runs.max()),
        "longest_hold_ms": float(np.diff(boundaries).max() * ms_per_tick),
        "max_pts_step_ms": float(np.diff(offsets).max() * ms_per_tick),
    }


def summarize(movie, region, warmup, seconds, csv_path=None):
    if warmup < 0 or seconds <= 0:
        raise ValueError("Invalid measurement duration")
    codes = read_numbers(movie, region)
    pts, duration, base = packet_times(movie)
    if len(codes) != len(pts):
        raise ValueError("Decoded frame count differs from packet count")
    # A pre-roll with no layer is allowed. A blank during playback is a test failure.
    valid = np.flatnonzero(codes)
    if not len(valid):
        raise ValueError("No readable markers")
    span = slice(valid[0], valid[-1] + 1)
    marker_pts = pts[span]
    unreadable = np.flatnonzero(codes[span] == 0)
    if len(unreadable):
        # Preserve the failure and report its location even when the packet clock is intact.
        first = unreadable[0]
        after = first + np.flatnonzero(codes[span][first:])[0]
        timestamp = int(marker_pts[first]) * base
        gap = int(marker_pts[after] - marker_pts[first]) * base
        raise ValueError(
            f"{len(unreadable)} unreadable markers during playback. "
            f"First gap at PTS {float(timestamp):.6f} s covers {after - first} frames "
            f"({float(gap * 1000):.3f} ms)."
        )
    ids = unwrap(codes[span])
    if ids[0] != 1 or not np.any(ids > 1):
        raise ValueError("Start recording before starting playback at frame 1")
    first_motion = np.searchsorted(ids, 2)
    source_time = Fraction(int(ids[first_motion]) - 1, RATE)
    origin = int(marker_pts[first_motion]) - source_time / base
    gaps = pts[1:][np.diff(pts) != duration[:-1]]

    def interval(left, right):
        start, end = origin + left / base, origin + right / base
        row = window_stats(ids, marker_pts, start, end, base, last_duration=duration[valid[-1]])
        gap_start, gap_end = packet_range(gaps, start, end)
        # A picture can be presented just outside its nominal time interval.
        # Count its ID once in source time, independently of output cadence.
        low, high = np.searchsorted(ids, [1 + left * RATE, 1 + right * RATE])
        count = (right - left) * RATE
        unique = len(np.unique(ids[low:high]))
        row.update(
            source_ids=count,
            missing_ids=count - unique,
            distinct_fps=unique / (right - left),
            packet_discontinuities=int(gap_end - gap_start),
        )
        return row

    stats = interval(warmup, warmup + seconds)
    # The overall continuity check covers the entire track, including pre-roll.
    stats["packet_discontinuities"] = len(gaps)
    if csv_path is not None:
        with csv_path.open("x", newline="") as handle:
            writer = csv.DictWriter(handle, fieldnames=["second", *stats])
            writer.writeheader()
            for second in range(0, seconds, 30):
                left = warmup + second
                right = min(left + 30, warmup + seconds)
                row = interval(left, right)
                writer.writerow({"second": second, **row})
    return stats


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    generate = commands.add_parser("make")
    generate.add_argument("source", type=Path)
    generate.add_argument("output", type=Path)
    check = commands.add_parser("check")
    check.add_argument("movie", type=Path)
    check.add_argument("--region", type=parse_region, default=REGION)
    check.add_argument("--warmup", type=int, default=120)
    check.add_argument("--seconds", type=int, default=360)
    check.add_argument("--csv", type=Path, help="Write 30-second windows to a new CSV file")
    args = parser.parse_args()
    if args.action == "make":
        make_fixture(args.source, args.output)
    else:
        print(json.dumps(summarize(args.movie, args.region, args.warmup, args.seconds, args.csv), indent=2))


if __name__ == "__main__":
    main()
