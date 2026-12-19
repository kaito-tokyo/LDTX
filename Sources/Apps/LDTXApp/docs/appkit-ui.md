<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
SPDX-License-Identifier: Apache-2.0
-->

# Application and pane ownership

LDTXMain creates the public WorkspaceApplication subclass before invoking
`LDTXApp.main()`. `LDTXApp` is a SwiftUI `App`; its body directly declares
the Record Player and Workspace `DocumentGroup`s, `Settings`, and the Vision
Programmer `Window`. Applets provide documents, content Views, and their processing.
App initialization configures authentication storage.
DocumentGroup initializes and manages both Workspace and Record Player documents.
The App installs AppDelegate through NSApplicationDelegateAdaptor
to wait for output shutdown.
SwiftUI owns the main menu and Scene presentation.
The Record Player DocumentGroup is the first Scene and uses the
macOS 27 Document API, as does the Workspace DocumentGroup. SettingsRootView
provides settings content and VisionProgrammerView owns training state and processing. Vision Programmer
is suppressed as a default launch window in LDTXApp, but opens normally in the
standalone test app.

LDTXApp installs RecordPlayerCommands on the Record Player DocumentGroup,
WorkspaceCommands and TextFormattingCommands on the Workspace DocumentGroup, and
VisionProgrammerCommands on the Vision Programmer window. SwiftUI keeps every
Scene's commands in the main menu across windows and without an open document.
Standard Open and editing commands come from SwiftUI. VisionProgrammerWindow
defines the Vision Programmer window once for LDTXApp and the standalone app.

WorkspaceDocument conforms to the macOS 27 Document API. DocumentGroup owns
creation, opening, standard Save and Close commands, autosaving, restoration,
and the document window. New presents an untitled editable Workspace; saving
chooses its location through the standard document flow. Info.plist registers
its content type without an NSDocumentClass.
Save As and Duplicate use the standard DocumentGroup behavior. SwiftUI manages
document filenames and window titles; saving does not derive the stored Workspace
display name from its package filename. An explicitly edited display name is preserved.
The external ID is assigned before the first save. Output controls stay disabled
until a document location exists, and the output controller also requires a
persisted runtime snapshot before starting.

Document owns one editable Workspace value, its last canonical read, UI state,
and file persistence. AppDelegate strongly retains a WorkspaceAppletCoordinator
for each Document runtime UUID. That Coordinator constructs and owns the ProgramRuntime
pair, preview, capture, output, audio and Vision resources, references the Document,
and coordinates shutdown. WorkspaceDocumentContent retains its document connection
in State; that connection routes URLs and references the existing Coordinator.
The Applet defines WorkspaceAppletDelegate and its Environment key. The AppDelegate
implements that protocol in an extension. The application's existing adaptor instance
is explicitly injected on the Workspace DocumentGroup through
`.environment(\.workspaceAppletDelegate, appDelegate)`. The standard `@Entry`
property is Optional and defaults to nil, allowing SwiftUI's environment updates
to read the previous value while writing through its key path. Content unwraps
and requires the delegate in its installed `.task`, before requesting runtime
resources; initialization does not read the environment. Component tests may
supply a fake delegate. No NSApplication delegate cast or injection relay is used.
WorkspaceDocumentContent places the UI views directly and connects their toolbar,
error reporting and lifecycle. Input Views supply their environment UndoManager
to synchronous document editing operations. There is no intermediate Scene or
RootView, and no separate view-state or presentation model.
UI views read WorkspaceDocument directly. WorkspaceAppletCoordinator owns manual
inference tasks; isInferring, isClosed, results, failures, and queued operation
errors are observable Document facts. The alert owns its current error in
State, and the screenshot button owns its popover result in State. The
NavigationSplitView in WorkspaceLayout owns pane widths; WorkspaceContentPane
owns its preview height and canvas tab. Reconstructing views preserves those
SwiftUI State values and injected runtimes. The preview height uses
WorkspaceDivider.
The runtime controller holds the framework's window weakly and does not replace
its delegate or install its own restoration policy. Window closure finalizes
output and tears down capture, audio, Vision, and preview resources asynchronously.
View disappearance and connection release do not shut down the Coordinator.
A registered Coordinator retains its Document through cleanup. Close and Quit
explicitly drain it; Document deinitialization is not the lifetime boundary.
A small NSViewRepresentable obtains
the framework-owned window from PairedProgramPreview and installs a document
action responder that prevents Revert and Browse Versions during output.
The connection also routes the standard close button action (including Command-W)
through an asynchronous NSDocument activity. Its continuation invokes the original
action inside `continueActivity`, so AppKit's nested save/close serialization does
not synchronously block the executor needed by SwiftUI's save completion.
Save and Save As enter the same asynchronous activity mechanism through the
document action responder. Their activities remain open until the standard
NSDocument save delegate reports completion, including failure or cancellation;
returning from the save action is not sufficient. This keeps repeated saves and
closure ordered without letting a later command synchronously acquire file access
while SwiftUI is still finishing the preceding write.
AppKit's document-action lookup can select the SwiftUI document before the
window's custom responder. WorkspaceApplication therefore resolves nil-target
Save and Save As actions to the matching Workspace responder and explicitly
dispatches them there. Explicit targets and other document types retain their
standard routing. Native-menu regression cases verify both target resolution
and actual arrival at the asynchronous save coordinator.
AppKit retains ownership of save confirmation and failure handling. Disconnecting
restores the original button target and action.

