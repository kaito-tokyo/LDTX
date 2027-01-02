<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# Testing Policy

See [presentation timestamp testing](../Sources/LDTXProgramRuntime/docs/presentation-timestamps.md)
for the PTS test requirements.

## Test gate

The pull-request gate generates the Xcode project and runs the complete test
suite in the `LDTXApp` scheme. Corelibs tests run separately on Linux. The hostless
`LDTXAppUIComponentTests` target is included in the app test scheme and
covers SwiftUI bindings and directly constructed AppKit components, Documents,
Windows, and Sheets under a serialized MainActor parent suite. Its shared
Document Controller resolves both Workspace and Recording document types.
Its behavior definitions live in [`behaviors/`](behaviors/README.md), alongside
the contracts for the other test targets.
Shared setup and probes live in the test target's `Support` directory.
Tests that would launch the application solely to inspect menus or operating
system dialogs are not included; directly constructed windows and views belong
in `LDTXAppUIComponentTests`.
Tests that need the signed application host's entitlements, such as the
data-protection keychain tests, remain in the isolated `LDTXAppHostedTests` scheme. Easy, Medium, and Hard tags classify suites but do not
filter the standard test run.
The macOS-only, hostless `LDTXOutputTests` target and scheme
collect output configuration, media delivery, recording/streaming session, and
output media conversion tests across those framework tiers. The app test scheme
includes this target; app-hosted tests stay in `LDTXAppHostedTests`. The same
workflow separately runs the SwiftPM `LDTXUtilsTests` and CMake AudioEngine
tests. Full-app archive validation is owned by the release workflow and is
intentionally separate from the GitHub test gate. This repository does not use
GitHub's merge queue.

For XcodeGen-managed tests, [the classification inventory](test-classification.md)
is the authoritative classification policy. Easy covers pure logic, Medium covers macOS APIs such as CoreGraphics,
CoreAudio, and AudioToolbox, and Hard covers Vision, VideoToolbox, CoreML, Metal,
and AVFoundation. CI availability does not determine the tier;
suite names describe Unit or Integration scope. SystemTests and `LDTXAppHostedTests` are
isolated target boundaries for a specific SUT, not aliases for serialized
Swift Testing suites. SwiftPM- and CMake-managed tests remain under their own
module policies.

## Xcode Cloud framework tests

A separate PR Test workflow named `On pull request - HardTests` can be configured in
Xcode Cloud for pull requests targeting `main`. Select the `LDTXApp` scheme,
Debug configuration and macOS 27. Leave signing to
Xcode Cloud and keep the existing release Archive workflows unchanged.
`ci_scripts/ci_post_clone.sh` generates the project before the test action.
HardTests is a hostless unit-test bundle exercising the Hard-tier frameworks listed in
[the classification inventory](test-classification.md). It neither uses XCUI nor launches an application host. Only `LDTXAppHostedTests`
may use `TEST_HOST`.
The local command for the same test run is:

```sh
xcodebuild -project LDTX.xcodeproj -scheme LDTXApp \
  -configuration Debug -destination 'platform=macOS,arch=arm64' test
```

GitHub Actions uses ad-hoc signing and clears provisioning profiles and custom
entitlements for its test builds. Production app entitlements remain unchanged.
No Apple Development certificate or provisioning-profile secrets are consumed
by the GHA test workflow. Existing secrets are retained for human-managed cleanup.

Output suites share the serialized `OutputTestSuite` parent to coordinate
media-session startup and callbacks while preserving individual Unit and
Integration suite names. This remains a hostless unit-test target.

OutputTests also includes DASH upload and local-file pipelines, recording-track
creation, MP4 encoding, and output timing helpers. The AVAssetWriter lifecycle
parent and its audio/video child suites remain grouped under `OutputTestSuite`.
Recording playback/verification and marker editing keep their existing targets;
Corelibs bundle-format tests keep their cross-platform target.

## Test plans and schemes

After changing the LDTXApp test target list, regenerate the checked-in test
plans from the XcodeGen project and commit them:

```sh
xcodegen generate
python3 .agents/skills/ldtx-generate-xctestplan/scripts/generate-test-plans.py
```

The target names and shard plan settings are defined in
`.agents/skills/ldtx-generate-xctestplan/scripts/generate-test-plans.py`; UI suites declare their shard in the test
sources. Run the script with `--check` to verify the plans without modifying them.

Select the shared `LDTXApp` scheme for the Xcode Cloud test workflow, using
`Debug`. It runs the complete test suite.
The macOS-only `LDTXOutputTests` scheme runs output configuration, media delivery,
and recording/streaming service tests in one hostless bundle.
Easy, Medium, and Hard share the hostless `LDTXModuleTests` bundle. Their suites
carry `.easy`, `.medium`, and `.hard` Swift Testing tags for classification;
the standard test invocation runs all of them.
It does not launch `LDTXApp` or use XCUI automation. Keep archive workflows on
`LDTXApp` with `Distribution`.

Run the hostless module tests locally with:

```sh
xcodebuild -project LDTX.xcodeproj -scheme LDTXModuleTests \
  -destination platform=macOS -derivedDataPath .derivedData test
```

Build the shared test bundle without running it with:

```sh
xcodegen generate
xcodebuild \
  -project LDTX.xcodeproj \
  -scheme LDTXModuleTests \
  -destination platform=macOS \
  -derivedDataPath .derivedData \
  build-for-testing
```

Unit-test bundles run without a host application, except `LDTXAppHostedTests`, which use
the signed application host for tests that need its entitlements. UI component tests
construct their own windows and hosted SwiftUI views.

## Screen capture on macOS

The four live tests in `WorkspaceScreenCapturesIntegrationTestSuite` are
opt-in. Run one at a time on a logged-in Mac. For example, after generating
the project, use the following command for a two-minute sample per mode.

```sh
TEST_RUNNER_LDTX_SCREEN_BENCH=120 xcodebuild test \
  -project LDTX.xcodeproj -scheme LDTXModuleTests -destination platform=macOS \
  -configuration Release ENABLE_TESTABILITY=YES -parallel-testing-enabled NO \
  -only-testing:LDTXModuleTests/WorkspaceScreenCapturesIntegrationTestSuite
```

