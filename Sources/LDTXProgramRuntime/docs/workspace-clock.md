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
- An output rendition that must share IDR positions across Canvases (for
  example a multitrack stream) is clock-aligned: it starts at a key frame tick,
  forces an IDR frame on every key frame tick, encodes every n-th tick when its
  frame rate is a fraction of the Canvas rate, and ignores ad-hoc key frame
  requests. VideoToolbox scales the Canvas frame to the rendition size inside
  the compression session.
- A ProgramRuntime constructed without a clock creates its own and configures it
  from its Program; this serves tests and single-Canvas tools, not Workspaces.
