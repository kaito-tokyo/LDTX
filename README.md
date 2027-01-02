<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# LDTX

LDTX lets users build a custom screen and send it to a live stream. That
custom screen is called a **Program**. LDTX also provides the **Program
Editor** for building user-defined Programs.

**A Program on LDTX can:**
- Output an input device or screen capture
- Place shapes, text, and images on it
- Remove the background from your portrait

## Screen Capture Video

Under **Video Components**, add **Screen Capture Video**, choose whether
to show the cursor and add the component to the Program's Video Layers.
Save the Workspace, then click **Select Content…** in the Inspector and
choose a display, window or application. Capture is video only. Choose
content again each time you open the Workspace.

**Capture Size** controls the input shared by both Canvases.

- **Auto** (default) follows the target's backing pixels as windows resize
  or change display scale. Odd dimensions round up to even pixels for NV12.
  Choose a window to follow its bounds. An application captured within a
  display can occupy the full display surface.
- **Custom** requests a fixed size from ScreenCaptureKit. Enter positive
  even pixel dimensions. Switching to Custom starts at 1920 × 1080.

**Resolution** shows the current buffer size or a dash without a frame.
Both modes allow independent placement, cropping, scaling and overlap on
each Canvas. Unit scale uses the capture dimensions and clips at Canvas
edges. Older Direct components open in Auto at unit scale.

At 1.0 scale on both axes, each Canvas automatically copies screen pixels
directly when both position coordinates and all crop edges fall on even
pixels. This preserves the captured luma and chroma without resampling
when the screens use the same chroma location. If aligned screens use
different locations, LDTX adjusts only the mismatched chroma samples.
Other placements use the regular sampler. LDTX leaves the layer settings
unchanged when the window resizes or the sampling method changes.

**Change Content…** keeps the current capture live while you choose another
source. Cancelling leaves it live. Use **Stop Capture** to clear the layer
without stopping Program output. Hiding the layer leaves capture running.
Removing the component in the editor stops capture immediately, including
through Undo or Redo. If you restore the component, choose its content again.
If another app removes the component during output, reloading the Workspace
keeps the current capture and its last layer order, visibility, crop and
placement on each Canvas. This also applies when a different component takes
the screen's ID. LDTX ignores pending picker responses for the removed screen.
When output ends, LDTX stops the capture if the saved component is gone.
If capture fails, the Issues list in Content identifies the screen input
and VoiceOver announces the error. Select the issue to find the component
while it remains in the Sidebar. The issue clears when capture recovers
or the input leaves both the editor and output.

The Inspector always shows **Refresh Rate** and **Capture Quality**. Both
show a dash until a stream is running. LDTX selects the mode automatically
using the display and the saved Canvas frame rate. Changing the display rate
or saving a different Canvas rate updates the mode without a new selection.

| Capture Quality | What it does |
| --- | --- |
| Optimal | Selects regular frames when the display rate is a whole multiple of the Canvas rate. |
| Scheduled | Times the selection for a faster display with a fractional ratio, such as 50 Hz at 30 fps. |
| Buffered | Holds up to two frames at 50 or 59.94 Hz with a 60 fps Canvas. This adds about one frame of latency to reduce dropped updates. |
| Best Effort | Uses the latest available frame for variable, unknown or other slower display rates. |

The mode describes how frames are selected. If the source updates less
often than the Canvas, some frames will repeat. For an independent window
on a multi-display Mac, the refresh rate may be **Unknown**.

## Dynamic Text

Workspace edits support **Edit → Undo / Redo** and **Command-Z / Shift-Command-Z**
while output is idle. Macro text and variable edits share Workspace's history.

Add **Dynamic Text** under **Video Components**, then enter text and use
the text editor's **Insert Variable** context menu to insert a Vision's OCR text,
classification label, confidence, or live transcript. Save the Workspace to apply the component to preview and output.
Variable values update automatically as Vision results arrive. Variables appear
as inline chips; click one to choose a replacement or remove it. Arrow keys,
selection, and deletion use the native text editor; Undo/Redo uses Workspace's
history. RTFD copying preserves formatting and variable attachments; RTF and
plain-text export represent variables as `{{id/sel}}`. Ordinary pasted text stays
literal. Missing variables render empty and retain their references for editing.
Unicode and multiline text are supported. Content is stored exclusively as valid
RTFD bytes in `rtfd_document`; earlier XML and token documents are unsupported.
See [Dynamic Text persistence](Sources/LDTXRichText/docs/dynamic-text.md) for the format details.
Width and height are relative to the Landscape Canvas; layer transforms control
placement. Text wraps at its authored font sizes and clips to this extent,
using a transparent background.