`Tools/Regression/workspace-save-close.sh` runs the real macOS 27 SwiftUI save
bridge in disposable processes with delayed writes, repeated saves and write
failure, Save As cancellation, and retry after acknowledging a save error.
It checks event-loop responsiveness, closure or unsaved-content
retention, and the disk contents. `--baseline` bypasses the production activity
coordination and requires the watchdog to detect the original hang. Component
tests separately exercise the production Workspace snapshots, safe bundle IO,
close-action restoration, and queued saves. No running LDTX Workspace is used.
Quit is also checked with pending saves, multiple documents, cancellation of
standard document confirmation, and save failure. `--quit` runs just these
termination cases. The baseline includes the original pending-save Quit hang.
`--menu` launches a separate, uniquely identified test app through LaunchServices
and exercises the actual File > Close item and Command-W key equivalent. It
checks the generated `performClose:` action, nil target, responder resolution to
the test window, and dispatch through the close button's existing target. These
cases are also included in the default run and the unprotected baseline.
They require a GUI login session; only the isolated probe is activated.
The quit-cancellation case asserts that no save or write preceded Quit, that the
cancelled panel appeared after Quit was requested, and that no sheet/modal panel
or pending save remains after cancellation.

WorkspaceApplication overrides the public `terminate` entry point to await
pending save requests and asynchronous NSDocument activity barriers for every
open document. Requests made while waiting are coalesced. The save generation
and document inventory are rechecked before proceeding, so new saves or windows
are included. Barriers are released before calling `super.terminate`; no document
activity is held during standard confirmation or another document's wait.
The gate hands standard termination to the main RunLoop, outside both its Swift
Task and the main dispatch queue. This lets a delegate's MainActor shutdown task
run while AppKit waits for its asynchronous termination reply. The handoff
rechecks save generation and document inventory and coalesces repeated Quit
requests until that check completes.
SwiftUI performs its document review before calling the adapted application
delegate, so placing this wait only in AppDelegate would be too late. Creating
the subclass before SwiftUI starts is necessary; NSPrincipalClass alone does not
select the application instance created by SwiftUI. The gate does not decide
whether documents should be saved or discarded and does not issue termination
replies; standard review owns save confirmation, cancellation and write errors.

The SwiftUI App installs its application-owned AppDelegate through
`NSApplicationDelegateAdaptor`. AppDelegate delegates asynchronous Workspace
termination to `WorkspaceApplicationTermination`.
Quit returns `terminateLater` while any Workspace controller is alive or its
shutdown is running, and replies only after all controllers finish. This includes
controllers whose windows have already closed. Shutdown failures are retained
until they can be presented before cancelling termination; another Quit may then
proceed. Standard document save confirmation remains owned by SwiftUI.
The ordinary-close presentation acknowledges its queued shutdown failure. The
termination policy exposes its pending state synchronously when it returns
`terminateLater`, so even a close failure delivered before the shutdown task
starts belongs to termination and can cancel Quit.

User edits synchronously update the Document's single Workspace value and
register the previous value with the standard UndoManager passed from the input
View's environment. No asynchronous manager connection is required. Undo
restoration uses that same operation to register Redo. Editing Bindings enter
this operation with the same manager; read-only content projections cannot bypass it.
Standard event grouping remains owned by UndoManager; one Binding assignment is
not necessarily a separate user-visible Undo step. The connection
has no asynchronous edit observer or Undo baseline. UI selections and runtime
results are not undoable. Undo/Redo commands remain disabled during output.

Reader and Writer use WorkspaceV4Bundle snapshots. Reader applies loaded values
directly without Undo. Snapshot capture returns the current value without changing
model or persisted state. Writer validates and writes its supplied snapshot and
destination. Failed writes retain editable content. The connection tracks only
URL routing and runtime lifetime. WorkspaceAppletCoordinator independently observes loaded content, URL,
canonical modification metadata and output state to read and adopt persisted
runtime content while idle. Adoption is deferred during output. It compares the
canonical package against the persisted baseline and modification metadata rather
than the runtime projection with live preferences. Confirming unchanged persisted
content does not publish another Document mutation, so later edits cannot cause
an adoption loop.

UI receives the document explicitly as a weak WorkspaceDocumentContext whose
fileURL is supplied by URLDocumentConfiguration. No document environment box is
used. Applet-local state uses the transient URL until the framework assigns a
formal URL. URL changes copy local state and update persistence routing. The
AppDelegate aggregates the Dock badge from its registered WorkspaceAppletCoordinators
and keeps it active while any registered Workspace has active output.

