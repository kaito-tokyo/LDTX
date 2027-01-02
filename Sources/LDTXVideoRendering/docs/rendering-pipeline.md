<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# Rendering Pipeline Data Formats

This document defines the media formats at the boundaries between Program
rendering, live output, recording, and DASH delivery. Size, frame rate, and
bit rate come from each Canvas's Program configuration; the values below are
fixed by the encoders.

## Video

- **Program renderer output:** NV12 (`420YpCbCr8BiPlanarVideoRange`), 8-bit
  4:2:0, tagged BT.709. A single Direct screen draw that maps its whole
  buffer exactly to the output reuses the screen store's read-only copy.
  For other Direct layouts, `CanvasVideoCompositor` copies the NV12 planes
  into a pooled buffer. Small overlays on a full Direct background can be
  blended and packed locally. Floating-point Y′CbCr composition packs the
  affected region or the full Canvas once in video range (nominal luma
  16...235, chroma 16...240). The bottom visible Direct screen supplies the
  chroma location. Only mismatched chroma grids require interpolation.
  Untouched Direct screen samples on the same grid retain their original
  420v codes, including headroom and footroom
  (see [Canvas compositor](canvas-compositor.md)).
- **Encoder input:** `H264VideoEncoder` accepts only video-range NV12 of the
  configured size and passes the renderer's buffers to VideoToolbox unchanged.
  It rejects full-range buffers, because VideoToolbox would encode them as a
  full-range stream.
- **Preview:** the Program preview kernel expands video-range frames to full
  range before converting to RGB.
- **Encoded stream:** H.264 Main profile at level 4.2. Twitch Enhanced
  Broadcasting renditions use their negotiated profile at level 4.2. Each
  stream uses its configured size, frame rate, and constant bit rate,
  Rec.709 primaries/transfer/matrix, 8-bit 4:2:0,
  **video range**, a closed GOP whose key-frame interval is the target segment
  duration (2 seconds by default) counted in frames, and no B-frames. When
  frames are missing, a GOP ends at most half a second after that duration.
  The actual SPS/PPS and codec string are the source of truth and must be
  verified before publishing initialization or media segments; a sample whose
  format description declares full-range video is rejected.
- **Encoders per output:** each Canvas has one encoder, and its encoded
  stream is fan-out input for recording, YouTube, and Standard Twitch. It runs
  only when one of them reads it. Twitch gets a dedicated encoder of its Canvas
  when the Canvas's bit rate is above Twitch's limit, and Twitch Enhanced
  Broadcasting encodes each of its renditions separately. Outputs never share
  an encoder with another Canvas.
- **Container and delivery:** fragmented MP4 initialization/media segments,
  DASH segments, and the recording manifest all use the verified stream codec
  and color description. The filler data the encoder adds to hold its
  constant bit rate is left out of fragmented MP4, where ISO/IEC 14496-15 does
  not allow it, so a recording of a still picture is smaller than its bit rate
  suggests. YouTube and Twitch still receive it.

## Audio

- **Program mix:** Linear PCM, interleaved Float32, 48,000 Hz, stereo. Input
  devices with other formats are normalized before they enter the Program mix.
- **Encoder input:** timestamped normalized PCM sample buffers. Audio PTS must
  be continuous; discontinuities are output-session errors rather than silently
  retimed samples.
- **Encoded stream:** AAC-LC, 48,000 Hz, stereo, 128,000 bit/s unless an
  output sets its own bit rate (Twitch Enhanced Broadcasting does).
- **Encoders per output:** the recording and each RTMPS output encode AAC
  from the Program mix themselves; no encoded audio stream is shared between
  outputs. Audio/video timing follows the output session's shared timeline.
