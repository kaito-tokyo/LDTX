<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# Design Principles

This document is the source of truth for cross-cutting design decisions in
LDTX. Implementation, tests, and reviews should follow these principles.
UI-specific rules are maintained in [UI Rules](ui-rules.md).

Design Principles (DP) define the project-wide invariants and decision rules
that must remain consistent across modules. They are normative guidance for
architecture, persistence, runtime behavior, UI behavior, and tests. DP should
describe *what must be true* and *how trade-offs are decided*; detailed API
contracts, individual control behavior, and implementation procedures belong in
the relevant design or feature documentation instead.

## Workspace UI depends on presentation contracts

- Use `Messages` only for Protobuf messages and their schema-specific extensions.
  Handwritten shared values that are not Protobuf messages belong in `Values`.
- Workspace UI consumes Corelibs values and presentation/operation contracts.
  Capture, discovery, rendering, inference and streaming implementations are
  supplied by the controller/composition root rather than imported into UI.

## Version 4 is the authoritative workspace model

- Version 4 Workspace protobuf documents are the authoritative representation
  of a V4 Workspace.
- Runtime state, editor state, and persistence code must project from that
  model rather than maintaining an independent parallel representation.
- WorkspaceDocument owns one observable WorkspaceV4Bundle as the authoritative
  editable value, together with observable UI status. Runtime resources remain
  outside the Document.
- User edits enter a synchronous MainActor document operation, directly or
  through an explicit editing Binding. The operation captures the previous
  Workspace value and registers its restoration with the View environment's
  document UndoManager, supplied by the input View at the synchronous call site.
  Restoration uses that same manager to register Redo.
  Compound edits, including model selection and component deletion, commit once.
- No asynchronous observer reconstructs user edits or registers Undo afterward.
  Read-only field projections cannot bypass the edit operation. Reading content
  replaces the value directly without creating a user-edit Undo action.
- Workspace uses the standard document history while output is idle. Undo/Redo
  commands remain disabled during output; registration still tracks content edits.
  Other Applets retain their standard commands.

## Document content, editing state and runtime state have distinct roles

- WorkspaceDocument owns the editable Workspace value and UI state directly;
  there is no parallel mutable StateService. UI selections, runtime results and
  output status are not part of the undoable Workspace value.
- Snapshot capture returns the current value without publishing a confirmation,
  changing editable content or adopting runtime state. Writer validates and writes
  the supplied snapshot to the supplied destination. Failure retains the edits.
- Reader applies loaded content directly to the Document without registering Undo.
  The last canonical content read is distinct from a pre-write snapshot.
- WorkspaceDocumentContent retains its connection through SwiftUI State. The
  connection only routes URLs and lifecycle; input Views pass their environment
  UndoManager directly to synchronous Document edits. Document caches no manager.
  AppDelegate strongly retains one WorkspaceAppletCoordinator per transient runtime
  UUID. The Coordinator owns runtime Program pairs, previews, capture, output,
  audio and Vision. The Applet resolves it through an explicitly injected Optional
  Environment delegate and requires the dependency after View installation.
  View reconstruction preserves Coordinator identity. Close releases the application
  registration only after asynchronous cleanup; Document holds no runtime owner.
- Snapshots contain captured values and the source URLs of models and images.
  Model and image IDs are assigned on selection and remain unchanged during
  saving. Writer copies resources without modifying Definition and holds no
  callbacks into Document.
- Reader and Writer snapshots are WorkspaceV4Bundle values. Configuration owns
  document location separately. Applying a Reader snapshot replaces the whole
  editable value without Undo, preserving UI status. There is no implicit
  three-way merge, and snapshot capture never adopts or replaces editing data.
- Runtime adoption remains independent of editable content and snapshot capture.
  A canonical package read may update the recorded persisted content; pending
  edits stay in the Document until explicitly changed or a Reader applies data.

## Definition changes reach the runtime only after persistence

- New Workspaces open and accept edits before their first save. Their external
  IDs are allocated at creation, independently of a package location. Output
  requires a saved document URL and a successfully persisted runtime snapshot;
  creating a snapshot or completing a staging write alone does not enable it.

- This rule applies across the entire Workspace runtime, including
  ProgramRuntime and Vision inference. Changes to the Store's
  `workspaceDefinition` must not reach the runtime until they have been
  successfully written to disk.
- The runtime uses the last successfully persisted Definition. A failed save
  leaves that runtime Definition unchanged. If editing continues during a save,
  only the successfully saved Definition is applied; subsequent edits remain
  pending for a later save.
- The Store's `workspaceDefinition` retains the current edits. Editing UI and
  prospective range previews may use those values before saving, but runtime
  execution must use the persisted Definition. In particular, Vision ROI edits
  are validated on save and are not passed to inference before persistence.
- `workspacePreferences` may reach the runtime before they are written to disk,
  subject to the runtime's supported operations and output restrictions.
- RecordingSession captures OutputSettings before entering the starting state.
  Service construction, subscriptions, and session reconfiguration use that
  snapshot until cleanup, even if Document content changes meanwhile.
  The next start captures new settings; live mix preferences remain independent.

## Preferences are permissive input

- Preferences may contain values that are not meaningful for every component
  type.
- The preference model accepts the complete set of preference fields.
- The runtime is responsible for applying supported values and safely ignoring
  unsupported values.

