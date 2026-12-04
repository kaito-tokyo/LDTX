<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# Captured input color validation

CapturedInputNormalizer runs before background removal and composition, on the
Program renderer's serialized background executor. It does not convert color:
it admits only SDR BT.709 8-bit NV12 and passes the capture buffer through
unchanged. Every other input is rejected, and the Program shows nothing for that
input. Camera capture does not change its device format to satisfy a canvas's
size, cadence, or color space. The original sample PTS, capture-session UUID and
sequence number are kept.

## Accepted input

| Property | Requirement |
| --- | --- |
| Pixel layout | 8-bit bi-planar 4:2:0 (`420v` or `420f`). Both ranges are kept as captured. |
| YCbCr matrix, color primaries | BT.709, or absent. A missing tag counts as BT.709. |
| Transfer function | BT.709, SMPTE 240M, or absent. SMPTE 240M and a missing tag count as BT.709. |
| `CGColorSpace` attachment | Absent, or exactly the space Core Video synthesizes from the buffer's own primaries, transfer and matrix tags (a QuickTime 'nclc' space). |
| ICC profile, Apple Log attachments | Must be absent. |

Anything else makes that input unavailable, including:

- BT.601, SMPTE 240M or any other explicit non-709 YCbCr matrix or primaries
  (P3, BT.2020, unknown strings).
- Any other explicit transfer function (sRGB, PQ, HLG, unknown strings).
- BGRA, packed 4:2:2 YUV (YUY2 / `2vuy` / `yuvs`), 10-bit bi-planar, and every
  other layout.
- An attached ICC profile, or a `CGColorSpace` other than the one synthesized
  from the buffer's tags, even if it describes BT.709.

UVC cameras commonly declare a SMPTE 240M transfer function. It is read as
BT.709 without conversion: the two curves differ by at most about two 8-bit code
values in the shadows and under one code value in mid-tones and highlights, which
is not visible in normal viewing.

Capture requests `420v`, then `420f`, from `AVCaptureVideoDataOutput`; a device
that offers neither cannot be added. A camera range override is applied by the
compositor to the unchanged capture buffer, not by the normalizer.

A later version may add a first-stage kernel that converts YUY2 to NV12. Until
then, YUY2 is not supported.

## CLI capture

The `ldtx` CLI must own its pixels independently of the capture callback and
render at its canvas size. After the same validation, it bilinear-scales each
plane with Metal Performance Shaders into a pooled buffer of the same pixel
format. Range is therefore kept, no color conversion happens, and the copy is
tagged BT.709. The command waits for completion before publishing the buffer.

## Shared per-camera input stage

Validation and background removal depend only on the captured frame, not on the
canvas that draws it. One `CameraInputStage` per Workspace is therefore shared
by the Landscape and Portrait runtimes and by on-demand component renders. Each
renderer keeps only its input-key-to-camera mapping and pipeline identity; the
stage holds per-camera state:

- The latest validation result, keyed by capture session, sequence number and
  pixel buffer, so every renderer and repeated canvas frame reuse one
  validation of a capture frame.
- One segmentation model, created when any renderer first asks that camera for
  a mask and rebuilt when the camera's capture session changes. Every renderer
  that enables background removal for that camera receives the same mask
  texture; a renderer that does not simply ignores it.

Different cameras are processed concurrently; one camera is processed by one
renderer at a time. A camera's validation state is dropped after no renderer
reads it for ten seconds, and its model is released after no renderer asks for
a mask for five seconds.

## Lifetime and failure isolation

The latest validation result is cached per camera/session/sequence, so repeated
canvas frames do not revalidate the same capture frame. No frame path uses a
`CVMetalTextureCache`: the cache keys backings by a parameter block with
uninitialized padding, so lookups from varying threads added backings for pooled
buffers that were never reclaimed and slowed every later lookup. Instead each
frame views buffer planes as Metal textures created directly on the IOSurface
(`NV12PlaneTextures`, or `IOSurfacePlaneTexture` for one plane). These textures
retain the IOSurface but not the CVPixelBuffer, so each caller holds the buffer
until its GPU work completes. A Program views each camera frame once, as
normalized (`r8Unorm`/`rg8Unorm`) plane textures carried in its source; the
canvas compositor samples those views rather than creating its own.

A rejected input is removed from the available source map, so other cameras,
dummy-input rendering and overlays continue. Diagnostics log the rejection
reason once per camera until recovery, then log recovery.
Repeated failure/recovery episodes are limited to one announced failure per
camera per ten seconds; rejected frames are not logged individually.
