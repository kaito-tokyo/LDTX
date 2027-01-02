# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

@LUB-1087 @LDTXProgramRuntime
Feature: Capture video from content selected for a Workspace

  @LUB-1087.1 @Integration
  Scenario: Select content independently for each saved component
    Given a reopened Workspace with two saved screen components
    When the user selects content for one component
    Then only that component captures video with its saved cursor setting
    And neither system nor microphone audio is captured

  @LUB-1087.2 @Integration
  Scenario: Keep capturing during a change of content
    Given an active screen capture
    When the user cancels a replacement selection or the picker fails
    Then the original capture continues to supply frames
    And the Workspace reports a picker failure once even if the Inspector is hidden
    And a cancellation or a late response after Stop Capture shows no alert

  @LUB-1087.3 @Integration
  Scenario: Discard an obsolete selection
    Given a pending content selection
    When the operator stops sharing, removes the component or closes its Workspace
    Then completing the selection cannot start another capture
    And a picker reply arriving before the Workspace handles a macOS stop is ignored
    And Undo or Redo that removes the component also stops any live capture before saving
    And restoring the component leaves it unselected without affecting other captures
    And a failed stop after removal reaches the Workspace alert once, even after saving
    And the failure cannot change the status of a new capture with the restored ID

  @LUB-1087.4 @Integration
  Scenario: Retry a failed stream
    Given the user is retrying after a failed start
    When the failed stream reports a delayed stop
    Then the retry can still start the newly selected stream

  @LUB-1087.5 @Integration
  Scenario: Clear unavailable video
    Given a screen layer above other Program content
    When its stream stops, fails or reports a blank frame
    Then the underlying content becomes visible
    And retired streams cannot restore their old frames

  @LUB-1087.6 @Integration
  Scenario: Scale a screen capture independently on each Canvas
    Given one captured frame shared by two Canvases
    When the layer scale changes on one Canvas
    Then the other Canvas retains its own placement and size

  @LUB-1087.7 @Integration
  Scenario: Copy Direct video into the layer stack
    Given a screen layer at unit scale with even pixel crop edges
    When the Program composites the visible region at an even pixel offset
    Then it overwrites earlier layers with the original luma and chroma samples
    And later layers can cover the copied region
    And moving to an odd position uses regular sampling at the requested position

  @LUB-1087.8 @UIComponent
  Scenario: Edit placement independently of capture size
    Given a selected Auto screen layer
    When the user enters an odd position and scales the layer
    Then the saved transform retains the position and scale
    And a window resize updates the preview without editing the transform

  @LUB-1087.9 @Integration
  Scenario: Replace screen video during output
    Given a Program is recording and publishing captured video
    When the capture stops and a replacement starts
    Then preview clears and resumes
    And both encoded video subscribers continue receiving advancing timestamps

  @LUB-1087.10 @Integration
  Scenario: Retry after permission denial
    Given a saved screen component with no selected source
    When macOS denies the capture request
    Then the Workspace reports the selection failure once without publishing frames
    And the component remains unselected without a persistent capture failure
    And a new authorized selection can start capture

  @LUB-1087.11 @Integration
  Scenario: Stop independent screen streams
    Given two Workspaces are capturing the same window with different sizes
    When one Workspace closes and the other stops one of its two captures
    Then the remaining capture still receives new frames
    And closing the source window clears the last frame

  @LUB-1087.12 @Integration
  Scenario: Preserve screen colors through encoding
    Given a screen layer containing four solid color bars
    When recording and publishing receive the first H.264 keyframe
    Then both decoded frames have a mean absolute error of at most four codes per channel

  @LUB-1087.13 @Integration
  Scenario: Resume a temporarily blank stream
    Given the selected screen content becomes unavailable
    When the stream supplies a blank frame
    Then its capture status reports unavailable content
    And a subsequent complete frame restores the capturing status

  @LUB-1087.14 @Integration
  Scenario: Capture one application through the system picker
    Given the picker allows only a single application
    When macOS provides a display-bound application filter
    Then the selected stream can supply video frames

  @LUB-1087.15 @Unit
  Scenario Outline: Match the frame selection policy to the display and Canvas
    Given a display with a refresh rate of <rate>
    When the saved Canvas runs at <fps> fps
    Then the capture uses <quality> selection

    Examples:
      | rate           | fps | quality     |
      | 60 Hz          | 60  | Optimal     |
      | 120 Hz         | 30  | Optimal     |
      | 50 Hz          | 30  | Scheduled   |
      | 59.94 Hz       | 30  | Scheduled   |
      | 144 Hz         | 60  | Scheduled   |
      | 50 Hz          | 60  | Buffered    |
      | 59.94 Hz       | 60  | Buffered    |
      | 30 Hz          | 60  | Best Effort |
      | 24 to 120 Hz   | 60  | Best Effort |
      | unknown        | 30  | Best Effort |

  @LUB-1087.16 @Integration
  Scenario: Apply a timing change during capture
    Given a running screen capture
    When the display timing or saved Canvas frame rate changes
    Then the existing stream switches its frame selection policy
    And a stationary source stays visible throughout the change

  @LUB-1087.17 @UIComponent
  Scenario Outline: Display the active capture quality
    Given the Inspector for Screen Capture Video in <mode> mode
    When the running stream changes its frame selection policy
    Then Refresh Rate and Capture Quality reflect the applied timing without reopening the Inspector
    And both rows show a dash after the stream stops

    Examples:
      | mode   |
      | Auto   |
      | Custom |

  @LUB-1087.18 @Unit
  Scenario Outline: Distribute fractional display periods over a complete cycle
    Given a steady <rate> Hz display updating on every refresh
    When the Canvas advances by <ticks> ticks at <fps> fps
    Then the selected source advances by <periods> display periods

    Examples:
      | rate  | fps | ticks | periods |
      | 50    | 30  | 3     | 5       |
      | 59.94 | 30  | 1001  | 2000    |
      | 144   | 60  | 5     | 12      |
      | 165   | 60  | 4     | 11      |

  @LUB-1087.19 @Integration
  Scenario: Share a screen image between Canvases
    Given both Canvases use the same screen capture
    When the source updates between their samples of the same Program tick
    Then both Canvases use the first image sampled for that tick
    And if the first Canvas found no stream, neither shows a new image until the next tick

  @LUB-1087.20 @Integration
  Scenario: Preserve a final screen update while copies are busy
    Given the previous screen copy is still running
    When several more updates arrive and the source stops moving
    Then the final update becomes visible without another input frame
    And only Buffered also preserves the preceding pending update

  @LUB-1087.21 @Integration
  Scenario: Release buffered updates in order across two Canvases
    Given a Buffered capture with two updates waiting
    And each copy finishes before the following tick
    When both Canvases render the same Program tick
    Then only one waiting update is released for that tick
    And both Canvases keep the same image even if the copy finishes between samples
    And the next two ticks show the waiting updates in arrival order

  @LUB-1087.22 @Unit
  Scenario: Recover the fractional selection cycle after a late input
    Given a 50 Hz source and a 30 fps Canvas
    When one input misses the selection deadline and regular updates resume
    Then the selection returns to its original cycle without a persistent extra frame of latency

  @LUB-1087.23 @Unit
  Scenario: Protect a late copy from replacement
    Given a capture whose last copy missed the current sample
    When another input arrives before the next Program tick
    Then the late copy stays available for that tick

  @LUB-1087.24 @Unit
  Scenario: Select a fresher integer stride after a late update
    Given a 60 Hz capture that started on an older frame at 30 fps
    When newer updates arrive half a display period ahead of each copy deadline for half a second
    Then the capture switches to the more recent sequence of alternate frames

  @LUB-1087.25 @Integration
  Scenario: Free a pending slot while rendering a 59.94 Hz capture
    Given a 59.94 Hz capture with two updates waiting on a 60 fps Canvas
    When Program samples the current image and the copy queue is available
    Then the oldest waiting update can start copying before the render finishes
    And an update arriving after that copy starts can join the queue without displacing the other update

  @LUB-1087.26 @Integration
  Scenario: Include a 50 Hz update that arrives during rendering
    Given a 50 Hz capture with no updates waiting on a 60 fps Canvas
    And the other Canvas finishes without sampling that screen
    When an update arrives after the current image is sampled and before the render finishes
    Then publishing the Program frame releases that update for copying

  @LUB-1087.27 @Integration
  Scenario: Follow a window's backing pixels while capturing
    Given Auto and Custom are capturing the same window
    When the window changes size or backing scale
    Then Auto publishes the new pixel dimensions rounded up to even numbers
    And the previous picture remains visible until a matching frame is ready
    And Custom retains its configured dimensions

  @LUB-1087.28 @UIComponent
  Scenario: Inspect an Auto layer's current size
    Given an Auto component with no saved dimensions
    When its stream publishes a different resolution
    Then the read-only Resolution and the preview selection frame follow the live size
    And the user's layer position stays unchanged

  @LUB-1087.29 @Integration
  Scenario: Reuse an exact full-Canvas screen image
    Given the only draw maps an entire Direct screen image to an equal-sized Canvas
    When the Program produces two ticks from the same screen update
    Then both frames share the completed screen copy and keep their own presentation times
    And an overlay, a partial placement or a larger clipped source gets a separate output buffer
    And stopping capture clears the next frame without changing the published images

  @LUB-1087.30 @Integration
  Scenario: Copy overlapping Direct screen layers into a pooled video-range Canvas
    Given aligned Direct screens on the same chroma grid with crops and placements extending beyond the Canvas
    When the Program draws the visible rectangles in layer order
    Then the topmost screen supplies both luma and chroma for every covered block
    And uncovered pixels are video black even when the output buffer was used before

  @LUB-1087.31 @Integration
  Scenario: Blend a small overlay on a full Direct screen
    Given a Direct screen covering the Canvas and an overlay with odd pixel boundaries
    When the Program composites the overlay and its shared chroma blocks
    Then all luma and chroma bytes match full composition in the same layer order
    And a GPU reset retries the copies and blending together

  @LUB-1087.32 @Integration
  Scenario: Keep a private screen image while switching copy paths
    Given an Auto screen input that changes resolution and row padding
    When each update is copied into the screen store
    Then both planes match the active image bytes and preserve the chroma location
    And retaining a Program frame does not hold the original capture surface

  @LUB-1087.33 @Integration
  Scenario: Render a delayed Canvas from the same screen pictures as the other Canvas
    Given both Canvases record every tick of a changing screen
    When Portrait waits while Landscape renders the allowed backlog
    Then each Portrait tick has the same screen image as its Landscape counterpart

  @LUB-1087.34 @Integration
  Scenario: Invalidate a pending screen picture
    Given a Canvas has queued a screen picture
    When sharing goes blank or the stream is replaced before rendering
    Then that tick cannot show the old picture or substitute the next one
    And a second Canvas sampling that tick cannot adopt the replacement either

  @LUB-1087.35 @Integration
  Scenario: Preserve the chroma location across Direct rendering paths
    Given a screen with left-sited chroma
    When the user moves it by two pixels or adds a small or large overlay
    Then the output keeps the screen's chroma location and the untouched samples
    And an overlay one pixel wide contributes color even on an odd column
    And a subsequent empty Canvas does not retain the old location

  @LUB-1087.36 @Integration
  Scenario: Combine screens with different chroma locations
    Given one left-sited screen and one centered screen
    When one partially covers the other at unit scale
    Then both use the bottom screen's chroma grid
    And the upper screen keeps its original luma
    And colors outside the visible crop do not contribute to the upper screen
    And a subsequent full-Canvas screen sets its own chroma location

  @LUB-1087.37 @Integration
  Scenario Outline: Restore the pixel extent of a screen placed at a saved position
    Given a 640 by 360 screen at unit scale on a 1920 by 1080 Canvas
    When the Program renders the saved normalized translation for <position>
    Then the layer starts at <pixel> and covers exactly 640 by 360 pixels

    Examples:
      | position                 | pixel |
      | 63, 7                    | 63, 7 |
      | 62.75, 6.75              | 62, 6 |
      | 76800/76801, 86400/86401 | 0, 0  |

  @LUB-1087.38 @Integration
  Scenario Outline: Exclude the cropped border when enlarging a screen
    Given a screen with <location> chroma and a contrasting outer border
    When the user crops out the border and doubles the layer scale
    Then the enlarged layer contains only the interior luma and chroma

    Examples:
      | location |
      | centered |
      | left     |

  @LUB-1087.39 @UIComponent
  Scenario: Report and clear a screen capture failure in Content
    Given a running screen input with the Inspector hidden
    When the capture fails
    Then the Content issue list identifies the screen input and announces the error
    And selecting the issue selects that video component
    And the issue disappears when capture recovers

  @LUB-1087.40 @UIComponent
  Scenario Outline: Change Capture Size through VoiceOver
    Given a screen input set to <initial> while editing is available
    When the user selects <requested> through the Capture Size actions
    Then Capture Size changes to <requested>
    And during output the value remains accessible without either change action

    Examples:
      | initial | requested |
      | Auto    | Custom    |
      | Custom  | Auto      |

  @LUB-1087.41 @Integration
  Scenario: Mirror the visible part of a screen
    Given a screen cropped to its central half on each axis
    When the user reverses Scale X, Scale Y or both
    Then the visible luma pixels and chroma pairs reverse on the selected axes
    And the crop keeps the same boundaries

  @LUB-1087.42 @Integration
  Scenario: Keep the cropped extent when leaving the Direct grid
    Given a 1920 by 1080 screen at unit scale with 10 percent cropped from the top and left
    And 80 percent cropped from the bottom and right
    When its position changes from (0, 0) to (1, 1)
    Then the screen moves one pixel on each axis and remains 192 by 108 pixels

  @LUB-1087.43 @Integration
  Scenario: Render into a buffer that shares the screen input's surface
    Given a screen crop enlarged to fill the Canvas
    When the compositor writes to the same surface as the source
    Then both NV12 planes match a render into a separate buffer of the same range
    And an interruption during rendering or copy back preserves that result

  @LUB-1087.44 @Integration
  Scenario: Move a screen with fractional crop edges
    Given a 1920 by 1080 screen at unit scale with 39 percent cropped from the top and left
    And 51 percent cropped from the bottom and right
    When its position changes from (832, 832) to (833, 833)
    Then the sampled layer remains 192 by 108 pixels
    And changing the top and left crops to 39.01 percent samples 9.99 percent on each axis
    And the layer then occupies 191 by 107 pixels at both positions

  @LUB-1087.45 @Integration
  Scenario: Mirror a screen with a fractional cropped size
    Given a 1920 by 1080 screen at (832, 832) with 39.01 percent cropped from the top and left
    And 51 percent cropped from the bottom and right
    When the user changes either scale from 1 to -1
    Then the layer stays 191 by 107 pixels and samples 9.99 percent of each source axis
    And the source direction reverses only on the mirrored axes

  @LUB-1087.46 @Integration
  Scenario: Scale a fractional screen crop to a whole number of pixels
    Given a 1920 by 1080 screen cropped by 30 percent on the top and left
    And 54 percent cropped on the bottom and right
    When the user sets each scale to 1.25 or -1.25
    Then the layer occupies 384 by 216 pixels
    And increasing the top and left crops to 30.01 percent gives 383 by 215 pixels

  @LUB-1087.47 @Integration
  Scenario: Preserve a sample at the leading edge when mirroring a screen
    Given a screen with a marked column centered on the left crop boundary
    When the user changes the horizontal scale from 2 to -2
    Then the marked column contributes equally in both orientations on each NV12 plane
    And moving the boundary past its center excludes the marked column

  @LUB-1087.48 @Integration
  Scenario Outline: Remove a screen while the system picker is open during output
    Given the picker is open for <selection>
    When an external reload removes the screen component
    Then the picker response is ignored even if the component returns before the response
    And the capture <result>

    Examples:
      | selection            | result                    |
      | an initial selection | stays unselected          |
      | a change of content  | keeps its original source |

  @LUB-1087.49 @UIComponent
  Scenario: Report a failed capture after its removal from the editor
    Given output still uses a screen removed by an external reload
    When the screen stream fails
    Then Content lists the saved screen name and error and announces the failure
    And the issue has no Inspector action until the screen returns to the editor
    And restoring the screen does not duplicate the issue
    And the issue disappears when the input leaves output and the editor

  @LUB-1087.50 @Integration
  Scenario: Switch Programs while a Canvas is behind
    Given a Canvas has queued a solid color Program
    When the user switches to a screen and changes its placement and visibility
    Then the queued solid color frame still appears
    And each later frame uses the screen image, placement and visibility at its tick
    And changing Programs cannot remove images or overlays from already queued frames

  @LUB-1087.51 @UIComponent
  Scenario: Close a Workspace while the Inspector still holds screen controls
    Given the Inspector displays a screen with a custom capture size
    When the Workspace closes
    Then the screen controls allow the document to be released
    And retained selection and stop actions no longer resolve the Workspace
    And late reads return the default values and late edits have no effect

  @LUB-1087.52 @Integration
  Scenario: Keep a covering image through the last tick of a Program
    Given an image covers a screen on one Canvas and the other Canvas shows the screen alone
    When the clock ticks while the Workspace prepares to remove or transfer the image
    And one Canvas renders the queued ticks after the switch
    Then both Canvases keep their previous layers through the same last tick
    And the image disappears or moves to the other Canvas on the same first tick of the new Program

  @LUB-1087.53 @Integration
  Scenario: Transfer a covering image between Canvases without decoding it again
    Given a Program uses a decoded image to cover a screen on Landscape
    When the user switches to a Program that uses the image only on Portrait and switches back
    Then the same decoded image stays available through both switches

  @LUB-1087.54 @Integration
  Scenario: Close or replace a screen as macOS ends sharing
    Given a screen stream is starting or capturing
    When macOS ends the stream before the Workspace finishes closing or replacing it
    Then the Workspace drains pending work without stopping the ended stream again
    And a replacement can start and stop normally

  @LUB-1087.55 @Integration
  Scenario: Stop a stream after a local configuration failure
    Given a screen stream is capturing
    When a configuration change fails while the stream is still running
    Then the Workspace reports the failure and stops that stream exactly once

  @LUB-1087.56 @Integration
  Scenario Outline: Stop a screen capture during an Auto resize
    Given a screen capture is applying a size change
    When a stop is requested and the stream <state> before the resize finishes
    Then cleanup waits for the resize and <action>

    Examples:
      | state          | action                             |
      | ends in macOS  | skips the redundant stop           |
      | remains active | asks ScreenCaptureKit to stop once |

  @LUB-1087.57 @Integration
  Scenario Outline: Retire a capture before its start completes
    Given a screen capture is waiting for startup
    When the operator <change> and the pending start <result>
    Then the Workspace <action>
    And the requested change completes without publishing a stale frame or reporting a stop error

    Examples:
      | change               | result   | action                         |
      | closes the Workspace | succeeds | stops the original stream once |
      | closes the Workspace | fails    | skips the stop                 |
      | replaces the source  | succeeds | stops the original stream once |
      | replaces the source  | fails    | skips the stop                 |

  @LUB-1087.58 @UIComponent
  Scenario Outline: Close a Workspace while a screen selection is pending
    Given a pending <request> and an unfinished inference
    When the Workspace accepts Close and the picker returns <result> before inference finishes
    Then the reply cannot start a capture or raise an alert
    And runtime cleanup stops any existing capture once

    Examples:
      | request           | result      |
      | initial selection | a selection |
      | initial selection | an error    |
      | change of content | a selection |
      | change of content | an error    |

  @LUB-1087.59 @UIComponent
  Scenario: Reject Close during a screen selection
    Given output is active and a screen selection is pending
    When the Workspace rejects Close
    Then the selection remains active until the picker replies

  @LUB-1087.60 @Integration
  Scenario: Close and reopen all windows of a shared application
    Given both Canvases have access to the last complete screen image
    When ScreenCaptureKit reports an inactive stream without a blank frame
    Then the Workspace clears the image and its resolution and reports unavailable content
    And complete frames delivered while inactive cannot restore the image
    And after activation the next complete frame restores the image on the same stream

  @LUB-1087.61 @UIComponent
  Scenario: Cancel a retry after the first content selection fails
    Given the picker failed and the Workspace reported the selection error once
    When the operator retries and cancels the picker
    Then the component remains unselected and the previous selection error clears
    And the failure never appears as a Content issue or a second alert

  @LUB-1087.62 @UIComponent
  Scenario: Keep an unresolved capture issue while retrying
    Given a screen stream has failed and its issue is visible in Content
    When the operator selects content again and the picker fails or is cancelled
    Then Content keeps the same issue throughout the attempt without announcing it again
    And a new selection keeps the issue visible until the replacement stream starts

  @LUB-1087.63 @UIComponent
  Scenario: Inspect both capture and selection errors
    Given the screen stream failed and the next selection also failed
    When the operator opens the screen Inspector
    Then the Inspector exposes both failure messages to VoiceOver

  @LUB-1087.64 @Integration
  Scenario Outline: Preserve a replacement request across a stream failure
    Given an active screen and a request to change its content
    When the original stream fails <order>
    Then the Workspace <result>
    And only a local failure requires an explicit stop of the old stream

    Examples:
      | order                             | result                                      |
      | before the user chooses a target  | accepts the selection and starts the target |
      | after the picker reports an error | keeps the capture and selection errors      |

  @LUB-1087.65 @Integration
  Scenario: Apply a system stop during capture settings changes
    Given a screen is shared with or without a pending change of target
    When the user stops sharing in macOS while size and cursor changes are applied
    Then the previous selection cannot restart and the pending reply is ignored
    And a fresh selection uses the new size and cursor settings

  @LUB-1087.66 @Integration
  Scenario: Stop sharing after a local error with a picker open
    Given a local error has retired the current screen while the picker is open
    When the user stops sharing in macOS before cleanup finishes
    Then the pending reply cannot start a new capture
    And the screen returns to the unselected state

  @LUB-1087.67 @Integration
  Scenario: Show an image from the first sample of a static window
    Given the active stream starts with a valid image at the requested size
    When the next samples are idle
    Then the first image remains available without waiting for another update
    And a sample from an inactive stream or a transitional surface cannot replace it

  @LUB-1087.68 @Integration
  Scenario: Drain an ended stream before closing or replacing it
    Given macOS has ended a starting or running stream with local work pending
    When the Workspace closes or a new selection replaces the stream
    Then that operation waits for resizing and queued samples to drain
    And the stream receives no second stop request

  @LUB-1087.69 @UIComponent
  Scenario: Leave a screen Inspector open across an ID change
    Given the screen Inspector is open
    When a reload reuses its ID for a different kind of component and output stops
    Then the Inspector reports the missing item without layer controls or Delete
    And restoring the screen restores its controls

  @LUB-1087.70 @UIComponent
  Scenario: Resize a live Custom screen after a reload changes its dimensions
    Given output is using a 960 by 540 screen on a 1920 by 1080 Canvas
    When a reload sets the same screen to 1920 by 1080
    Then the selection outline still covers 960 by 540 pixels
    And resizing to 720 by 405 saves a scale of 0.75 on each axis
    And when capture stops the outline uses the configured dimensions at that scale
