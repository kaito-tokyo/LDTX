<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# Canvas compositor

The Program renderer chooses a path per Canvas on every tick. Screen Capture
Video uses the same rules in Auto and Custom size modes. A change in source
dimensions, crop, position, scale or visible layers can change the path.

1. **Share the picture.** A single Direct draw from origin zero that maps
   the entire source to the entire output shares the screen store's immutable
   BT.709 video-range NV12 copy, including its chroma-location tags.
2. **Copy the planes.** For an even-sized pooled `420v` output containing
   only Direct draws on a common chroma grid, copy Y and CbCr rectangles in
   layer order. Chroma coordinates and dimensions are half the luma values.
   Start at the last screen covering the Canvas, even if it was clipped
   from a larger source.
   With no such screen, first fill the area outside the bottom screen with
   video black (16, 128, 128). An empty frame clears the entire output
   when sharing stops.
3. **Blend a region.** If the bottom draw is a full-Canvas Direct screen,
   find the bounding rectangle of all other kinds of draws. Expand it outwards
   to whole 2×2 blocks. If it covers at most a quarter of the Canvas, copy the
   Direct layers as in step 2, then draw all layers inside this scissor in
   their original order. The full viewport preserves texture and gradient
   coordinates. Pack only these blocks at their original offset. The first
   draw initializes the entire scissor, including transparent gaps between
   overlays.
4. **Blend the whole Canvas.** Use the full floating-point pass for mixed
   Direct chroma grids, all other layouts, full-range and odd-sized outputs,
   and caller-supplied destinations.
   If a supplied destination shares an IOSurface with a camera or screen
   input, pack and correct chroma in a temporary NV12 buffer with the
   destination's pixel format. The original planes stay readable throughout
   composition, even when two pixel buffers wrap the same surface.

The compositor records the render passes in one Metal command buffer.
Only a shared destination needs a second command buffer to copy both planes
back after the render succeeds. An interruption retries the affected command
buffer, so a partial copy never becomes a new render input. The same clock,
frame selection and capture-buffer ownership apply to every path.

## Canvas and color

- **Canvas:** one private `rgba16Float` texture allocated on first use. Full
  composition clears it to black (Y′=0, Cb=Cr=0). Regional composition uses
  `.dontCare` because only the overwritten area is read.
- **Working space:** gamma-domain BT.709 Y′CbCr, normalized, with Cb and Cr
  centered on 0.
- **Blending:** fixed-function source-over (source alpha, one minus source
  alpha) for color. Canvas alpha tracks the remaining contribution from a
  Direct screen layer. It starts at zero. Direct overwrites it with one and
  subsequent blended layers multiply it by one minus their source alpha.
- The bottom Direct screen determines the output chroma location.
  A later Direct screen covering the whole Canvas replaces that choice.
  Copies, partial blends and full blends preserve both field attachments.
  With no Direct screen, clear both attachments and use centered sampling.
  A progressive image uses the top-field location. Untagged inputs use the
  centered grid. A Left sample lies half a luma pixel left of the center.

## Layers

During floating-point composition, each `MetalVideoComponentCommand` draws
one quad over its `destinationRect` with its own fragment function.

- **Solid color and gradients:** colors are converted to Y′CbCr on the CPU.
  Linear, radial and conic gradients are evaluated per fragment.
- **Camera input:** the luma and chroma planes are sampled with a hardware
  linear sampler. Video-range input is expanded per draw. The crop is a
  normalized source rectangle (`sourceOrigin`, `sourceScale`) that the fragment
  function applies to the quad's coordinates. Camera input has no rotation or
  flip. An 8-bit alpha mask or a background-removal mask is sampled in the same
  fragment.
