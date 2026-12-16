# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1077 @LDTXProgramRuntime
Feature: Interleave Twitch multitrack media

  @LUB-1077.1 @Unit
  Scenario: Release media in decode order once every stream has media waiting
    Given audio and two video tracks deliver media out of decode order
    When media is released
    Then it is released in decode order only while every stream has media waiting
    And media at the same time goes audio first, then tracks in ID order

  @LUB-1077.2 @Unit
  Scenario: Release media a stalled stream would hold back
    Given one stream has no media waiting
    When the waiting media spans more than the maximum span
    Then the earliest media is released without waiting for the stalled stream
