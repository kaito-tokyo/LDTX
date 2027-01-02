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

  @LUB-1029.10 @Unit
  Scenario: Keep an accepted reorder when a later move crosses a retained screen
    Given output retains a screen removed from the editor or replaced by another component
    And the operator has reordered two layers on the same side of the screen
    When the operator moves a third layer across that screen
    Then both Canvases keep their last accepted order
    And a subsequent reload keeps that order until the layers return or output ends

  @LUB-1029.11 @Unit
  Scenario: Reorder an intact group after a structural reload
    Given a retained screen separates two groups of layers
    When a reload removes a layer from one group or adds a new layer
    Then the operator can still reorder an intact group
    And output keeps the original layer membership on each side of the screen

  @LUB-1029.12 @Unit
  Scenario: Remove one occurrence of a layer shared across a retained screen
    Given the same layer occurs on both sides of a retained screen
    When a reload removes one occurrence and reorders the other side
    Then the intact group adopts its new order
    And the changed group keeps its previous order and occurrences

  @LUB-1029.13 @Unit
  Scenario: Duplicate a shared layer after removing its separator
    Given a screen separates two groups that share a layer
    When a reload removes the screen row and duplicates the layer in one group
    Then the intact group can still reorder
    And the group with the extra copy retains its original order and membership

  @LUB-1029.14 @Unit
  Scenario: Duplicate a layer belonging to just one group
    Given two retained screen rows are missing from the editor
    When a layer is duplicated at the start, middle or end of its own group
    Then that group keeps its previous order and membership
    And both other groups accept their own reordering

  @LUB-1029.15 @Unit
  Scenario: Locate a repeated layer across two removed screens
    Given the first and last groups share a layer absent from the middle group
    When a reload changes the number of copies on one side of the middle group
    Then only that group keeps its previous order
    And both intact groups accept their new order

  @LUB-1029.16 @Unit
  Scenario: Move a replacement and remove an unrelated layer during output
    Given a retained screen separates two groups of distinct layers on both Canvases
    When a reload moves a replacement with that screen ID and removes a layer from one group
    Then the operator can still reorder the intact group on each Canvas
    And the retained screen and the incomplete group keep their previous positions
