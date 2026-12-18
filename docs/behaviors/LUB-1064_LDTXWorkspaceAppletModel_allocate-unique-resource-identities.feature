# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1064 @LDTXWorkspaceAppletModel
Feature: allocate unique resource identities

  @LUB-1064.1 @Unit
  Scenario: Generate positive unique IDs against every resource kind
    Given a Workspace with existing resource IDs and a controlled clock and random source
    When new IDs are allocated across collisions or clock rollback
    Then each ID is positive and odd and does not reuse an existing or already issued ID

  @LUB-1064.2 @Unit
  Scenario: Wait only when an identity collides
    Given a deterministic ID generator with a repeated candidate
    When a second ID is requested
    Then collision waits reread the clock before returning a fresh ID

  @LUB-1064.3 @Unit
  Scenario Outline: Report a resource without an internal ID instead of skipping it silently
    Given <resources> where one has no internal ID
    When <consumer> reads their internal IDs
    Then the resources with internal IDs are used in Workspace order
    And the resource without one is reported with its kind and left out

    Examples:
      | resources                         | consumer                 |
      | OCR Visions                       | the variable registry    |
      | Audio Input Devices               | the audio channel graph  |

  @LUB-1064.4 @UIComponent
  Scenario Outline: Reject an edit that breaks a resource's internal ID
    Given a Workspace document whose resources have unique internal IDs
    When an edit adds a Program with <internal ID>
    Then the edit is reported with the field paths of the <issue> and is not applied
    And no Undo step is registered

    Examples:
      | internal ID                         | issue                                  |
      | the ID of an Audio Input Device     | Program and Audio Input Device IDs     |
      | no internal ID                      | Program ID                             |

  @LUB-1064.5 @UIComponent
  Scenario: Apply an edit whose internal IDs stay valid while a name is still a draft
    Given a Workspace document
    When an edit adds a Program with a new internal ID and no name
    Then the edit is applied without a report

  @LUB-1064.6 @Integration
  Scenario: Fail manual classification of a Vision without an internal ID with a specific error
    Given a Scene Detector Vision without an internal ID
    When it is classified manually
    Then the missing internal ID is reported
    And classification fails with the missing-internal-ID error instead of a corrupt-file error

  @LUB-1064.7 @Unit
  Scenario: Report resources without internal IDs while listing internal IDs
    Given a list of resources in which some have no internal ID
    When their internal IDs are listed, including for allocating a new internal ID
    Then the listed internal IDs keep the resources' order without the missing ones
    And each resource without an internal ID is reported by its position

  @LUB-1064.8 @Unit
  Scenario: Allocate an ID against the whole editing Workspace
    Given an editing Workspace with entity, model, and image IDs
    When a new ID is allocated for it
    Then the ID reuses none of its entity, model, or image IDs

  @LUB-1064.9 @Integration
  Scenario: Reject a runtime Workspace with duplicate internal IDs instead of crashing
    Given a runtime that has adopted a valid Workspace
    When it is asked to adopt a Workspace whose Audio Input Devices share an internal ID
    Then the duplicate internal IDs are reported by field path
    And adoption fails with a validation error and the runtime keeps the valid Workspace

  @LUB-1064.10 @Unit
  Scenario: Derive runtime keys from internal IDs in one place
    Given Workspace resources with internal IDs
    When the Program runtime needs String keys for them
    Then each key is derived from the internal ID and reads back to the same ID
    And Core Audio device assignments are keyed the same way
