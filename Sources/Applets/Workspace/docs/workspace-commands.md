<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# Workspace commands

Each Workspace Coordinator runs its six resource operations as commands on its
own queue. This document describes the queue, its failure handling, and the
boundary each command awaits before it completes.

## Queue and failure contract

Each Coordinator owns an independent WorkspaceCommandQueue backed by its own
EventTaskQueue. Media-processing queues remain resource implementation details.
A running operation retains its completion until its asynchronous work finishes.
No Workspace queue waits on another Workspace queue.

On execution failure the dispatcher prevents successors from executing, awaits
minimal consistency repair, confirms Stall, increments its retryNumber once,
and publishes one aggregated error before completing failed/rejected results.
Stop has no notification-priority exception. Its error warns output may still be
running; Close guidance mentions optional Force Quit and possible data loss.
Input validation precedes QueueItem creation and does not cause Stall.
StartOutputSession also validates before it is submitted; the Coordinator reports
that rejection itself, and the queue reports every later failure, so each failure
is presented once. A start that the user cancels completes its command without an
error, so it neither stalls the queue nor discards a Stop queued behind it.

Discarded items never return. Explicit user reapplication joins the retired
queue and opens an empty queue. It preserves retryNumber and performs no replay.
Requests arriving during repair wait outside admission, then receive rejection.
Reconciliation callbacks must not enqueue and await their own queue.
WorkspaceCommandState includes the Workspace-owned retryNumber in value equality;
there is no separate dirty flag, desired-value store, revision, or rollback history.

## Connected operations and completion boundaries

| Command | Implemented path and awaited boundary |
| --- | --- |
| ReconstructRuntime | Validate canonical input before admission; adopt definition and VariableStore; await Capture, Audio and model preparation. Explicit successful native Save can reapply unchanged saved values after Stall. Automatic observation cannot reopen Stall. |
| UpdateDeviceAssignment | Picker, resource addition and assignment observation enter the queue. Await structured Capture results and Audio restart result before completion. Unavailable cameras alone are successful assignments; actual start/configuration errors fail the command. |
| SwitchProgram | Await both enabled output audio mixers. On failure restore only the previous selected ID and projections, preserve edits and output failure/cleanup, and do not restart output. |
| StartOutputSession | Await model preparation, canonical validation and service startup result. A failed started operation awaits cleanup; a discarded pending Start does not stop an existing session. |
| StopOutputSession | Stop/Pause await subscription/media/archive drain and finalization. A confirmed Stop cancels a pending Start or Resume before admission, dismisses a pending plan and queues behind an admitted Start. Current stop errors are distinct from retained prior UI failure text. |
| CloseWorkspace | Reject during active output or admitted Start. Queue after prior work, drain the output first so its failure rejects the close with nothing torn down, then await inference/Vision, preview GPU completion, runtime rendering, Overlay rendering (including retired overlays), component rendering, Capture and Audio stop. Verify stopped native coordinators before marking closed and releasing registration. |

While output is active, Reconstruct, assignment, Start and Close are forbidden;
Switch and Stop are allowed. Close during Start is forbidden: the user must wait
for Stop completion before closing. Rejected input
neither stops output nor changes the retry sequence.

Start and Resume show the starting state before the first save or read,
even when the Workspace has no unsaved changes. The controls enable Stop
and disable another start while saving, adopting and rereading the
Workspace and while reopening a stalled queue. A confirmed Stop or an accepted
Close lets pending I/O finish but prevents that attempt from starting output.
Cancelling the Stop sheet leaves the original request in progress.
When retrying a failed output, clearing the previous session's references
keeps the pending Stop confirmation open through startup.
If preparation ends before startup, the controls reflect the session's
current state, including a paused session after an unsuccessful Resume.

The toolbar, Output menu and Stream Deck request the same confirmation in
the target Workspace. Enhanced Broadcasting uses its stream plan for Start and
Resume. Each response applies only to the sheet and operation still on screen.
Keep the selected Twitch and YouTube assignments, their Keychain entries and
the recording folder in memory for this attempt only. Compare the current
output settings and active destinations before saving, after preparation,
after capture access and after the user accepts an Enhanced Broadcasting plan.
Recheck when the recording's audio inputs are ready. Once the main and
VOD mixers for all enabled Canvases are ready, validate the destinations
again before any Canvas can send media. This also applies to streaming
without recording.
If a destination changed, drain the prepared subscriptions and services,
discard the unused recording and restore the idle or paused state.
Disabling a service invalidates the confirmation even when its key stays the
same. A change requires another explicit Start or Resume and leaves a paused
session paused.

