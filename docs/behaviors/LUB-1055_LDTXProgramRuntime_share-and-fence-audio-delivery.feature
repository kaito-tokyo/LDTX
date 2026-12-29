# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1055 @LDTXProgramRuntime
Feature: share and fence audio delivery

  @LUB-1055.1 @Integration
  Scenario: Share physical capture across logical consumers
    Given multiple logical routes using one physical audio device
    When consumers subscribe, unsubscribe, or change monitor routing and gains
    Then capture remains shared and monitor changes do not restart the input generation

  @LUB-1055.2 @Integration
  Scenario: Fence callbacks on unsubscribe and stop
    Given an audio callback copied for delivery or already in flight
    When unsubscribe or shutdown completes
    Then no later callback reaches the retired subscriber and repeated cancellation joins the same fence

  @LUB-1055.3 @Integration
  Scenario: Recover from failed capture without stale delivery
    Given capture fails during start or runtime
    When all affected subscribers complete and a later subscription retries
    Then failure is reported once per subscriber and callbacks from the retired capture cannot contaminate its replacement

  @LUB-1055.4 @Integration
  Scenario: Produce bounded clocked audio
    Given a monitor mixer with missing or late input
    When its output clock advances
    Then missing frames become silence and catch-up work remains bounded

  @LUB-1055.5 @Unit
  Scenario: Report audio device failures to captures and outputs
    Given a recording audio capture or an output audio mix that uses an audio device
    When the audio engine reports a Core Audio error for that device or for the engine itself
    Then the capture or output receives that failure once, so it stops instead of continuing with silence

  @LUB-1055.6 @Unit
  Scenario: Distinguish unmeasured sources from silent ones
    Given a mix with an unassigned input and a source producing silence
    When a meter reads each source
    Then the unassigned input and unbound meters have no reading and the silent source has level zero

  @LUB-1055.7 @Unit
  Scenario: Combine Web Widget slot peaks
    Given a quieter slot that overloaded after the loudest slot
    When the channel meter combines their readings
    Then the loudest level and the most recent overload are both retained

  @LUB-1055.8 @Integration
  Scenario: Recover after a delayed meter read
    Given a peak older than two seconds and a fresh silent block
    When the meter resumes reading audio
    Then it returns the silent block and the original overload time
    And the reading becomes unavailable when all audio is stale