## PERSISTENCE: Separate definition, preferences, and output settings

- `definition` is the authoritative inventory of Workspace resources and Programs.
  Editing operations and UI controls must prevent definition edits while
  recording or streaming is active; the Store does not enforce this by rejecting
  property assignments.
- `preferences` contain presentation and mix state, including each Program and
  canvas's video layer order, transforms, visibility, mute state, and gain.
- Video layer IDs are ordered from back to front. During output, reordering is
  allowed, but layer membership and occurrence counts must remain unchanged.
- Other preferences may change during output when the pipeline supports them.
  Runtime preference projection retains the layer membership and occurrence
  counts captured when output starts. Structural reloads stay pending until
  output is idle; valid ordering, mix, transforms, and visibility remain live.
- `outputSettings` is a separate persisted Workspace document for recording and
  streaming configuration. Editing controls may change it between sessions;
  each active output session uses the configuration captured at startup.
- Device assignments, recording folder paths, and stream-key assignments belong
  to AppletData rather than the Workspace documents. Workspace-specific output
  assignments are keyed by the definition envelope's external ID.

## Device availability must not make output start unintuitive

- A disconnected or unassigned input device must not, by itself, prevent
  recording or streaming from starting.
- The affected input should be represented as unavailable.
- Its status should be visible to the user.
- Capture synchronization should retry when the device becomes available.
- Only a configuration error that makes the selected output fundamentally
  invalid may prevent startup.

## Preserve observable failures

- Failures during startup, output, and finalization must remain observable to
  the user.
- Cleanup must not replace an actionable failure with a generic idle or
  successful state.

## Output backlogs are bounded and stop the output

- Every queue between rendering and an output destination is bounded: media hub
  channels by pending events and duration, and each H.264 encoder by frames in
  flight (one second of frames, and at least 8). A frame in flight holds its
  Canvas pixel buffer, so an unbounded encoder queue turns a slow hardware
  encoder into memory exhaustion.
- Exceeding a bound fails the output with an error the user sees, and the
  output stops. Frames are not dropped silently and the output does not recover
  by itself: a hardware encoder that fell behind once will fall behind again,
  so the user decides what to send instead.
- A Canvas's own encoding runs only when a destination reads it. Hardware
  encoders are limited by pixel rate, so an unread encoding costs capacity the
  destinations need.

## Keep expensive media work off the main actor

- Image conversion, encoding, and filesystem work associated with media output
  must not block the main actor.
- Such work should use a serialized background executor when ordering is
  significant.

## Process boundaries contain code and input the app does not control

- Code and input the app controls, such as its own encoders, muxers, and upload
  pipelines processing media the app produced, run in the application process.
  A separate process does not reduce the privilege of such code, and its
  transport, versioning, and lifecycle costs are not justified.
- A process boundary is reserved for code or input the app does not control,
  such as user-supplied plugins or models. Such a process must be sandboxed
  without access to credentials, the network, or files the work does not need.
  Entitlements that weaken library validation belong only to that process.
- The application treats every reply from such a process as untrusted input and
  validates its size, format, and timing.
- Web content, such as a Web Widget page, runs in WebKit's own sandboxed
  WebContent process, and that sandbox is its process boundary; the app adds no
  process of its own. Such a page needs the network, so the rule above that the
  process has no network access does not apply to it. The application still treats
  every capture from the page as untrusted input and validates its size, format,
  and timing.

## Editing commits synchronously to WorkspaceDocument

- SwiftUI edits commit the Document's authoritative Workspace value. There
  is no separate Submit or Apply operation and no window-wide draft registry.
- Input controls may retain incomplete or unrepresentable numeric text locally;
  they must write representable values without requiring Return. Navigation does
  not require a separate confirmation operation.
- Semantic validation, including Vision ROI bounds and rational denominators,
  occurs when saving. Failed validation preserves the edits in the Document and
  leaves the persisted Definition and runtime unchanged.
- Changing screens or starting output does not implicitly save the Definition.

## Video visibility terminology

Use Hidden and Visibility for video layers and components, including model APIs,
persistence fields, rendering, and tests. Reserve Mute and Muted for audio.

Hidden video layers are excluded from Program composition, including VFX Sources.
Do not replace hidden layers with dummy images. Visibility does not stop capture
or change the configured PTS master.

## Public logs contain diagnostics, not user content

- Public log interpolation is limited to counts, dimensions, timing, numeric
  status/error codes, fixed implementation phases/enums, and transient UUIDs
  created by the runtime for diagnostic correlation.
- Omit workspace/recording paths, file names, authored step names and OCR text
  when the event alone is sufficient. Treat error descriptions and arbitrary
  error domains as private: they can contain user content, paths or server text.
  Retain numeric error codes and the operation/phase publicly. Error propagation
  and user-visible error details remain intact.
- Failure sites log `PublicErrorDiagnostic` publicly: the Swift type, enum case,
  numeric code, allowlisted Apple or LDTX domains and the same summary of
  underlying errors. It never includes associated values, localized text or other
  domains, so output, RTMPS, folder access and OAuth failures stay diagnosable.
- Device/source identifiers requiring correlation use private hash masking;
  persistent document identifiers are not public diagnostic correlation IDs.
- Validate with distinctive fixture names and error text. Source inspection and
  focused tests do not establish shipped-build log visibility or retention;
  report actual unified-log collection separately, using normal privacy settings.
