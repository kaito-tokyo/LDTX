// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import CoreMedia
import Foundation
import LDTXCorelibs
import LDTXWorkspaceAppletModel
import OSLog
import Observation
import Synchronization

/// Cancels one audio subscription of a Live Transcription Vision.
public struct WorkspaceLiveTranscriptionAudioSubscription {
  public let cancel: @MainActor () -> Void
  public init(cancel: @escaping @MainActor () -> Void) { self.cancel = cancel }
}

/// The runtime services that Live Transcription Visions use.
@MainActor
public struct WorkspaceLiveTranscriptionContext {
  /// The Core Audio UID assigned to an Audio Input Device, if any.
  public var audioDeviceUID: (Int64) -> String?
  /// Subscribes to the raw audio of a device before gain and mute.
  public var subscribeAudio:
    (
      _ uid: String, _ samples: @escaping @Sendable (CMSampleBuffer) -> Void,
      _ failure: @escaping @Sendable (any Error) -> Void
    ) -> WorkspaceLiveTranscriptionAudioSubscription
  public var reportText: (Int64, String) -> Void
  public var reportFailure: (Int64, any Error) -> Void
  public var reportRecovered: (Int64) -> Void
  public var isCurrent: () -> Bool

  public init(
    audioDeviceUID: @escaping (Int64) -> String?,
    subscribeAudio:
      @escaping (
        String, @escaping @Sendable (CMSampleBuffer) -> Void,
        @escaping @Sendable (any Error) -> Void
      ) -> WorkspaceLiveTranscriptionAudioSubscription,
    reportText: @escaping (Int64, String) -> Void,
    reportFailure: @escaping (Int64, any Error) -> Void,
    reportRecovered: @escaping (Int64) -> Void = { _ in },
    isCurrent: @escaping () -> Bool = { true }
  ) {
    self.audioDeviceUID = audioDeviceUID
    self.subscribeAudio = subscribeAudio
    self.reportText = reportText
    self.reportFailure = reportFailure
    self.reportRecovered = reportRecovered
    self.isCurrent = isCurrent
  }
}

/// Continuous Live Transcription Vision execution from the persisted Definition.
///
/// Each Live Transcription Vision with an assigned device has one session: an audio
/// subscription feeding a transcription engine. A session restarts when its Vision or
/// device assignment changes, and a failed session restarts at the next synchronization.
@MainActor
@Observable
public final class WorkspaceV4LiveTranscriptionFeature {
  /// How long text updates are collected before they are published together.
  public static let publishInterval: Duration = .milliseconds(100)
  /// How much audio waits for the engine before the oldest is dropped (about 5 seconds
  /// of 10-millisecond buffers), while the model loads or if transcription falls behind.
  static let audioBufferLimit = 512

  private struct SessionKey: Equatable {
    let configuration: WorkspaceLiveTranscriptionConfiguration
    let deviceUID: String?
  }

  private final class Session {
    let key: SessionKey
    let token = UUID()
    let mailbox = TextMailbox()
    var subscription: WorkspaceLiveTranscriptionAudioSubscription?
    var audio: AsyncStream<WorkspaceLiveTranscriptionAudio>.Continuation?
    var task: Task<Void, Never>?
    var failed = false

    init(key: SessionKey) { self.key = key }
  }

  @ObservationIgnored private let engine: any WorkspaceLiveTranscriptionEngine
  @ObservationIgnored private var sessions: [Int64: Session] = [:]
  @ObservationIgnored private var context: WorkspaceLiveTranscriptionContext?
  @ObservationIgnored private var stopped = false
  nonisolated private static let logger = Logger(
    subsystem: "tokyo.kaito.ldtx", category: "LiveTranscription")

  public init(engine: any WorkspaceLiveTranscriptionEngine = WorkspaceSpeechAnalyzerEngine()) {
    self.engine = engine
  }

  /// The IDs of the Visions with a running or failed session.
  var sessionVisionIDs: Set<Int64> { Set(sessions.keys) }

  public func synchronize(
    visions: [Ldtx_Workspace_V4_VisionWrapper], context: WorkspaceLiveTranscriptionContext
  ) {
    guard !stopped else { return }
    self.context = context
    var desired: [Int64: SessionKey] = [:]
    for wrapper in visions {
      guard case .liveTranscriptionVision(let vision)? = wrapper.vision,
        let id = WorkspaceInternalID.checked(vision.internalID, of: "Vision")
      else { continue }
      desired[id] = SessionKey(
        configuration: .init(vision: vision),
        deviceUID: vision.audioInputDeviceInternalIDIfPresent.flatMap(context.audioDeviceUID))
    }
    for (id, session) in sessions where desired[id] != session.key || session.failed {
      end(session)
      sessions[id] = nil
    }
    for (id, key) in desired.sorted(by: { $0.key < $1.key }) where sessions[id] == nil {
      start(id: id, key: key, context: context)
    }
  }