## Starting and stopping output

Confirm **Start Output**, **Pause Output**, **Resume Output** or **Stop Output**
in the Workspace window, including when using a Stream Deck. For Twitch Enhanced
Broadcasting and Dual Format, the stream plan serves as the start confirmation.
Pausing finishes the current recording and disconnects live streams. Resuming
starts a new session.

If you change the output settings, a selected stream key or the recording
folder during confirmation or startup, LDTX asks you to review the destinations
and start or resume again. This includes changes to Twitch's Bandwidth Test
setting. Changing the default recording folder has no effect when the
Workspace has its own folder or no Canvas will record.

LDTX asks macOS to keep the display and system awake during output.
If you lock the Mac, screen capture may briefly go black or repeat frames.
Recording and streaming continue through frame rate changes.

## VoiceOver

Choose **Output → Show Output Status** to inspect the active Workspace without
starting or stopping output. You can also hear its state by moving to the
Start, Pause, or Resume Output button. Connection states describe what LDTX
is sending. Check the streaming service to confirm reception.

The **Output** menu lists **Start Output**, **Pause Output**, **Resume Output**
and **Stop Output** separately. Each command is available from the menu
without a shortcut. To assign a key combination, choose LDTX in
[macOS App Shortcuts](https://support.apple.com/guide/mac-help/mchlp2271/mac)
and enter the exact menu title, for example `Output->Show Output Status`.

- Open a Workspace pop-up button to choose a value. The **Set** actions in
  VoiceOver’s Actions menu offer the same choices. Locked controls retain
  their current values and omit change actions.
- Open **Edit Programs** to rename or delete a Program. Save the Workspace
  after creating a video component before adding it to a Program.
- Select a video layer and use the four move buttons to change its position
  in the stack. Its **Hide** checkbox changes visibility.
- Activate a peak meter to hear its channel and current level without changing
  the volume. Activate it again or use **Read** to repeat the measurement,
  including any clipping risk detected in the last two seconds.
- In Record Player, enter a time or choose **Use Current Time**, enter a note
  and choose **Add Marker**. Select a marker to hear its time and note. Choose
  **Delete Marker…** to review the deletion before confirming or cancelling.

## Screenshots

The Workspace toolbar and Stream Deck share Stop Output, Start/Pause Output,
Capture Screenshot(s), and Show Recording in Finder actions. Sidebar and Inspector
toggles remain toolbar-only editing controls; the Inspector toggle is the only
item on the trailing side of the toolbar.

After screenshots are saved, LDTX requests notification permission on first use
and sends one silent macOS notification per capture, with the Landscape Program
screenshot attached as its image preview when available and the capture timestamp
as its body. Click the notification to
select the saved images in Finder. Denying notifications does not prevent saving;
notification display follows macOS notification settings and Focus. Both toolbar
and Stream Deck captures use OS notifications without a result popover.

Screenshot conversion, JPEG encoding, and file writes run on a serialized background
queue after the current frames and destinations are captured. One active capture
and one waiting capture are allowed per Workspace; further requests report that
saving is busy. Completion notifications follow successful writes. A failure in
either the global save or the recording-package copy rolls back that capture set.
Package copies require active recording with an accepted video frame. Pause and
Stop close package-copy admission and wait for this session's accepted package
copies before finalizing. Closing a Workspace waits for all of its accepted
captures. Save errors that finish during closing are retained for application-level
error presentation. Global screenshots remain available in every output state.

## Manual OCR

Recordings save Vision results as JSON without storing the analyzed frames.

Select an OCR Vision and choose **Run** in its **Recognition Result** section.
Run uses the last successfully saved configuration and remains available during
local recording while configuration editing is locked. Repeated requests for the
same OCR are ignored while it is running. Results and errors appear in the
Inspector; successful results also update Dynamic Text variables and use the
existing recording-package archive when the same recording is still active.
Save new OCR Visions before running them.

## Manual Scene Detection

Select a Scene Detector Vision and choose **Run** in its **Inference** section.
Run requires a saved Workspace whose saved Vision has a model and a sized input
video. The classification result or error appears in the same section.

## Live Transcription

Add a **Live Transcription** Vision and choose one of the Workspace's Audio Input
Devices. Once the Workspace is saved, its speech is transcribed on this Mac and
published to the Vision's text variable for Dynamic Text. Words appear as soon as
they are heard and are corrected when each sentence is finalized, usually within
half a second after speech ends. The variable holds the most recent characters, 60 by
default. Choose the model and language in the Inspector: Speech Transcriber
corrects text less often, and Dictation Transcriber shows each word sooner. The
system downloads the language model on first use.

## Clock

Clock uses **Font Size** in Landscape Canvas pixels (48 by default for new
components). The same pixel size applies on the Portrait Canvas. The renderer
derives a stable text extent from the bundled font metrics and the enabled date
and time fields; layer Scale X/Y scale the resulting image.

The Clock inspector supports up to two text outlines in back-to-front order,
with opacity-aware colors and widths in output Canvas pixels. Add or remove an
outline in **Text Outlines**. New widths must be between 0 and 64 pixels,
including zero. Invalid editing drafts leave the last accepted width unchanged.
Older saved widths above 64 remain intact and display a rendering-limit notice;
the renderer continues to cap them at 64 pixels. Outline edits use Workspace
Undo/Redo and are disabled during output. Clock has a transparent background; its former
background-color fields are reserved and have no editor.

Clock's former `width` and `height` Protobuf fields are reserved. Older V4 Clocks
without `font_size` automatically import at 48 pixels. Unknown and reserved
protobuf fields are discarded when decoding. Reading does not rewrite the
package; the new font size is stored on the next save.

## Vision Programmer

Open **LDTX → Vision Programmer…** to train an LDTX Scene Detector. Choose a folder
containing one subfolder per class, set the maximum iteration count (25 by default),
then select **Start training**. Training uses Image Feature Print V2 with aspect-ratio-preserving
scale-to-fit, no augmentation, and a fixed 95% training / 5% validation split using
Create ML Components' `randomSplit`.
When training completes, the progress sheet closes and the standard file exporter
opens to save the `.mlpackage`.
For standalone testing, run the `LDTXVisionProgrammerApp` scheme in Xcode.

## Internal Framework Modules

This table lists the app's library modules. Corelibs targets are defined by
`Packages/LDTXCorelibs/Package.swift`; `LDTXCorelibs` and `LDTXFontRasterizer` are
dynamic SwiftPM products. Other modules are XcodeGen framework targets. The internal nanopb C target contains
message descriptors; Swift models copy to and from owned C messages. External libraries
remain SwiftPM dependencies.

| Module                     | Description                                                        |
| -------------------------- | ------------------------------------------------------------------ |
| LDTXApp                   | Application lifecycle, Workspace orchestration, UI, and output coordination. |
| LDTXAudioEngine            | Workspace-owned C++ HAL input, monitoring, timed mixing and PCM output. |
| LDTXBackgroundSegmentation | Background-removal model loading and compatibility checks.         |
| LDTXCapture                | AVCapture camera sources, services, and capture-session management. |
| LDTXDeviceRegistry         | Workspace device discovery using AVCapture cameras and Core Audio input UIDs. |
| LDTXFontRasterizer         | C-backed TrueType glyph rasterization used by runtime overlays.    |
| LDTXInternalProtocols      | Internal interfaces shared across optional feature boundaries.     |
| LDTXMP4                    | Segmented MP4 writing and audio/video sample normalization.        |
| LDTXCorelibs               | Shared values, Program definitions, bundle IO, and re-exported Swift messages. |
| LDTXMessages               | Swift Protobuf messages and copying codec. |
| LDTXNanopbGenerated        | Generated nanopb C message structures and descriptors. |
| LDTXWorkspaceAppletInterface | Workspace presentation and runtime-operation contracts. |
| LDTXProgramRendering       | Translation from Program definitions to renderable compositions.   |
| LDTXProgramRuntime         | Runtime services for preview, capture, recording, and streaming.   |
| LDTXRecordPlayerApplet      | Recording playback windows, pane UI, and marker persistence.       |
| LDTXRecording              | Media-track validation, playback composition, and remux.     |
| LDTXTaskQueue              | Workspace event sequencing and Session-scoped task flow.           |
| LDTXUtils                  | Command-line utilities shared by the LDTX helper tool.            |
| LDTXVariableMacro          | Variable Macro text editor and insertion UI.                      |
| LDTXRichText          | macOS RTFD persistence, variable attachment validation, and rich-text expansion. |
| LDTXVideoComposition       | Shared video composition model used by renderers and runtimes.     |
| LDTXVideoRendering         | Metal-backed video compositing, shader loading, and render output. |
| LDTXVisionProgrammerApplet | Vision Programmer windows and training UI. |
| LDTXVisionTraining | Scene detector training and Core ML model export using Create ML Components. |
| LDTXVision                 | On-device OCR and classical computer-vision processing.            |
| LDTXWorkspaceAppletModel    | Workspace app models and runtime configuration values.           |
| LDTXWorkspaceAppletStore    | Active Workspace bundle state and application preferences.       |
| LDTXWorkspaceAppletService  | Workspace runtime coordination and stateless feature services.   |
| LDTXWorkspaceAppletController | SwiftUI Workspace document connections and runtime lifecycle.         |
| LDTXWorkspaceAppletUI       | Observable Workspace document, SwiftUI interface, Metal bridges, and local app data. |
| LDTXYouTube                | YouTube Live API models and client.                                |
| LDTXYouTubeAuth            | Google OAuth authorization and token refresh for YouTube.          |
| LDTXRTMPS           | RTMPS and RTMP publishing and YouTube dual-output coordination. |

Linux-compatible modules are maintained under `Packages/LDTXCorelibs` and share one
SwiftPM manifest. XcodeGen consumes the local package product; see the [Corelibs build guide](project/docs/build.md#corelibs)
for Docker verification and test placement.

See [target dependencies](project/docs/target-dependencies.md) for the Workspace UI
contracts and the schema-independent nanopb runtime boundary.

See [`Packages/LDTXCorelibs/Sources/LDTXCorelibs/docs/ldtxrecord.md`](Packages/LDTXCorelibs/Sources/LDTXCorelibs/docs/ldtxrecord.md) for the stable recording-package
layout, MPEG-DASH timing model, and remux requirements.

See [`Sources/Apps/LDTXApp/docs/appkit-ui.md`](Sources/Apps/LDTXApp/docs/appkit-ui.md) for application and pane ownership,
and [`docs/ui-rules.md`](docs/ui-rules.md) for UI behavior rules.
See [`Sources/Apps/LDTXApp/docs/preview-accessibility.md`](Sources/Apps/LDTXApp/docs/preview-accessibility.md) for preview
image retrieval through the `AXImageData` accessibility attribute.

## Documentation

[`docs/design-principles.md`](docs/design-principles.md) and
[`docs/ui-rules.md`](docs/ui-rules.md) are the source of truth for
implementation, tests, and reviews across the project. Rules in a module's
`docs/` directory are the source of truth for that module. Apart from the two
project-wide documents, `docs/` holds only the repository-wide test policy
(`docs/testing.md`) and test classification (`docs/test-classification.md`),
the C++ style guides, the behavior contracts in `docs/behaviors/`, and the inputs of the
documentation site build (`_BUILD.mjs`, `_lib/`, `guides/`, `protos/`).
`docs/guides/` holds the user guides that the app links to. Other documentation
lives beside what it describes:

- Module documentation, including test requirements specific to one module,
  lives in a `docs/` directory beside the module's sources, such as
  `Sources/LDTXRTMPS/docs/` or
  `Packages/LDTXEnhancedRTMP/Sources/LDTXEnhancedRTMP/docs/`.
- Build, code generation, and dependency update procedures live in
  `project/docs/`.

`docs/behaviors/` is the project-wide catalogue of behavior contracts, numbered
in one LUB sequence across modules. It is not module design documentation: each
Feature names its primary module, but module design stays in that module's
`docs/` directory.

Place new documents according to this layout.
