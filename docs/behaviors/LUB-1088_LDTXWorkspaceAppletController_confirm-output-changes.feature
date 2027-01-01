# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1088 @LDTXWorkspaceAppletController
Feature: Confirm Workspace output changes

  @LUB-1088.1 @UIComponent
  Scenario Outline: Wait for a decision in the target Workspace
    Given output is <state>
    When the user requests <operation> from the toolbar, Output menu or Stream Deck
    Then the Workspace asks for confirmation
    And cancelling leaves output <state>

    Examples:
      | state     | operation |
      | idle      | Start     |
      | recording | Pause     |
      | paused    | Resume    |
      | recording | Stop      |
      | paused    | Stop      |

  @LUB-1088.2 @UIComponent
  Scenario: Ignore an obsolete answer
    Given a confirmation has been replaced or its operation is no longer available
    When the previous confirmation receives an answer
    Then the current state and any replacement dialog stay unchanged

  @LUB-1088.3 @Integration
  Scenario Outline: Validate the confirmed settings before starting
    Given output is <state> and the user has confirmed the output destinations
    When the saved destinations change during startup
    Then output stays <state> and the user is asked to review the destinations

    Examples:
      | state  |
      | idle   |
      | paused |

  @LUB-1088.4 @UIComponent
  Scenario Outline: List only active recording destinations
    Given YouTube is enabled and local recording is <enabled>
    And the saved recording selection is <selection>
    When the Workspace asks the user to confirm <operation>
    Then the message lists YouTube and local recording is <listed>

    Examples:
      | operation | enabled | selection | listed  |
      | Start     | on      | neither   | omitted |
      | Resume    | on      | Landscape | shown   |
      | Start     | on      | Portrait  | shown   |
      | Resume    | off     | both      | omitted |

  @LUB-1088.5 @UIComponent
  Scenario Outline: Reject a response to an outdated set of destinations
    Given output is <state> and the <operation> dialog lists only local recording
    When YouTube is enabled between pressing the button and processing the response
    Then the original dialog still describes only local recording
    And output stays <state> without saving or starting
    And the user is asked to review the changed destinations

    Examples:
      | state  | operation |
      | idle   | Start     |
      | paused | Resume    |
