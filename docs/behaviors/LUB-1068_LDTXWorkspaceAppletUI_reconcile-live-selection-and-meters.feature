# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1068 @LDTXWorkspaceAppletUI
Feature: reconcile live selection and meters

  @LUB-1068.1 @Unit
  Scenario: Keep device drafts separate from restored assignments
    Given a restored device assignment and unresolved dynamic candidates
    When discovery succeeds, fails, or removes a candidate
    Then display status reflects availability and discovery never selects or reassigns a device automatically

  @LUB-1068.2 @Unit
  Scenario: Restrict edits and Program switching by current state
    Given an output state that is idle, running, or transitioning
    When selection is validated
    Then only operations supported by that state are admitted and clearing a selection remains explicit

  @LUB-1068.3 @Unit
  Scenario: Display a bounded audio peak envelope
    Given audio peaks including sudden attacks, silence, and nonfinite values
    When the meter envelope advances
    Then attack is immediate, release decays with elapsed time, and invalid values cannot escape the display range

  @LUB-1068.4 @Unit
  Scenario: Read a peak without consuming a second audio sample
    Given a meter with a named channel and its last measured peak
    When assistive technology reads the meter
    Then it can distinguish an unavailable sample, no signal, a very low signal, and the level in dBFS
    And an unassigned input has no numeric value while measured silence reports no signal
    And the reading does not consume another sample or intercept slider events

  @LUB-1068.5 @Unit
  Scenario: Preserve a short overload for a subsequent peak reading
    Given a peak above full scale followed by a normal reading
    When the peak is read on demand
    Then the reading includes a clipping risk for two seconds after the overload
    And returning to a hidden meter does not restart the warning or replay an expired peak

  @LUB-1068.6 @UIComponent
  Scenario: Identify each master peak in the mixer
    Given a Workspace with Landscape and Portrait masters
    When the user navigates to a master meter
    Then both the meter name and its read action identify the same canvas
    And activating the meter focuses the selected reading without changing either volume

  @LUB-1068.7 @UIComponent
  Scenario: Read an unassigned input from the mixer list
    Given an Audio Input Device without a physical assignment
    When the user navigates to its input peak
    Then the meter is a separate level indicator with the input name
    And reading the meter reports that the level is unavailable without a numeric value
