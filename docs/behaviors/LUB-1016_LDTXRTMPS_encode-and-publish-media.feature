# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1016 @LDTXRTMPS
Feature: LDTXRTMPS encode and publish media

  @LUB-1016.1 @Unit
  Scenario: Encode protocol packets
    Given supported audio or video metadata and payload
    When RTMP and FLV packets are encoded
    Then packet lengths, timestamps, and payload boundaries match the supplied media

  @LUB-1016.2 @Integration
  Scenario: Report transport failure
    Given an active publisher using a controllable transport
    When the transport fails
    Then the publisher reports failure rather than successful delivery

  @LUB-1016.3 @Unit
  Scenario: Validate stream configuration
    Given a missing or invalid stream key configuration
    When publishing configuration is prepared
    Then configuration fails before connecting


  @LUB-1016.4 @Unit
  Scenario Outline: Package additional H.264 tracks as Enhanced RTMP multitrack
    Given a <packet> of video track <track>
    When it is encoded as an FLV video packet
    Then it starts with <header>

    Examples:
      | packet                | track | header                                               |
      | sequence start        | 2     | 0x96 0x00 "avc1" 2, then the decoder configuration    |
      | key frame without CTO | 2     | 0x96 0x03 "avc1" 2, then the sample                   |
      | inter frame with CTO  | 2     | 0xA6 0x01 "avc1" 2, then the 24-bit CTO and the sample |
      | key frame             | 0     | the classic 0x17 0x01 AVC header                      |

  @LUB-1016.5 @Integration
  Scenario: Start additional tracks after track 0
    Given a publisher with additional video tracks
    When track 1 delivers frames before and after track 0's first key frame
    Then every sequence start is sent before media
    And track 1 is sent from its first key frame at or after track 0's

  @LUB-1016.6 @Integration
  Scenario: Unpublish before closing
    Given a publishing publisher configured to unpublish on finish
    When it finishes
    Then it sends FCUnpublish and deleteStream before closing the connection

  @LUB-1016.7 @Integration
  Scenario: Stop instead of reconnecting right after publish
    Given a publisher with an early disconnect window
    When the connection drops within the window after publishing started
    Then the publisher stops and reports a publish protocol failure to later media

  @LUB-1016.8 @Unit
  Scenario: Back off exponentially with jitter
    Given a number of reconnect attempts
    When backoff delays are made
    Then each delay doubles from one second up to one minute, shortened by at most a fifth

  @LUB-1016.9 @Unit
  Scenario: Follow one reconnect rule on every platform
    Given a YouTube or Twitch stream
    When its publisher is made
    Then it stops for a disconnect within ten seconds of publishing, reconnects up to 25 times with backoff after a later one, and unpublishes on finish

  @LUB-1016.10 @Unit
  Scenario Outline: Select the connection from the URL scheme
    Given a stream URL <url>
    When its publisher connects
    Then it uses <connection>

    Examples:
      | url                              | connection              |
      | rtmps://ingest.example/live2     | TLS on port 443         |
      | rtmp://ingest.example/live2      | plain TCP on port 1935  |
      | rtmp://127.0.0.1:19350/live2     | plain TCP on port 19350 |