The Workspace sidebar owns one SwiftUI `.sheet(item:)` presentation for adding
input devices, video components, and OCR or Create ML image-classification visions. The window injects its device
registry and app-local data. Form drafts do not change the document until Add
validates a live document, the current output state, name, and input references.
Missing documents disable Sidebar additions, and submission rechecks document
availability so an already-open sheet cannot add resources after release. Add
selects the new resource in the inspector without placing it in a Program or saving the
Workspace automatically. Physical-device assignments remain app-local. Content
has no duplicate input, component, or Vision creation controls; its Add Video
Layer menus place existing resources into the selected Program.

The Content pane implementation is organized by feature under
`Sources/Applets/Workspace/UI/Content`: Audio, VideoLayers, and Preview.
WorkspaceContentPane is a SwiftUI View with a draggable preview divider and a
ScrollView containing SwiftUI audio and video-layer editors. NSViewRepresentable
embeds only the retained Metal preview surface inside PairedProgramPreview.
Audio meters are layer-backed AppKit views updated by their own display link.
MasterVolumeEditor and AudioMixEditor remain visible above the Landscape Video
Layers and Portrait Video Layers choices. Both canvas editors retain their local
drafts when switching tabs. SwiftUI observes the shared WorkspaceDocument.
Reducing the lower pane height scrolls all editors together.
Output and canvas settings, including their supporting types and helpers, live
under `Sources/Applets/Workspace/UI/Inspector`. Physical-device assignment is
owned by the video and audio input Inspectors, which share
WorkspacePhysicalDeviceField for selecting, clearing, and refreshing devices.

WorkspaceLayout presents a NavigationSplitView whose sidebar column is the
Sidebar and whose detail column is the Content with the Inspector as an
`.inspector` column. Window-local pane visibility binds to the split view in
both directions; see the side pane rule in [UI Rules](../../../../docs/ui-rules.md).
WorkspaceDocument exposes shared UI and runtime state. Window attachment uses the preview bridge;
DocumentGroup owns the window and SwiftUI installs the toolbar directly.
Record Player lives under Sources/Applets/RecordPlayer in the
LDTXRecordPlayerApplet module. Its small implementation uses a flat directory.
RecordPlayerDocument conforms to SwiftUI's macOS 27 Document API and is
Observable. Its URLDocumentConfiguration supplies the recording location, and
the Document owns in-memory marker edits and the playback model. DocumentGroup
opens existing recordings with allowCreating set to false and creates their
SwiftUI roots directly, without a custom WindowController. The root uses
NavigationSplitView, an inspector, a toolbar,
and alerts. VideoPlayer supplies playback controls; marker navigation performs
exact seeks through the Document-owned model. Inspector commands use the focused
SwiftUI binding rather than finding a WindowController. Document release stops
playback; rebuilding the UI does not stop or recreate the playback model.
Marker additions, replacements and deletions register undo actions with the document's
environment UndoManager. DocumentGroup manages saving and autosaving using
SwiftUI's standard document commands.
Markers are auxiliary information without strict conflict detection. A coordinated
save atomically writes individual marker files, then reads the disk contents under
the same coordination. The Writer uses the coordinated staging package supplied
by DocumentGroup and does not start a nested file-coordination operation.
Deletion requests carry in-memory tokens. The Writer compares them with SwiftUI's
previous successfully written snapshot, so an acknowledged deletion is not
replayed against an externally recreated filename. Undo followed by Redo creates
a fresh deletion token; a failed write does not acknowledge a token.
Deletions resolve disk filenames by canonical timestamp, so filename reconciliation
during a previous save does not leave a marker behind.
Subsequent reader snapshots update the observable marker
list while preserving edits made since the previous snapshot. Disk-only
markers and unknown files remain intact; media and required metadata are untouched.
There is no baseline comparison, whole-directory replacement, or rollback. A failed
write or reread preserves the document's edits and change state for retry, even if
some files were already written. Timestamp identity uses millisecond precision and
reuses the first existing filename in filename order. Other same-time files remain
untouched. Existing empty notes can be saved; new empty notes are rejected.
Deletion requires a separate confirmation and updates only the in-memory marker
list. Undo restores the removed marker; Redo removes it again. The captured save
snapshot includes explicit deleted filenames, and Writer removes only those files
from its coordinated staging copy. Other pending edits and externally added
markers are retained. Missing files count as deleted. Active recordings reject writes.
The reader and writer perform URL-based I/O off the main actor. The writer
requires an existing valid recording package at its destination. DocumentGroup
prepares and replaces the staging package; the writer updates only marker files.
The applet Commands do not replace the standard Close, Save, or related document commands.
SwiftUI owns window closing, document presentation, and restoration. Playback
stops when the Document is released; UI disappearance alone does not stop it.

