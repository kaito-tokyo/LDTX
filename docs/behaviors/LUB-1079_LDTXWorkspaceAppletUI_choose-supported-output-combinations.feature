# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1079 @LDTXWorkspaceAppletUI
Feature: Choose supported output combinations

  @LUB-1079.1 @Unit
  Scenario: Read the streaming choice from the saved switches
    Given output settings with YouTube and Twitch each on or off
    When the inspector reads the streaming choice
    Then it is Off, YouTube, Twitch, or YouTube + Twitch when both are on

  @LUB-1079.2 @Unit
  Scenario: A streaming choice sets both switches
    Given output settings with any streaming switches and service settings
    When the user chooses Off, YouTube, Twitch or YouTube + Twitch
    Then only the chosen services are on, and each service's own settings are unchanged

  @LUB-1079.3 @Unit
  Scenario: Read the recording toggles from the saved values
    Given a Workspace with saved recording and Canvas switches
    When the Output inspector opens
    Then each toggle is on only when recording and that Canvas are enabled

  @LUB-1079.4 @Unit
  Scenario: Toggle each recording Canvas independently
    Given recording is off with both Canvases saved
    When the user enables Portrait
    Then only Portrait records
    When the user enables Landscape and disables Portrait
    Then only Landscape records
    When the user disables Landscape
    Then recording is off and the saved selection and custom fields are preserved

  @LUB-1079.5 @Integration
  Scenario: Choose streaming and ingest modes through accessibility actions
    Given the Output inspector is editable
    Then Streaming exposes a named action for each of its four choices
    When YouTube is selected alone or with Twitch
    Then YouTube Ingest exposes named actions for Landscape, Portrait and Dual RTMPS
    And selecting an action has the same effect as choosing the menu item
    When output is active
    Then both controls remain readable and expose no custom selection actions
