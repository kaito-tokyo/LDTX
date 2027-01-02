<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# UI Rules

This document is the source of truth for UI-specific behavior in LDTX.
Implementation, tests, and reviews should follow these rules alongside the
[design principles](design-principles.md).

## Screen capture refresh rate

The Screen Capture Video Inspector defaults Capture Size to Auto. Only
Custom shows Width and Height. Resolution displays the published pixel
dimensions or a dash without a frame. Keep the Auto preview selection in
sync with the live size without editing the Workspace or adding Undo steps.

Always show Refresh Rate and Capture Quality.
Read the applied timing from the runtime. Do not classify the rate in a view.
Show an em dash for each value when there is no active stream. A running
stream shows a rate in Hz, a range for variable refresh or Unknown, together
with the name and icon of its actual frame selection policy. Use a green check
for Optimal, a blue clock for Scheduled, an orange stack for Buffered and a
neutral dot for Best Effort. Include a text explanation in the help and
accessibility hint. The rows are read-only and remain available during output.
Keep displaying the original policy during a replacement selection until
the old stream stops. A cancelled selection leaves the rows unchanged.

## Video Layer editing

Video components may constrain editing of the existing Video Layer fields.
Keep the shared fields and their serialized representation unchanged. Screen
Capture Video uses ordinary layer controls in Auto and Custom, including
odd integer positions, cropping and independent scaling on each Canvas.

## VoiceOver identifies the target and reads live values on request

- Give repeated controls the name of their Program, source, layer, marker,
  canvas or setting. Use the stream key's display name only. Keep credentials
  and internal assignment IDs out of accessibility labels, actions and speech.
- Keep native menus. Each enabled choice also has a named accessibility action
  using the same binding as the menu. Distinguish repeated names by position
  in the list. Placeholders and missing assignments have no selection action.
  A locked menu still exposes its value and has no custom selection actions.
- A Program button exposes the available Rename and Delete actions. They
  open the same dialogs and obey the same restrictions as the context menu.
- Every task has a path through ordinary controls using navigation and activation
  alone. Key combinations and custom actions are optional conveniences. Never
  require them to read a value, confirm a destructive action or operate output.