Document captures protobuf documents on the main actor and copies chosen
models into its model cache outside the package, so the snapshot does not
depend on the package being saved or on files that may change later.
The DocumentWriter validates the snapshot off the main actor before writing. It writes a
complete package from the snapshot alone, copying native model files and package directories
under their assigned IDs, and performs package I/O off the main actor at DocumentGroup's
coordinated destination without nesting a file coordinator or reading that destination. Past
models are written because the snapshot retains them; files outside the format are not carried
over. Save failure leaves the current edits intact.
Snapshots exclude edits made after their capture.

Writing the staging package alone does not update runtime definitions. After
URLDocumentConfiguration reports a committed URL/modification date, WorkspaceAppletCoordinator
reads the formal package independently and adopts that
persisted Definition for ProgramRuntime and Vision. Newer edits and model
selections remain pending. Preferences can reach the runtime immediately.
External Reader snapshots overwrite the editing documents through the full
synchronization mode. The runtime independently adopts the on-disk Definition
when its execution state permits that update.

Invalid content prevents snapshot confirmation. The framework
handles its normal unsaved-change review; pane visibility does not own runtime
lifetime. Output uses the last successfully persisted Definition and requires a
formal document URL.

Workspace requests a 240-point sidebar, a content width of at least 320 points,
and a 320-point inspector. SwiftUI manages pane layout and resizing;
the inspector width ranges from 240 to 480 points. Toolbar buttons update
window-local sidebar visibility and the Store's inspector visibility.
Hiding a side pane preserves its last expanded width. Divider gestures and
accessibility adjustments update these window-local widths without touching the document.
The minimum window width includes only visible panes: 320 points for Content
plus the current widths of the Sidebar (at least 200) and the Inspector (at
least 240). WorkspaceLayout measures the side panes and applies the minimum to
the whole split view rather than to a column.
The Sidebar and Inspector stay mounted at zero visible width while collapsed,
retaining local editing drafts, scroll state, and task results without accepting interaction.

WorkspaceAppletCoordinator constructs the Landscape and Portrait ProgramRuntimes,
their shared capture coordinator and Workspace clock, and a Program preview
`MTKView` when AppDelegate first resolves the Document's non-persisted runtime
UUID. AppDelegate reuses the
same Coordinator for subsequent requests, including View reconstruction. The
Coordinator passes the view to `ProgramCanvasPairedPreview` for layout and input.
Shutdown pauses and disconnects drawing before stopping runtime resources, then
detaches the view and removes the AppDelegate registration. Component tests and
Xcode previews construct their own dependencies. A
`ProgramPairPreviewRenderer` supplied as its delegate reads the latest
`ProgramFrame` from the Landscape and Portrait runtimes and draws the 16:9 and
9:16 images at equal height into the drawable. The four-pixel gap is transparent
so the pane's background shows through; the drawable uses linear
`BGRA8Unorm`.

Menus and toolbars route commands to their owning window. Workspace restoration
uses DocumentGroup's document reopening and window restoration. Workspace
Inspector selection starts at nil and is neither encoded nor restored; the former
versioned selection key is ignored. SwiftUI owns column layout; preview height is
stored separately in application preferences.

Run `LDTXAppUIComponentTests` for directly constructed component, document lifecycle, saving, window, sheet, observation, and meter tests. These share a serialized MainActor parent suite and one Document Controller in a hostless AppKit test process. The suite can host SwiftUI views directly in `NSWindow` instances without launching the application or automating system menus and dialogs. Tests that need the signed application host's entitlements remain isolated in `LDTXAppHostedTests`. Generate project changes with XcodeGen and run builds and tests outside the sandbox.

## Source folders

XcodeGen source roots under `Sources` use `syncedFolder`. Intermediate groups
preserve the Sources and Applets hierarchy. Sources/LDTX* folders and each applet
folder are synchronized roots; Workspace subdirectories are discovered inside
one Workspace root rather than registered as separate navigator groups.

Workspace retains its existing module boundaries because lower-level frameworks
also consume its model. Each Workspace target includes only its own Controller,
Model, Service, Store, or UI subdirectory. Workspace has no Interface umbrella
module: consumers import their dependencies directly. Shared state enums live
in Model; runtime protocols and Program resolution live in Service. XcodeGen generates the
per-target membership exceptions, so a source compiles in one Xcode target.
Adding or removing Workspace files requires regenerating the project to update
these exceptions. Corelibs are defined by `Packages/LDTXCorelibs/Package.swift`; CLI entrypoints remain XcodeGen-managed.

XcodeGen 2.46 does not generate synchronized-folder public-header visibility
exceptions. The AudioEngine and FontRasterizer public headers therefore retain
explicit header entries in virtual Public Headers groups, excluded from automatic
folder membership. Internal headers remain filesystem-visible compile dependencies.
Fonts and licenses live under Resources/LDTX/Fonts/NotoSans, outside source roots,
with their existing bundle copy destinations preserved.

