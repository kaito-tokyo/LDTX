# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1076 @LDTXTwitchEnhancedBroadcasting
Feature: Plan Twitch Enhanced Broadcasting

  @LUB-1076.1 @Unit
  Scenario Outline: Ask Twitch for tracks with OBS's field types
    Given the Canvases <canvases> and the limits <limits>
    When the GetClientConfiguration request body is built
    Then it has a numeric system build, the stream key as authentication, the Canvases in order and the limits <sent>

    Examples:
      | canvases                           | limits                  | sent                    |
      | 1920x1080 at 60 fps                | Auto                    | as null                 |
      | 1920x1080 and 1080x1920 at 60 fps  | 4 tracks and 10000 kbps | as 4 and 10000          |

  @LUB-1076.2 @Unit
  Scenario: Accept a Dual Format configuration LDTX can encode
    Given Twitch answers with three Landscape and two Portrait H.264 tracks, an RTMPS endpoint and AAC audio
    When the answer is validated against the requested Canvases
    Then the plan lists the tracks with their IDs, Canvases, sizes, frame rates, bit rates and profiles
    And it publishes to the ingest URL without the key placeholder as the authentication value with the config ID

  @LUB-1076.3 @Unit
  Scenario Outline: Refuse tracks LDTX cannot encode from its Canvas
    Given Twitch asks for a track with <difference>
    When the answer is validated against a 1920x1080 Canvas at 60 fps with a 2 second key frame interval
    Then the plan is refused with <error>

    Examples:
      | difference                | error                       |
      | another encoder type      | an unsupported track        |
      | B-frames                  | an unsupported track        |
      | variable bit rate         | an unsupported track        |
      | 2560x1440                 | an unsupported size         |
      | 45 fps                    | an unsupported size         |
      | an odd width              | an unsupported size         |
      | a 4 second key interval   | an unsupported key interval |
      | Canvas 1                  | an unknown Canvas           |

  @LUB-1076.4 @Unit
  Scenario Outline: Carry Twitch's rating of the Mac
    Given Twitch rates the request as <result> with an HTML message
    When the answer is validated
    Then the plan <outcome>

    Examples:
      | result  | outcome                                        |
      | success | succeeds                                       |
      | missing | succeeds                                       |
      | warning | succeeds with the message as plain text        |
      | error   | is refused with the message as plain text      |

  @LUB-1076.8 @Unit
  Scenario: Keep the first HTTPS link of Twitch's message
    Given Twitch's HTML message contains links
    When the answer is validated
    Then the plan keeps the first link with an HTTPS destination and text, with the text as it appears in the plain-text message

  @LUB-1076.5 @Unit
  Scenario: Report a rejected request without the stream key
    Given Twitch answers HTTP 400 with a body that repeats the stream key
    When the configuration is fetched
    Then the error carries the status and the body with the stream key redacted

  @LUB-1076.6 @Unit
  Scenario: Describe a key frame with Broadcast Performance Metrics
    Given a key frame's stage times and cumulative counters
    When the Broadcast Performance Metrics SEI is built
    Then it holds a timestamps, a session metrics and a rendition metrics SEI NAL unit, each length-prefixed, with RFC 3339 UTC times and emulation prevention

  @LUB-1076.7 @Unit
  Scenario: Report counters since the previous key frame of the same track
    Given a track has reported counters at a key frame
    When its next key frame reports larger cumulative counters
    Then the SEI carries the differences, and the first key frame of each track carries zeros
