<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# UI Rules

This document is the source of truth for UI-specific behavior in LDTX.
Implementation, tests, and reviews should follow these rules alongside the
[design principles](design-principles.md).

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
- Deletion removes the device's gain and its mute state in every Program, as
  one edit in the existing Workspace Undo history. App-local physical device
  assignments are retained so Undo restores the device with its assignment.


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
- Do not offer drag and drop, keyboard shortcuts, or context menus for
  reordering. The labeled buttons are the single path, and assistive
  technologies operate them directly.

## The Content pane keeps a measured minimum width

- `WorkspaceDocument.minimumContentWidth` is the single source of the Content
  pane's minimum width. The Workspace layout, the Content pane, and the minimum
  window width all derive from it.
- The value is the narrowest width at which every Content editor stays usable,
  not an initial or preferred width. It is 320 points: the selected layer's
  Placement grid is the widest editor and needs about 308 points, so narrower
  widths push its fields past the list margin and then clip them.
- Keep Content editor rows within that width. The Content editor picker hides
  its label, and Audio Mix routes are icon toggle buttons with help tags and
  accessibility labels rather than titled checkboxes.
- When an editor change needs more width, measure it at the narrowest widths
  before changing the value, and update this rule with the new limiting editor.