Record Player panes and the playback model do not cache the document location.
The model uses the shared weak DocumentReference to read fileURL at the start of
an asset load. Existing playback resources remain alive across external moves;
subsequent canvas loads use the current document URL. DocumentGroup manages document
access, without a separate security-scope lifetime or application move observer.
Marker identity is a package-relative filename, never an absolute URL. Save
writes the in-memory snapshot at the URL supplied to the DocumentWriter without
deleting unknown files. Successful Reader snapshots always replace marker contents and discard
unsaved additions, deletions, and note edits, including during the standard Revert operation.
Access failures preserve
pending marker edits and are reported through the existing error paths.

RecordPlayerDocument is observable and is the sole owner of marker contents.
Player panes observe its markers through an explicitly supplied weak Document reference; playback
models contain no marker copies or editing callbacks. Marker edits enter through
the document methods, which register marker editing with the UndoManager supplied
by DocumentGroup. Lifecycle bookkeeping is excluded from Observation.
Missing documents disable marker actions. Save synchronization and in-memory
deletion clear selections whose marker filenames no longer exist.

Physical input assignments are app-wide and keyed only by InputDevice internalID.
WorkspaceAppletData owns the observable dictionary and stores it as a binary plist
under tokyo.kaito.ldtx.input-device-assignments.v1. Same IDs share assignments across
workspaces; nil removes an assignment. Closing a document or deleting an input does
not remove its stored assignment. The map is deliberately not scoped per Workspace:
the generator gives every internal ID a millisecond no other ID of the app uses, so
IDs of different Workspaces practically never meet, and a copied package shares its
original's assignments because it means the same devices on the same Mac. Entries
outlive a deleted input so that undoing the deletion restores its assignment.
Legacy URL-keyed device assignments are ignored and require reselection; the remaining WorkspaceLocalState fields are retained.
UI bindings access the assignment API without a document URL. Runtime projections
and recording sessions receive an explicit assignment provider or snapshot. Each
window observes shared changes and updates program runtimes, physical captures,
and audio monitoring, cancelling its observer during shutdown. Program selection,
monitor selection and YouTube selection remain path-keyed;
relocation cleanup for those fields is a separate change. Landscape and Portrait
master volumes are independent; audio Mute and mix membership are Workspace-wide. There is no mix
synchronization setting between the canvases.

WorkspaceDocumentContent connects the UI toolbar with SwiftUI ToolbarContent and the
toolbar modifier. Output state updates labels, images, and enabled state.
The toolbar has no Apply item, Inspector title, or Run Inference item; its trailing
side holds only the Inspector toggle. Sidebar and Inspector actions
update the SwiftUI visibility bindings. SwiftUI owns native toolbar presentation.

Editors commit representable values through WorkspaceDocument editing operations. OCR ROI
uses the same bound RegionOfInterestEditor as Scene Detector ROI. Master-volume
and transform fields write numeric values as they change; incomplete numeric text
remains local to the control. There is no separate WorkspaceEditingState, Apply,
or window-wide Submit. Inspector, Program, and tab selection are not gated by
pending drafts. Saving validates the authoritative documents and preserves edits
on failure; Definition changes reach execution only after persistence succeeds.

Toolbar controls project the V4 recording session state. Pause drains
and finalizes the current output and leaves the session paused; the next Start
creates a new output session. Stop from paused returns to idle. Transition states
keep definition editing and output toolbar actions disabled, and finalization
failures remain visible. Pause state is not persisted in the Workspace package.

The Workspace Content pane uses SwiftUI for preview placement, gestures, audio
controls, canvas selection, and layer rows. `WorkspaceAppletCoordinator` owns the
`ProgramPairPreviewRenderer`, which reads the same Program runtimes used for
output. `ProgramCanvasPairedPreview` receives its Metal device and delegate,
centers a fixed 16:9 plus 9:16 pair with 12-point padding, and shows black when
frames are absent. It uses a standard `MTKView` with automatic drawable resizing.
Xcode previews use a dedicated delegate under `Content/XcodeHelpers` to draw
black canvases separated by a gray gap. Those previews pause the timed draw loop
and redraw on display invalidation without starting Program runtimes.
Preview clicks and accessibility actions update the window's transient
`isPortraitAudio` selection without changing document contents.

The preview starts at 280 points. A SwiftUI drag gesture changes its height,
and an accessibility adjustment changes it in 20-point increments. The height
is clamped to the available space without overwriting the requested height
during window resizing. The editors absorb the remaining space and scroll.
WorkspaceContentLayout saves the requested height to application preferences
under `WorkspaceContentPane.<externalID>.previewHeight`; the document's external
ID keeps it stable across renaming. Repeated configuration does not reset a drag.
The content View observes external ID changes and restores the corresponding
height when a Reader snapshot replaces the initially generated ID.
When the new height key is absent, the first frame in the legacy AppKit
`NSSplitView Subview Frames WorkspaceContentPane.<externalID>` array supplies
the height. A finite nonnegative height is copied once into the new key;
existing new values take precedence and the old preference remains untouched.
Divider configuration is not stored in the Workspace package.
Shutdown pauses the MTKView, detaches its delegate,
and stops the renderer before shutting down the runtimes.

