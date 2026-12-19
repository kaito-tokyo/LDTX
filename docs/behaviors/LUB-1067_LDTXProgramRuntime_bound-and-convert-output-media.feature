# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1067 @LDTXProgramRuntime
Feature: bound and convert output media

  @LUB-1067.1 @Integration
  Scenario: Isolate slow output subscribers
    Given multiple consumers of a shared ordered audio and video channel
    When one consumer stalls or exceeds its pending limit
    Then other consumers continue and the affected subscriber drains accepted events before closing

  @LUB-1067.2 @Integration
  Scenario: Preserve media format and high-resolution timestamps for RTMPS
    Given supported H264 or AAC samples
    When they are converted for RTMPS output
    Then codec configuration, timestamps, and payload boundaries survive while malformed or unsupported formats fail

  @LUB-1067.3 @Unit
  Scenario: Fail an output that falls behind the latency budget
    Given an output whose destination takes media more slowly than the Program produces it
    When its oldest pending media has waited two seconds, in the media hub or in its service
    Then the output fails with an error saying it fell behind, instead of piling up latency
