<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# Class Model

This document sketches the top-level lifecycle structure of LDTX.

```mermaid
flowchart TD
    App["LDTX App"]

    App --> ActiveProgram["Active Program"]
    App --> DefinedPrograms["All defined Programs"]
    App --> WorkspaceCapture["WorkspaceCaptureSessionCoordinator"]
    WorkspaceCapture --> CaptureSessions["[AVCaptureSession]"]
    App --> MemoryPools["Memory pools"]
```

## Active Program

Active Program is the Main stream screen. It can be shown on the Preview screen, recorded, or streamed.

All defined Programs only exist as available definitions. A Program gains runtime management responsibility when it is promoted to Active Program.

Active Program is responsible for the areas and resources needed by the active Program. For now, Active Program owns all runtime management responsibility except `[AVCaptureSession]`.

`WorkspaceCaptureSessionCoordinator` is the sole Workspace-global owner of
video and audio `AVCaptureSession` instances. It creates one audio capture per
physical device and fans PCM samples out through synchronous subscriptions.
Monitor, Main Mix, and recording code own only subscription tokens. Removing a
consumer or cutting a recording never stops or reopens physical capture;
Workspace reconfiguration and shutdown determine capture lifetime.

`ActiveProgramOutputSession` is a single-use output graph, but its lifetime is
distinct from a Session Record. `SessionRecordService` writes exactly one
standalone `.ldtxrecord` package and owns only that package's writers, AAC
encoders, timeline, and MPD. It owns no capture session, physical
device, Workspace subscription, or shared H.264 encoder.

A Cut replaces the current `SessionRecordService` at the next naturally
occurring H.264 sync sample. The Output Session, Program runtime, capture,
Main Mix, shared encoder, and streaming output continue uninterrupted. The sync
sample and subsequent recording media are held at an explicit boundary until
the Workspace event queue commits the replacement. The sync sample belongs to
the new Session Record only after its first-video acceptance succeeds; otherwise
the complete boundary is returned to the previous service. A boundary that
spans more than 60 seconds is aborted and likewise returned in full, so the
buffer remains bounded without introducing a recording gap. The previous service
drains accepted audio and finalizes asynchronously. Thus Cut is a Session Record
boundary, not an Output Session boundary or a Session disconnection. Audio that
arrives before first-video commit is retained in one cross-track 60-second PTS
window and older samples are discarded without silence insertion or splitting. Canvas
video that arrives after one Canvas's first sync sample, while the other Canvas
has not produced its own, is held in full; if it spans more than 60 seconds the
record fails with `otherCanvasVideoDidNotStart` rather than dropping the start
of the GOP.

Continuity behavior belongs at an output boundary. For example, an output
service may hold its last accepted video frame while upstream output is being
reconstructed. Capture and active-program stages do not retain output-session
state to hide such a gap.

For YouTube output, `WorkspaceV4RecordingSession` owns a
`RTMPSWorkspaceService` for the output's RTMPS destinations rather than
`ActiveProgramOutputSession`. The service converts and delivers media in the
application process; output delivery has no process boundary of its own.

Memory ownership still ends at Memory pools. Active Program does not need to strictly own the lifetime of individual memory allocations.

## Memory pools

Memory pools have the same lifecycle as the app window. They hold `CVPixelBufferPool` instances and vend `CVPixelBuffer` values from those pools.

Different Programs and components can require different pixel-buffer settings.
Memory pools receive requests from Programs or components, prepare matching `CVPixelBufferPool` instances, and provide buffers when needed.

Individual `CVPixelBuffer` lifetime is handled by Core Video reference counting, so LDTX does not need its own buffer reference counting for now.

## Concurrency and callback policy

Swift Package modules provide synchronous APIs by default. They do not choose
an executor or introduce parallelism on behalf of the app unless an underlying
framework requires asynchronous delivery.

Use APIs in this order of preference:

1. synchronous methods;
2. delegate or protocol callbacks for streams of external events;
3. completion-handler methods for operations that finish later; and
4. `async` APIs only when the dependency has no synchronous, delegate, or
   completion-handler equivalent.

When a framework provides equivalent `async` and completion-handler variants,
Package code must use the completion-handler variant. Package modules do not
publish convenience `async` wrappers. The app and UI layers may wrap a
completion-handler API in `async`/`await` when that makes an interaction flow
clearer.

Media data follows an additional ownership rule. A `CVPixelBuffer`,
`CVMetalTexture`, or other reference to shared media storage that a stage may
write must not cross a concurrency boundary merely by being captured in an
escaping closure, stored in a continuation, or hidden in an `@unchecked
Sendable` wrapper. A media stage must instead do one of the following:

- borrow the buffer synchronously on the stage's documented queue;
- retain it in explicit in-flight state until the downstream consumer reports
  completion; or
- repack it into storage whose ownership belongs to the downstream stage.

A ready `CMSampleBuffer` is the exception. LDTX never changes a ready sample
buffer's data, timing or attachments, so one may cross a concurrency boundary,
including to several readers at once, but only inside `SampleBufferHandoff`,
the single `@unchecked Sendable` wrapper for this purpose, and only to stages
that read it. LDTXAudioKit, which does not depend on this module, keeps an
equivalent private wrapper in its track recorder.

Completion handlers communicate completion, errors, identifiers, and immutable
summary values. They should not transport media buffers. Each completion
handler must be invoked exactly once, and its callback queue must be part of the
API contract.