  public func stop() async {
    stopped = true
    let tasks = sessions.values.compactMap(\.task)
    for session in sessions.values { end(session) }
    sessions.removeAll()
    context = nil
    for task in tasks { await task.value }
  }

  private func start(id: Int64, key: SessionKey, context: WorkspaceLiveTranscriptionContext) {
    let session = Session(key: key)
    sessions[id] = session
    guard let uid = key.deviceUID else {
      session.failed = true
      context.reportFailure(id, WorkspaceLiveTranscriptionError.audioInputDeviceUnassigned)
      return
    }
    let token = session.token
    let (audio, continuation) = AsyncStream.makeStream(
      of: WorkspaceLiveTranscriptionAudio.self,
      bufferingPolicy: .bufferingNewest(Self.audioBufferLimit))
    session.audio = continuation
    session.subscription = context.subscribeAudio(
      uid,
      { sampleBuffer in
        // The capture lends the sample buffer only for this call, so copy it now.
        if let chunk = WorkspaceLiveTranscriptionAudio(sampleBuffer: sampleBuffer) {
          continuation.yield(chunk)
        }
      },
      { [weak self] error in
        Self.logger.error(
          "live transcription audio failed error=\(PublicErrorDiagnostic(error).description, privacy: .public)"
        )
        Task { @MainActor [weak self] in
          self?.fail(
            id: id, token: token, error: WorkspaceLiveTranscriptionError.audioCaptureFailed)
        }
      })
    let mailbox = session.mailbox
    let engine = engine
    let ready: @Sendable () -> Void = { [weak self] in
      Task { @MainActor in self?.ready(id: id, token: token) }
    }
    let publish: @Sendable (String) -> Void = { [weak self] text in
      guard mailbox.post(text) else { return }
      Task { @MainActor in
        try? await Task.sleep(for: Self.publishInterval)
        self?.flush(id: id, token: token)
      }
    }
    session.task = Task { [weak self] in
      do {
        try await engine.run(
          configuration: key.configuration, audio: audio, ready: ready, publish: publish)
      } catch is CancellationError {
      } catch {
        Self.logger.error(
          "live transcription failed error=\(PublicErrorDiagnostic(error).description, privacy: .public)"
        )
        self?.fail(id: id, token: token, error: error)
      }
    }
  }

  private func end(_ session: Session) {
    session.subscription?.cancel()
    session.subscription = nil
    session.audio?.finish()
    session.audio = nil
    session.task?.cancel()
  }

  private func current(id: Int64, token: UUID) -> Session? {
    guard !stopped, let session = sessions[id], session.token == token, !session.failed,
      context?.isCurrent() ?? false
    else { return nil }
    return session
  }

  private func ready(id: Int64, token: UUID) {
    guard current(id: id, token: token) != nil else { return }
    context?.reportRecovered(id)
    // An empty result tells the Inspector that the model is listening.
    context?.reportText(id, "")
  }

  private func flush(id: Int64, token: UUID) {
    guard let session = sessions[id], session.token == token else { return }
    // Always take the text so that the next result schedules another flush.
    guard let text = session.mailbox.take(), current(id: id, token: token) != nil else { return }
    context?.reportText(id, text)
  }

  private func fail(id: Int64, token: UUID, error: any Error) {
    guard let session = current(id: id, token: token) else { return }
    session.failed = true
    end(session)
    context?.reportFailure(id, error)
  }
}

/// Holds the latest text of a session until the main actor publishes it.
final class TextMailbox: Sendable {
  private let state = Mutex<(text: String?, scheduled: Bool)>((nil, false))

  /// Stores the text; returns true when the caller must schedule a flush.
  func post(_ text: String) -> Bool {
    state.withLock { state in
      state.text = text
      guard !state.scheduled else { return false }
      state.scheduled = true
      return true
    }
  }

  /// Takes the stored text and allows the next post to schedule a flush.
  func take() -> String? {
    state.withLock { state in
      state.scheduled = false
      defer { state.text = nil }
      return state.text
    }
  }
}
