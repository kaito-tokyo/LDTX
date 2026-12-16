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
    When the user chooses Off, YouTube or Twitch
    Then only the chosen service is on, and each service's own settings are unchanged

  @LUB-1079.3 @Unit
  Scenario: Read the recording choice from the saved values
    Given output settings with recording on or off and each Canvas on or off
    When the inspector reads the recording choice
    Then recording off is Off whatever the Canvases are, and recording on is the Canvases it records, or No Canvas when it records none

  @LUB-1079.4 @Unit
  Scenario: A recording choice sets the recording switch and its Canvases
    Given output settings with recording on Landscape
    When the user chooses Off and then Portrait
    Then Off turns recording off and keeps the Canvases, and Portrait turns recording on with only Portrait