Resolve the recording folder only if at least one Canvas will record. Use the
Workspace assignment first, then the application default, then Movies. Compare
the resolved folder URLs so changing an unused default or selecting the same
folder keeps the confirmation valid. Use the confirmed URL for the write probe
and recording packages, and the confirmed keys for streaming.

The activity assertion requests that macOS keep the system and display
awake during output. LDTX does not query the login session or observe lock
notifications.

Report a picker failure once in the Workspace and show the selection
error in the Inspector until the next request. A failed selection leaves
the stream state unchanged. Only a capture failure belongs in Content.
Keep its issue visible while choosing a replacement and starting the new
stream. Cancelling or failing to select must not announce the issue again.
If both operations failed, the Inspector shows both messages. Clear the
capture issue on recovery, explicit stop or removal of the input.
A stream failure retires that stream while preserving any pending picker
request or selection error. An explicit stop also cancels the request.

Accepting Close immediately invalidates pending screen selections before
waiting for earlier work. A late selection or picker error has no effect.
Existing streams continue until runtime cleanup. Rejecting Close during
output leaves pending selections intact.

When a removed screen fails to stop, present the error once in the Workspace
even if the user has already saved or restored the component. Keep the
current capture independent of that failure. During Close, include the
failure with the other shutdown errors.

Capture publishes status before callbacks. Structured results separate missing
hardware, per-camera execution failures and coordinator lifecycle errors. Audio
restart returns its current result; cancellation is joined before monitor stop.
Stop returns current finalization errors even when their text matches an older
failure, while successful cleanup preserves the old failure display.

Preferences remain synchronous values/snapshots. Monitor gain changes use a
native values-only API: they update existing routes without constructing inputs,
rebuilding missing monitors, or rereading the output device. Output-device
preference notifications filter changes and ask the Coordinator to enqueue
assignment work; they do not rebuild directly from UserDefaults callbacks.
Monitor topology toggles use UpdateDeviceAssignment and require inactive output.
Only an explicit toggle can open new admission after Stall. There is no
Preferences command. Internal renderer frame loops remain independent; command
completion is not a promise that the first new frame has appeared onscreen.

## Other command paths

- Program deletion edits the document only. It does not switch the applied
  selection or restart resources before the saved definition is reconstructed.
- Monitor topology and the compatibility Capture callback enter the Workspace
  queue. Audio restart joins its predecessor instead of cancelling accepted work.
- When output becomes inactive, the output observer submits an ordinary
  UpdateDeviceAssignment item that reads the current assignment and global
  monitor-device values. It neither reopens Stall nor replays an invalidated
  request.
- Monitor routes keep their logical channel keys. Value updates match gains by
  those keys and preserve route order and membership, so routes that share one
  physical input keep separate gains. The native layer rejects mismatched route
  counts or input order without changing topology.
- Requests waiting through repair retain their admission retryNumber. Opening a
  new queue cannot admit a request from the failed generation.
- Normal native Window close reviews unsaved changes before requesting resource
  cleanup. Cancellation preserves the runtime; successful drain precedes the
  native close request. A delegate proxy forwards other Window events.
  Programmatic NSWindow.close and NSDocument.close bypass that review by AppKit
  design; their willClose fallback requests the same Coordinator Close operation
  and never marks a rejected operation closed.
- Application termination validates Close admission before and after save waits.
  Its final resource pass collects results once, preserving independent Workspace
  execution, and cancels termination on failure instead of retrying forever.
- Native output faults retain service-local containment. Start joins
  interrupted-start cleanup; Program reconfiguration also joins an already
  running or concurrently started failure drain before returning. Native
  dual-output startup reports its completion exactly once, including when a
  child session rejects Start synchronously.
- Closed state and registration release occur only after successful drain. Failed
  or discarded Close leaves the document open, preserves Stall and gives Force
  Quit guidance. A new explicit Close is a new item, never restored old work.
- No automatic correction exists; users explicitly reapply after an error.