The benchmark captures only its own animated 640 × 360 point window. Leave
it visible. It requests 1920 × 1080 and 3840 × 2160, then drives the Program
renderer with synthetic 60 fps ticks at each size using Flexible and Direct
placement. For measurements with the Workspace clock, see
[Checking all four runtime policies](#checking-all-four-runtime-policies).
The benchmark opens two more streams in another Workspace, stops capture
in the first Workspace and closes the source window. It never publishes or
saves frames.

Read the `SCREEN` lines in the test log. Input fps counts new frames copied
to the shared slot. Render fps counts completed render calls, including
repeated frames. The p95 duration includes render and tick notification.
Memory samples cover the whole test process every ten seconds. Compare
samples after warm-up within each mode. This measures the cost of the requested
output sizes with a scaled source. It does not establish native 4K source
throughput or include encoding. Increase the duration for soak testing.

For native size tracking, replace `TEST_RUNNER_LDTX_SCREEN_BENCH=120` with
`TEST_RUNNER_LDTX_SCREEN_NATIVE=1`. This captures only the test process's
own window. Compare the `NATIVE` lines to its frame size in points times
the backing scale, rounded up to even dimensions. Check the initial frame,
growth, shrinkage, rapid resizes and reselection with the original filter.
Auto should follow without restarting and Custom should stay at 320 × 180.
The test also switches Auto to Custom and back without reopening the picker.

For interactive testing, replace `TEST_RUNNER_LDTX_SCREEN_BENCH=120` with
`TEST_RUNNER_LDTX_SCREEN_PICKER=1`. Choose a window, an application and then
a display in consecutive system pickers. Use non-sensitive content. Add
`TEST_RUNNER_LDTX_SCREEN_AUTO=1` to exercise Auto instead of Custom.
The test checks the reported resolution against the first available frame
and stops each stream. It logs the filter style
and capture state without source names. To check a subset, set the value to
a comma-separated list such as `application,display` instead of `1`.
Each presentation allows only its requested mode. A single-application
selection can return a display-bound stream on macOS 27.3. Do not infer
the selected source from the filter style alone. On macOS 15.2 and later
the test also requires exactly one entry in
[`includedApplications`](https://developer.apple.com/documentation/screencapturekit/sccontentfilter/includedapplications).
It records only the count. Apple's
[`SCContentFilter`](https://developer.apple.com/documentation/screencapturekit/sccontentfilter)
supports display capture restricted to the windows of specific applications.

### Program-paced measurement

With the DELL U2720Q at 60 Hz and the same animated test window, the
uncapped stream used Optimal selection. This Debug run lasted 32 seconds
per row. The footprint range covers the samples at 10, 20 and 30 seconds
and includes the rest of the test process. The baseline below ran longer,
so use these values as a short-run check.

| Requested pixels | Layer | New frames/s | Renders/s | Render p95 (ms) | Footprint (MiB) |
| --- | --- | ---: | ---: | ---: | ---: |
| 1920 × 1080 | Flexible | 59.99 | 59.99 | 2.63 | 88–89 |
| 1920 × 1080 | Direct | 60.00 | 60.00 | 2.59 | 89 |
| 3840 × 2160 | Flexible | 59.97 | 60.00 | 4.57 | 188 |
| 3840 × 2160 | Direct | 59.96 | 59.99 | 5.12 | 188 |

### Baseline with a 1/60 s minimum interval

Before Program-paced selection, the December 30, 2026 Debug run on macOS
27.3 requested a 1/60 s minimum interval. The animated window ran for 120
seconds per row. The physical footprint range excludes the first sample
in each row. The 1080p Flexible run overlapped a test build. The current
runtime requests a zero minimum interval and selects updates in LDTX.

| Requested pixels | Mode | New frames/s | Renders/s | Render p95 (ms) | Footprint (MiB) |
| --- | --- | ---: | ---: | ---: | ---: |
| 1920 × 1080 | Flexible | 56.37 | 60.00 | 2.68 | 88–90 |
| 1920 × 1080 | Direct | 56.37 | 60.00 | 2.97 | 88 |
| 3840 × 2160 | Flexible | 56.03 | 60.00 | 4.41 | 188 |
| 3840 × 2160 | Direct | 56.27 | 60.00 | 4.89 | 188 |

The requested [minimum frame interval](https://developer.apple.com/documentation/screencapturekit/scstreamconfiguration/minimumframeinterval)
limits the maximum update rate. The measured rate of new frames remained
below 60 fps. The run does not isolate the source animation cadence from
ScreenCaptureKit delivery or the Metal copy. The memory range covers eight
minutes across modes and cannot rule out slower growth.

### Isolating new-frame cadence

Use `TEST_RUNNER_LDTX_SCREEN_CADENCE=5` in place of the benchmark flag
above. This captures only the test process's window. Each sampling interval
lasts five seconds after a one-second warm-up. A fresh stream is started
for each minimum frame interval, in order 1/60, zero, 1/61 and 1/60.
The Program clock stays at 60 fps. The optional
`TEST_RUNNER_LDTX_SCREEN_FOREGROUND=1` centers a floating test window and
shortens the run to 1080p at 1/60, zero and 1/60.

- `BASELINE` counts display-link callbacks and Metal drawable presentations
  with a positive presentation time. With capture enabled it also counts
  complete samples before any LDTX copy or Program rendering.
- In this comparison, `CADENCE` enables the Metal writer for every complete
  update and runs the Program. A Core Animation color fade runs first,
  followed by a Metal source. Only the Metal source has drawable
  presentation callbacks. The Program rate
  is computed from published frame IDs. The paired Workspace preview has
  a separate 15 fps display target.
- `gaps` counts consecutive input PTS intervals longer than 25 ms.
  `median` and `copyP95` are in milliseconds. Counts can differ by one
  at a sampling boundary. The visibility flag comes from AppKit occlusion
  state and may remain false in the hostless test runner.

On macOS 27.3, the following rates were measured with just the Metal
source and ScreenCaptureKit, without the copy or Program. The 640 × 360
point source presented about 60 drawables/s before and after the run.

| Requested pixels | 1/60 | Zero | 1/61 | 1/60 repeat |
| --- | ---: | ---: | ---: | ---: |
| 1920 × 1080 | 56.6 | 60.0 | 58.3 | 56.4 |
| 3840 × 2160 | 56.0 | 60.0 | 59.0 | 55.8 |

The lower rate reproduced upstream of the copy and renderer. With the
full pipeline and 1/60, the median input PTS interval was about 17–18 ms.
Zero raised average delivery to about 60 fps but some runs had more
intervals over 25 ms. It also removes the requested cap on high-refresh
displays. These observations concern independent-window capture on one
machine. They do not establish how ScreenCaptureKit schedules updates
internally or how other picker modes behave.

### Comparing push-side copy policies on a high-refresh display

Set both `TEST_RUNNER_LDTX_SCREEN_CADENCE=8` and
`TEST_RUNNER_LDTX_SCREEN_COMPARE=60` on the same module test command.
Use `30` instead of `60` for a 30 fps Program. Leave the foreground flag
unset to measure both resolutions. The display link requests the screen's
maximum refresh rate. The controlled Metal source varies its color on each
tick. No screenshot API or external display content is used.

Each `COMPARE` line starts with the requested width, the ScreenCaptureKit
rate limit (zero removes it) and the test-only copy policy. Each condition
runs twice, in opposite orders, with one second of warm-up per sample.

- `every` passes every complete input to the Metal writer without scheduling.
- `timestamp(fps)` copies the first pushed frame in each input PTS bucket.
- `afterRender` grants one non-accumulating copy permit after each Program
  frame delivery. The next pushed frame consumes it. Neither experimental
  policy retains a pending source buffer, so a final update before a pause
  could be missed. Check static content, hidden layers, multiple Canvases
  and sharing termination before using a policy in production.

Rates include input callbacks, completed copies, Program frame IDs and
delivered frames. `changes` counts adjacent changes to the center Cb/Cr
pair in delivered frames. This is a proxy for distinct output on this
animated pattern only. `copyMsPerSecond` sums elapsed receiver time,
including GPU waits, per second. It is not a GPU utilization measurement.
`cpu` is test-process CPU time as a percentage of one core, including
source generation and output inspection. It excludes WindowServer.

#### 180 Hz reference run

On December 30, 2026 the M2 Pro test Mac used a 1920 × 1080 main display
at 180 Hz. These Debug results average two eight-second samples per policy
at a Program rate of 60 fps. AppKit reported the test window as occluded.
Both sizes are scaled capture requests for the same animated window.

| Width | SCK cap | Copy policy | Input/s | Copies/s | Changes/s | Copy ms/s | CPU % |
| --- | --- | --- | ---: | ---: | ---: | ---: | ---: |
| 1920 | 60 | every | 56.0 | 56.0 | 55.1 | 47.2 | 27.9 |
| 1920 | none | every | 175.1 | 175.0 | 60.0 | 138.6 | 37.2 |
| 1920 | none | timestamp | 171.8 | 60.0 | 51.7 | 54.2 | 32.7 |
| 1920 | none | afterRender | 174.4 | 60.0 | 59.8 | 49.1 | 31.7 |
| 3840 | 60 | every | 56.1 | 56.1 | 53.9 | 87.8 | 31.3 |
| 3840 | none | every | 179.5 | 179.5 | 59.4 | 213.4 | 35.9 |
| 3840 | none | timestamp | 178.5 | 60.0 | 59.0 | 82.1 | 33.4 |
| 3840 | none | afterRender | 179.7 | 60.0 | 59.9 | 73.7 | 34.3 |

The timestamp policy was sensitive to timing. Its two 1080p samples gave
45.2 and 58.3 changes/s. The afterRender policy reduced time in the copy
path by about 65% versus copying all uncapped frames at either size. It
still incurs the cost of receiving every callback. The CPU values include
other work in the test process and do not measure system-wide power.

### Tracing repeated frames and pauses

Use the module command above with `TEST_RUNNER_LDTX_SCREEN_TRACE=1`,
`TEST_RUNNER_LDTX_SCREEN_COMPARE=60` and `TEST_RUNNER_LDTX_SCREEN_CADENCE=16`.
Optionally set `TEST_RUNNER_LDTX_SCREEN_SOURCE_FPS=60` to request a 60 Hz
source on the high-refresh screen. Check the actual presentation rate.
The trace uses uncapped independent-window capture and measures three
policies in order, every frame, afterRender and coalesced. The last policy
keeps only the latest pending pushed buffer and copies it on the next
Program delivery. When nothing is pending, the next arrival may copy
immediately. This is a test-only experiment with one output consumer.
Set `TEST_RUNNER_LDTX_SCREEN_TRACE=coalesced` to run only that policy.

The Metal source draws a 16-bit tick number and its complement across
the center of the image. The probe reads luma at each bit center on input
and Program delivery, and records the accepted ID after each copy.
Trace readbacks add work and can affect timing. A skipped source number
is expected when the source runs faster than the Program.

- `PATH` checks that delivered IDs appeared at both earlier stages. The
  unused-copy estimate omits the last two copies at the sampling boundary.
- `REPEAT` reports how often the first arrival between repeated outputs had
  a different ID, skipped source tick numbers, and up to 24 intervals
  between repeats in Program ticks. Use the ID trace for duplicate counts.
  The older color-change metric can undercount when the color ramp reverses.
- `TRACE` counts adjacent equal IDs, longest run including the original,
  backwards jumps, Program tick gaps and delivery frame-ID gaps. For each
  repeat it counts input and copy activity between the two callbacks.
  A copy in this interval can still finish after the renderer sampled
  its input. These timing groups alone do not establish causation.
- `jumpMax` is the largest difference in source presentation times between
  changed IDs. `holdMax` measures the longest observed wait for changed
  content at delivery. `AGE` measures input observation to Program callback.
  All three are in milliseconds. The age does not include display scanout.
- `PAUSE` checks ten stops per mode, outside the motion sample. After
  250 ms, `missedSource` compares the last source tick with the last
  captured ID and `stale` compares the last captured and delivered IDs.
  This tests a static window while the stream remains open.

#### Frame trace reference

With the 180 Hz display and a 60 fps Program, the animated test window
delivered approximately 173–179 frames/s. Each row below used 16 seconds
of motion and ten separate pauses. The last column counts pauses where
the last captured frame was still missing from output after 250 ms.

| Width | Policy | Delivered | Repeats | Max hold (ms) | Stale pauses |
| --- | --- | ---: | ---: | ---: | ---: |
| 1920 | every | 961 | 0 | 24.0 | 0 |
| 1920 | afterRender | 960 | 0 | 21.0 | 4 |
| 1920 | coalesced | 961 | 0 | 20.5 | 0 |
| 3840 | every | 960 | 0 | 44.2 | 0 |
| 3840 | afterRender | 960 | 0 | 20.1 | 9 |
| 3840 | coalesced | 960 | 0 | 20.3 | 0 |

An earlier run also reproduced stale pauses with afterRender (8/10 and
7/10). If the last update arrives before the next permit, a static source
may never send it again. The pending slot avoids depending on another
arrival. These tests do not cover a sustained halt in Program delivery
or the lifetime of pending buffers across stream replacement.

With the source also paced at 60 fps, a 12-second coalesced run had one
adjacent repeat in 720 delivered 1080p frames and none in 721 4K frames.
The longest run of an identical ID was two. A separate 45-second run per
size delivered 2,701 and 2,700 frames with no repeated or skipped source
IDs, backward steps, missed Program ticks or missing delivery IDs. Maximum
change intervals were 24.4 and 24.5 ms. Input-to-delivery p95 was 21.7
and 17.9 ms respectively. Neither run proves that repeats cannot occur.
Across the three coalesced runs at both sizes, all 60 pause checks matched.

#### Variable refresh rate

To vary the source without restarting the stream, set
`TEST_RUNNER_LDTX_SCREEN_TRACE=sweep`, `TEST_RUNNER_LDTX_SCREEN_COMPARE=60`
and `TEST_RUNNER_LDTX_SCREEN_CADENCE=6`. With the coalesced policy active,
the test changes the window display link's requested rate every six seconds
from the screen maximum to 60, 48, 90, maximum and 60 fps. The Program
clock remains at 60 fps. The test does not change system display settings.
Read the actual drawable presentation intervals in `PRESENT`. Display-link
requests are hints, and drawable callbacks do not measure panel scanout.
The total trace includes transitions across sampling boundaries.

On the M2 Pro Mac with a 1920 × 1080 display, AppKit reported refresh
intervals from 5.555 to 20.833 ms and zero update granularity. In the
45-second coalesced test requesting a 60 fps source, these were the results
compared with the earlier fixed 180 Hz run. Each row uses a scaled capture
of the same 640 × 360 point test window. Repeats count adjacent equal IDs.

| Width | Display | Input/s | Delivered | Repeats | Max hold (ms) | Input to delivery p95 (ms) |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| 1920 | Fixed | 60.0 | 2701 | 0 | 24.4 | 21.7 |
| 1920 | Variable | 61.3 | 2700 | 5 | 37.6 | 31.0 |
| 3840 | Fixed | 60.0 | 2700 | 0 | 24.5 | 17.9 |
| 3840 | Variable | 63.5 | 2700 | 1 | 32.4 | 31.0 |

During the sweep, the 48 fps request produced 280 and 282 captured frames
for the two sizes. The Program delivered 360 and 361 frames, with 79 and
77 repeats respectively. No copied frame was flagged as unused within
either 48 fps interval. Across the whole sweep the longest run was two
frames, with no backward IDs or missed Program ticks. All ten pause checks
per size passed in both the sweep and the 45-second test. These short
measurements do not isolate refresh mode from scheduler phase or load.

In a separate 12-second comparison per policy requesting 60 fps on the
variable display, every, afterRender and coalesced produced 44, 59 and 0
repeats at 1080p and 35, 81 and 0 at 4K. Median age rose from 8.3 to
22.5 ms at 1080p and from 9.5 to 23.7 ms at 4K between every and
coalesced. Each policy ran sequentially with a different source phase.
The coalesced policy trades some latency for more consistent delivery.

### Fixed 50 Hz with a 60 fps Program

Use the same trace command with TEST_RUNNER_LDTX_SCREEN_TRACE=buffer,
TEST_RUNNER_LDTX_SCREEN_CADENCE=10, TEST_RUNNER_LDTX_SCREEN_COMPARE=60
and TEST_RUNNER_LDTX_SCREEN_SOURCE_FPS=60. Verify DISPLAY reports 20 ms
for both intervals. The staged probes queue up to one or two pushed
buffers, evict the oldest on overflow and copy one in FIFO order after
each delivery. They never copy immediately on arrival.

LOSS compares IDs between the first and last delivered IDs inclusive.
Use short runs without 16-bit wrap. All six runs received every ID in
that span. No Program ticks or frame IDs were lost.

| Width | Policy | ID span | Outputs | Repeats | Lost before copy | Lost after copy | Median age (ms) |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1920 | coalesced | 501 | 601 | 124 | 0 | 24 | 13.9 |
| 1920 | staged 1 | 500 | 600 | 140 | 40 | 0 | 27.5 |
| 1920 | staged 2 | 500 | 599 | 99 | 0 | 0 | 28.8 |
| 3840 | coalesced | 501 | 600 | 125 | 0 | 26 | 14.8 |
| 3840 | staged 1 | 500 | 600 | 124 | 24 | 0 | 25.4 |
| 3840 | staged 2 | 501 | 600 | 99 | 0 | 0 | 27.2 |

The coalesced policy can copy on arrival after the renderer has already
sampled its slot, then publish a pending frame before the next sample.
Of the skipped copies, 24/24 and 25/26 had another copy complete within
one nominal tick. Completion times approximate publication times. Staging
two frames preserved all IDs in this trial at higher latency. These
sequential tests do not establish behavior under sustained faster input.

### Checking all four runtime policies

Use the test process's own animated window to check the
[screen capture scheduler](../Sources/LDTXProgramRuntime/docs/workspace-clock.md#screen-capture-timing).
Run this from a logged-in session without the other live test flags.

```sh
TEST_RUNNER_LDTX_SCREEN_TRACE=runtime \
TEST_RUNNER_LDTX_SCREEN_COMPARE=30 \
TEST_RUNNER_LDTX_SCREEN_CADENCE=20 \
xcodebuild test -project LDTX.xcodeproj -scheme LDTXModuleTests \
  -configuration Release ENABLE_TESTABILITY=YES -parallel-testing-enabled NO \
  -destination platform=macOS \
  -only-testing:LDTXModuleTests/WorkspaceScreenCapturesIntegrationTestSuite
```

Use `TEST_RUNNER_LDTX_SCREEN_COMPARE=60` for a 60 fps Canvas and add
`TEST_RUNNER_LDTX_SCREEN_DIRECT=1` for Direct composition. For repeatable
comparisons the probe requests fixed-size uncapped input for both compositors.
Use `TEST_RUNNER_LDTX_SCREEN_NATIVE=1` separately to test live size tracking.
The probe reads frame IDs at the input, copy and Program boundaries. The
regular scheduler, Metal writer, Program clock and compositing path run during
this measurement. The test captures its own window without opening the picker
or changing the display mode.

- Compare `DISPLAY` intervals and the installed `APPLIED` mode with the
  Inspector. The nominal maximum fps can round 59.94 to 60.
- Use `PRESENT` to distinguish producer stalls from capture loss.
  `STRIDES` counts changes in source ID between consecutive outputs. A
  stride of zero is a repeat. Expect mostly strides of one and two for
  50 Hz at 30 fps.
- `LOSS beforeCopy` includes deliberate selection when input is faster than
  output. `afterCopy` counts copied IDs missing from Program. Compare these
  with the inclusive ID span and `TRACE` repeats. Use samples shorter than a
  full 16-bit ID cycle. Check `PAUSE stale=0` after each series of ten pauses.
- `OFFSET` compares the input PTS, the stream's display-time attachment
  and the observed arrival time with Metal's reported presentation time for
  the same ID. These timestamps can refer to different stages. Their spread
  helps explain jitter even when the application's presentations are regular.
- `AGE` is the elapsed time from the first observed capture callback for an
  ID to its Program delivery. It includes repeated deliveries and excludes
  any latency before the callback or after delivery.

#### Runtime reference

These Debug runs used an independent 640 × 360 point Metal window scaled
to the two requested pixel sizes. The MacBook provided 59.94 Hz. The other
runs used a Mac mini and a DELL U2720Q. The display's nominal 30 Hz setting
reported 33.826833 ms per refresh (29.56 Hz), also seen in Metal presentation
intervals. Use the actual interval when interpreting Best Effort at 30 fps.

Each cell with two values lists 1080p first and 4K second. The ID span counts
from the first to the last delivered source ID. A faster source intentionally
supplies more IDs than the Canvas selects. The 59.94 Hz to 60 fps runs in
this table predate the change to copying at sample time.

| Display → Canvas | Quality | Layer | Seconds each | ID span | Program frames | Repeats | Lost after copy | Median age (ms) |
| --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 60 Hz → 60 fps | Optimal | Flexible | 23 | 1379 / 1380 | 1379 / 1381 | 1 / 1 | 0 / 0 | 30.6 / 21.6 |
| 60 Hz → 30 fps | Optimal | Direct | 24 | 1438 / 1437 | 720 / 721 | 0 / 0 | 0 / 0 | 31.4 / 39.5 |
| 50 Hz → 30 fps | Scheduled | Flexible | 24 | 1199 / 1199 | 720 / 720 | 0 / 0 | 0 / 0 | 22.0 / 20.5 |
| 59.94 Hz → 30 fps | Scheduled | Direct | 38 | 2278 / 2279 | 1142 / 1141 | 0 / 1 | 0 / 0 | 25.5 / 29.5 |
| 50 Hz → 60 fps | Buffered | Direct | 15 | 749 / 750 | 900 / 901 | 151 / 151 | 0 / 0 | 25.8 / 26.4 |
| 59.94 Hz → 60 fps | Buffered | Flexible | 60 | 3592 / 3597 | 3598 / 3601 | 7 / 19 | 0 / 0 | 32.5 / 33.4 |
| 59.94 Hz → 60 fps | Buffered | Direct | 41 | 2455 / 2454 | 2461 / 2460 | 7 / 11 | 0 / 0 | 28.8 / 30.0 |
| 29.56 Hz → 30 fps | Best Effort | Direct | 10 | 296 / 295 | 301 / 301 | 5 / 6 | 0 / 0 | 21.7 / 24.0 |
| 29.56 Hz → 60 fps | Best Effort | Flexible | 10 | 297 / 297 | 600 / 600 | 303 / 303 | 0 / 0 | 21.6 / 22.9 |

At 50 Hz with a 60 fps Canvas, every input ID in the span reached Program.
The 151 repeats in each run equal the difference between output and source
counts. At 59.94 Hz and 60 fps, Flexible omitted 1 and 15 input IDs before
copying. Direct omitted 1 and 5. The runs used different lengths and source
cadences, so these counts do not establish a difference between layer types.
The 1080p Flexible preview at 59.94 Hz also skipped two Program ticks. At
60 Hz and 60 fps, one input ID was omitted before copying at 1080p.

The 50 Hz to 30 fps runs each advanced by one source ID 240 times and by
two IDs 479 times. All runs delivered the final still after each pause.
These measurements vary with producer and GPU load. They exclude native 4K
source content, encoding and end-to-end playback latency.

#### Investigating loss before the copy at 59.94 Hz

For the 4K Flexible case, set `TEST_RUNNER_LDTX_SCREEN_TRACE=runtime`,
`TEST_RUNNER_LDTX_SCREEN_4K_ONLY=1`, `TEST_RUNNER_LDTX_SCREEN_COMPARE=60` and
`TEST_RUNNER_LDTX_SCREEN_CADENCE=60`. Keep the display at fixed 60000/1001 Hz.
Check both `DISPLAY` intervals and `APPLIED buffered`. Each 60-second run
covers about 3.6 cycles of 1,000 input periods per 1,001 Program periods.
Use the observed ID span for each run, since the producer can also stall.
The runtime now starts a waiting copy when the first Canvas pins the
current image. The 50 Hz path still waits for Program publication.

In the original run, 3,601 deliveries covered 3,597 IDs. Every ID reached
the callback and 15 were missing before the copy (0.42%). Four more
deliveries than IDs plus those 15 omissions account for all 19 repeats.
A rerun without additional instrumentation missed 3 of 3,597 IDs.

The follow-up used a MacBook with an M1 Max and macOS 27.3.1. Temporary
instrumentation recorded queue admission and eviction, the Program sample
and post-render decision, dequeue, Metal timing and slot publication.
Input PTS and published sequence numbers linked those events to the
visual IDs. Only numeric data was recorded. Each trial ran for 60 seconds
after warm-up. The table pools the input spans bounded by the first and last
delivered frames. Render is the median from the Program tick to the
post-render callback. Copy is the median wall time inside the writer.
Age measures admission to Program delivery, including repeats.

| Probe | Runs | Evictions / inputs | Loss | Render (ms) | Copy (ms) | Age p50 / p95 (ms) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 4K, release after render | 5 | 35 / 17,943 | 0.195% | 4.2 | 2.9 | 31.6 / 41.9 |
| 4K, no pixel reads | 2 | 10 / 7,160 | 0.140% | 4.2 | 2.9 | 32.2 / 41.0 |
| 4K, three pending inputs | 2 | 7 / 7,156 | 0.098% | 4.1 | 2.9 | 38.9 / 53.3 |
| 4K, release at sample | 3 | 0 / 10,777 | 0.000% | 4.5 | 3.6 | 36.8 / 47.4 |
| 1080p, release after render | 2 | 5 / 7,164 | 0.070% | 2.5 | 1.5 | 31.0 / 40.6 |

In the five original 4K trials, all missing IDs matched oldest-input evictions
from the two-frame queue. Every ID in each span reached the callback.
No copied ID or Program tick was lost. At 22 of the 35 evictions, Program
had selected a frame and had yet to finish the post-render check. The other
13 followed a check that protected an in-flight or unread copy. The control
without pixel reads used PTS and sequence numbers only. Source phase and
load varied across trials. These results describe the test window without
encoding.

When copying waited for render completion, the median time from copy
permission to the next sample was 12.7 ms at 4K. Releasing at sample time
increased this to 16.7 ms. Median age rose by 5.2 ms in these trials.
Increasing capacity alone still lost IDs.

A late copy can displace a different ID. In the run with 13 losses in
3,597 IDs, tick 1811 sampled ID 1835. All times below are relative to
that sample.

| Elapsed (ms) | Event | Waiting IDs, oldest first |
| ---: | --- | --- |
| 0.000 | Sample 1835 | 1836, 1837 |
| 7.200 | Finish rendering and release a copy | 1836, 1837 |
| 7.659 | Dequeue 1836 | 1837 |
| 19.763 | Sample 1835 again | 1837 |
| 22.070 | Publish copy 1836 | 1837 |
| 22.134 | Receive 1838 | 1837, 1838 |
| 23.100 | Keep unread copy 1836 for the next tick | 1837, 1838 |
| 27.315 | Receive 1839 and evict 1837 | 1838, 1839 |
| 31.573 | Sample 1836 | 1838, 1839 |
| 33.251 | Dequeue 1838 | 1839 |
| 49.021 | Sample 1838 | 1839, 1840 |

In that run, 15 of 17 repeated samples occurred while the next copy was
still outstanding. The other two followed a post-render check with an
empty queue. ID 1836 took 14.41 ms from dequeue to publication. About
12.76 ms elapsed from the return of Metal commit to the GPU start, and
GPU execution took 0.35 ms. Other misses involved long renders or a
late wakeup on the copy queue. The 60 fps clock provides only one extra
opportunity per 1,000 periods of perfectly regular 60000/1001 Hz input.

Replaying the five original 4K runs with the recorded arrivals and
dequeues reproduced the same 35 evicted IDs. Simulating an instantaneous
dequeue at each completed render with a waiting frame left two evictions.
Using the sample times left one. These simulations omit GPU work and the
protection for an unread copy. The early release control in the table
ran the real copy after pinning the current image and kept that protection.

The `bufferedCopyDeadline` integration test controls the completion time
of the first copy. It checks on-time completion, completion during the
following render and completion after it. In all three cases, sampling
releases a pending update before the render finishes. The second Canvas
keeps the pinned image, and the next arrival fits in the two-frame queue.
The test uses synthetic ticks and does not require a 59.94 Hz display.
The `liveQuality` test switches a running stream from 50 Hz to 59.94 Hz.
The copy starts at sample time after the switch and the quality stays
Buffered.

#### 59.94 Hz to 60 fps with the new copy timing

The same MacBook ran the updated scheduler with the two-frame queue,
the 640 × 360 point test window and 4K capture and delivery. Each trial
lasted 60 seconds. The first row reuses the five earlier Flexible trials
with queue instrumentation. The new trials used only the runtime probe.
All rows use `AGE` from the capture callback to Program delivery, with
one median per trial in run order.

| Layer | Copy release | Runs | Missing before copy / IDs | Loss | Repeats / deliveries | Median age per run (ms) |
| --- | --- | ---: | ---: | ---: | ---: | --- |
| Flexible | After render | 5 | 35 / 17,943 | 0.195% | 94 / 18,002 | 30.5, 33.4, 33.0, 28.0, 32.5 |
| Flexible | At sample | 5 | 7 / 17,966 | 0.039% | 43 / 18,002 | 35.4, 37.6, 35.0, 37.0, 35.0 |
| Direct | At sample | 3 | 1 / 10,753 | 0.009% | 50 / 10,802 | 33.5, 35.5, 36.4 |

Every ID in each span reached the capture callback. No copied ID or
Program tick was lost. For each run, the delivery count minus the ID
span plus the IDs missing before copy equals the repeat count. The
new timing reduced observed loss at the cost of higher frame age in
the Flexible trials. Source phase and load varied, and occasional
losses remained. These results exclude encoding and native 4K input.

A 60-second Flexible run at 1080p delivered all 3,593 IDs across 3,601
frames. A 20-second Direct run at 4K and 30 fps stayed Scheduled. Its
600 outputs advanced by two IDs 598 times and by one ID once, with no
repeated frame. Each of the ten new runs delivered the final captured
image in all ten pause checks.

### Screen Capture Video performance and plane checks

Use the [recording benchmark](../Tools/ScreenCaptureBench/README.md) to
prepare numbered video, play it under controlled load and check the
recorded pictures against the output clock. The live module tests above
are separate diagnostics. Use the full warm-up and measurement intervals
below when comparing performance.

Measure performance in **Release**. Warm up for **120 seconds per run**,
then measure 360 seconds at 60 fps. Use a separate muted player window
with numbered frames. Check its backing size and the captured NV12 size
independently. Disable publishing and audio inputs. Exercise one pressure
source at a time, including a compute-heavy Metal kernel and a streaming
buffer copy. Their operation and byte counts describe the generated load.
They do not measure the application’s physical DRAM traffic.

- Compare the compositor’s pooled output with full composition into a separate
  caller-supplied buffer. Compare every active Y and CbCr byte before encoding.
  Include clipped and overlapping Direct screens, uncovered areas, odd overlay
  edges, a resize, a return to unit scale and a completely blank frame.
- Test a full Direct background with small overlays. Expand their combined
  bounds to whole chroma blocks before measuring area. In a separate test
  build, alternate full and regional composition in five-second halves,
  reversing order across pairs. Drop the first and last half-second of
  each half for timing only. Include all ticks when checking frame numbers.
- Compare admission methods separately. Keep the same Program clock and
  source, disable CPU reads of input markers for the timing control, and
  check the decoded recording. Also test a consumer that retains frames.
  Report the interval from the writer’s entry to publication separately
  from the interval between capture callback and Program output.
- Record to a local package. Verify and remux it in strict mode, decode all
  frame numbers and check the presentation times. On a run with input
  markers, compare the callback, private copy, Program and recording in
  sequence. A repeated input number can occur with a complete output clock.

On an M2 Pro, with no CPU inspection of incoming pixels, the mean of the
per-interval median times to copy and publish was 1.07 ms with Metal and
0.36 ms with CPU copying for 1920 × 1080. Process CPU fell from 26.2% to
24.2% of one core. With 3840 × 2160 input scaled to 1080p, the corresponding
times were 3.23 and 1.45 ms, while process CPU rose from 41.9% to 42.8%.
That experiment set the initial limit at 1920 × 1080 pixels.

For the follow-up, alternate CPU copies and synchronous Metal blits in
five-second halves as above. Test three recordings per resolution on
each Mac, with idle, arithmetic and transfer intervals in each recording.
At 2560 × 1440 the CPU path reduced the median time from writer entry to
publication in all 18 comparisons across the M2 Pro and M1 Max. It reduced
P99 in 16 comparisons. Across the three loads, the median reduction in
process CPU was 3.27 and 1.00 percentage points of one core, respectively.
Check callback cadence, repeated selections and receipt-to-output time
separately. At 3840 × 2160 the M2 Pro received fewer callbacks with the
CPU path in all three idle comparisons, even though copying was faster.
Use the CPU path on unified memory through the 2560 × 1440 pixel budget
in either orientation. Retain Metal for larger frames and as a fallback.

Two M2 Pro sweeps compared regional and full composition with a 1080p60
output. One used a 960 × 540 window captured at 1920 × 1080 and received
60 updates per second. The second used a 1920 × 1080 window and received
30 updates per second while the session was locked. In both sweeps, the
median render time fell in at least five of six pairs at 1%, 10% and 25%
coverage. It rose overall at 50%, 70% and 87%. This is the basis for the
25% limit. At 25% in the second run, the median fell from 1.499 to 1.461 ms
and P99 rose from 2.041 to 2.083 ms. Check actual input cadence separately
from the configured refresh rate and Program clock.

In a follow-up Release comparison on the M2 Pro, nine recordings covered
18 layouts with three runs per layout. Each run included idle, arithmetic
and transfer load. All 524 sampled pairs of pre-encode frames matched in
both planes. For an exact full-Canvas screen, sharing the owned copy saved
1.54 ms on the median of 18 paired differences in render time. The table
counts improvements over full composition across the nine combinations of
run and load for each layout.

| Layout | Lower median | Lower P99 |
| --- | ---: | ---: |
| Full screen, shared copy | 9/9 | 9/9 |
| Regional composition, 10% coverage | 9/9 | 7/9 |
| Regional composition, 25% coverage | 7/9 | 7/9 |
| Regional composition, 50% coverage | 6/9 | 3/9 |

Across these recordings, 14 source numbers were absent. Eleven were
already missing at the first complete capture callback and three were
lost before the private copy. Every number selected by Program reached
the recording. To localize a loss before the callback, instrument the
player separately. A running media clock or a display link tick alone
does not prove that the player presented a particular image.

In a separate Release check on the M2 Pro, a Metal player enlarged the
numbered 1080p source to a 4K window. Compare three recordings at native
capture size and half scale with three requesting 1080p at unit scale.
Trace the item time fetched from AVPlayerItemVideoOutput, the display
link target timestamp and the drawable's presentation time. Match these
to the numbers at capture, publication, Program selection and recording.

All 126,178 numbers with confirmed presentation reached the recording.
The player did not fetch 3,422 of the 129,600 expected numbers. Of those,
3,416 fell between fetches spanning a display link target interval over
25 ms. With no added load, the two configurations recorded 56.17 and
55.05 distinct pictures per second. Both recorded at 60 fps. Requesting
1080p reduced median process CPU from 36.17% to 23.50% of one core and
median P99 frame preparation from 5.32 to 0.54 ms. These figures describe
this player and workload. They cannot establish the presentation behavior
of a game or identify why its display timing might change.

### Empty Canvas during screen capture

Both previews advance during a single-Canvas recording. The renderer can
reuse the immutable black pixels while a Canvas has no drawing commands.
The Program frame, timestamp and resource preparation state still advance.
To check this path, use a moving numbered screen on Landscape, leave
Portrait empty and record both. Verify matching presentation timestamps.
Decode Portrait as video-range 8-bit YUV 4:2:0 and check that every luma
sample is 16 and every chroma sample is 128. Add a visible layer, remove it
and repeat after changing the output dimensions or restarting the session.

On the M2 Pro, alternating black redraw and reuse in the comparison above
saved a median 1.02 ms per empty frame with a single screen and 1.13 ms
with overlays. All 176 sampled pre-encode pairs matched. In a separate
comparison with overlays, three runs per setting, the median process CPU
fell from 39.36% to 34.65% of one core. Landscape P99 time from tick to
ready rose from 4.12 to 4.33 ms. Both settings recorded 64,800 frames,
including repeats, with no missing source numbers after capture.

In the dual-Canvas recording check, all 29,026 decoded Portrait frame
checksums matched video-range black. Full scans at 0, 120, 300 and 480
seconds confirmed Y = 16 and Cb = Cr = 128. Landscape and Portrait had
identical video presentation times, audio packets and relative audio
timestamps. After warm-up, both recorded 21,600 pictures in 360 seconds
while the moving Landscape screen delivered 30 updates per second.

### Screen update rate during recording

Record the reported refresh interval, the number of complete screen
callbacks and the recorded frame numbers separately. On the DELL U2720Q
at nominal 30 Hz, AppKit returned 33.826833 ms per refresh. Both Release
recordings contained 10,642 distinct source numbers in 360 seconds after
warm-up. The 30 fps recording repeated 158 pictures and the 60 fps one
repeated 10,958. No received number was lost after the capture callback.
Compare against the interval reported by the screen, including small
differences from the mode name. Recheck the display and window backing
size at each end of the run.

For an endurance check, overlay a second, independently updated video and
a label. Send the same Program to a local RTMP receiver. Use a flash and
synchronized audio pulses to check drift. Decode both outputs, align the
first common keyframe by the visible frame numbers and compare through the
end of the recording. Keep every packet in the timing check even if a
marker is unreadable. Compare that interval with the screen frame returned
to the renderer and inspect regions inside and outside the overlays.

In a four-hour M2 Pro run after warm-up, both outputs had 864,000 frames.
The screen delivered about 30 fps at first. Around minute 66, it was absent
for 23 ticks during a 400 ms gap in complete capture callbacks. Both outputs
showed a black background for 383 ms while the overlays continued. No
individual stream status was recorded. After excluding ten seconds on each
side of the transition, 620,376 frames arrived over the final 10,432 seconds.
Six were replaced while pending. Every published frame was sampled. The
recording contained 620,370 distinct numbers, or 59.468 per second. The
audio pulses matched all 14,400 flashes on both channels in each output.

In Release, record a single Screen Capture Video layer on a 60 fps Canvas.
Warm up for 120 seconds with a numbered video updating at 60 fps. Change
the player to 30 fps for a minute. Request Pause and leave the confirmation
open during the change. Check that recording continues, cancel the sheet,
then confirm Stop. Verify the finalized recording still has 60 fps timestamps
while the visible frame numbers advance about 30 times a second.

### Picture quality in local recordings

The following comparisons document the earlier separate Direct and Flexible
paths. Both size modes now select Direct automatically for aligned unit-scale
layers. Compare an even origin with an odd X position to exercise both
paths. The benchmarks use X = 0 for Direct and X = 1 for regular sampling.

Use a private test window with black and white text, colored text, bars,
vertical and horizontal stripes, and a moving frame counter. Match its
**backing pixels** to the requested capture size for the first comparison.
Record each layer separately at the origin with unit scale. Repeat with a
3840 × 2160 window. Auto at unit scale should clip the input to the Canvas.
Compare Custom at 1920 × 1080 with Auto at 0.5 scale on both axes. Keep the
Landscape Canvas and recording at 1920 × 1080 and publishing off.

The following measurements used an isolated LDTX Debug app on an M2 Pro
Mac mini at 60 Hz on macOS 27.3. A temporary driver selected its own
window by ID and operated the Workspace and Record Player. It used the
normal ScreenCaptureKit stream, compositor and recording pipeline.
The [Inspector checks](#inspector-checks) cover the system picker separately.

With native Direct capture, a 60 fps recording started at 1920 × 1080 and
followed a window through 1280 × 720, 2560 × 1440, 1002 × 666 and back to
1920 × 1080. A second run started at 3840 × 2160, put Direct at (−420, 420)
on Portrait and held Flexible at 1920 × 1080 on Landscape. At each settled
size the visible Direct luma and chroma matched the input byte for byte
before encoding. All 842 frames in the first recording and 907 per Canvas
in the second decoded successfully. These checks used one 2× display.

Each value is the absolute difference between the mean 8-bit sample values
in alternating vertical stripes in a decoded H.264 frame. Widths refer to
the output. The white and black stripes were one pixel wide. The red and
blue stripes were two pixels wide, aligned with the chroma grid.

| Window | Capture | Layer | White/black ΔY | Red/blue ΔCb |
| --- | --- | --- | ---: | ---: |
| 1080p | 1080p | Direct | 218.0 | 137.0 |
| 1080p | 1080p | Flexible at 1.0 | 218.0 | 68.9 |
| 4K | 1080p | Direct (historical fixed-size version) | 49.4 | 88.6 |
| 4K | 1080p | Flexible at 1.0 | 49.5 | 44.4 |
| 4K | 4K | Flexible at 0.5 | 218.0 | 136.5 |

At native 1080p the two static input buffers matched byte for byte.
Direct preserved all Y and CbCr samples through Program composition.
Flexible preserved luma, but chroma contrast had already fallen before
encoding. The input reported left-sited chroma. Red and blue stripes only
one pixel wide already shared chroma at capture. The exact 2:1 reduction
retained more contrast in this chart than requesting 1080p from the 4K
window. Other ratios, alignment and source content can change that result.

For a recording check, stop and reselect a Direct layer above a Flexible
layer during output. Verify that the lower layer appears and the top one
returns without stopping the recording. Record both Canvases together,
then open the bundle in Record Player, seek and switch Canvases. Verify
the bundle and remux each Canvas into a new file. Set `recording` to
the path of the dual-Canvas `.ldtxrecord` bundle before running these
commands.

```sh
ldtx record verify --strict "$recording"
ldtx record remux --strict --canvas landscape -o landscape.mp4 "$recording"
ldtx record remux --strict --canvas portrait -o portrait.mp4 "$recording"
```

Compare the encoded video packets and relative presentation times with
each original fragmented MP4.

All 16 recordings passed verification. Remuxing preserved the H.264
payloads and relative timestamps of 22,144 frames across 17 tracks.
The two simultaneous tracks had identical presentation times for all
963 frames. The silent audio mix was intentional.

Trace the source counter separately from presentation timestamps. In nine
traced 60 fps runs, 39 of 14,345 counter updates never appeared in a complete
ScreenCaptureKit frame. All 14,306 distinct IDs observed at capture
reached the recording. The source counts application updates, which can
coalesce before presentation. An earlier run without that trace held
one ID for nine frames (150 ms). The longest holds in one-minute repeats
were three frames for Flexible and two for Direct. The cause of the
original hold remains unknown.

### Inspector checks

Use a disposable Workspace, two non-sensitive test windows and a solid color
layer underneath the capture. Keep publishing off. The default tests inject
picker results and frames, so check the system UI separately.

1. Add two Screen Capture Video components. Keep one in Auto and choose
   Custom on the other. Check the initial 1920 × 1080 and enter a smaller
   even size. Check both cursor settings and save the Workspace.
2. Select the same window for both components. Resize it and move it between
   displays with different backing scales. Only Auto should change Resolution.
   Check that the Workspace stays unmodified.
3. Use odd and negative positions, crop, drag and scale each layer on both
   Canvases. Change layer order and verify overlap.
4. Cancel a replacement selection, then stop sharing and resume. Verify
   that other layers stay live. Check the timing rows with VoiceOver.
5. Reopen the Workspace. Both components should need a fresh selection.
   Verify that capture sizes, placement and cursor preferences persist.

## Real OCR recognition

See [Vision testing](../Sources/LDTXVision/docs/testing.md) for the suites that
run real Vision OCR and where they are skipped.

See [regression probes](../Tools/Regression/README.md) for the unified-log privacy
probe and the Workspace save and close probe.
