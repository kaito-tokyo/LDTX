# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1082 @LDTXWorkspaceAppletService
Feature: Confirm what an Enhanced Broadcasting start sends and records

  @LUB-1082.1 @Unit
  Scenario: List every Twitch track and recorded Canvas
    Given Twitch issued an Enhanced Broadcasting configuration
    When output starts
    Then the start plan lists each Twitch track, then each recorded Canvas with its size, frame rate and bit rate, and whether it reuses a Twitch track's encode

  @LUB-1082.2 @Unit
  Scenario: Total the upload and the encoder load
    Given a start plan
    Then its upload is the Twitch tracks' bit rates plus the audio
    And its encoder load counts only the streams that encode on their own

  @LUB-1082.3 @Unit
  Scenario: Carry Twitch's warning
    Given Twitch returned a warning with its configuration
    When output starts
    Then the start plan shows Twitch's message, or a generic one when the message is empty
    And the text of the message's link, such as "Click here", opens the page it links to
