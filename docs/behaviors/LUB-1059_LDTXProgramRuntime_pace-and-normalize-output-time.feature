# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1059 @LDTXProgramRuntime
Feature: pace and normalize output time

  @LUB-1059.1 @Unit
  Scenario: Preserve cadence without catch-up bursts
    Given a paced output whose render time or frame rate changes
    When the next render delay is requested
    Then render time is subtracted from the interval and missed deadlines do not create a burst

  @LUB-1059.2 @Unit
  Scenario Outline: Advance only with valid master timestamps
    Given a selected video timing master with an accepted timestamp
    When a subsequent timestamp is <timestamp>
    Then output <result>

    Examples:
      | timestamp | result            |
      | later     | advances          |
      | missing   | does not advance  |
      | repeated  | does not advance  |
      | backward  | does not advance  |

  @LUB-1059.3 @Unit
  Scenario: Use host time without a configured master
    Given a Workspace without a selected video timing master
    When a video timestamp is selected
    Then the host clock supplies a numeric presentation time while audio inputs cannot become video masters

  @LUB-1059.4 @Unit
  Scenario: Apply a common recording origin
    Given audio and video samples with different start times
    When the recording timeline normalizes them
    Then relative track offsets remain intact and finalization uses the latest accepted media end

  @LUB-1059.5 @Unit
  Scenario: Bound pre-start and pending media by one time window
    Given samples arriving before output activation or out of order
    When the pending recording window advances
    Then only the bounded shared window is retained and late samples cannot move it backward

  @LUB-1059.6 @Unit
  Scenario: Require reset after changing timing masters
    Given a selector with an established video timing master
    When a different master is supplied without resetting the selector
    Then the new master cannot advance the old timing epoch

  @LUB-1059.7 @Unit
  Scenario: Render every Canvas on one Workspace clock
    Given Landscape and Portrait runtimes attached to the same Workspace clock
    When the clock produces ticks
    Then both Canvases render each tick with the same tick index and presentation time

  @LUB-1059.8 @Unit
  Scenario Outline: Start a new clock timeline when Workspace timing changes
    Given a Workspace clock that has produced ticks
    When <change>
    Then the next tick <result>

    Examples:
      | change                                   | result                                              |
      | the frame rate changes                   | starts a new timeline at index zero on a key frame tick |
      | the key frame interval changes           | starts a new timeline at index zero on a key frame tick |
      | the epoch is reset                       | starts a new timeline at index zero on a key frame tick |
      | the same timing is configured again      | continues the timeline at the next index            |

  @LUB-1059.9 @Unit
  Scenario Outline: Never skip a key frame tick
    Given a renderer that receives <arrivals> before it can render
    When it drains its backlog
    Then it renders <renders>

    Examples:
      | arrivals                                              | renders                                      |
      | ordinary ticks                                        | only the latest tick                         |
      | a key frame tick followed by ordinary ticks           | the key frame tick, then the latest tick     |
      | a key frame tick as the latest tick                   | the key frame tick once                      |
      | a key frame tick of an ended timeline                 | only the latest tick of the new timeline     |
      | key frame ticks of an ended and of the new timeline   | the new timeline's key frame tick, then the latest tick |

  @LUB-1059.10 @Unit
  Scenario: Advance missing output times by Workspace clock ticks
    Given output frames rendered on a Workspace clock without source presentation times
    When frames are coalesced between two ticks
    Then the output time advances by the elapsed tick count rather than by frame IDs

  @LUB-1059.11 @Unit
  Scenario Outline: Align rendition key frames with the Workspace clock
    Given a clock-aligned rendition encoder with a frame rate divisor of <divisor>
    When it receives <ticks>
    Then it encodes <encoded> and forces IDR frames on <idr>

    Examples:
      | divisor | ticks                                              | encoded                       | idr                        |
      | 1       | ticks 3 to 5, then key frame tick 120 to 122       | ticks 120 to 122              | tick 120                   |
      | 2       | key frame tick 0 and ticks 1 to 4                  | ticks 0, 2 and 4              | tick 0                     |
      | 1       | ticks 0, 1, then 121 without key frame tick 120    | ticks 0, 1 and 121            | ticks 0 and 121            |
      | 1       | ticks 0, 1 and tick 1 again                        | ticks 0 and 1                 | tick 0                     |
      | 1       | ticks 0, 1, then key frame tick 0 of a new timeline | all three ticks              | both ticks 0               |

  @LUB-1059.12 @Unit
  Scenario: Reject renditions that do not fit the Canvas or the clock
    Given a Canvas of 1920x1080 at 60 fps on a clock with a 2-second key frame interval
    When a rendition is larger than the Canvas, has a frame rate that does not divide 60, or another key frame interval
    Then the output session refuses it

  @LUB-1059.13 @Unit
  Scenario: Deliver a tick requested during a Program change
    Given Landscape and Portrait share a clock
    When a tick is requested while the Canvases are changing size and key frame interval
    Then delivery waits for both Canvases to adopt their new sizes
    And both frames carry the same tick with the new key frame interval

  @LUB-1059.14 @Integration
  Scenario: Start both clock-aligned renditions during a preview key frame
    Given Landscape and Portrait previews share the Workspace clock
    When both outputs are ready while only one preview has received a key frame tick
    Then neither output encodes that preview tick
    And both first encoded samples carry the presentation time of the next key frame tick

  @LUB-1059.15 @Integration
  Scenario: Start both clock-aligned renditions without a preview
    Given neither Canvas has started its preview
    When the first clock tick occurs during the output started notification
    Then both outputs are already running
    And both first encoded samples carry the presentation time of that first tick
