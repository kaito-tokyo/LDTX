# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1009 @LDTXDeviceRegistry
Feature: LDTXDeviceRegistry represent device availability

  @LUB-1009.1 @Unit
  Scenario: Preserve stable device identity
    Given an audio input with a persistent device UID
    When discovery updates its display information
    Then the logical identity remains the device UID

  @LUB-1009.2 @Integration
  Scenario: Expose discovery failure
    Given audio input discovery fails
    When the registry refreshes
    Then the audio input list is empty and the discovery error is available
    And the registry records that a refresh was attempted


  @LUB-1009.3 @Unit
  Scenario: Keep listing devices when one cannot be read
    Given several audio input devices, one of whose properties cannot be read during hot-plug
    When the device list is refreshed
    Then the readable devices are listed and the unreadable one is left out and logged
