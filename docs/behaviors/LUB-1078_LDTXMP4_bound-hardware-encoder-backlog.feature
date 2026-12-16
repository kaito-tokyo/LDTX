# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1078 @LDTXMP4
Feature: Bound the hardware encoder backlog

  @LUB-1078.1 @Unit
  Scenario: Stop the output when an encoder falls a second behind
    Given an H.264 encoder whose frames in flight reach its limit of one second of frames, and at least 8
    When another frame arrives
    Then the frame is not queued, the encoder reports a backlog failure once, and later frames are refused without further reports

  @LUB-1078.2 @Unit
  Scenario: Report encoder statistics
    Given an encoder that has encoded frames
    When its statistics are taken
    Then they give the frames encoded, the frames in flight and their peak, and the average and maximum latency for the period, and the next period starts from the frames still in flight