### Dynamic reference selection

Workspace Sidebar selection starts at `nil` and is not restored by AppKit. Explicit user selection and resource-addition selection remain window-local.

Physical assignments and VFX/OCR inputs show their current value separately from a Change sheet. Each sheet owns an initially unselected draft and applies it only after checking availability and edit permissions. Cancel leaves the model untouched. Stream key assignments in the Output inspector are plain dropdowns bound to the saved assignment; see the UI rules. Unresolved or unavailable references remain visible without rewriting their saved IDs. Fixed enumerations retain their existing controls.

Monitor output selection is application-wide and belongs to SettingsRootView's
Audio tab. The current device is displayed separately from an initially
unselected candidate list. Selecting a candidate rechecks availability and
immediately persists it, without Apply or Cancel. System Default is an explicit candidate.
Device changes refresh the candidates without
rewriting the saved assignment. Discovery errors use the Settings Scene's
SwiftUI alert, with repeated failures suppressed until recovery. Workspace
editors expose monitor volume and input routing, not output-device selection.
Monitoring uses Workspace audio devices and their shared gains independently of
Program selection. It remains available with no Programs; Program master volume,
Mute and mix membership affect output mixes and meters, not monitor routing.

Screenshot capture results appear in a SwiftUI popover anchored to the
screenshot toolbar item. Successful captures show the saved Program image count
and the Landscape file icon and name; Portrait and VFX Source images remain saved but
are excluded from the popover. Clicking a file opens it in its default application;
dragging it provides a file URL for Finder or other destinations. Quick Look
generates the file icon asynchronously with `iconMode` enabled; the standard file
icon remains visible until a representation is available. Capture
failures show the error without modifying the output session's failure state.
Subsequent captures replace the message. Window closure closes the popover;
ordinary interaction dismissal and sizing are managed by SwiftUI.
Toolbar items are declared with SwiftUI ToolbarContent and project the current
Workspace state. SwiftUI installs the toolbar on the document window.

SettingsRootView's Output tab configures the application-wide screenshots folder,
defaulting to ~/Movies. Captures save there regardless of recording state and
also save identical images in the active local recording's Screenshots folder.
The toolbar folder action opens the global folder; the result counts images,
not duplicate copies. Recording and screenshots folder settings are independent.

YouTube RTMPS stream key configurations are application-wide and belong to
SettingsRootView's Stream Keys tab. AppDelegate reads them into the shared
WorkspaceAppletData in `applicationWillFinishLaunching`, before SwiftUI creates
any Workspace window; a failure is logged and reported again when an inspector
or the tab reloads. LDTXApp supplies the tab as the Workspace
Applet's YouTubeStreamKeySettingsView, because the configurations are stored
through the shared WorkspaceAppletData; the tab and every Output inspector
observe the same collection, so saved changes reach the inspector pickers
without reopening the Workspace. Add and Edit open a sheet holding a draft of
one configuration. Save trims surrounding whitespace, validates the fields,
rejects duplicate names and keys, rereads the Keychain collection and writes it
back. A failed save keeps the sheet open and shows the error; a Keychain read
failure blocks writing instead of replacing configurations that could not be
read. Delete asks for confirmation and saves immediately. Workspace assignments
to a deleted configuration remain saved and display as unavailable.
Twitch stream key configurations follow the same rules in the same tab, whose
StreamKeysSettingsView switches between the YouTube list and the Workspace
Applet's TwitchStreamKeySettingsView with a segmented control. The selected
list is stored under `StreamKeysSettingsService.defaultsKey`. Twitch has no
import; see [Twitch RTMPS output](../../../LDTXTwitchEnhancedBroadcasting/docs/twitch-rtmps.md).
Import from YouTube opens a sheet listing the authorized account's LiveStreams
and saves the chosen one immediately. LDTXApp supplies the importer, which owns
OAuth and the YouTube Live API; the Workspace UI sees only the
YouTubeStreamKeyImporter contract and holds no access token. Listing or
retrieval failures stay in the sheet, which suggests authorizing in the Account
tab.

The Output inspector keeps only each Workspace's Landscape and Portrait YouTube
stream key dropdowns and its Twitch stream key dropdown. Each lists None, the saved configurations and, for a saved ID
without a configuration, a disabled Unavailable item. A choice is applied only
while output is idle and after rereading the Keychain confirms it still exists.
Its Edit Stream Keys in Settings buttons store the service's list under
`StreamKeysSettingsService.defaultsKey` and the Stream Keys tab under
`ApplicationSettingsTab.defaultsKey`, which the Settings TabView uses
as its selection, and then calls SwiftUI's `openSettings`.

### Video layer editing belongs to Content

