# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1075 @LDTXWorkspaceAppletService
Feature: Retry capture when assigned cameras connect

  @LUB-1075.1 @Unit
  Scenario Outline: Synchronize capture again only for cameras the last synchronization missed
    Given the last capture synchronization could not capture <pending>
    When the camera <connected> is connected
    Then capture synchronization is retried <retries> times

    Examples:
      | pending       | connected | retries |
      | camera A      | camera A  | 1       |
      | camera A      | camera B  | 0       |
      | no cameras    | camera A  | 0       |

  @LUB-1075.2 @Unit
  Scenario: Stop retrying after the Workspace stops observing connections
    Given the last capture synchronization could not capture camera A
    And the Workspace stopped observing camera connections
    When camera A is connected
    Then capture synchronization is not retried
