# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1053 @LDTXProgramRuntime
Feature: normalize and retain captured frames

  @LUB-1053.1 @Integration
  Scenario: Admit only BT.709 8-bit NV12
    Given captured input with a pixel layout and optional range, matrix, primaries, transfer function, and color profile
    When the input is validated for rendering
    Then 8-bit NV12 whose color tags are BT.709 or absent passes through unchanged, and any other layout or color declaration makes that input unavailable

  @LUB-1053.2 @Integration
  Scenario: Recover from unsupported input
    Given one camera produces unsupported metadata or a conversion failure
    When other sources render and a later valid camera frame arrives
    Then unrelated content continues rendering and the camera can recover

  @LUB-1053.3 @Integration
  Scenario: Keep retained output immutable
    Given a consumer holding a previously normalized or rendered frame
    When more frames are produced
    Then the held pixels and source metadata remain unchanged until released

  @LUB-1053.4 @Integration
  Scenario: Use explicit preprocessing and foreground masks
    Given a camera frame and an optional background-removal implementation
    When the preprocessing pipeline runs
    Then the provider receives the original frame and the resulting mask is applied with its declared format

  @LUB-1053.5 @Integration
  Scenario: Share per-camera input work across renderers
    Given the Landscape and Portrait renderers and component renders read the same camera
    When each renders a frame from one captured camera frame
    Then the frame is validated once and segmented by a single model whose mask every renderer receives

  @LUB-1053.6 @Integration
  Scenario Outline: Remove the background by the foreground share
    Given a camera frame with a foreground share mask of <share>
    When the frame is composited
    Then the pixel shows <result> without blending

    Examples:
      | share   | result             |
      | 128/255 | the camera frame   |
      | 127/255 | the cleared canvas |
