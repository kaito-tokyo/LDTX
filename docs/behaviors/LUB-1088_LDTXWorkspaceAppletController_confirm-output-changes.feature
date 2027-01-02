# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1088 @LDTXWorkspaceAppletController
Feature: Confirm Workspace output changes

  @LUB-1088.1 @UIComponent
  Scenario Outline: Wait for a decision in the target Workspace
    Given output is <state>
    When the user requests <operation> from the toolbar, Output menu or Stream Deck
    Then the Workspace asks for confirmation
    And cancelling leaves output <state>

    Examples:
      | state     | operation |
      | idle      | Start     |
      | recording | Pause     |
      | paused    | Resume    |
      | recording | Stop      |
      | paused    | Stop      |

  @LUB-1088.2 @UIComponent
  Scenario: Ignore an obsolete answer
    Given a confirmation has been replaced or its operation is no longer available
    When the previous confirmation receives an answer
    Then the current state and any replacement dialog stay unchanged

  @LUB-1088.3 @Integration
  Scenario Outline: Validate the confirmed settings before starting
    Given output is <state> and the user has confirmed the output destinations
    When the saved destinations change during startup
    Then output stays <state> and the user is asked to review the destinations

    Examples:
      | state  |
      | idle   |
      | paused |

  @LUB-1088.4 @UIComponent
  Scenario Outline: List only active recording destinations
    Given YouTube is enabled and local recording is <enabled>
    And the saved recording selection is <selection>
    When the Workspace asks the user to confirm <operation>
    Then the message lists YouTube and local recording is <listed>

    Examples:
      | operation | enabled | selection | listed  |
      | Start     | on      | neither   | omitted |
      | Resume    | on      | Landscape | shown   |
      | Start     | on      | Portrait  | shown   |
      | Resume    | off     | both      | omitted |

  @LUB-1088.5 @UIComponent
  Scenario Outline: Reject a response to an outdated set of destinations
    Given output is <state> and the <operation> dialog lists only local recording
    When YouTube is enabled between pressing the button and processing the response
    Then the original dialog still describes only local recording
    And output stays <state> without saving or starting
    And the user is asked to review the changed destinations

    Examples:
      | state  | operation |
      | idle   | Start     |
      | paused | Resume    |

  @LUB-1088.6 @UIComponent
  Scenario Outline: Require another confirmation after a stream key changes
    Given a Workspace is <state> and its Twitch key has Bandwidth Test enabled
    When the selected key changes or Bandwidth Test is turned off during confirmation or startup
    Then output stays <state> and the user is asked to review the destinations
    And no connection is made with the changed key

    Examples:
      | state  |
      | idle   |
      | paused |

  @LUB-1088.7 @Integration
  Scenario: Only the selected YouTube destinations affect a pending start
    Given the portrait key changes while saving before output starts
    When both YouTube Canvases are selected
    Then the user must review the destinations before output can start
    And a landscape-only start would be unaffected

  @LUB-1088.8 @Integration
  Scenario Outline: Reject an outdated Enhanced Broadcasting plan
    Given a Workspace shows the Enhanced Broadcasting plan for <operation>
    When <change> before the user accepts the plan
    Then the session returns to <state> and no output connects

    Examples:
      | operation | change                               | state  |
      | Start     | the Twitch key changes               | idle   |
      | Resume    | the Twitch key changes               | paused |
      | Start     | Twitch is disabled with the same key | idle   |
      | Resume    | Twitch is disabled with the same key | paused |
      | Start     | the active recording folder changes  | idle   |
      | Resume    | the active recording folder changes  | paused |

  @LUB-1088.9 @UIComponent
  Scenario Outline: Recheck the confirmed destinations after capture access
    Given the user has confirmed <operation> with <destination> enabled
    When <change> during startup
    Then the session returns to <state> before any output connects
    And the Workspace asks the user to check the destinations again

    Examples:
      | operation | destination     | change                                         | state  |
      | Start     | Twitch          | Twitch is disabled without changing the key    | idle   |
      | Resume    | Twitch          | Twitch is disabled without changing the key    | paused |
      | Start     | local recording | the Workspace recording folder changes         | idle   |
      | Resume    | local recording | the Workspace recording folder changes         | paused |

  @LUB-1088.10 @UIComponent
  Scenario Outline: Answer Stop while checking the saved Workspace
    Given the user opened the Stop sheet while <operation> was saving changes
    When the save finishes and the user <decision> Stop during the Workspace check
    Then the changes remain saved and output <result>
    And no output error appears

    Examples:
      | operation | decision | result                         |
      | Start     | confirms | stays idle until another Start |
      | Resume    | confirms | stays idle until another Start |
      | Start     | cancels  | starts once                    |
      | Resume    | cancels  | resumes once                   |

  @LUB-1088.11 @UIComponent
  Scenario Outline: A Workspace read fails after the user answers Stop
    Given <operation> is checking a saved Workspace with no unsaved changes
    When the user <decision> Stop and the read fails
    Then output is <state> and the error is <result>

    Examples:
      | operation | decision | state  | result        |
      | Start     | confirms | idle   | ignored       |
      | Start     | cancels  | idle   | reported once |
      | Resume    | confirms | idle   | ignored       |
      | Resume    | cancels  | paused | reported once |

  @LUB-1088.12 @UIComponent
  Scenario Outline: Require a new confirmation when the recording folder changes
    Given a Workspace is <state> and will record to the application default folder
    When the user changes the default in Settings before confirming <operation>
    Then output stays <state> without saving the Workspace or starting a recording
    And the Workspace asks the user to review the destinations
    And a new <operation> request uses the new folder

    Examples:
      | operation | state  |
      | Start     | idle   |
      | Resume    | paused |

  @LUB-1088.13 @Integration
  Scenario Outline: Check only the effective recording folder during startup
    Given a Workspace will <destination>
    When the application default recording folder changes during the save
    Then the start <result>

    Examples:
      | destination                                         | result                      |
      | record Portrait to the default                      | requires a new confirmation |
      | record to a Workspace folder                        | continues                   |
      | keep recording to Movies via a Workspace assignment | continues                   |
      | stream with recording disabled                      | continues                   |
      | stream with no recording Canvases                   | continues                   |

  @LUB-1088.14 @UIComponent
  Scenario Outline: Offer Stop during the first read of an unchanged Workspace
    Given the user requests <operation> with no changes to save
    When the Workspace begins checking the saved package
    Then the controls disable another start and enable Stop
    And when the user <decision> Stop the original request <result>

    Examples:
      | operation | decision | result                        |
      | Start     | confirms | ends without starting output  |
      | Start     | cancels  | starts output once            |
      | Resume    | confirms | ends without resuming output  |
      | Resume    | cancels  | resumes output once           |

  @LUB-1088.15 @UIComponent
  Scenario: Keep Stop confirmation across cleanup of a failed output
    Given the operator retries a failed output
    And the operator requests Stop while the Workspace is being checked
    When the session clears the previous failure and begins startup
    Then the original Stop confirmation remains available
    And a new startup failure dismisses the obsolete confirmation

  @LUB-1088.16 @Integration
  Scenario Outline: Reject changes while recording inputs are starting
    Given <operation> has prepared a recording and is waiting for an audio input
    When <setting> changes before the audio input is ready
    Then the Workspace requires a new confirmation before sending media
    And prepared services and subscriptions close without leaving a recording
    And output returns to <state>

    Examples:
      | operation | setting                  | state  |
      | Start     | the recording folder     | idle   |
      | Resume    | the recording folder     | paused |
      | Start     | the recording setting    | idle   |
      | Resume    | the recording setting    | paused |
      | Start     | Twitch Bandwidth Test    | idle   |
      | Resume    | Twitch Bandwidth Test    | paused |

  @LUB-1088.17 @Integration
  Scenario Outline: Confirm destinations after the output mixers are ready
    Given <operation> is preparing one or both Canvases
    When the recording folder changes during mixer startup
    Then the Workspace requires a new confirmation before either Canvas sends media
    And the unused recording is discarded and output returns to <state>

    Examples:
      | operation | state  |
      | Start     | idle   |
      | Resume    | paused |

  @LUB-1088.18 @Integration
  Scenario: Cancel pending activation on a Canvas preparation failure
    Given both Canvases are preparing for output
    When one Canvas fails to prepare an encoder
    Then the other Canvas also stops without sending media
    And the original startup failure is reported once
