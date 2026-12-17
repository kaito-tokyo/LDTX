# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1020 @LDTXProgramRendering
Feature: LDTXProgramRendering translate visible program layers

  @LUB-1020.1 @Integration
  Scenario: Respect saved layer order
    Given visible layers listed from top to bottom as A, B, and C
    When its composition is prepared
    Then drawing commands are emitted in order C, B, A so A appears on top

  @LUB-1020.2 @Integration
  Scenario: Leave an unprepared overlay transparent
    Given a Clock layer without a completed retained texture
    When its drawing commands are prepared
    Then the Clock emits no placeholder pixels
    And a completed retained texture is used when it becomes available

  @LUB-1020.3 @Integration
  Scenario Outline: Cover the canvas with an Image
    Given a <canvas> canvas and an Image layer cropped by a left inset of <inset> percent
    And its decoded image of <image> pixels
    When its drawing commands are prepared
    Then the image is drawn over <destination> from the region <source> of the image

    Examples:
      | canvas      | inset | image       | destination       | source                      |
      | 1920 x 1080 | 0     | 1000 x 1000 | 0, 0, 1920, 1080  | 0, 0.21875, 1, 0.5625       |
      | 1080 x 1920 | 0     | 1000 x 1000 | 0, 0, 1080, 1920  | 0.21875, 0, 0.5625, 1       |
      | 1920 x 1080 | 0     | 3840 x 2160 | 0, 0, 1920, 1080  | 0, 0, 1, 1                  |
      | 1080 x 1920 | 50    | 1000 x 1000 | 0, 0, 540, 1920   | 0.5, 0, 0.28125, 1          |

  @LUB-1020.4 @Integration
  Scenario: Leave an Image transparent until its image is decoded
    Given an Image layer whose image is not decoded or not assigned, over a camera frame
    When its drawing commands are prepared
    Then the Image emits no drawing command and never draws the camera frame