- **Screen Capture Video (Auto and Custom)** normally uses the same NV12 sampler and chroma
  path as an unmasked camera. At unit scale the input texture determines the
  layer's pixel dimensions on either Canvas. Crop reduces that extent before
  scaling. Canvas clipping adjusts the sampled region without stretching it.
  Subtract both insets in double precision in source pixels. Two fractional
  edges can leave an integer width or height. Resolve round-trip errors
  before clipping, allowing two units in the last place for pixel coordinates
  and accounting for both saved percentages' precision in the remaining
  extent. Carry that precision through scaling, since a fractional crop can
  produce an integer destination size. Round the origin down and the
  scaled width and height toward zero before computing the opposite edge
  and clipping to the Canvas. This keeps a fractional origin just below
  a pixel boundary from adding a row or column.
  Mirroring then preserves the pixel dimensions. Sampling keeps the
  fractional source interval. Fractional boundaries and odd positions
  still use regular sampling.
  For a cropped screen, restrict linear sampling to the visible texel centers
  on each plane, accounting for the source chroma location. Apply the same
  bounds when replacing chroma for fully covered blocks. Negative scales
  reverse the sample direction while the bounds remain ordered. Include a
  center on the lower boundary and exclude one on the upper boundary.
  Allow two units in the last place at normalized coordinate 1 for the
  insets and the reconstructed endpoint on each plane. If the crop contains
  no center on an axis, use the nearest sample to its midpoint.
  Both Programs read the same Workspace frame store. A missing frame omits
  the layer without delaying other layers or changing the Program clock.
- **Direct screen drawing** uses integer reads from the 420v planes.
  Evaluate each layer against the current texture size after resolving its
  Canvas placement. Both scales must equal one, the output must match the
  Canvas size and all position and crop coordinates must be even pixels.
  A fractional or odd boundary falls back to ordinary sampling. Recheck
  after each resize since a percentage crop can change alignment.
  Clip the destination against the Canvas. Clipping the left or top advances the source origin equally.
  On a matching grid each luma sample uses the chroma pair of its original
  2×2 block. On a different grid the fragment samples CbCr at the output
  location, keeping the original luma. A Left-to-Center conversion samples
  a quarter of a chroma texel to the right. Clamp that sample to the visible
  crop so hidden colors cannot bleed across its boundary. The quad overwrites
  all four Canvas channels in layer order. No camera chroma correction pass
  runs for this command.
- **Retained textures** (such as Text Overlay and Web Widget): the color
  texture and an optional separate alpha texture are sampled with hardware
  filtering and converted to Y′CbCr per fragment.
- **Test pattern:** a fragment function.

## Pack pass

One compute dispatch runs per 2×2 block. It writes four luma samples and the
average of the four chroma samples into the NV12 output. The output range
follows the output buffer: `420v` is written in video range (luma 16...235,
chroma 16...240) and `420f` in full range. The buffer is tagged BT.709.
For `420v`, preserve all original code values on untouched Direct luma
pixels and fully Direct chroma blocks on a matching grid, including
headroom and footroom. Align sampled video to the output grid before
blending so one-pixel overlays contribute on either column of the block.
Where a layer above contributes color, pack its blended luma and average
the four resulting chroma contributions using the ordinary range limits.

Program buffers are `420v`. `H264VideoEncoder` passes them to VideoToolbox
unchanged and rejects full-range input; see
[Rendering Pipeline Data Formats](rendering-pipeline.md).

For a complete 2×2 block covered by an unmasked camera and untouched by later
layers, a subsequent dispatch replaces the packed chroma with one bilinear
sample at the output chroma location mapped through the camera's crop. It
uses the same range conversion as the pack pass. Partial blocks, masked
cameras and blocks intersecting any later layer use the per-pixel blended
chroma average. The direct sampler uses a centered chroma grid when the
input is tagged Center or has no chroma-location attachment, following
the normalized texture convention.
An explicit non-centered location on either field keeps the blended pack
result. Luma always comes from the original canvas.

## Preview and completion

- **Preview:** the Program preview and the Workspace preview pane expand the
  `420v` frame with `previewNV12RegionKernel`, built by `PreviewRegionPipeline`.
  Each Canvas supplies its own chroma location. Subtract its offset in source
  luma pixels before normalizing the chroma coordinates, including when the
  preview is scaled. Luma uses the original coordinates. Untagged and centered
  frames use zero offset even when the preceding region had a different grid.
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
