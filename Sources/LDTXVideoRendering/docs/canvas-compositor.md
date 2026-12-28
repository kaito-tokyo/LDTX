<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# Canvas compositor

`CanvasVideoCompositor` renders each Program frame by drawing its components as
quads into a floating-point canvas and packing that canvas once into the NV12
output buffer. Pixels are therefore quantized once per frame, not once per
layer, and compositing cost does not grow with re-quantization per layer.

## Canvas and color

- **Canvas:** one private `rgba16Float` texture per compositor. Each frame starts
  with `loadAction = .clear` to black (Y′=0, Cb=Cr=0).
- **Working space:** gamma-domain BT.709 Y′CbCr, normalized, with Cb and Cr
  centered on 0.
- **Blending:** fixed-function source-over (source alpha, one minus source
  alpha) for color. Destination alpha is unused.

## Layers

Every `MetalVideoComponentCommand` is one quad draw over its `destinationRect`,
with a fragment function per component kind:

- **Solid color and gradients:** colors are converted to Y′CbCr on the CPU.
  Linear, radial and conic gradients are evaluated per fragment.
- **Camera input:** the luma and chroma planes are sampled with a hardware
  linear sampler. Video-range input is expanded per draw. The crop is a
  normalized source rectangle (`sourceOrigin`, `sourceScale`) that the fragment
  function applies to the quad's coordinates. Camera input has no rotation or
  flip. An 8-bit alpha mask or a background-removal mask is sampled in the same
  fragment.
- **Retained textures** (such as Text Overlay and Web Widget): the color
  texture and an optional separate alpha texture are sampled with hardware
  filtering and converted to Y′CbCr per fragment.
- **Test pattern:** a fragment function.

## Pack pass

One compute dispatch runs per 2×2 block. It writes four luma samples and the
average of the four chroma samples into the NV12 output. The output range
follows the output buffer: `420v` is written in video range (luma 16...235,
chroma 16...240) and `420f` in full range. The buffer is tagged BT.709.

Program buffers are `420v`. `H264VideoEncoder` passes them to VideoToolbox
unchanged and rejects full-range input; see
[Rendering Pipeline Data Formats](rendering-pipeline.md).

For a complete 2×2 block covered by an unmasked camera and untouched by later
layers, a subsequent dispatch replaces the packed chroma with one bilinear
sample at the block center mapped through the camera's crop. It uses the same
range conversion as the pack pass. Partial blocks, masked cameras and blocks
intersecting any later layer use the per-pixel blended chroma average. The
direct sampler uses a centered chroma grid when the input is tagged Center or
has no chroma-location attachment, following the normalized texture convention.
An explicit non-centered location on either field keeps the blended pack
result. Luma always comes from the original canvas.

## Preview and completion

- **Preview:** the Program preview and the Workspace preview pane expand the
  `420v` frame with `previewNV12RegionKernel`, built by `PreviewRegionPipeline`.
  The pack pass does not also write a preview image: the preview needs a
  scaling pass into its drawable anyway, so combining them saves less than the
  measurement noise.
- **Completion:** a render waits for its command buffer with
  `waitUntilCompleted()`. Moving to completion handlers would not lower CPU or
  GPU work and would extend buffer lifetimes past `render`. Revisit it if render
  ticks start to run late, for example on an older GPU or with more Programs.
- **Interrupted renders:** when any process hangs the GPU, the system resets it
  and discards the command buffers of every other process. A render whose
  command buffer fails with `MTLCommandBufferError.internal`, the code Metal
  reports for such a victim, is submitted again into the same output buffer, up
  to three attempts in total. Any other error, or a third failure, fails the
  render.