- Keep Output menu commands visible with stable names so users can assign
  [App Shortcuts](https://support.apple.com/guide/mac-help/mchlp2271/mac).
  Follow [Apple’s menu bar guidance](https://developer.apple.com/design/human-interface-guidelines/the-menu-bar).
  Disable unavailable commands. Route them to the focused Workspace and apply
  the same state checks as the toolbar. A Start command must never pause or
  resume, even if the state changes before it runs.
- Show Output Status opens the Output inspector and moves assistive focus to
  its read-only status. Keep the status available while settings are locked.
- The Start/Pause/Resume Output button exposes the output state as its value.
  Moving to it reads that Workspace’s recording state and the sending status of
  each connection without changing output. A reconnect reports the attempt
  number. After resumption, report the total attempts and any discarded media
  samples for that connection. These figures describe the sender only.
- Each audio meter exposes the last measured peak. Its Read action announces
  the channel and level, silence or unavailability, including a warning for a
  peak above full scale in the last two seconds. Queries reuse the sample from
  the meter. Do not poll the audio engine again or speak each meter update.

## Dynamic selection in the Workspace main window starts unselected

- In the Workspace main window, selection controls populated from dynamic
  resources must start with no selection. This area may appear immediately at
  application startup, before resource discovery has resolved its candidates.
- In that area, restored assignments and asynchronously resolved references are
  displayed separately from editing controls. Candidate removal clears only the
  editing selection, without replacing it or changing the saved assignment.
- This initial-selection restriction applies only to the Workspace main window,
  not to editing sheets explicitly opened by the user. Device selection was moved
  into a sheet to keep it outside the area that may appear at startup. Such a
  sheet may preselect the saved assignment when its candidate is available;
  opening the sheet or discovering candidates must not itself change the saved
  assignment.
- Candidates defined by the Workspace Definition are outside this dynamic-device
  selection rule. This includes Programs, Video Components used as Vision inputs,
  and VFX Sources used as the PTS master. Their controls may bind directly to the
  defined assignment and display a restored selection; no initially unselected
  editing draft or separate restored-assignment display is required. A VFX Source
  defined in the Workspace remains a Definition-derived candidate regardless of
  whether its physical device is currently connected. Selection of the physical
  device itself remains subject to the dynamic-resource rule above.
- YouTube stream key assignments in the Output inspector are also outside the
  initially unselected rule. Their candidates are the application-wide
  configurations managed in Settings, read synchronously from the Keychain when
  the application launches, before any Workspace window exists; they are not
  discovered asynchronously. Each assignment is a plain dropdown bound directly
  to the saved assignment, with None to clear it. The dropdown always contains
  an item tagged with the saved value: a saved ID without a matching
  configuration appears as a disabled Unavailable item. Because the selection
  never lacks a matching item, the Picker has no invalid state to resolve, and
  the saved ID is written only when the user chooses another item.
- The Twitch stream key assignment in the Output inspector follows the same
  rule, with the Twitch configurations managed in Settings as its candidates.

## The Workspace frame rate is 30 or 60 fps

- The Canvas inspector offers the Workspace frame rate as a menu of 30 and
  60 fps, not as a free number. These are the rates LDTX's outputs are built
  and tested for; streaming services such as Twitch accept only a few rates,
  and a rendition at half the Canvas rate needs an even Canvas rate.
- A Workspace saved with another rate keeps it and shows it as a disabled
  Unsupported item until the user picks 30 or 60 fps; opening the inspector does
  not rewrite the saved rate.

## Canvas bit rates are output presets

- The Output inspector, not the Canvas inspector, offers the video bit rate of
  each Canvas, because it sets how the Canvas is encoded and not how it is
  composed. The bit rates stay saved in the Canvas configuration.
- Each bit rate is a menu of presets, not a free number. Default comes first and
  names the bit rate it stands for. Choosing it clears the saved bit rate instead
  of saving a copy of the default.
- A Workspace saved with a value outside the presets keeps it and shows it as a
  disabled Custom item until the user picks another; opening the inspector does
  not rewrite the saved bit rate.
- The Bit Rate Guide button opens the bit rate guide on the documentation
  site (`docs/guides/bit-rate.html`). How to choose a bit rate is explained there,
  not in the app, and LDTX does not measure the upload speed itself.

## Output is chosen from supported combinations

- Recording has independent Landscape and Portrait toggles. Both appear off
  when recording is disabled. Turning off the last Canvas disables recording
  and preserves the saved Canvas switches. Turning one on enables only that
  Canvas if recording was off. Opening the inspector preserves saved values.
- Recording opens Custom Fields in a modal sheet. Changes apply immediately.
  Done or Escape closes the sheet. Empty and duplicate keys cannot be added.
- The Streaming menu offers Off, YouTube, Twitch and YouTube + Twitch.
- YouTube + Twitch preserves both services' settings. With Enhanced Broadcasting
  or Dual Format, the start sheet shows the actual Landscape rate YouTube shares
  with Twitch. In Dual Format it also shows the shared Portrait rate when selected.
- Output has two sections, Recording and Streaming. Each keeps its selectors visible
  when off and hides its other controls. Streaming contains the selected services.
  Canvas bit rates appear in Streaming for a single service or in Recording
  when recording alone. YouTube + Twitch hides the Canvas rates, Bit Rate Guide
  and Twitch total bit rate limit while preserving their saved values.

## Twitch Enhanced Broadcasting limits are presets

- The Twitch controls under Streaming offer the maximum number of video
  tracks and, for Twitch alone, the maximum total bit rate as menus of presets with Auto first, not
  as free numbers. Auto leaves the limit unset. A Workspace saved with a value
  outside the presets keeps it and shows it as a disabled Custom item until the
  user picks another.
- The limits are disabled in the Standard mode, and the Canvas selection is
  disabled in Enhanced Broadcasting and Dual Format, where it does not apply.
- While an Enhanced Broadcasting stream runs, Streaming shows what is sent
  in place of the mode description: each track's Canvas, size, frame rate and bit
  rate, then the track count and total bit rate with their configured maximums
  (Auto when unset).

## Output changes require confirmation

- Start, Pause, Resume and Stop each require confirmation in the target
  Workspace, whether requested from the toolbar, Output menu or Stream Deck.
  Cancel keeps the current output state. A response to a previous sheet cannot
  authorize a new request. The Enhanced Broadcasting plan below is the single
  start or resume confirmation for that mode.
- A change in the Mac's lock state has no effect on output controls.

## Enhanced Broadcasting starts are confirmed in a sheet

- Every start of Twitch Enhanced Broadcasting or Dual Format shows a sheet after
  Twitch issues its configuration: one row per stream (each Twitch track, then
  each recorded Canvas) with its Canvas, size, frame rate, bit rate and whether
  it reuses a Twitch track's encode, then the upload and the encoder load. A
  warning from Twitch, such as rating the Mac below its recommendation, is shown
  at the top of the same sheet, with the text of its link opening the page.
- The sheet has Start and Cancel. Cancelling ends startup quietly, without an
  error dialog or an output failure message. Stopping output or closing the Workspace while it is
  shown cancels it.

## Starting output saves the Workspace

- Output starts from the saved Workspace. Start, including resuming from a pause,
  first saves any unsaved changes without asking, because the system autosaves
  them anyway. A Workspace that has never been saved is rejected instead, because
  it has no location yet.
- When that save fails, AppKit shows the reason and output does not start. The
  issue list keeps a message; the Workspace shows no second dialog.

## A failed output action shows a dialog

- When Start, Pause, Stop or Cut fails, the Workspace shows one error dialog with
  the reason, whether the action came from the toolbar or a Stream Deck. This
  includes a start rejected before output begins, such as one with no Program
  selected. A failed start also stays in the issue list after the dialog closes.
- Output that fails on its own while running appears in the issue list only.

## Inspectors stay scrollable during output

- When output makes Inspector controls read-only, disable the controls inside the
  Form rather than the Form itself. A disabled Form also stops scrolling, which
  hides the lower part of the Inspector while recording or streaming.

## Video Components are deleted from their Inspectors

- Each Video Component Inspector ends with a right-aligned, borderless Delete
  button with red foreground text. Keep this infrequent action visually subdued.
- Disable deletion during output and after Workspace closure. A component used
  as a Vision input must be reassigned before deletion; show that reason beside
  the disabled action rather than leaving a required input invalid.
- Deletion removes the component from every Program canvas and clears its layer
  transforms and visibility preferences. Clear a matching PTS master selection.
  These edits participate in the existing Workspace Undo history.

## Audio Input Devices are deleted from their Inspectors

- The Audio Input Device Inspector ends with the same right-aligned, borderless
  red Delete button as Video Component Inspectors.
- Disable deletion during output and after Workspace closure.
- Deletion removes the device's gain, mute, mix membership and its legacy
  per-Program mute state, as one edit in the existing Workspace Undo history. App-local physical device
  assignments are retained so Undo restores the device with its assignment.
- A device used as a Live Transcription input must be reassigned first, as for
  Video Components.

## Visions are deleted from their Inspectors

- Each Vision Inspector ends with the same right-aligned, borderless red Delete
  button.
- Disable deletion during output and after Workspace closure. A Vision whose
  values a Dynamic Text shows stays until those values are removed from the
  Dynamic Text; show that reason beside the disabled action.

## One deletion rule

- Every delete, from an Inspector or from the runtime editing API, goes through
  `WorkspaceV4Bundle.removeResource(_:kind:)`. It refuses only what a Vision or a
  Dynamic Text still needs, and removes every other reference with the resource
  in the same edit.

## Audio sources join mixes in their Inspectors

- The Audio Mix shows each audio source with only its Mute and Monitor toggles
  and its level meter. Mute silences the source in every mix it joins and stays
  editable during output.
- The Inspector of an Audio Input Device, and of a Web Widget that captures
  audio, has an Audio Mix section with the source's gain and the mixes it joins:
  Landscape Mix, Portrait Mix and Twitch VOD Track.
- Mix membership is decided before output, so its toggles are disabled during
  output like the rest of the Inspector. Gain is live mix state and stays
  editable during output.
- Membership and Mute are Workspace-wide, not per Program.

## Video Layers are reordered with buttons, not drag and drop

- The Video Layers editor lists layers front to back: the top row is the
  frontmost layer, which is the last entry of `video_layer_internal_ids`. Show
  that direction beside the section title.
- Rows contain only the layer name and its Hide checkbox. Selecting a row shows
  its placement fields in a separate Placement section, so no row holds text
  fields.
- Reorder the selected layer with four buttons in the section header: Bring to
  Front, Bring Forward, Send Backward, and Send to Back. Disable a button when
  nothing is selected or the move would not change the order. Each move is one
  Undo step.
- Assistive technologies can select a layer by name and invoke the available
  moves on the selected layer. Use the same command and Undo history as the
  buttons. Do not offer drag and drop, keyboard shortcuts, or context menus
  for reordering.

## The Content pane keeps a measured minimum width

- `WorkspaceDocument.minimumContentWidth` is the single source of the Content
  pane's minimum width. The Workspace layout and the Content pane derive from
  it. The window minimum width is this value plus the current widths of the
  visible side panes.
- The value is the narrowest width at which every Content editor stays usable,
  not an initial or preferred width. It is 320 points: the selected layer's
  Placement grid is the widest editor and needs about 308 points, so narrower
  widths push its fields past the list margin and then clip them.
- Keep Content editor rows within that width. The Content editor picker hides
  its label, and Audio Mix Mute and Monitor are icon toggle buttons with help
  tags and accessibility labels rather than titled checkboxes.
- When an editor change needs more width, measure it at the narrowest widths
  before changing the value, and update this rule with the new limiting editor.

## Side panes use NavigationSplitView behavior

- The Workspace window is a NavigationSplitView: the Sidebar is its sidebar
  column and the Inspector is an `.inspector` column of the Content. Pane
  widths are owned and restored by the split view.
- Shrinking the window never collapses or narrows a side pane: the split view
  keeps side pane widths, and the window minimum width is the visible side
  panes' current widths plus the Content minimum, so Content absorbs resizing
  down to its minimum and then the window stops shrinking.
- Column minimum sizes are fixed values, never measured from content. The
  window minimum width is applied to the whole layout outside the split view,
  from side pane widths measured inside their columns. On macOS 27.0, a detail
  column that measures its own minimum counts the Sidebar it extends beneath in
  some layout passes and not in others, and a window narrower than its panes
  keeps SwiftUI updating safe areas; either makes the split view update
  constraints until AppKit raises an exception.
- Dragging a side pane's divider to the window edge collapses that pane, as in
  other Mac apps. The collapse is reported through `isSidebarVisible` and
  `isInspectorVisible`, and showing the pane again restores its previous width.
- The Sidebar is at least 200 points wide. The Inspector is between 240 and 480
  points wide. Content never extends beneath a side pane.
- The Sidebar and Inspector toggles stay at fixed positions in the Workspace
  toolbar; the split view's own sidebar toggle is removed.
- Bindings and callbacks inside the split view, such as List selections and
  preview callbacks, capture the Document weakly. The split view can keep its
  column views after the window closes, and a strong capture there keeps the
  Document alive.

## The Workspace toolbar shows the launcher

- The launcher sits on the navigation side of the toolbar with the output
  controls. The document name appears in the Window menu and Mission Control.
- When space allows, the toolbar shows a button for every launcher entry
  followed by Edit Launcher…. At smaller widths, the Launcher menu contains
  all the same actions. An empty launcher offers Add Launcher Links….
- Entries show their title and an `arrow.up.forward.app` icon. The user's
  choice from the launcher's fixed palette tints the icon.
- Start/Pause Output, Stop Output and Cut Recording have high toolbar visibility priority, so
  when the window narrows the launcher item moves into the overflow menu, as
  one item, before the output controls do.

## Programs are switched from the Program Switcher Bar

- The Program Switcher Bar is a fixed row at the top of the Content pane,
  directly below the toolbar. Switching Programs is a
  frequent live operation, so it stays one click away whatever the Sidebar
  and Inspector show; the Sidebar has no Programs item.
- Each Program is a button in Workspace order, showing the `rectangle.stack`
  Programs icon before its name. The icon is on every button rather than once
  at the start of the row: with many Programs, a single leading icon ends up
  far from the later buttons and no longer tells what they are. The icon is
  decorative; the name identifies the Program. The selected Program is a
  prominent button with the selected accessibility trait, so its fill is not
  the only signal. The buttons are disabled when Program switching is not
  allowed.
- The buttons never scroll. When they do not fit, they wrap at the trailing
  edge onto further rows and the bar grows taller, so every Program, the
  selected one included, stays visible. The bar's minimum size is still one
  row as wide as the Edit Programs button, so it never raises the Content
  pane's minimum width or height. A name too long for a row is truncated.
- Adding, renaming and deleting Programs happen in the Programs editor sheet,
  opened from the Edit Programs button pinned at the leading edge of the first
  row, before a divider. Every row of Programs starts beside it, so the button
  never moves however many Programs there are, and the Programs keep one
  indent. It is a `pencil` icon with the accessory bar action style and an
  Edit Programs… tooltip and accessibility label: it has no resting bezel, so
  it never looks like a Program to switch to, but it highlights on hover and
  press, which plain borderless text does not. A Program button's context menu
  offers Rename… and Delete… as shortcuts. These edits are disabled during
  output.
- An empty Program Switcher Bar shows a single Add Program… button that opens
  the editor.

## The preview keeps a minimum height

- The preview is at least `WorkspaceContentLayout.minimumPreviewHeight`
  (120 points) tall. Dragging the divider or restoring a saved height never
  hides it; the editors below absorb the remaining height.

## Persistent failures are shown as state, not alerts

- Separate two kinds of failure. A one-shot failure is the result of an
  operation the user started, such as Start, Cut or choosing a device. It goes
  to the Workspace error alert (`WorkspaceErrorAlert`). A persistent failure is
  a condition that lasts until its cause goes away, such as an unavailable
  camera, a failed audio input, a vision model that cannot be prepared, a Web
  Widget that keeps failing to load, or output that stopped mid-session. Never
  present a persistent failure as an alert: a device that connects and
  disconnects repeatedly must not raise one modal per change.
- Each Workspace keeps its persistent failures as one collection of issues.
  An issue names its subject (a Video Component, an Audio Input Device, a
  Vision, a Web Widget, or output), its severity (error or warning), a message
  and, when one exists, a recovery action. Issues are derived from runtime
  state: they are not persisted, not part of Undo, and disappear by themselves
  when the cause is resolved. The user never has to dismiss them.
- Transient preparation is not an issue. Report an input as an issue only once
  it is known to be unavailable or failed, or after preparation has lasted
  long enough to rule out ordinary startup, so that opening a Workspace does
  not flash issues.
- The Content pane is the place for issues. Every issue is listed there,
  between the preview and the Content editor picker, whichever editor is
  selected. The Content pane is always visible, so failures stay in view while
  the Sidebar or the Inspector is collapsed during output; the toolbar and the
  Sidebar carry no issue indicators. Each entry shows an
  `exclamationmark.triangle.fill` symbol, its subject and its message, and
  selecting it selects the subject in the Sidebar. The list takes no space
  when there are no issues, and its rows stay within the Content pane's
  minimum width. Per-editor failure text, such as the output failure shown in
  the Audio and Video Layers editors, is replaced by this list.
- The Inspector of the issue's subject may also show the issue as a
  supplement, next to the setting that resolves it, for example beside the
  Choose… button of an unavailable device. This is optional and never the only
  place an issue appears.
- Color is never the only signal: the symbol and the text carry the meaning.
- The preview stays faithful to the output and carries no error overlay. A
  failed input is omitted from its Program; it must not blank or freeze the
  other layers. Which input was omitted is told by the Content pane list.
- When a new error-severity issue appears, post an accessibility announcement
  with its message.
- macOS notifications and the Dock badge are reserved for output that stopped
  during recording or streaming, since the user may not be watching the
  window. Other issues do not post notifications.
- Existing per-feature failure state (`visionFailureMessages`,
  `outputFailureMessage`, the Web Widget status, audio engine failures and
  capture failures) moves into the issue collection over time. New persistent
  failures use the collection from the start.

## Display name generation

- `display_name` values are unique across the entire Workspace UI.
- When adding a Resource, Program, or Vision, include all existing Resource,
  Program, and Vision names in the candidate-name set.
- If the preferred name is already used, append a numeric suffix to make it
  unique, such as `Video Input`, `Video Input 2`, and `Video Input 3`.
- Never automatically rename an existing item to make room for a new one.
