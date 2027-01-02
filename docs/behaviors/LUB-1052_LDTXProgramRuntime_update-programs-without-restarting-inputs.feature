# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1052 @LDTXProgramRuntime
Feature: update programs without restarting inputs

  @LUB-1052.1 @Integration
  Scenario: Share current Program and preference values
    Given Program runtimes sharing a preference state
    When the current definition or live preferences change
    Then consumers observe the new values while equal updates do not publish a new revision

  @LUB-1052.2 @Integration
  Scenario: Apply placement independently of input pipelines
    Given a running Program with a prepared input pipeline and retained overlays
    When only layer placement or visibility changes
    Then composition updates without replacing the input pipeline or capture timing state

  @LUB-1052.3 @Integration
  Scenario: Keep output running across Program switches
    Given an active recording and another valid Program
    When the selected Program changes
    Then new frames use the selected Program while the same recording package remains active

  @LUB-1052.4 @Integration
  Scenario: Use explicit valid Program selection
    Given a Workspace with selected and unselected Programs
    When a Program is selected or removed
    Then the selected runtime follows a valid remaining Program without inventing a missing definition

  @LUB-1052.5 @Unit
  Scenario: Report a Canvas projection that fails
    Given a selected Program whose projection onto a Canvas fails
    When the runtimes are updated repeatedly
    Then the Canvas keeps its previous Program and the failure is reported once as a Workspace operation error

  @LUB-1052.6 @Unit
  Scenario: Keep a Vision that Dynamic Text refers to
    Given a Dynamic Text that refers to a Vision
    When the Vision is removed
    Then the removal fails as resource in use and the Workspace is unchanged

  @LUB-1052.7 @Integration
  Scenario: Validate another Program without changing the current overlays
    Given a Clock is present on both Canvases of the current Program
    When the Workspace checks a Program without the Clock before switching
    Then the Clock stays in place on both Canvases
    When the current Program is removed and the other Program becomes active
    Then both Canvases release the Clock

  @LUB-1052.8 @Integration
  Scenario: Move a shared overlay on the first frame after a switch
    Given two Programs place the same Clock on opposite sides of a Canvas
    When the first frame of the second Program renders before the overlay producer updates
    Then the completed Clock texture appears only on the second Program's side
    And the previous Program's placement remains unchanged

  @LUB-1052.9 @Integration
  Scenario: Keep both Canvases on the active Program after a failed switch
    Given both Canvases are showing the same Program at 60 fps
    When a switch to another Program at 30 fps fails on Portrait
    Then both Canvases keep the previous Program at 60 fps
    When the operator corrects the Portrait profile and retries
    Then both Canvases show the new Program at 30 fps
