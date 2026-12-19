# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1026 @LDTXProgramRuntime
Feature: LDTXProgramRuntime coordinate live media and output

  @LUB-1026.1 @Integration
  Scenario: Invalidate failed capture frames
    Given a camera with a previously accepted frame
    When capture reports a runtime failure
    Then the failed camera's frame becomes unavailable until a new frame is accepted

  @LUB-1026.2 @Unit
  Scenario: Maintain cadence without source timestamps
    Given a 30 fps video timeline with frame 10 timestamped at zero
    When the next accepted frame is frame 14 without a source timestamp
    Then its timestamp is 4 divided by 30 seconds
    And switching pipelines does not reuse the previous pipeline's frame numbering

  @LUB-1026.3 @Integration
  Scenario: Stop only after media delivery finishes
    Given an output session with accepted media and an in-flight delivery callback
    When stop is requested
    Then new media is rejected and stop completes after accepted delivery and finalization

  @LUB-1026.4 @Integration
  Scenario: Produce overlays independently
    Given a runtime with Clock or Dynamic Text overlays
    When overlay content changes while no Program frame is requested
    Then overlay generation publishes a new texture without invoking composition

  @LUB-1026.5 @Integration
  Scenario: Encode a Canvas only when something reads it
    Given an output session whose Canvas encoding has no reader, such as Twitch Enhanced Broadcasting without recording or YouTube
    When the session starts with its additional encodings
    Then no Canvas encoder is created, and the additional encodings' hubs still receive the audio mix
    And a session with neither a Canvas encoding nor additional encodings refuses to start

  @LUB-1026.6 @Unit
  Scenario: Share the publishing state of the RTMPS outputs
    Given a YouTube or Twitch RTMPS output with callers waiting for it to publish
    When it publishes, fails, or finishes before publishing
    Then the waiters resume once with success, the first failure, or the output's stopped error
    And a later failure or a second finish changes nothing