The Editor vertically arranges MasterVolumeEditor, AudioMixEditor, and the
Landscape/Portrait Video Layers choices. Each canvas uses SwiftUI rows and
empty-state labels.
VideoLayersEditor has no internal scroll view; the Content pane scrolls all
editors together.
Transforms remain in the layer rows. MasterVolumeEditor owns both master volumes
and monitor volume controls. AudioMixEditor owns one Workspace-wide Mute per source, local monitor controls, shown
as icon toggle buttons, and a level meter per source. Gain and mix membership live in
the source's Inspector (AudioSourceMixSection). It has no canvas selector. Tab selection starts at
Landscape, is window-local, and does not select an audio canvas or Sidebar item.

The Content pane embeds its retained MTKView with a Representable wrapper.
All editor controls and scrolling are SwiftUI. Only the name band is draggable;
drop tokens identify the editor instance, Program, and layer, rejecting foreign,
multiple, and stale drags.
Each layer operation copies the latest ProgramPreferences and updates the complete
value, preserving unrelated fields. Reordering submits the complete ID array and
must preserve the current membership. Tab and Program changes need no Submit;
Program changes discard incomplete local text. SwiftUI Observation updates editors
without an externally invoked `stop()`. Model and recording-folder selection use
SwiftUI file importers; numeric fields use SwiftUI TextField bindings.
Each audio meter updates its layers from a 15 fps display link while it is in a
window, without changing SwiftUI state; removing the view ends its updates.

### Program selection in the Inspector

The first entry in Sidebar's WORKSPACE section is Programs. Selecting it opens
an Inspector containing a standard vertical SwiftUI radio-group Picker.
Content contains only the fixed previews and tabbed editor; Program selection
has no reserved row, horizontal scrolling, or custom layout sizing.

The Program candidates are static entries in the Workspace definition. The
Picker uses matching optional `Int64` selection and tag values and reads the
resolved Program directly from model state. Its setter uses the existing
dispatcher; failed changes retain the model selection and report the error through
the Workspace standard error sheet. No independent selection state is kept. With an empty Program
array, the Inspector displays "No Program" instead of constructing a Picker.
The empty Content preview remains visible. Resolving a stale saved ID does not
rewrite it. Sidebar initially remains unselected.

The controller validates both canvas projections before updating the
Workspace-local selection. Selection leaves Sidebar and Inspector state alone.
Program changes are allowed during output, but not during start, pause, or stop.
Both existing runtimes and output audio mixes receive the selected Program's
configuration and preferences. Recording packages and publishing sessions stay
open across the change; output failures follow the normal finalization path.

Video layer tables always allow ordering, visibility, and transform editing,
including during output. Reordering uses the drag handle and is restricted to
a single layer from the same table. The table keeps
cell identity and incomplete transform text across ordinary model updates.

Each Video Component Inspector has separate Landscape and Portrait membership
Toggles and displays the selected Program name. Turning a Toggle on appends the
component to that canvas; turning it off removes the layer without deleting the
component or its saved preferences. The controls read current membership and
commit immediately through WorkspaceDocument. They are unavailable without
a Program or while output is active. Submission revalidates the Program,
component, and output state. Content retains ordering, visibility, and transform
editing; it has no membership management button or sheet.
WorkspaceDocument allows only permutations of existing video-layer arrays during
output and retains the latest accepted order as its protected definition.

Recording folder overrides are stored per Workspace in `WorkspaceAppletData` local
state. They are selected with SwiftUI `fileImporter` and are not part of the
Workspace definition. Recording uses the local override, then the application
default folder, then the built-in default.

## Workspace state and cross-layer operations

WorkspaceDocument is the Observable owner of the editable Workspace value and
UI/runtime status. WorkspaceAppletCoordinator receives that same instance.
Transient UI status may change directly. Persistent user edits use synchronous
document operations or editing Bindings, including coordinated multi-field edits. There is no separate UI Dispatcher.
The service does not reference runtime actions or assemble capture, rendering,
or output resources. UI owners receive runtime actions through weak providers.
Disconnected runtime operations that need a result report an explicit error.

Content Views receive the service and construct their editors where
they are used. MasterVolumeEditor and AudioMixEditor have no reference back to
their parent pane. Each VideoLayersEditor retains its row editing state and
connects edits directly to the Store. The window does not refresh or operate
individual editors. Initial rendering uses current state.
Content does not require a shutdown cascade. SwiftUI owns observation tracking;
each meter runs its display link only while its view is in a window.
Program Preview and runtime shutdown remain explicit, and runtime shutdown
disconnects the service's runtime actions before releasing resources.

## Validation before saving

Reader and Writer use WorkspaceBundleValidatorV4 in LDTXCorelibs/WorkspaceBundleFormat
as their content gate. Validation collects independent field-level issues,
including model resource references, into one error containing the diagnostic
array. Invalid values are rejected without normalization. The document framework
presents every diagnostic together; Snapshot capture itself does not validate.
A rejected save retains the edited model and leaves the existing package intact.

Transforms and hidden flags may remain for detached layers, as long as their
Video Components still exist. Their values remain subject to normal validation.
Workspace Version stays 4 and Workspace Bundle Version stays 4.0.

### Rational32 numeric editing

