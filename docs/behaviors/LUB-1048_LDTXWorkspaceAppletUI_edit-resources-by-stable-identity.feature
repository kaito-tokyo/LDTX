# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1048 @LDTXWorkspaceAppletUI
Feature: edit resources by stable identity

  @LUB-1048.1 @UIComponent
  Scenario Outline: Keep fill edits attached to their resource
    Given a <kind> Inspector for internal ID 11 beside another component with ID 21
    When the name for ID 11 is edited to "Renamed"
    Then ID 11 is named "Renamed" and ID 21 is unchanged

    Examples:
      | kind            |
      | solid           |
      | linearGradient  |
      | radialGradient  |
      | conicGradient   |

  @LUB-1048.2 @UIComponent
  Scenario: Edit layers without changing unrelated content
    Given independent Program canvases with layer preferences
    When a layer's visibility is changed in one Program canvas
    Then only that layer's visibility changes

  @LUB-1048.3 @UIComponent
  Scenario Outline: Reject deletion of a referenced component
    Given a component referenced by a <vision> Vision
    When deletion is requested
    Then the component and its references remain unchanged

    Examples:
      | vision        |
      | OCR           |
      | SceneDetector |

  @LUB-1048.4 @UIComponent
  Scenario Outline: Commit supported outline widths and preserve invalid drafts
    Given a Clock outline with saved width <saved>
    When the width field receives "<input>"
    Then its draft remains "<input>" and its document width is <expected>

    Examples:
      | saved | input      | expected |
      | 1     | 3          | 3        |
      | 3     | 3.         | 3        |
      | 1     | 3.5        | 3.5      |
      | 1     | 0          | 0        |
      | 1     | 64         | 64       |
      | 1     | 65         | 1        |
      | 1     | 100        | 1        |
      | 1     | -1         | 1        |
      | 1     | 1/0        | 1        |
      | 1     | 2147483648 | 1        |
      | 1     |            | 1        |
      | 100   | 65         | 100      |
      | 100   | 64         | 64       |

  @LUB-1048.5 @UIComponent
  Scenario Outline: Derive name submission from the normalized input
    Given a name dialog where "Taken" is unavailable
    When its input is <input>
    Then its candidate is "<candidate>" and submission is <allowed>

    Examples:
      | input           | candidate | allowed |
      | "  Camera  \n" | Camera    | true    |
      | " \n  "        |           | false   |
      | " Taken \n"    | Taken     | false   |

  @LUB-1048.6 @UIComponent
  Scenario Outline: Commit master volume in tenths of a decibel
    Given a master volume of -12 decibels
    When the field receives "<input>"
    Then its document numerator is <numerator> with denominator 10
    And the input is <accepted>

    Examples:
      | input  | numerator | accepted |
      | -12.04 | -120      | true     |
      | -80    | -800      | true     |
      | 20     | 200       | true     |
      | -      | -120      | false    |
      | 100    | -120      | false    |
      | -81    | -120      | false    |
      | 20.1   | -120      | false    |
      | inf    | -120      | false    |

  @LUB-1048.7 @UIComponent
  Scenario Outline: Commit only the edited transform field
    Given an editable layer on a 1920 by 1080 canvas
    When field <field> receives "<input>"
    Then its value is <numerator> divided by <denominator> and other fields are unchanged

    Examples:
      | field        | input | numerator | denominator |
      | translationX | 960   | 960       | 1920        |
      | translationY | 270   | 270       | 1080        |
      | scaleX       | -1.25 | -125      | 100         |
      | scaleY       | 2     | 2         | 1           |

  @LUB-1048.8 @UIComponent
  Scenario Outline: Move layers only within a current Program
    Given layer IDs 1, 2, 3 and Program presence <programPresent>
    When source indices <source> move to offset <destination>
    Then stored layer IDs are <expected>

    Examples:
      | source | destination | programPresent | expected |
      | 2      | 0           | true           | 3, 1, 2  |
      | 0      | 3           | true           | 2, 3, 1  |
      | 0, 1   | 3           | true           | 3, 1, 2  |
      | 99     | 0           | true           | 1, 2, 3  |
      | 0      | 99          | true           | 1, 2, 3  |
      | 0      | 3           | false          | 1, 2, 3  |

  @LUB-1048.9 @UIComponent
  Scenario Outline: Preserve content when deletion is unavailable
    Given component 10 with output active <outputActive> and document closed <closed>
    When deletion of <targetID> is requested
    Then document content is unchanged

    Examples:
      | outputActive | closed | targetID |
      | true         | false  | 10       |
      | false        | true   | 10       |
      | false        | false  | 999      |

  @LUB-1048.10 @UIComponent
  Scenario: Preserve an incomplete transform draft while editing another field
    Given a layer with an incomplete X position draft "-"
    When its Y scale is edited to 0.5
    Then the X position stays unchanged and its draft remains "-"
    And the Y scale is committed as 0.5

  @LUB-1048.11 @UIComponent
  Scenario Outline: Validate integer drafts and values by numeric type
    Given signed Int32 and unsigned UInt32 fields
    When the input is "<input>"
    Then signed draft acceptance is <signedDraft> and value acceptance is <signedValue>
    And unsigned draft acceptance is <unsignedDraft> and value acceptance is <unsignedValue>

    Examples:
      | input       | signedDraft | unsignedDraft | signedValue | unsignedValue |
      |             | true        | true          | false       | false         |
      | 0           | true        | true          | true        | true          |
      | 0001        | true        | true          | true        | true          |
      | -           | true        | false         | false       | false         |
      | -1          | true        | false         | true        | false         |
      | 2147483647  | true        | true          | true        | true          |
      | 2147483648  | false       | true          | false       | true          |
      | -2147483648 | true        | false         | true        | false         |
      | -2147483649 | false       | false         | false       | false         |
      | 4294967295  | false       | true          | false       | true          |
      | 4294967296  | false       | false         | false       | false         |
      | 1.5         | false       | false         | false       | false         |
      | 1/2         | false       | false         | false       | false         |
      | +1          | false       | false         | false       | false         |
      | １２        | false       | false         | false       | false         |
      | 1 2         | false       | false         | false       | false         |
      | 12px        | false       | false         | false       | false         |
      | 1\n         | false       | false         | false       | false         |

  @LUB-1048.12 @UIComponent
  Scenario Outline: Accept only ASCII digit drafts
    Given a Rational32 digit field
    When the input is "<input>"
    Then draft and final acceptance are <accepted>
    And accepted values preserve the input text

    Examples:
      | input | accepted |
      |       | true     |
      | 0     | true     |
      | 1920  | true     |
      | 0001  | true     |
      | -1    | false    |
      | +1    | false    |
      | 1.5   | false    |
      | 1/2   | false    |
      | １２  | false    |
      | 12px  | false    |
      | 1 2   | false    |
      | 12\n  | false    |

  @LUB-1048.13 @UIComponent
  Scenario Outline: Reset outline drafts after a membership change
    Given two outline widths 1 and <secondWidth> with an invalid draft in the first field
    When outline <removedIndex> is removed
    Then the obsolete field loses focus and the remaining field displays its saved width

    Examples:
      | secondWidth | removedIndex |
      | 1           | 0            |
      | 1           | 1            |
      | 2           | 0            |
      | 2           | 1            |

  @LUB-1048.14 @UIComponent
  Scenario Outline: Reject unavailable outline edits
    Given a Clock Inspector with output active <outputActive>, document closed <closed>, and component present <present>
    When an outline edit is requested
    Then the document content remains unchanged

    Examples:
      | outputActive | closed | present |
      | true         | false  | true    |
      | false        | true   | true    |
      | false        | false  | false   |

  @LUB-1048.15 @UIComponent
  Scenario: Discard a layer draft when the selected Program changes
    Given a layer editor with an unconfirmed draft
    When the selected Program changes
    Then the previous draft is discarded and stale callbacks cannot edit the old layer

  @LUB-1048.16 @UIComponent
  Scenario: Preserve layer drafts while reordering
    Given a layer editor with an unconfirmed draft
    When existing layers are reordered
    Then their membership is unchanged and retained layers keep their drafts

  @LUB-1048.17 @UIComponent
  Scenario: Update visible layer names without losing drafts
    Given a layer editor containing an unconfirmed draft
    When the referenced component name or layer visibility changes
    Then the displayed layer reflects the current definition and the draft is preserved

  @LUB-1048.18 @UIComponent
  Scenario: Restrict layer membership while output is active
    Given an active output with existing Program layers
    When a membership change or reorder is requested
    Then membership changes are rejected and existing layers can still be reordered

  @LUB-1048.19 @UIComponent
  Scenario: Show placement controls for positionable components
    Given a Program canvas containing a VFX Source, Clock, Dynamic Text, and solid fill
    When its layer editor is displayed
    Then the VFX Source, Clock, and Dynamic Text expose placement controls
    And the full-canvas solid fill does not

  @LUB-1048.20 @UIComponent
  Scenario: Edit an audio channel gain without a Program selection
    Given an audio input and no selected Program
    When its channel gain is changed
    Then the valid gain is stored in tenths of a decibel without changing canvas selection
    And non-finite gains or gains for missing inputs leave preferences unchanged

  @LUB-1048.21 @UIComponent
  Scenario: Keep monitor volume local to the Workspace
    Given a Workspace with local monitor settings
    When a monitor volume is edited
    Then a finite value is rounded to tenths of a decibel in local state
    And a non-finite value leaves it unchanged without editing the Workspace content

  @LUB-1048.22 @UIComponent
  Scenario: Ignore edits from a removed layer row
    Given a layer row retained after its layer is removed
    When that row requests a transform or visibility edit
    Then Workspace preferences remain unchanged even if a layer with the same ID is later added

  @LUB-1048.23 @UIComponent
  Scenario: Release a layer editor when a row remains referenced
    Given a retained layer row and its owning editor
    When the editor owner is released
    Then the editor and unretained rows are released
    And callbacks on the retained row remain safe

  @LUB-1048.24 @UIComponent
  Scenario: Preserve unrelated live preferences when editing a layer transform
    Given a layer editor and current Program preferences containing volume and visibility changes
    When a layer transform is edited
    Then the transform is updated without replacing the current volume or visibility preferences

  @LUB-1048.25 @UIComponent
  Scenario: Place layers outside the canvas from the preview
    Given a selected VFX Source layer outlined on the preview
    When it is moved or resized from a corner past the canvas edge
    Then its origin follows the pointer outside the canvas instead of stopping at the edge

  @LUB-1048.26 @UIComponent
  Scenario Outline: Commit VFX Source crop percentages
    Given a selected VFX Source layer
    When crop field <field> receives "<input>"
    Then its <inset> is <expected>

    Examples:
      | field  | input | inset        | expected                   |
      | Top    | 12.5  | top inset    | 0.125                      |
      | Right  | 0     | right inset  | 0                          |
      | Bottom | 100   | bottom inset | 1                          |
      | Left   | 101   | left inset   | unchanged with the draft   |
      | Left   | -1    | left inset   | unchanged with the draft   |

  @LUB-1048.27 @UIComponent
  Scenario: Show crop controls only for VFX Sources
    Given a Program canvas containing a VFX Source, Clock, and Dynamic Text
    When each layer is selected
    Then only the VFX Source exposes crop controls

  @LUB-1048.28 @Unit
  Scenario Outline: Offer resource choices keyed by checked internal IDs
    Given a Workspace whose <resources> include one without an internal ID
    When the <picker> choices are built
    Then each offered <kind> is identified by its internal ID in Workspace order
    And the resource without an internal ID is reported by its position and not offered

    Examples:
      | resources              | picker                      | kind               |
      | Video Components       | PTS Master VFX Source       | VFX Source         |
      | Audio Input Devices    | Live Transcription input    | Audio Input Device |

  @LUB-1048.29 @UIComponent
  Scenario: Key sidebar rows by internal IDs and leave out a resource without one
    Given a sidebar section whose resources include one without an internal ID
    When the section's rows are built, before and after the resources are reordered
    Then each row is identified by its resource's internal ID in Workspace order
    And the resource without an internal ID is reported by its position and not shown

  @LUB-1048.30 @Unit
  Scenario: Restore an Inspector selection only when its internal ID matches its kind
    Given restored Inspector selections of Workspace and resource kinds
    When a resource kind has no internal ID or a Workspace kind has one
    Then the selection is not restored
    And every other selection is restored unchanged

  @LUB-1048.31 @Unit
  Scenario: Delete a component with its references by the one deletion rule
    Given a video component in a Program's layers and set as the presentation time master
    When it is deleted while no Vision reads it
    Then its layers and the master setting are removed with it in one edit
    And a component that a Vision reads is not deleted

  @LUB-1048.32 @UIComponent
  Scenario: Delete a Vision from its inspector
    Given a Vision whose values a Dynamic Text may show
    When its Delete button is used
    Then a Vision shown by a Dynamic Text stays and the button explains why
    And any other Vision is deleted and the inspector is cleared

  @LUB-1048.33 @UIComponent
  Scenario: Edit every video component through one shared path
    Given a video component shown in its Inspector
    When one of its fields is edited
    Then the edit is one Undo step, an unchanged component records no step, and a missing one is reported
    And nothing changes during output or after the Workspace closes

  @LUB-1048.34 @UIComponent
  Scenario: Choose a canvas bit rate from presets
    Given a Workspace whose canvases have a saved bit rate, preset or not
    When the Output Inspector shows them
    Then the saved bit rates are unchanged
    When a preset or Default is chosen for one canvas
    Then that canvas saves the preset, or no bit rate for Default, and other canvas settings are unchanged
    And one Undo restores the saved bit rate
