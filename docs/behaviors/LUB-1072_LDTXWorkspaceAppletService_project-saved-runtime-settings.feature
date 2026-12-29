# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1072 @LDTXWorkspaceAppletService
Feature: Project saved settings into runtime values

  @LUB-1072.1 @Unit
  Scenario: Preserve independent canvas geometry
    Given saved Landscape and Portrait definitions, transforms, visibility, and bit rates
    When runtime canvas snapshots and render graphs are built
    Then each canvas receives its own saved settings and absent scale remains distinct from explicit zero
    And Clock font size remains in Landscape pixels before layer scaling

  @LUB-1072.2 @Unit
  Scenario: Derive audio routing independently of Program membership
    Given Workspace audio inputs, live channel gains, and a local monitor volume
    When monitor and output routing values are projected
    Then monitor routes can exist without a selected Program
    And monitor and output master levels retain their own scope


  @LUB-1072.3 @Unit
  Scenario: Keep translations outside the canvas as coordinates
    Given a VFX Source layer whose saved translation lies left of and below the canvas
    When its render graph is built
    Then the layer keeps that translation instead of moving it onto the canvas

  @LUB-1072.4 @Unit
  Scenario: Draw saved video layers from back to front
    Given a canvas whose saved video layer IDs list a back layer before a front layer
    When its render graph is built
    Then the front layer is composited on top of the back layer

  @LUB-1072.5 @Unit
  Scenario: Place Web Widget layers at their viewport size
    Given Landscape and Portrait canvases whose saved video layers include a translated and scaled Web Widget
    When their render graphs are built
    Then the Web Widget layer keeps its place in the composite as a Web Widget
    And its extent is its viewport in Canvas pixels multiplied by the layer scale

  @LUB-1072.6 @Unit
  Scenario: Place Image layers like VFX Source layers
    Given a Portrait canvas whose saved video layers include a cropped, translated, and scaled Image with a saved image and an Image without one
    When its render graph is built
    Then the Image layer takes its crop, translation in Canvas pixels, and scale as a VFX Source does
    And it refers to the saved copy of its image, while the Image without one refers to no image

  @LUB-1072.7 @Integration
  Scenario: Show why a Web Widget could not start
    Given a saved Web Widget whose runtime cannot be created
    When the Workspace synchronizes its Web Widgets
    Then the Inspector shows that the page could not start and why, and Reload tries to start it again

  @LUB-1072.8 @Unit
  Scenario Outline: Use the default bit rate for a canvas without one
    Given Landscape and Portrait canvases whose saved bit rate is <saved>
    When runtime canvas snapshots are built
    Then each canvas uses 17 Mbps

    Examples:
      | saved  |
      | absent |
      | 0      |

  @LUB-1072.9 @Unit
  Scenario: Explain an unavailable layer in the saved definition
    Given a canvas references a video layer missing from the definition
    When the Program is projected
    Then the error suggests saving the Workspace and checking the Program's layers
    And the message omits the layer's internal ID
