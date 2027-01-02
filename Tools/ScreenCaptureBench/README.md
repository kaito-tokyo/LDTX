<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
SPDX-License-Identifier: Apache-2.0
-->

# Screen Capture Video recording benchmark

This probe separates the presentation rate of a recording from the number of
distinct pictures it contains. It needs a logged-in Mac, Xcode, Python 3.10+
with NumPy, and FFmpeg with ffprobe and libx264. It does not require any
measurement code inside LDTX. Use the **Release** configuration.

## Prepare once

Use a local video with at least one minute of motion. The command converts
the first minute to silent 1920 × 1080 at 60 fps. Each frame carries its
number (1 through 3,600) and the inverse of that number, in two rows of
12 luma blocks. The command decodes the result and checks every number.

```sh
bench=Tools/ScreenCaptureBench
out=.derivedData/ScreenCaptureBench
mkdir -p "$out"
python3 "$bench/marker_video.py" make "$source" "$out/minute.mp4"
xcrun swiftc -O -whole-module-optimization "$bench/Player.swift" \
  "$bench/Pressure.swift" -o "$out/Player"
```

The movie and CSV destinations must be new files. Keep personal media and
recordings out of source control.

## Measure

1. Use a fixed 60 Hz display, a 60 fps Landscape Canvas and a single Screen
   Capture Video at scale 1, position (0, 0). Hide the cursor, turn off
   publishing and disconnect audio inputs. Save the Workspace.
2. Run the player in a separate terminal. Pick its window in the LDTX
   Inspector. Confirm the backing size printed by the player, **Resolution**
   in the Inspector, and the assigned **Capture Quality**.
3. Confirm Start Output in LDTX. Wait for recording to start before pressing
   Return in the terminal. Leave the display awake and the window unchanged.
4. The player runs a 120-second warm-up followed by the requested measurement
   interval and one second of margin. When it pauses, confirm Stop Output
   in LDTX, wait for finalization, then press Return in the terminal again.
5. Repeat with fresh files for each condition. Use at least three independent
   recordings for comparisons, reversing the order of the conditions.

```sh
"$out/Player" "$out/minute.mp4" 1920 1080 360 idle "$out/idle-1.csv"
"$out/Player" "$out/minute.mp4" 1920 1080 360 mixed "$out/mixed-1.csv"
```

The CSV stores elapsed seconds, loop number, media time and playback rate.
Check for stalls near missing numbers. The player clock does not establish
that a particular frame was presented by the window server.

`mixed` adds a single Metal workload at a time after warm-up. In 30-second
blocks, the order is `I G M I G M I M G I M G`, repeated as needed.
`I` is idle, `G` runs a floating-point kernel and `M` copies a 96 MiB
buffer. Each arithmetic dispatch requests 262,144 × 288 × 32 floating-point
operations. Each copy dispatch requests 192 MiB of reads and writes combined.
The terminal reports dispatch counts for each block. These are logical
workloads. Neither operation counts nor the GPU utilization percentage
measure physical DRAM bandwidth. A serious thermal warning aborts the load
and invalidates the comparison. LDTX continues recording independently.

## Validate

Set `recording` to the new `.ldtxrecord` package. The default region assumes
the entire input fits the Landscape Canvas. Use `--region x,y,width,height`
to identify the two rows after a placement change. Keep both rows visible.

```sh
ldtx record verify --strict "$recording"
python3 "$bench/marker_video.py" check "$recording/landscape.fragmented.mp4" \
  --seconds 360 --csv "$out/mixed-1-summary.csv"
python3 -B -m unittest discover -s "$bench"
```

- `frames` and `fps` refer to the output clock. Each measurement includes
  packets at its start and excludes packets at its end. The probe compares
  integer presentation timestamps against exact bounds in the track's time
  base. A final readable frame whose duration reaches the end of the
  measurement completes the window. The overall report checks packet
  continuity on the full video track.
- `distinct_fps` counts distinct source numbers that reached the recording
  per second of source time. A 60 fps recording that repeats every
  other picture can have a `distinct_fps` of 30.
- `missing_ids` counts expected source numbers absent from the recording.
  `repeated` counts consecutive equal numbers within the selected time
  window. They can differ when a frame crosses a window boundary.
- `longest_run` counts equal pictures and `longest_hold_ms` uses actual
  presentation times. Frame numbers and their inverse must agree.
- If a marker becomes unreadable between valid pictures, the check fails
  and reports the first affected presentation timestamp and duration.
  Inspect that interval for a missing layer, clipping or low contrast.
  A blank picture can have a perfectly continuous packet timestamp.
- For a 30 fps Canvas or a slower display, expect decimation or repetition.
  Assess excess loss separately. This probe uses the first moving picture
  to estimate the playback origin and assumes uninterrupted 60 fps playback.
  It cannot disambiguate a freeze longer than half the marker cycle.
- The optional CSV reports consecutive 30-second intervals. Each interval
  counts its own transitions, so repeats spanning two intervals can appear
  only in the overall report.

For compositor checks and internal timing measurements, see
[the testing guide](../../docs/testing.md#screen-capture-video-performance-and-plane-checks).
