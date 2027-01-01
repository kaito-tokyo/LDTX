# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1051 @LDTXWorkspaceAppletService
Feature: serialize commands and shutdown

  @LUB-1051.1 @Integration
  Scenario: Drain accepted commands before closing
    Given a Workspace with an accepted suspended resource operation
    When close is requested
    Then close waits for that operation without blocking unrelated Workspaces and releases resources once

  @LUB-1051.2 @Integration
  Scenario: Require an explicit retry after a stalled operation
    Given a failed command that leaves the resource queue stalled
    When the error is acknowledged or unrelated state changes
    Then the failed command is not automatically replayed and only a new valid user request retries it

  @LUB-1051.3 @Integration
  Scenario: Retain failures through asynchronous shutdown
    Given a Workspace whose cleanup or capture fails while closing
    When shutdown completes or Quit is cancelled
    Then the originating owner presents the actionable failure without reporting a successful close

  @LUB-1051.4 @Integration
  Scenario: Keep queue ordering through cancellation
    Given queued resource commands with a running operation
    When stop or a cancellation barrier is requested
    Then accepted operations observe their prescribed completion order and stale callbacks cannot reopen closed admission

  @LUB-1051.5 @UIComponent
  Scenario: Present Workspace errors in order
    Given a Workspace with multiple reported operation errors
    When the user acknowledges each alert
    Then the errors are presented in order with their details

  @LUB-1051.6 @UIComponent
  Scenario: Report recurring runtime failures after recovery
    Given two Workspace windows with independent runtime failures
    When a failure repeats, recovers, and recurs
    Then only its owning Workspace presents the continuing failure once
    And the recurrence is reported again

  @LUB-1051.7 @UIComponent
  Scenario: Stop reporting Workspace errors after shutdown
    Given a Workspace coordinator with queued operation errors
    When the coordinator shuts down and another error is reported
    Then the queued errors are cleared and the late error is not presented

  @LUB-1051.8 @UIComponent
  Scenario: Finish a queued save before closing the Workspace
    Given a Workspace save is writing while a later save is requested
    When the user closes the Workspace before both saves finish
    Then closing waits for the queued save
    And the package contains the later save's captured content

  @LUB-1051.9 @Integration
  Scenario: Report an edit whose resource no longer exists
    Given an inspector open on a resource that another window or an undo has removed
    When the inspector applies an edit
    Then the Workspace is unchanged and an operation error says that the resource no longer exists

  @LUB-1051.10 @UIComponent
  Scenario Outline: Report a failed output start once
    Given a saved Workspace whose output start fails <stage>
    When the user starts output
    Then one operation error says that output could not be started and why

    Examples:
      | stage                        |
      | before the command is queued |
      | while the command runs       |

  @LUB-1051.11 @UIComponent
  Scenario Outline: End a cancelled output start quietly
    Given an output start waiting for the user's confirmation
    When the user <action>
    Then no error is presented, no output failure is kept, and output can be started again

    Examples:
      | action       |
      | cancels it   |
      | stops output |

  @LUB-1051.12 @UIComponent
  Scenario: Save unsaved changes before starting output
    Given a saved Workspace with unsaved changes
    When the user starts output
    Then the changes are saved without asking, and output starts from the saved Workspace

  @LUB-1051.13 @UIComponent
  Scenario Outline: End an output start while it saves
    Given an output start that is saving the Workspace
    When the user <action>
    Then output does not start and no error is presented

    Examples:
      | action               |
      | stops output         |
      | closes the Workspace |

  @LUB-1051.14 @UIComponent
  Scenario: Fail to save before starting output
    Given a saved Workspace with unsaved changes
    When the user starts output and saving fails
    Then output does not start and the issue list says that the Workspace was not saved

  @LUB-1051.15 @UIComponent
  Scenario: Report screen stop failures after draining the Workspace
    Given a Workspace with several screen captures
    When one or more streams fail to stop while the Workspace closes
    Then Close waits for every screen, rendering, camera and audio operation to finish
    And the Workspace stays open with a single alert listing the stop failures
    And an explicit retry finishes closing without repeating the same failures
