<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# Task Queue Design Policy

`LDTXTaskQueue` manages task ordering and queue lifecycles. It does not
implement the concrete work performed by a task. Application code injects that
work through closures and remains responsible for files, media, services, and
UI state.

## Ownership

One Workspace Window owns editing, persistence, and Output orchestration. The
window switches between Edit and Output modes without replacing its
`WorkspaceWindowRuntime`. New Workspaces open and accept edits without saving;
their external IDs are assigned at creation. Entering Output requires a
successfully saved `.ldtxworkspace` and locks structural editing; it does not
implicitly save the editing state. The same runtime retains the persisted document lock
and owns the Output Operation until normal finalization or failure cleanup is
complete. `LDTXCorelibs/WorkspaceBundleFormat` performs every `.ldtxworkspace` filesystem
operation; the Runtime owns operation timing and lock lifetime.

- **Event task queue:** The Workspace Window runtime owns the event queue. It
  serializes Output state transitions and Session creation or termination, and
  lives for the lifetime of that Workspace Window.

Session-independent output control work belongs on the Workspace Window's event
task queue. Session Record Cut request acceptance, sync-sample commit, current
service replacement, old-service finalizer registration, Pause, and Stop all use
that same FIFO queue. Media callbacks may retain samples in an explicit Cut
boundary while the commit is queued, but they cannot replace the current
service themselves.
Small operations that must run without a Session may execute directly on the
MainActor when they do not access Session state or Session-owned output.

## Clock refresh uses a native timer

Each `ClockOverlayRuntime` owns a `DispatchSourceTimer` while active. It requests
refreshes roughly once per second on a utility queue and dispatches rendering to
its renderer queue. Activation also requests an immediate render. Deactivation
cancels the timer; stale callbacks from earlier activations are ignored.
Clock refresh uses its current-time provider rather than canvas timestamps.
Recurring refreshes do not use `EventTaskQueue`, whose one-shot task lifecycle
is different.

## Output failure handling

Output services report failures to the Workspace Window runtime instead of
implementing local recovery. The runtime serializes one failure handler on its event
task queue.
That handler notifies the user immediately, stops the complete output Session,
drains Session work, finalizes its outputs, and returns the Workspace to a
stopped state. A failed recording or streaming sink must not leave the other
sink running as a partial Session.

The failure handler does not retry or restart output automatically. Future
recovery policies may select a different Workspace-level event flow from user
settings, but service implementations must remain unaware of that policy.

## Module boundary

The `LDTXTaskQueue` module may define queue state machines, submission rules,
deduplication policies, stop tokens, one-shot completions, and callback-delivery
contracts. It must not depend on application features or contain concrete
recording, screenshot, vision, storage, or UI implementations. Application
modules construct the task closures.
