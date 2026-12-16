# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1081 @LDTXProgramRuntime
Feature: Reserve the recording package when the recording starts

  @LUB-1081.1 @Integration
  Scenario: Reserve the package before the first video
    Given a recording whose first video sample has not arrived
    When the recording is created
    Then its package directory already exists, so no other writer can take its name

  @LUB-1081.2 @Integration
  Scenario: Shift a colliding record ID
    Given a recording package with the record ID of the current millisecond already exists
    When a recording is created
    Then its record ID moves forward one millisecond at a time until the name is free
