# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1083 @LDTXProgramRuntime
Feature: LDTXProgramRuntime decode images for Image components

  @LUB-1083.1 @Integration
  Scenario Outline: Convert an image for the canvas once
    Given an sRGB image of one color with alpha <alpha>
    When the image is decoded
    Then it becomes full-range BT.709 NV12 with luma <luma>, Cb <cb>, and Cr <cr>
    And its alpha plane is <plane>

    Examples:
      | alpha | luma | cb | cr  | plane  |
      | 255   | 54   | 99 | 255 | absent |
      | 128   | 54   | 99 | 255 | 128    |

  @LUB-1083.2 @Integration
  Scenario Outline: Reduce large images while decoding
    Given an image of <width> x <height> pixels
    When the image is decoded
    Then it is kept at <decoded>, at most 3840 pixels on its longer side and even on both

    Examples:
      | width | height | decoded     |
      | 1920  | 1080   | 1920 x 1080 |
      | 7680  | 4320   | 3840 x 2160 |
      | 3000  | 6000   | 1920 x 3840 |
      | 5     | 3      | 4 x 2       |
      | 1     | 1      | 2 x 2       |

  @LUB-1083.3 @Integration
  Scenario: Leave an image that cannot be decoded undrawn
    Given an image file that is not a readable image
    When the image is decoded
    Then no decoded image is offered for drawing

  @LUB-1083.4 @Integration
  Scenario: Keep an image while any canvas draws it
    Given the Landscape and Portrait canvases both draw one image
    When the Landscape canvas stops drawing it and then the Portrait canvas stops
    Then the decoded image remains until the last canvas stops and is then released
