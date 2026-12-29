# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1002 @LDTXCorelibs
Feature: LDTXCorelibs validate and persist workspaces

  @LUB-1002.1 @Integration
  Scenario: Round trip a valid V4 bundle
    Given a valid Workspace with bundled resources
    When the bundle is written and read
    Then the Workspace values and referenced resources are restored

  @LUB-1002.2 @Unit
  Scenario: Report invalid content
    Given a Workspace with invalid references or rational denominators
    When the Workspace is validated
    Then validation reports the invalid content instead of silently repairing it

  @LUB-1002.3 @Integration
  Scenario: Keep reading separate from writing
    Given an older valid V4 bundle with preserved unknown data
    When the bundle is read
    Then its files are not rewritten and the unknown data remains available

  @LUB-1002.4 @Unit
  Scenario: Collect independent validation issues
    Given a Workspace containing invalid Clock geometry and colors
    When the Workspace is validated
    Then each issue is reported with its field path and owning entity


  @LUB-1002.5 @Integration
  Scenario: Write a complete package from the Workspace alone
    Given a Workspace whose models were read from another package
    When the Workspace is written to a new destination and its sources are removed
    Then the destination holds the metadata, documents, and models without reading anything else

  @LUB-1002.6 @Unit
  Scenario: Keep model copies outside the package
    Given a model chosen for an ID
    When it is staged into a model cache and the chosen file later changes or disappears
    Then the first copy for that ID is reused unchanged

  @LUB-1002.7 @Unit
  Scenario Outline: Validate Web Widget pages
    Given a Web Widget with URL <url>, viewport <width> x <height> and frame rate <frame_rate>
    When the Workspace is validated
    Then validation reports <result>

    Examples:
      | url                        | width  | height | frame_rate | result                    |
      | https://example.com/widget | 1920   | 1080   | absent     | no issue                  |
      | http://example.com         | 1      | 1      | 60         | no issue                  |
      | ftp://example.com/widget   | 1920   | 1080   | 30         | invalidWebWidgetURL       |
      | /widget.html               | 1920   | 1080   | 30         | invalidWebWidgetURL       |
      | https://example.com/widget | 0      | 1080   | 30         | invalidWebWidgetGeometry  |
      | https://example.com/widget | 4097   | 1080   | 30         | invalidWebWidgetGeometry  |
      | https://example.com/widget | 4096   | 4096   | 30         | invalidWebWidgetGeometry  |
      | https://example.com/widget | 1920   | 1080   | 0          | invalidWebWidgetFrameRate |
      | https://example.com/widget | 1920   | 1080   | 61         | invalidWebWidgetFrameRate |

  @LUB-1002.8 @Unit
  Scenario Outline: Validate Web Widget loopback access
    Given a Web Widget with loopback access <access> and ports <ports>
    When the Workspace is validated
    Then validation reports <result>

    Examples:
      | access       | ports      | result                        |
      | absent       | none       | no issue                      |
      | denied       | none       | no issue                      |
      | listed ports | 50021, 80  | no issue                      |
      | all ports    | 50021      | no issue                      |
      | raw value 9  | none       | invalidWebWidgetLoopbackFetch |
      | listed ports | 0          | invalidWebWidgetLoopbackFetch |
      | listed ports | 65536      | invalidWebWidgetLoopbackFetch |
      | listed ports | 8080, 8080 | invalidWebWidgetLoopbackFetch |

  @LUB-1002.9 @Unit
  Scenario Outline: Validate audio preferences keyed by an audio source
    Given a Workspace preference of audio gain and mute keyed by <source>
    When the Workspace is validated
    Then validation reports <result>

    Examples:
      | source                  | result                  |
      | an Audio Input Device   | no issue                |
      | a Web Widget            | no issue                |
      | another Video Component | missingAudioInputDevice |
      | no resource             | missingAudioInputDevice |

  @LUB-1002.10 @Integration
  Scenario: Keep images assigned to Image components
    Given an Image component whose image ID names an image file
    When the Workspace is written, read, and written again after its Image is cleared and the source removed
    Then the image is stored in the Images directory named by its image ID, under its original name
    And the image remains in the package after its Image is cleared

  @LUB-1002.11 @Unit
  Scenario Outline: Validate image references and resources
    Given an Image component with image ID <image_id> and image resource <resource>
    When the Workspace is validated
    Then validation reports <result>
    And a Workspace with an issue is not written

    Examples:
      | image_id | resource                | result               |
      | 9        | a JPEG file             | no issue             |
      | absent   | none                    | no issue             |
      | 9        | none                    | missingImage         |
      | -1       | none                    | invalidImageID       |
      | 9        | a GIF file              | invalidImageResource |
      | 9        | a directory named .png  | invalidImageResource |
      | 9        | a symbolic link to .png | invalidImageResource |

  @LUB-1002.12 @Unit
  Scenario Outline: Validate the input and language of a Live Transcription Vision
    Given a Live Transcription Vision with <input> and <language>
    When the Workspace is validated
    Then validation reports <result>

    Examples:
      | input                         | language | result                               |
      | a defined Audio Input Device  | ja-JP    | no issue                             |
      | no Audio Input Device         | ja-JP    | missingVisionAudioInputDevice        |
      | an undefined resource         | ja-JP    | missingTranscriptionAudioInputDevice |
      | a defined Audio Input Device  | none     | missingTranscriptionLocale           |

  @LUB-1002.13 @Unit
  Scenario: Report internal ID issues alone for editing
    Given a definition with a duplicated internal ID, a missing internal ID, and empty names
    When only its internal ID issues are requested
    Then the duplicated and missing internal IDs are reported by field path
    And the empty names are not reported

  @LUB-1002.14 @Unit
  Scenario: Deny loopback access for an unrecognized mode
    Given a Web Widget whose saved loopback access mode this version does not recognize
    When its loopback access is read
    Then loopback access is denied, while an absent or unspecified mode still allows every port

  @LUB-1002.15 @Integration
  Scenario: Save only the images and models that the Workspace refers to
    Given a Workspace whose image or Vision model is no longer referred to
    When the Workspace is saved, also in place
    Then the package keeps only referred images and models, while the open document can still restore the earlier one with Undo

  @LUB-1002.16 @Integration
  Scenario: Migrate legacy output settings on save
    Given a Workspace with Bundle Version "4.1" and only output_settings.pb for output
    When the Workspace is opened
    Then its files are unchanged
    When the Workspace is saved
    Then output_settings.json preserves the settings and their external ID
    And Workspace Version remains integer 4 and Bundle Version becomes string "4.2"
    And the legacy output file is removed only after JSON is written successfully

  @LUB-1002.17 @Integration
  Scenario: Prefer external JSON edits over stale output settings
    Given both JSON and legacy output files
    When the Workspace is opened
    Then JSON supplies the output settings and invalid JSON fails the read
