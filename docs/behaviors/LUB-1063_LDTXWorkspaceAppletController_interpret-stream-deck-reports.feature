# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1063 @LDTXWorkspaceAppletController
Feature: interpret stream deck reports

  @LUB-1063.1 @Unit
  Scenario: Dispatch one action at the intended key transition
    Given valid Stream Deck reports including held and repeated keys
    When reports are received
    Then immediate actions fire on key down and Start or Pause fires only on key up

  @LUB-1063.2 @Unit
  Scenario: Reject malformed or obsolete key transitions
    Given a held key and a changed target generation or malformed report
    When a release report arrives
    Then no action is sent to a different target and malformed input preserves held state

  @LUB-1063.3 @Unit
  Scenario: Frame image chunks without losing payload
    Given an image spanning one or more HID report payloads
    When image reports are generated
    Then chunk indices, final flags, lengths, and padding preserve the original image bytes

  @LUB-1063.4 @Unit
  Scenario: Stop without waiting for a device that does not answer
    Given a Stream Deck worker blocked by a device that does not answer
    When the wait for the worker reaches its limit
    Then the caller continues while the worker is still blocked

  @LUB-1063.5 @Unit
  Scenario: Leave the logo alone after a failed attempt
    Given a connected device whose logo could not be restored
    When the logo is due to be restored again on the same connection
    Then no other attempt is made
