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
    Then its upload includes the video and audio of every network destination
    And its encoder load counts only the streams that encode on their own

  @LUB-1082.3 @Unit
  Scenario: Carry Twitch's warning
    Given Twitch returned a warning with its configuration
    When output starts
    Then the start plan shows Twitch's message, or a generic one when the message is empty
    And the text of the message's link, such as "Click here", opens the page it links to

  @LUB-1082.4 @Unit
  Scenario: Share the highest compatible Landscape track with YouTube
    Given Twitch provided a full-size Landscape track compatible with YouTube
    When the user starts both services with YouTube Landscape
    Then the start sheet shows the selected rate for both destinations
    And the track counts twice toward upload and once toward encoder load
    And the saved Canvas settings stay unchanged

  @LUB-1082.6 @Unit
  Scenario: Share both top tracks in Dual Format
    Given Twitch offers full-size Landscape and Portrait tracks at the Canvas frame rates
    When YouTube sends both Canvases and recording reuses both tracks
    Then the YouTube rows show the two Twitch rates and add no video encoders
    And an incompatible Portrait track prevents startup before either service connects

  @LUB-1082.5 @Unit
  Scenario: Refuse a start without a compatible Landscape track
    Given Twitch provided no compatible full-size Landscape track
    When the user starts both services with YouTube Landscape
    Then LDTX reports the incompatibility before either publisher connects
