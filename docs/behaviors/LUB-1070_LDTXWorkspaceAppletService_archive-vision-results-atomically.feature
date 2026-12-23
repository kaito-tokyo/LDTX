# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1070 @LDTXWorkspaceAppletService
Feature: archive vision results atomically

  @LUB-1070.1 @Integration
  Scenario Outline: Archive a Vision result according to the image saving setting
    Given a Vision result destined for a recording package
    And Save Vision Input Images is <setting>
    When the archive write is attempted
    Then a successful write creates <files>
    And a failed write rolls back files created by that attempt, including partial files
    And any existing files at colliding paths are preserved

    Examples:
      | setting | files                                  |
      | off     | only readable JSON metadata            |
      | on      | a readable matching JPEG and JSON pair |

  @LUB-1070.2 @Integration
  Scenario: Preserve the original archive error
    Given an archive write and its rollback both fail
    When the result is reported
    Then the original write failure remains primary

  @LUB-1070.3 @Integration
  Scenario: Drain only the owning recording's archives
    Given accepted Vision archive work in two Workspaces
    When one recording pauses or stops
    Then its finalization waits for its own accepted archive work without waiting for the other Workspace