Workspace V4 stores geometry, OCR parameters, and audio gains as `Rational32`
values. RGBA remains floating point. Rational32 decimal and fraction parsing
preserves the entered value; pixel coordinates are normalized using Rational32
arithmetic and restored without rounding. Audio gains are stored directly in
decibels, without a tenths multiplier. Missing scales resolve to identity while
an explicitly stored zero remains zero. Rendering and audio processing use
`Rational32.float` or `Rational32.double` at their numeric boundaries. Conversion
uses standard floating-point division: zero divided by zero produces NaN, and
nonzero values divided by zero produce signed infinity. These are the only custom Rational32 members;
constants use Protobuf `with`, text parsing and formatting belong to the UI
FormatStyle and ParseStrategy, and range checks belong to the integrity
validator.

A persisted Rational32 must have a positive denominator. Saving validates the
exact Rational32 ranges before writing the Workspace. Workspace Version remains
4 and Workspace Bundle Version remains 4.0.

## Workspace operation errors

Save validation errors are surfaced by the document framework. Runtime operation
errors use WorkspaceAppletCoordinator's queued error presentation. Editors and
Inspectors receive the error-reporting boundary explicitly or through the SwiftUI
error environment. Output-session failures and continuous OCR results retain
their existing state and display paths.

The UI error modifier presents Document operation errors using a SwiftUI alert.
The alert includes the failure reason and recovery suggestion. Dismissing an
alert advances the queue. Closing the UI or starting shutdown discards queued
and late errors. The alert owns its display state and acknowledges the queued error on dismissal.

Native audio status notifications include an engine identifier and a failure
snapshot. The controller reads its own engine's initial monitor state, then
forwards subsequent notifications asynchronously to the main actor. An unchanged
monitor failure is reported once; recovery permits a later recurrence to be
reported again. Restart completions report orchestration errors, while native
hardware errors arrive through status notifications rather than that completion.
Capture synchronization similarly reports newly failed camera IDs together,
retains assignments, and clears failure state on successful retry. Device
enumeration retains its availability state and reports new failures.

Save preflight reports its aggregated LocalizedError through the non-modal
validation callback and completes with cancellation. Background snapshot
validation still throws before I/O. Runtime save failures retain standard
AppKit error presentation.

## Local YouTube authorization storage

Debug and Release builds check
`~/Library/Application Support/<application bundle identifier>/.YouTubeAuth`
once at application startup. If the file exists, Settings and Workspace use it
for both the OAuth client and authorization state. Otherwise they use
Keychain. Distribution builds compile out file storage and always use Keychain.
Changing the file's presence requires restarting the application. Invalid or
removed files produce errors rather than falling back to Keychain.

Keychain storage uses the data-protection keychain in the application's default
access group, with items readable only after the first unlock on the same Mac.
Every save applies that accessibility to new and existing items. Versions before
this policy stored both items in the legacy file-based keychain; those items are
not migrated. When the data-protection item is missing or deleted, the legacy
item is deleted too, so users load the OAuth client and authorize again once.
The data-protection keychain requires the `keychain-access-groups` entitlement,
so builds signed without entitlements, such as ad-hoc CI builds, report a
Keychain failure instead of storing credentials.

To enable local file storage, create the application's Application Support
directory and an empty `.YouTubeAuth` file (or one containing `{}`) before
launching LDTX. Set the directory permissions to `0700` and file permissions to
`0600`. Import the
Desktop OAuth client JSON through the existing Account controls and authorize
normally. No storage-selection UI is added. The file uses a JSON envelope with
base64 `oauthClientJSON` and an `authorizations` dictionary keyed by client ID;
authorization values are base64 JSON token state. Existing AppAuth secure
archives are treated as unauthenticated, so users authorize YouTube once after
upgrading. Writes are atomic and set file permissions to `0600`. This
development file contains credentials, including refresh tokens, and is not
encrypted by this mechanism.

## Create ML Image Classification Inspector

The Add Vision sheet selects OCR or Create ML Image Classification and requires
an explicit Video Component selection. Classification Visions have their own
Sidebar selection and Inspector with name, Video Component, update interval,
and ROI settings. Name, input, interval, and ROI use direct Bindings to the Store.
An invalid ROI remains in the Store until corrected and is rejected on save.
Editing is disabled during output.
The Inspector includes Default and Output Active previews. Classification
settings are validated and saved in Workspace V4. Model import and classification
execution are separate work; this UI does not select or compile a model.

OCR and Create ML Image Classification Inspectors select their input Video
Component with a menu Picker. Unassigned clears the reference; a missing current
reference appears as Unavailable until the user chooses a replacement. Selection
changes synchronize Vision immediately, and output activity disables editing.

Physical device, timing master, and stream-key assignments use inline menu
Pickers rather than selection sheets. Physical-device and stream-key selections
retain their availability checks before committing. Missing assigned values
remain visible as Unavailable; clearing an assignment uses Unassigned, Automatic,
or Host Clock as appropriate.
