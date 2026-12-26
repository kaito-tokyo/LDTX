# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1021 @LDTXVideoRendering
Feature: LDTXVideoRendering render compositions and previews

  @LUB-1021.1 @Integration
  Scenario: Composite visible content
    Given a supported composition with known colors and placement
    When a frame is rendered on Metal
    Then the rendered pixels reflect layer placement and opacity

  @LUB-1021.2 @Integration
  Scenario: Keep preview canvases distinct
    Given different Landscape and Portrait compositions
    When a paired preview is rendered
    Then each preview shows the corresponding canvas

  @LUB-1021.3 @Integration
  Scenario: Retain frames held by consumers
    Given a rendered frame retained by a consumer
    When additional frames are rendered
    Then the retained frame's pixels are not overwritten


  @LUB-1021.4 @Integration
  Scenario: Render the same composition through the floating-point canvas
    Given a composition of solid colors, gradients, cameras, masks, and retained textures
    When it is rendered into a full-range and a video-range output buffer
    Then the video-range buffer receives the full-range values mapped to 16...235 luma and 16...240 chroma

  @LUB-1021.5 @Integration
  Scenario: Load each framework's compiled shaders or report why not
    Given a framework whose shaders Xcode compiled into its default Metal library
    When a renderer loads them
    Then it uses that library, and a bundle without one fails at once with its name and cause

  @LUB-1021.6 @Integration
  Scenario: Draw a frame again after a GPU reset discarded it
    Given a render whose command buffer fails with Metal's internal error
    When the same frame is submitted again and succeeds within three attempts
    Then the render returns that frame with the pixels of an uninterrupted render
    But a third failure in a row, or any other command buffer error, fails the render
