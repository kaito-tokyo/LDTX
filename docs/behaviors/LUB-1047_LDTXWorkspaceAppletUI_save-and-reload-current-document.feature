# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1047 @LDTXWorkspaceAppletUI
Feature: save and reload current document

  @LUB-1047.1 @UIComponent
  Scenario Outline: Keep pending edits independent of persisted content
    Given saved content A and pending edits B
    When <operation> is performed
    Then pending edits remain B and the runtime baseline remains A

    Examples:
      | operation               |
      | capture a snapshot      |
      | write a staging copy    |

  @LUB-1047.2 @UIComponent
  Scenario Outline: Preserve content after an unsuccessful save
    Given saved content A and pending edits B
    When saving fails because <failure>
    Then the saved package and runtime baseline remain A and pending edits remain B

    Examples:
      | failure                 |
      | the ROI is invalid      |
      | the destination cannot be written |

  @LUB-1047.3 @UIComponent
  Scenario: Reload canonical content without adding Undo
    Given an open Workspace with pending edits and a readable saved package
    When the saved package is explicitly reloaded
    Then saved content replaces pending edits without creating an Undo action

  @LUB-1047.4 @UIComponent
  Scenario: Create an editable unsaved document
    Given a request for a new Workspace
    When the document is created before choosing a destination
    Then it has a unique external identity and editing is available
    And output remains unavailable until a successful save

  @LUB-1047.5 @UIComponent
  Scenario: Resolve unsaved Workspace changes when closing
    Given an open Workspace with unsaved changes
    When the user cancels or discards the close confirmation
    Then cancellation retains the open Workspace and its edits
    And discarding closes it after shutdown without saving the pending changes

  @LUB-1047.6 @UIComponent
  Scenario: Retain edits made after a save snapshot
    Given a background save has captured a Workspace snapshot
    When the Workspace is edited before that snapshot is written
    Then the saved package contains the snapshot and later edits remain pending

  @LUB-1047.7 @UIComponent
  Scenario: Restrict Revert during output
    Given a Workspace document that is open and editable
    When output becomes active
    Then Revert and browsing document versions are unavailable until output ends

  @LUB-1047.8 @UIComponent
  Scenario: Adopt a changed Workspace document location
    Given an open Workspace with location-specific local state
    When its document acquires a different URL
    Then the coordinator copies its local state to the new location
    And subsequent persistence operations use the new document URL

  @LUB-1047.9 @Integration
  Scenario: Make a continuous edit one Undo step
    Given a slider drag, or typing in a field from focus to focus loss
    When the operation changes the Workspace many times
    Then Undo reverts the whole operation in one step, and an operation that changes nothing adds no step

  @LUB-1047.10 @UIComponent
  Scenario: Reject a Workspace with no Programs when opening it in the app
    Given a saved Workspace package with no Programs
    When the app opens the Workspace
    Then document loading fails with a validation error identifying the missing Program
    And the package remains readable through the shared bundle reader

  @LUB-1047.11 @Integration
  Scenario Outline: Defer an external screen removal during output
    Given an active output uses a screen capture
    And the user has changed the screen's visibility and crop since starting output
    When a reloaded Workspace <change>
    Then the document reflects the removal and capture continues
    And each Program and Canvas retains the screen's last visibility, crop and placement
    And edits to the remaining layers still reach the output
    When output ends with the screen <saved> in the saved Workspace
    Then the existing capture <result>

    Examples:
      | change                                      | saved    | result                  |
      | removes that screen                         | absent   | stops                   |
      | removes that screen                         | restored | continues uninterrupted |
      | reuses the screen's ID for a solid color    | absent   | stops                   |
      | reuses the screen's ID for a solid color    | restored | continues uninterrupted |

  @LUB-1047.12 @UIComponent
  Scenario: Retire a removed screen even if Stop or Pause fails
    Given a reloaded Workspace has removed a screen during output
    When Stop or Pause ends output with a finalization error that stalls runtime reconstruction
    Then the removed screen stops unless it returned before output ended
    And other screen captures continue uninterrupted
    And the finalization error remains visible

  @LUB-1047.13 @UIComponent
  Scenario: Move a layer in front of a retained screen
    Given a reload replaces a hidden screen with a different component using the same ID during output
    When the operator brings a layer forward over another layer in front of the screen
    Then the editor and output both show the new order and the screen stays hidden
    When the operator brings the replacement to the front
    Then the editor shows the move and the running output keeps the screen in place
