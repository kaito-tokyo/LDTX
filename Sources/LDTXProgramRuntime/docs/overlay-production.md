<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# Overlay production

Overlay production is independent of Program frame rendering.

- Dynamic Text rasterization rejects more than 8,388,608 pixels before allocating
  its CPU buffers or textures. At 10 bytes per pixel across staging buffers and
  textures, this bounds those allocations to 80 MiB per render while permitting 4K UHD.

- Workspace owns Clock and Dynamic Text texture producers separately from
  ProgramRuntime, preview consumers, output consumers, and on-demand frame rendering.
  Producers can prepare and update textures without requesting a Program frame.
- Projecting a Program for validation or peak meters leaves both producers
  untouched. Each Canvas updates its producer after publishing the Program.
  While that update is pending, a shared overlay uses the completed texture
  with the current tick's placement and clipping. This leaves the placement
  retained by earlier ticks unchanged.
- Workspace owns one Web Widget runtime per Web Widget component, shared by every
  canvas, so page state never diverges between canvases. Each canvas's producer
  only places that runtime's texture; it never creates or stops the runtime. The
  runtime reuses an output texture only once no store or snapshot references it.
- Dynamic Text observes the Workspace's ephemeral variable state. Changes schedule
  texture generation independently; they do not poll at frame rate or reconfigure
  ProgramRuntime. Clock updates use their own timer.
- ProgramRuntime only reads snapshots of completed textures and composites them.
  Its frame loop must not initialize, synchronize, or start texture generators.
  Generation and publication never wait for the compositor, and composition never
  waits for a new overlay. The last completed texture remains usable during refresh.
- Published textures are immutable. Generation identity rejects late publication
  after removal or shutdown. Each canvas owns its producer and placement projection;
  failed refreshes retain the last successful texture. Definition changes still
  reach producers only after successful persistence.
