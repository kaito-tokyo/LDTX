# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1086 @LDTXWorkspaceAppletService
Feature: Track the local state of each output connection

  @LUB-1086.1 @Integration
  Scenario: Count reconnections independently
    Given an output session with multiple publishers
    When one publisher resumes after retrying a connection
    Then only that connection accumulates the attempts and discarded media samples
    And YouTube Landscape, YouTube Portrait and Twitch are tracked separately

  @LUB-1086.2 @Integration
  Scenario: Discard callbacks from an earlier output attempt
    Given an output session whose publishers have been cleared
    When a delayed publisher event arrives during a subsequent attempt
    Then it cannot restore the old state or affect the new connections
