# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1029 @LDTXWorkspaceAppletService
Feature: LDTXWorkspaceAppletService adopt persisted workspace state

  @LUB-1029.1 @Integration
  Scenario: Adopt only successfully persisted definitions
    Given runtime definition A and editable definition B
    When a save of B fails
    Then the runtime continues using A and editable content remains B
    And a subsequent successful save adopts B

  @LUB-1029.2 @Unit
  Scenario: Schedule Vision without catch-up queues
    Given Vision occurrences whose execution lane is busy or overdue
    When their scheduled time arrives
    Then those occurrences are skipped instead of accumulating catch-up work
    And initial phases are distributed within fixed-budget frames without overlapping reservations
    And long or fractional periods retain their timing across frame boundaries

  @LUB-1029.3 @Integration
  Scenario: Preserve output failures through cleanup
    Given an output session with a startup or finalization failure
    When cleanup completes
    Then the actionable failure remains available for presentation

  @LUB-1029.4 @Unit
  Scenario: Encode resource names as single path components
    Given resource names containing dots, slashes, percent signs, or null characters
    When each name is encoded for a resource path
    Then those characters are escaped within a single path component
    And distinct names do not collide through escaping

  @LUB-1029.5 @Unit
  Scenario: Preserve canvas visibility in the runtime graph
    Given a saved Program whose camera layer is hidden on one canvas
    When its runtime graph is built
    Then that canvas marks the camera layer hidden for rendering
    And visibility on the other canvas is unchanged

  @LUB-1029.6 @Integration
  Scenario: Capture output settings at session start
    Given saved output settings A
    When output starts and editable output settings become B
    Then the active session continues using A
    And the next session uses B only after B has been successfully saved

  @LUB-1029.7 @Unit
  Scenario: Defer layer removals across successive reloads
    Given the operator has reordered layers and cropped a repeated layer during output
    When successive reloads remove layers from that Program
    Then the last valid order and occurrence counts remain in effect
    And each missing layer keeps its most recent transform and visibility
    And layers still in the editor accept live changes and resets

  @LUB-1029.8 @Unit
  Scenario: Keep a retained screen independent of its replacement
    Given a hidden, cropped screen is still in use during output
    When successive reloads reuse its ID for a different component and reorder the layers
    Then the active Program keeps the screen's previous order, visibility and crop
    And live edits to other layers still apply
    And restoring the screen allows its current preferences to apply again

  @LUB-1029.9 @Unit
  Scenario: Reorder layers on either side of retained screens
    Given the two Canvases use different layer orders and a layer occurs more than once
    When a reload removes one screen and reuses another screen's ID
    Then each Canvas accepts live reordering within each group between retained screens
    And each screen keeps its position and the same layers in front of and behind it
    And another reload preserves the last accepted order for missing layers

