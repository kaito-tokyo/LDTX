# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1085 @LDTXWorkspaceAppletUI
Feature: Operate Workspace controls with assistive technology

  @LUB-1085.1 @Unit
  Scenario: Distinguish choices with the same display name
    Given a menu with two identically named devices and a unique unassigned option
    When a user inspects the choices
    Then each repeated name has a distinct position in its action and selected value
    And no action reveals an internal assignment ID

  @LUB-1085.2 @UI
  Scenario: Perform an available choice directly
    Given an editable Workspace picker with available choices and an unavailable saved choice
    When the user performs a named choice action
    Then the result is the same as choosing the corresponding menu item
    And no action selects a placeholder or the unavailable assignment

  @LUB-1085.3 @UIComponent
  Scenario: Inspect a locked control
    Given four Streaming actions and three YouTube Ingest actions before output starts
    When output locks the controls
    Then both current selections are available without actions to change them

  @LUB-1085.4 @Unit
  Scenario: Read output status from the current session
    Given local recording and independent connections to YouTube and Twitch
    When the user reads output status
    Then the description identifies the recording phase and the sender phase for each connection
    And a failed output directs the user to Issues without exposing raw diagnostics
    And a rejected start or resume reports the failure even if the session stays idle or paused
    And cancelling the start does not add a failure

  @LUB-1085.5 @UI
  Scenario: Inspect a Program's available actions
    Given a Program in an editable Workspace
    When the user opens its accessibility actions
    Then Rename targets that Program and Delete is offered only if another Program remains
    And the actions open the same dialogs as the Program's context menu

  @LUB-1085.6 @UIComponent
  Scenario: Move the selected layer from its Hide checkbox
    Given a selected layer at the front of a stack
    When the user inspects its move actions
    Then only Send Backward and Send to Back are offered and both name the selected layer
    And moving it to the back replaces those actions with Bring Forward and Bring to Front

  @LUB-1085.7 @UI
  Scenario: Request status without activating an output control
    Given VoiceOver is on and two Workspaces have different output states
    When the user moves to the Start, Pause or Resume Output button in either Workspace
    Then VoiceOver announces the output state of the focused Workspace
    And neither Workspace changes its output state

  @LUB-1085.8 @Integration
  Scenario: Keep menu commands stable across output transitions
    Given a saved Workspace
    When its output state moves between idle, recording and paused
    Then Start Output, Pause Output and Resume Output remain distinct commands
    And only the action for the current state is enabled alongside any available Stop Output
    And Show Output Status reveals the inspector without changing output

  @LUB-1085.9 @UI
  Scenario: Move layers without custom actions
    Given a Workspace with two layers
    When the user selects a layer and activates its enabled move button
    Then the layer changes position and stays selected
    And its visibility is unchanged

  @LUB-1085.10 @UI
  Scenario: Inspect output without a key combination
    Given VoiceOver is running and focus is elsewhere in a Workspace
    When the user chooses Show Output Status from the Output menu
    Then focus moves to the read-only status and VoiceOver reads the current state
    And a start failure is read even if the Output inspector was already open before the attempt
    And navigation continues from that status into the available controls
