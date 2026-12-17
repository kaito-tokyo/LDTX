# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1083 @LDTXWorkspaceAppletService
Feature: Publish live transcription

  @LUB-1083.1 @Unit
  Scenario Outline: Show recognized words at once and correct them when finalized
    Given a transcript with finalized text "<finalized>"
    When the module reports "<result>" as <kind>
    Then the published text is "<published>"

    Examples:
      | finalized      | result            | kind     | published                  |
      | 今日は          | ランク           | volatile | 今日はランク                 |
      | 今日は          | ランクマッチ。      | final    | 今日はランクマッチ。           |
      | 配信は          | LDTX で          | volatile | 配信はLDTXで                |
      | Hello          |  world           | final    | Hello world                |

  @LUB-1083.2 @Unit
  Scenario: Keep only the most recent characters
    Given a transcript with a maximum length
    When its text exceeds that length
    Then the oldest characters are dropped first
    And the published text does not start with a separator of a dropped clause

  @LUB-1083.3 @Unit
  Scenario Outline: Request finalization when speech ends
    Given sound classification windows with speech confidences <confidences>
    When the windows are read in order
    Then finalization is requested after windows <requests>

    Examples:
      | confidences             | requests |
      | 0.9, 0.8, 0.2           | 3        |
      | 0.9, 0.2, 0.1, 0.9, 0.3 | 2, 5     |
      | 0.2, 0.4, 0.1           | none     |
      | 0.5, 0.49               | 2        |

  @LUB-1083.4 @Integration
  Scenario: Publish transcription to the Vision text variable
    Given a persisted Live Transcription Vision with an assigned Audio Input Device
    When the transcription engine reports text
    Then the text variable of that Vision is updated at most once per publishing interval
    And a failure resets the variable and is reported as a Vision issue

  @LUB-1083.5 @Integration
  Scenario: Restart transcription when its definition or device changes
    Given a running Live Transcription session
    When its saved settings, device assignment, or Vision list change
    Then the previous session ends and its late results are ignored
    And a Vision without an assigned device reports a failure without subscribing to audio

  @LUB-1083.6 @Unit
  Scenario: Declare the text variable of a Live Transcription Vision
    Given a definition with a Live Transcription Vision
    When its variable inventory is created
    Then the inventory holds an empty text variable for that Vision and no other item

  @LUB-1083.7 @Integration
  Scenario: Classify captured audio to find the end of speech
    Given captured interleaved multichannel audio without speech
    When it is downmixed and classified
    Then no end of speech is reported
