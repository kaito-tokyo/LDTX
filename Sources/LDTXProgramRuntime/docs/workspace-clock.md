<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# Workspace clock

- The Workspace owns one `WorkspaceProgramClock`. It holds the Workspace frame
  rate and the PTS master, paces frames, and selects each frame's presentation
  time from the PTS master (or the host clock). ProgramRuntimes have no timers of
  their own; they render the ticks the clock hands them.
- The Landscape and Portrait ProgramRuntimes share the clock, so frames of the
  same tick carry the same tick index and presentation time on both Canvases.
  Outputs that must align frames across Canvases, such as key frames, identify
  frames by their tick rather than by comparing presentation times.
- The Workspace prepares both Canvas projections before switching Programs.
  It publishes both projections and their timing on the clock's serial queue
  between complete tick deliveries. A tick requested during publication sees
  the new Program on both Canvases. If a projection fails during a switch,
  both Canvases keep the previous Program and timing until a successful retry.
- A change of frame rate, PTS master or key frame interval, or an explicit epoch
  reset, starts a new clock timeline whose ticks are counted from zero. Every
  key frame interval of a timeline starts with a key frame tick.
- A renderer slower than the frame interval coalesces the ticks it missed to the
  latest one, but renders a missed key frame tick first, so every Canvas has a
  frame for every key frame tick. This only serves previews: an output subscribes
  with the `everyFrame` delivery policy, under which the runtime keeps every tick
  and the output's mailbox keeps every frame, in order, for up to
  `maximumOutputLagSeconds` (0.5 s) so that a momentary stall costs no frames.
  Falling further behind, or a render failure, stops the output with a
  `ProgramFrameDeliveryFailure` instead of skipping frames. A frame that a GPU
  reset discarded is drawn again for the same tick, and is a render failure only
  when that fails too; see
  [Interrupted renders](../../LDTXVideoRendering/docs/canvas-compositor.md#preview-and-completion).
- A subscription receives frames and render failures only for ticks admitted
  after it subscribed. An explicit replay can also deliver the last published
  frame. Outputs disable replay, so a queued or in-flight preview cannot become
  the first frame of a recording or stream. Existing outputs keep their queued
  ticks. When the first output subscribes, a pending preview key frame stays
  outside the output's lag allowance and expires when the timeline changes.
- Dual output registers both video subscriptions together on the shared
  clock between complete tick deliveries. If activation overlaps delivery of
  a preview key frame, both renditions skip it and start at the next key frame
  tick. Starting without a preview attaches both runtimes before the timer
  can deliver its first tick. Mixer setup, destination checks and startup
  notifications run outside the clock queue.
- An output rendition that must share IDR positions across Canvases (for
  example a multitrack stream) is clock-aligned: it starts at a key frame tick,
  forces an IDR frame on every key frame tick, encodes every n-th tick when its
  frame rate is a fraction of the Canvas rate, and ignores ad-hoc key frame
  requests. VideoToolbox scales the Canvas frame to the rendition size inside
  the compression session.
- A ProgramRuntime constructed without a clock creates its own and configures it
  from its Program; this serves tests and single-Canvas tools, not Workspaces.

## Screen capture timing

ScreenCaptureKit pushes NV12 updates without a minimum frame interval.
Accept a valid image on the first `.started` sample with the same size
and activity checks as a `.complete` sample. Keep that image on `.idle`
so a static window is visible before its first change.
The Workspace clock still sets Program presentation times. A screen timestamp
only helps choose an input picture. Both Canvases share one copy scheduler
per selected stream. Each scheduler admits at most one copy per active
Program tick. The clock delivers a tick to both Canvases before it produces
the next tick. The first read of each screen ID determines its image for
that tick, including an absent stream. Installing or replacing a stream
after that read cannot supply an image until the next tick. Each Canvas
queues the selected sample with that tick's Program, visibility and layer
placement, even when the other Canvas has already finished rendering.
The Workspace publishes or clears both Canvases before releasing their
images or updating either overlay producer. Each runtime takes its input
snapshots while holding the same lock it uses to install its projection.
A tick admitted just before the switch therefore keeps the previous
Program's available images and overlay textures even if it renders later.
After both Canvases have chosen their Programs, the image store applies
the changes together. An image moving between Canvases remains decoded.
If a projection fails, that Canvas keeps its previous images. New images
still decode asynchronously.
Dropping or rendering the queued tick releases its input references.
A blank or retired screen stream invalidates queued screen images as well.
When ScreenCaptureKit reports that all shared windows have closed, the
Workspace clears the image even if no blank sample arrives. It ignores
complete samples while the stream is inactive. Reopening a window enables
delivery again. Only a new complete image restores the layer.
The render queues never wait for a screen copy. A late copy remains
available for the next tick.

The copy runs on the stream's serial queue. On unified memory, images with
at most 3,686,400 pixels (2560 × 1440 in either orientation) use a CPU copy
of the active bytes in each NV12 plane. The copy respects each buffer's
row stride. Larger frames, separate GPU memory or unavailable CPU access
use a Metal blit. Both paths publish a private BT.709 video-range image
with the original chroma location.
Neither path gives a preview or encoder ownership of a capture surface.

When the only draw command is a Direct screen that maps its entire buffer
to the entire output, the renderer publishes the screen store's completed
420v copy as the Program image. Every tick still gets a new Program frame
and its own presentation time, including ticks that use the same still.
The image remains read-only. Each Canvas checks its own commands and
dimensions on every tick. For a crop, placement or overlay the
[Canvas compositor](../../LDTXVideoRendering/docs/canvas-compositor.md)
can copy aligned NV12 rectangles and blend a small region, or blend the
full Canvas. All paths use the picture pinned for that tick.

Custom requests a fixed surface. Auto initially uses the selection's
point size and backing scale, then tracks the screen rectangle and scale
reported on complete frames. Align both dimensions up to even pixels for
NV12. Keep only the latest pending size while the stream applies configuration
changes in order. Skip scaled or old-size surfaces and keep presenting the
last valid image until the new copy completes. Both Canvases read the same
slot throughout the resize. The Inspector reports the published dimensions
once the slot is installed. Blanking or stopping clears those dimensions.

`ScreenVideoPlan` uses the selected display's reported refresh intervals and
the saved Canvas rate. A window without a display ID can use the only connected
screen. Multiple possible screens or a missing selected display give an unknown
rate. Display changes and saved rate changes replace the policy on the running
stream. The Inspector reads the timing installed on that stream.

For a fixed display, use the reciprocal of the refresh interval. Normalize
values within 0.02% of the nominal integer rate or its 1000/1001 variant.
This treats 59.9967 Hz as 60 Hz and keeps 59.94 Hz distinct. The fallback
precision is 0.001 Hz. Different minimum and maximum refresh intervals
indicate a variable display even if the maximum is an integer multiple.

- **Optimal** uses a fixed integer stride, including an immediate opportunity
  for a 1:1 source after the current frame has been sampled. For integer
  downsampling, the scheduler can advance the phase once per continuous run
  when newer updates arrive at least half a display interval before their copy
  deadlines for half a second. This leaves room for jitter.
- **Scheduled** distributes fractional strides with an integer remainder. For
  example, 50 Hz at 30 fps advances five source periods in three ticks. Both
  faster-source modes count complete updates to tolerate PTS jitter. The
  target PTS also allows selection to catch up after missing updates. A
  one-shot deadline ahead of the next render reserves time for the GPU
  copy without adding a fixed output delay. After a late input the scheduler
  carries a missed period into subsequent strides to recover the cycle.
- **Buffered** keeps up to two pending updates in arrival order at 50 Hz or
  60000/1001 Hz with a 60 fps Canvas. At 60000/1001 Hz, the first Canvas to
  sample the current image pins it for both Canvases and releases one waiting
  update for copying. The copy can run during rendering, leaving nearly a
  full tick for it to finish. At 50 Hz, the first Canvas that sampled
  the screen releases the update when it publishes its Program frame.
  A Canvas that omits or hides the screen cannot use that opportunity.
  An empty queue at the selected point waits for the
  next tick during active rendering. Overflow drops the oldest pending
  update. Buffering adds about one frame of latency.
- **Best Effort** keeps the latest update for variable, unknown or other slower
  displays. If no update is waiting after a render, the next arrival can use
  that opportunity.

If rendering pauses or a component is hidden, a pending update can wake the
copy queue at the Canvas rate. This preserves the final still without a
periodic wakeup while idle. A blank or stopped stream invalidates outstanding
copies and clears the sampled image. A change of timing also invalidates old
work but preserves the newest pending update and the last displayed image.

Closing or replacing a capture waits for its pending start. Each capture
keeps its own start result. If the start fails, cleanup skips the stop call.
If it succeeds after the change, cleanup stops the stream without publishing
its frames.

When ScreenCaptureKit reports that a stream has ended, the delegate and
scheduler record that fact immediately, even if a close or replacement
already retired the frame slot. The Workspace checks after draining copies.
The capture checks again after waiting for any Auto resize to finish.
Neither issues a second stop for an ended stream. Close and replacement
still wait for pending Auto resizes, detachment of the sample output
and the last queued callback. A local copy or configuration failure
still requires one stop for a running stream.
An explicit stop from macOS invalidates a pending picker reply even if
the reply reaches the Workspace before its stop handler runs. A stream
error leaves the pending selection available for recovery. If a local
error retires the stream first, the pending picker keeps its end signal
so a subsequent user stop still cancels the reply during cleanup.
Size and cursor edits reuse the current selection. A stop received before
or during those changes prevents an automatic restart, even across several
reloads. The next explicit selection uses the updated settings.
