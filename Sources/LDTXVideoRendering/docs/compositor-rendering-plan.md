<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# Compositor rendering plan

Status: proposal, backed by measurements from `Tools/CompositorBench`.

## Recommendation

Replace the integer NV12 compute compositor with a **render-pipeline canvas**:

1. Each Program frame draws its components as quads into one private
   `rgba16Float` canvas. The canvas holds BT.709 Y′CbCr in the gamma domain
   (Y′ 0…1, Cb/Cr centered on 0), and blends with fixed-function source-over
   blending.
2. One compute **pack pass** reads the canvas once. It writes **video-range
   NV12** for the encoder and the half-resolution BGRA preview in the same pass.
3. The encoder receives video-range buffers directly, so
   `NV12VideoRangeConverter` (the per-frame `VTPixelTransferSession`) and the
   separate preview conversion pass go away.

Measured against the current kernels on the same workload, this design uses:

- **GPU:** 34–40% less GPU time on a typical Program, and 54–63% less with
  many overlays. Its cost no longer grows with layer count.
- **CPU:** about half the command-encoding CPU. It also removes the 1.3 ms per
  frame per output range conversion, which the app's profile attributes 4.6–6.4%
  of one core to.
- **Quality:** Program pixels are quantized once instead of two or three times.

In the app, Program compositing currently takes about 7.4% of GPU time while
previewing. Scaling by the 60 fps benchmark ratio (CP ÷ A = 0.61–0.66), that
projects to about 4.5–5%.

## Current structure

Measured at `main` (`eeee59be`):

- **Integer compositing:** `VideoCompositor` renders every component into
  full-range NV12 `uint` textures. Each layer runs a luma dispatch and a chroma
  dispatch that each read, blend and rewrite 8-bit values, so every layer
  re-quantizes the frame.
- **Per-component encoders:** each component gets its own compute encoder, and
  a full-frame clear runs first even when a camera covers the frame.
- **Software sampling:** camera kernels sample `r8Uint`/`rg8Uint` plane views
  with hand-written bilinear filtering (four reads per sample), because integer
  textures cannot use a hardware sampler.
- **Range conversions:**
  - Video-range camera input is expanded to full range with truncating
    integer math (`(Y−16)·255/219`).
  - The encoder then compresses the full-range frame back to video range
    (`NV12VideoRangeConverter`, added because VideoToolbox otherwise emits a
    full-range stream).
- **Kernel duplication:** camera kernels exist once per rotation × flip ×
  plane (36 functions) and are further specialized per crop with function
  constants.
- **Synchronous completion:** the frame waits for `waitUntilCompleted()`
  before returning.

## Method

`Tools/CompositorBench/run.sh [frames] [idle-µs]` builds a standalone harness:

- **Variant A** compiles the integer `VideoCompositorShaders.metal` and
  `InputDeviceShaders.metal` and encodes them the way `VideoCompositor` did: a
  clear encoder, then one encoder per component. Step 4 removed them, so
  `run.sh` reads them from `a41c9b7e`, the last commit that has them.
- **Prototypes** are in `Tools/CompositorBench/proto.metal`.
- **Device:** Apple M2 Pro.
- **Timing:** GPU time is `gpuEndTime − gpuStartTime` per command buffer.
  CPU encode is the wall time to create, encode and commit it. Medians are
  over 300 frames after 30 warm-up frames.
- **Two cadences:**
  - **Back to back** (idle 0): GPU at high clocks.
  - **60 fps** (16 ms idle between frames): the clocks the app actually runs
    at. Absolute times are about 3× larger here.

Workloads (both 1080p60 NV12 cameras, video range):

| Layout | Landscape 1920×1080 | Portrait 1080×1920 |
|---|---|---|
| Normal (5 layers) | solid background; game camera 1600×900; webcam crop with 256×144 background-removal mask; clock 320×96; label 678×120 (RGB565 + A8) | same kinds, portrait placement, webcam 1080×908 |
| Stress (25 layers) | normal + 20 overlays of 200×60 | normal + 20 overlays of 200×60 |

Fidelity is compared with A's output after mapping A to video range in
floating point (`16 + 219·Y/255`, `128 + 224·(C−128)/255`).

**In-app check.** A 5 s Metal System Trace of the Release app (`main` at
`eeee59be`, Unite workspace, both Programs previewing, no output) showed:

- about 107 compute command buffers per second, with a median of 0.99 ms
  (p90 1.17 ms)
- 7.4% GPU busy time in total
- render work (the preview drawable) under 0.1%

Variant A at the 60 fps cadence measures 0.72–0.83 ms per Program frame, so
the benchmark slightly underestimates the in-app cost but has the same
magnitude. Compositing is almost all of the app's GPU time.

## Results

GPU time per Program frame, including the BGRA preview, in milliseconds. A
runs the current separate preview pass; every other variant writes the preview
in its own final pass:

| Variant | Normal L | Normal P | Stress L | Stress P | Normal L @60 | Normal P @60 | Stress L @60 | Stress P @60 |
|---|---|---|---|---|---|---|---|---|
| **A** current kernels | 0.242 | 0.278 | 0.423 | 0.462 | 0.717 | 0.826 | 1.143 | 1.148 |
| BF fused compute, float | 0.261 | 0.281 | 0.393 | 0.414 | 0.776 | 0.843 | 1.188 | 1.255 |
| BP fused compute, half | 0.251 | 0.273 | 0.382 | 0.402 | 0.751 | 0.813 | 1.150 | 1.218 |
| CT tile-memory canvas + tile pack | 0.298 | 0.316 | 0.306 | 0.325 | 0.929 | 0.985 | 0.736 | 1.006 |
| C10 `rgb10a2Unorm` canvas | 0.157 | 0.169 | 0.165 | 0.176 | 0.485 | 0.519 | 0.505 | 0.540 |
| CL linear-light RGB canvas | 0.198 | 0.213 | 0.207 | 0.222 | 0.611 | 0.655 | 0.637 | 0.680 |
| **CP `rgba16Float` canvas + pack** | **0.154** | **0.166** | **0.161** | **0.173** | **0.470** | **0.503** | **0.489** | **0.524** |

Other costs:

- **CPU encode per Program frame** (@60 cadence): A 0.29–0.41 ms; CP
  0.16–0.17 ms. Issuing the canvas draws as one instanced draw changed
  nothing, so command-buffer setup dominates.
- **Encoder range conversion:** `VTPixelTransferSession` full→video 1080p took
  1.29–1.32 ms wall per frame per output. In the app's Time Profiler during
  output, `NV12VideoRangeConverter` was 4.6% of a core (6.4% including all
  `VTPixelTransfer` frames), about 70% of it waiting on IPC. CP makes it
  unnecessary.
- **Preview pass** (current `previewNV12ToBGRAKernel`, 960×540): 0.108 ms. CP
  writes the preview in the pack pass instead.

Fidelity against A (8-bit code values):

| Variant | Luma RMSE (max) | Chroma RMSE |
|---|---|---|
| BF, CP, CI (one instanced draw) | 0.46–0.50 (2) | 0.46–1.02 |
| C10 | 0.49–0.52 (2) | 0.51–1.04 |
| CL linear light | 4.0–4.8 (39) | 7.7–8.8 |

The remaining ≈0.5 code difference is A's own repeated rounding. CL is a
visible look change, not an error: it blends in linear light.

### Rejected alternatives

- **Fused compute (B):**
  - What it is: one thread per 2×2 block loops over all layers and writes
    NV12 once.
  - Result: competitive only with few layers. Every thread tests every layer,
    so it is slower than A in the stress layout.
  - Half precision (BP) was only marginally faster and adds chroma error.
- **Tile-memory canvas (CT):**
  - What it is: a memoryless canvas packed by a tile shader.
  - Result: about 2× slower than CP. Three of four tile threads idle in the
    2×2 pack, and 32×32 tiles under-occupy the GPU.
- **10-bit canvas (C10):** halves canvas bandwidth but was slightly slower and
  slightly less accurate. The canvas traffic is not the bottleneck.
- **Linear-light blending (CL):** +30% GPU and a visible change in how edges
  and masks blend. It is worth revisiting only as a deliberate look decision.

## Proposed design

### Canvas and color

- **Canvas:** one private `rgba16Float` texture per compositor (16.6 MB for
  1080p). Each frame starts with `loadAction = .clear` (black: Y′=0, Cb=Cr=0),
  which replaces the clear dispatches.
- **Working space:** gamma-domain BT.709 Y′CbCr, normalized, Cb/Cr centered
  on 0. This keeps today's look; only rounding changes.
- **Blending:** source alpha / one-minus-source-alpha for color. Destination
  alpha is unused.

### Layers

Every `MetalVideoComponentCommand` becomes one quad draw over its
`destinationRect`, with a fragment function per component kind:

- **Solid color and gradients:**
  - Colors are converted to Y′CbCr on the CPU, as today.
  - Gradients are evaluated per fragment, with the existing linear, radial and
    conic math moved into fragment functions.
- **Camera input:**
  - Planes are viewed as `r8Unorm`/`rg8Unorm` IOSurface textures and sampled
    with a hardware linear sampler.
  - Video- or full-range expansion is a per-draw uniform.
  - Crop, rotation and flips become a 2×3 UV transform in the vertex stage, so
    the 36 specialized camera kernels collapse into one vertex and one
    fragment function, with no per-crop pipeline specialization.
  - The background-removal mask (`r16Float`) and alpha masks are sampled in
    the same fragment.
- **Retained textures** (clock, text, images): the RGB565 color and A8 alpha
  are sampled with hardware filtering and converted to Y′CbCr per fragment.
  Chroma is then averaged over each 2×2 block by the pack pass, which also
  preserves the premultiplied-edge behavior the current chroma kernel builds
  by hand.
- **Test pattern:** a fragment function.

### Pack pass

One compute dispatch over 2×2 blocks:

- writes four video-range luma samples and one chroma sample per block into
  the pooled 420v Program buffer
- writes one BGRA preview pixel from the block average

The Program buffer pool switches from `420f` to `420v`.

### Encoder and consumers

