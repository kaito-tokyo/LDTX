# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1010 @LDTXBackgroundSegmentation
Feature: LDTXBackgroundSegmentation gate inference results

  @LUB-1010.1 @Integration
  Scenario: Distinguish preparation from a usable mask
    Given a background-removal preprocessor whose model is preparing
    When a frame is submitted
    Then the result reports preparing instead of a completed alpha mask

  @LUB-1010.2 @Integration
  Scenario: Reuse the mask until a significant image change
    Given a completed mask and a stable input frame
    When the input is evaluated again
    Then the existing mask is reused without another inference
    But a sufficiently large spatially supported image change requests a new inference


  @LUB-1010.3 @Unit
  Scenario Outline: Refine the foreground probability into a foreground share
    Given a foreground probability mask where <foreground>
    When the mask is refined
    Then each texel holds the share of foreground texels in the 5x5 window around it, counting only texels inside the mask

    Examples:
      | foreground                                              |
      | one texel away from the edges is at least 0.5           |
      | one corner texel is at least 0.5                        |
      | texels are exactly 0.5, just below 0.5, or not a number |

  @LUB-1010.4 @Unit
  Scenario: Log why background removal fails
    Given background removal whose model load, frame textures, motion gate or prediction fails
    When frames keep arriving
    Then the failure is logged with its cause once until a success ends it, and the camera layer is omitted