- **Encoder:** `H264VideoEncoder` accepts `420v` input. Keep the
  full-range-stream rejection; delete `NV12VideoRangeConverter`.
- **Preview:** the Program preview reads the pack pass's BGRA output (or, if
  the preview needs another size, samples the canvas) instead of converting
  NV12 with `previewNV12ToBGRAKernel` / `previewNV12RegionKernel`.
- **Full-range assumptions:** other readers of Program frames (screenshots,
  Visions, the CLI) must be audited for full-range assumptions such as
  `yuvFullToRGB`.

## Migration

1. **Canvas renderer behind the existing API.** *Done:* `CanvasVideoCompositor`
   renders every component kind from the same commands and was checked against
   `VideoCompositor` until step 4 removed it.
   - Add the canvas compositor next to `VideoCompositor`, consuming the same
     `MetalVideoComponentCommand` values.
   - Port components in this order: camera, then retained texture, then the
     rest.
   - Gate it so both can render the same Program in tests. The fidelity test
     allows 3 code values of luma difference (mean at most 0.75) and a
     99th-percentile chroma difference of 3, except chroma across hard
     test-pattern edges, where chroma siting differs by design.
2. **Video-range Program buffers.** *Done:* `ProgramRuntime` renders through
   `CanvasVideoCompositor` into BT.709-tagged `420v` buffers, the encoder
   takes them unchanged, and the preview kernel expands video range.
   A 5 s Metal System Trace of the idle app (both Programs previewing) dropped
   from 7.50% to 4.01% GPU busy time. The median compute interval fell from
   0.99 ms to 0.25 ms, and the canvas draws add a median fragment interval of
   0.11 ms.
   Switch the pool to `420v`, feed the
   encoder directly, and delete `NV12VideoRangeConverter`. Update
   `Sources/LDTXVideoRendering/docs/rendering-pipeline.md` and `Sources/LDTXProgramRuntime/docs/captured-input-color.md`.
3. **Preview from the pack pass.** *Deferred:* replace the NV12→BGRA preview
   kernel. In the step 2 trace, `previewNV12RegionKernel` drawing both
   Programs into the 952×407 drawable took 0.17% GPU busy time (median 109 µs
   at 15 draws/s), against 1.87% for the two pack passes. Moving it into the
   pack pass would still need a scaling pass into the drawable and a BGRA
   write per Program frame, so the saving is below the measurement noise.
   The workspace preview pane also uses the kernel.
4. **Remove the integer kernels.** *Done:* `VideoCompositor`,
   `CompositorShaderRegistry`, `InputDeviceShaders.metal` (36 camera kernels)
   and `VideoCompositorShaders.metal` are deleted. `PreviewShaders.metal` keeps
   `previewNV12RegionKernel`, built by `PreviewRegionPipeline`. The integer
   compositor's tests now run against `CanvasVideoCompositor`. The fidelity
   test, which used the integer compositor as its reference, and the
   pipeline-specialization tests are removed.
5. **Asynchronous completion.** *Deferred:* replace `waitUntilCompleted()`
   with completion handlers and a two-frame buffer ring. This does not lower
   CPU or GPU work; it only stops the render thread from blocking for the GPU
   time each frame. Temporary timing logs in the Unite workspace (both
   Programs at 60 fps, 2,919 frames each, cameras live) measured:

   | Per Program frame | Median | p99 | Max |
   | --- | --- | --- | --- |
   | Whole render tick | 1.77 ms | 5.8 ms | 8.3 ms |
   | `waitUntilCompleted()` | 1.08 ms | 3.0 ms | 4.0 ms |
   | GPU execution | 0.54 ms | 2.3 ms | — |
   | CPU encoding | 0.18 ms | 0.53 ms | — |
   | Tick interval | 16.67 ms | 17.65 ms | 18.1 ms |

   The wait is about 6.5% of the 16.67 ms frame, and no tick interval
   exceeded 1.5 frames. About half of the wait is queueing before the GPU
   starts, which completion handlers would not shorten. The change would
   move error handling out of `render`, extend input and output buffer
   lifetimes past it, and need ordered delivery to the encoder, for a gain
   that is not visible at this load. Revisit it if render ticks start to
   run late, for example on an older GPU or with more Programs.

## Open questions and limits

- **Synthetic workload:** the benchmark images and layouts approximate the
  Unite workspace. In-app GPU time (about 1.0 ms per Program frame) is about
  20–35% above benchmark variant A, so in-app savings should be checked again
  with Metal System Trace once the canvas compositor exists. The effect on
  power was not measured.
- **Single device:** only Apple M2 Pro was measured. The ordering of variants
  should be rechecked on the oldest supported Apple silicon GPU.
- **Gradients and test pattern:** not prototyped. They are per-pixel math
  with no texture reads and should cost less than the camera layers.
- **Chroma siting:** the canvas keeps one Y′CbCr sample per luma pixel and
  averages chroma in the pack pass. That matches today's top-left 2×2 siting
  for overlays but upsamples camera chroma before downsampling it again;
  existing tests that pin exact chroma values at odd rectangle edges will need
  tolerances.
