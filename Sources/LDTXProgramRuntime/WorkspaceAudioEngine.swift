// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0
import CoreMedia
import Foundation
import LDTXAudioKit
import LDTXCapture
import LDTXCorelibs
import OSLog
import Synchronization
import os

/// Workspace-owned adapter. All PCM processing and hardware lifetime is native.
// @unchecked Sendable: The mutable Swift state (`inputs`, `busOwners`, `monitorRoutes`,
// `monitorMaster`, `observedMonitorDeviceID`, `monitorDeviceChangeHandler`) is accessed only inside
// `lock`, and `native` is an immutable handle that is destroyed in `deinit`. Native calls made
// outside `lock` (`hasActivePhysicalInput`, `peak`, subscribe) are safe because the C API
// applies every operation in call order on the engine worker (WorkspaceAudioEngine.h). Most
// calls only enqueue that work, so holding `lock` never waits for a worker blocked in Core Audio.
public final class WorkspaceAudioEngine: @unchecked Sendable {
  public static let outputDevicePreferenceKey = "tokyo.kaito.ldtx.monitor-output-device-uid"
  public static let statusDidChange = Notification.Name("LDTXAudioEngine.statusDidChange")
  private static let failures = OSAllocatedUnfairLock(initialState: [UUID: [String: Int32]]())
  public static var failureMessages: [String] {
    failures.withLock {
      $0.values.flatMap { $0.map { "\($0.key): Core Audio error \($0.value)" } }.sorted()
    }
  }
  public var statusIdentifier: UUID { id }
  public var currentFailures: [String: Int32] {
    Self.failures.withLock { $0[id] ?? [:] }
  }
  let native: OpaquePointer
  private let lock = NSRecursiveLock()
  private var observedMonitorDeviceID = ""
  private var monitorDeviceChangeHandler: (@Sendable () -> Void)?
  private let id = UUID()
  private var inputs: [String: UInt64] = [:]
  private var busOwners: [UUID: Bus] = [:]
  private var observer: NSObjectProtocol?
  private var monitorRoutes: [Route] = []
  private var monitorMaster: Float = 1
  var monitorRouteValues: [Route] { lock.withLock { monitorRoutes } }
  private let defaults: UserDefaults
  private let errors: Errors
  private final class Errors: Sendable {
    let id: UUID
    init(_ id: UUID) { self.id = id }
  }
  struct Route: Equatable {
    var channelKey: String? = nil
    var input: UInt64
    var gain: Float
    var connected: Bool
    var value: LDTXAudioRoute { LDTXAudioRoute(input: input, gain: gain, connected: connected) }
  }
  private struct Bus {
    var id: UInt64
    var routes: [Route]
    var master: Float
  }
  public init(hardwareEnabled: Bool = true, defaults: UserDefaults = .standard) {
    guard let native = LDTXAudioCreate(hardwareEnabled) else {
      preconditionFailure("Audio engine allocation failed")
    }
    self.native = native
    self.defaults = defaults
    errors = Errors(id)
    LDTXAudioSetErrorHandler(
      native,
      { context, source, status in
        guard let context, let sourcePointer = source else { return }
        let errors = Unmanaged<Errors>.fromOpaque(context).takeUnretainedValue()
        let source = String(cString: sourcePointer)
        let snapshot = WorkspaceAudioEngine.failures.withLock { values in
          var current = values[errors.id] ?? [:]
          current[source] = status == 0 ? nil : status
          values[errors.id] = current
          return current
        }
        NotificationCenter.default.post(
          name: WorkspaceAudioEngine.statusDidChange, object: errors.id,
          userInfo: ["failures": snapshot])
      }, Unmanaged.passUnretained(errors).toOpaque())
    if hardwareEnabled {
      observedMonitorDeviceID = defaults.string(forKey: Self.outputDevicePreferenceKey) ?? ""
      observer = NotificationCenter.default.addObserver(
        forName: UserDefaults.didChangeNotification,
        object: nil, queue: nil
      ) { [weak self] _ in
        self?.notifyMonitorDeviceChange()
      }
    }
  }
  public func setMonitorDeviceChangeHandler(_ handler: @escaping @Sendable () -> Void) {
    lock.withLock { monitorDeviceChangeHandler = handler }
  }

  func notifyMonitorDeviceChange() {
    let handler = lock.withLock { () -> (@Sendable () -> Void)? in
      let current = defaults.string(forKey: Self.outputDevicePreferenceKey) ?? ""
      guard current != observedMonitorDeviceID else { return nil }
      observedMonitorDeviceID = current
      return monitorDeviceChangeHandler
    }
    handler?()
  }
  func input(uid: String, kind: UInt32 = 0) -> UInt64 {
    lock.withLock {
      let key = "\(kind):\(uid)"
      if let input = inputs[key] { return input }
      let input = uid.withCString { LDTXAudioAddInput(native, $0, kind, 48_000, 2) }
      inputs[key] = input
      return input
    }
  }
  public func hasActivePhysicalInput(uid: String) -> Bool {
    uid.withCString { LDTXAudioHasActiveInput(native, $0) }
  }
  func synchronizePhysicalInputs(_ uids: Set<String>) {
    lock.withLock {
      for uid in uids { _ = input(uid: uid) }
      let removed = inputs.filter {
        $0.key.hasPrefix("0:") && !uids.contains(String($0.key.dropFirst(2)))
      }
      for (key, id) in removed {
        LDTXAudioRemoveInput(native, id)
        inputs[key] = nil
      }
    }
  }
  func routes(
    channels: [ProgramAudioChannel], mappings: [String: String], preferences: ProgramPreferences
  ) -> [Route] {
    channels.compactMap { channel in
      let key = channels.audioChannelKey(for: channel)
      let inputID: UInt64
      var connected = true
      switch channel.component.definition {
      case .inputAudioDevice:
        guard let uid = mappings[channels.inputAudioDeviceMappingKey(for: channel)], !uid.isEmpty
        else { return nil }
        inputID = input(uid: uid)
        if case .inputAudioDevice(let payload) = channel.component, let name = payload.inputDeviceID
        {
          connected = !preferences.isAudioMuted(inputDeviceName: name)
        }
      case .testPatternAudio: inputID = input(uid: key, kind: 1)
      case .silentAudio: inputID = input(uid: key, kind: 2)
      }
      return Route(
        input: inputID, gain: Float(preferences.audioChannelGain(for: channel, in: channels)),
        connected: connected)
    }
  }
  @discardableResult
  func configureBus(owner: UUID, routes: [Route], master: Float) -> UInt64 {
    lock.withLock {
      if let match = busOwners.values.first(where: { $0.routes == routes && $0.master == master }) {
        let previous = busOwners.updateValue(match, forKey: owner)
        releaseIfUnused(previous?.id)
        removeUnusedGeneratedInputs()
        return match.id
      }
      let previous = busOwners.removeValue(forKey: owner)
      let shared = previous.map { old in busOwners.values.contains { $0.id == old.id } } ?? true
      let busID = shared ? LDTXAudioCreateBus(native) : previous!.id
      let values = routes.map(\.value)
      values.withUnsafeBufferPointer {
        LDTXAudioConfigureBus(native, busID, $0.baseAddress, UInt32($0.count), master)
      }
      busOwners[owner] = Bus(id: busID, routes: routes, master: master)
      removeUnusedGeneratedInputs()
      return busID
    }
  }
  private func releaseIfUnused(_ bus: UInt64?) {
    if let bus, !busOwners.values.contains(where: { $0.id == bus }) {
      LDTXAudioRemoveBus(native, bus)
    }
  }
  private func removeUnusedGeneratedInputs() {
    let referenced = Set(
      busOwners.values.flatMap { $0.routes.map(\.input) } + monitorRoutes.map(\.input))
    for (key, id) in inputs
    where
      (key.hasPrefix("1:") || key.hasPrefix("2:")) && !referenced.contains(id)
    {
      LDTXAudioRemoveInput(native, id)
      inputs[key] = nil
    }
  }
  func releaseBus(owner: UUID) {
    lock.withLock {
      releaseIfUnused(busOwners.removeValue(forKey: owner)?.id)
      removeUnusedGeneratedInputs()
    }
  }
  func configureMonitor(routes: [Route], master: Float) {
    lock.withLock {
      monitorRoutes = routes
      monitorMaster = master
      refreshMonitor()
      removeUnusedGeneratedInputs()
    }
  }

  func existingInput(uid: String, kind: UInt32 = 0) -> UInt64? {
    lock.withLock { inputs["\(kind):\(uid)"] }
  }

  func updateMonitorValues(gains: [String: Float], master: Float) {
    lock.withLock {
      for index in monitorRoutes.indices {
        if let key = monitorRoutes[index].channelKey, let gain = gains[key] {
          monitorRoutes[index].gain = gain
        }
      }
      monitorMaster = master
      // Native configuration retains only connected routes, preserving their order.
      let values = monitorRoutes.filter(\.connected).map(\.value)
      values.withUnsafeBufferPointer {
        LDTXAudioUpdateMonitorValues(native, $0.baseAddress, UInt32($0.count), monitorMaster)
      }
    }
  }
  private func refreshMonitor() {
    lock.withLock {
      let values = monitorRoutes.map(\.value)
      (defaults.string(forKey: Self.outputDevicePreferenceKey) ?? "").withCString { uid in
        values.withUnsafeBufferPointer {
          LDTXAudioConfigureMonitor(native, uid, $0.baseAddress, UInt32($0.count), monitorMaster)
        }
      }
    }
  }
  func subscribe(
    source: UInt64, raw: Bool, waitsForVideo: Bool = false,
    handler: @escaping @Sendable (CMSampleBuffer) -> Void
  ) -> AudioEngineSubscription {
    AudioEngineSubscription(
      engine: self, source: source, raw: raw, waitsForVideo: waitsForVideo, handler: handler)
  }
  func peak(source: UInt64, raw: Bool) -> Float { LDTXAudioConsumePeak(native, source, raw) }
  public func stop(completion: @escaping @Sendable () -> Void) {
    // The worker fences callbacks and tears down HAL before completion.
    let box = Completion(completion)
    LDTXAudioStop(
      native,
      { context in
        guard let context else { return }
        Unmanaged<Completion>.fromOpaque(context).takeRetainedValue().handler()
      }, Unmanaged.passRetained(box).toOpaque())
    lock.withLock {
      inputs = [:]
      busOwners = [:]
      monitorRoutes = []
    }
  }
  private final class Completion {
    let handler: @Sendable () -> Void
    init(_ handler: @escaping @Sendable () -> Void) { self.handler = handler }
  }
  deinit {
    if let observer { NotificationCenter.default.removeObserver(observer) }
    LDTXAudioSetErrorHandler(native, nil, nil)
    LDTXAudioDestroy(native)
    _ = Self.failures.withLock { $0.removeValue(forKey: id) }
  }
}

// @unchecked Sendable: Every stored property is an immutable `let`; the native subscribe,
// source-switch and unsubscribe calls apply in call order on the engine worker (WorkspaceAudioEngine.h),
// and the retained `Handler` behind `context` is released only in `deinit` after `cancel()` has
// fenced the native callbacks.
final class AudioEngineSubscription: @unchecked Sendable {
  private let engine: WorkspaceAudioEngine
  private let context: UnsafeMutableRawPointer
  private let token: UInt64
  private final class Handler {
    let call: @Sendable (CMSampleBuffer) -> Void
    init(_ call: @escaping @Sendable (CMSampleBuffer) -> Void) { self.call = call }
  }
  init(
    engine: WorkspaceAudioEngine, source: UInt64, raw: Bool, waitsForVideo: Bool,
    handler: @escaping @Sendable (CMSampleBuffer) -> Void
  ) {
    self.engine = engine
    context = Unmanaged.passRetained(Handler(handler)).toOpaque()
    let callback: LDTXAudioSampleHandler = { context, sample in
      guard let context, let sample else { return }
      Unmanaged<Handler>.fromOpaque(context).takeUnretainedValue().call(sample)
    }
    token =
      waitsForVideo
      ? LDTXAudioSubscribeAtVideoBoundary(engine.native, source, callback, context)
      : LDTXAudioSubscribe(engine.native, source, raw, callback, context)
  }
  func noteVideoBoundary(_ pts: CMTime) {
    LDTXAudioSetVideoBoundary(engine.native, token, pts)
  }
  func switchSource(_ source: UInt64) {
    LDTXAudioSwitchSubscriptionSource(engine.native, token, source)
  }
  func cancel() {
    // Every caller must unsubscribe, even if another caller already requested
    // cancellation: it returns once no notification is running or will run,
    // waiting only for a notification already in progress.
    LDTXAudioUnsubscribe(engine.native, token)
  }
  deinit {
    cancel()
    Unmanaged<Handler>.fromOpaque(context).release()
  }
}

/// Raw subscriber adapter used by recording clients.
final class NativeAudioCapture: ProgramAudioCaptureStreaming, Sendable {
  private let engine: WorkspaceAudioEngine
  /// `WorkspaceCaptureSessionCoordinator.stopAndReset` can call `stop` while
  /// `startAudioCapture` is still running on another thread, so the slot is locked.
  private let subscription = Mutex<AudioEngineSubscription?>(nil)
  init(engine: WorkspaceAudioEngine) { self.engine = engine }
  func startAudioCapture(
    audioDeviceID: String?,
    failureHandler: @escaping @Sendable (CaptureSessionRuntimeFailure) -> Void,
    handler: @escaping @Sendable (CMSampleBuffer) -> Void,
    completionHandler: @escaping @Sendable (Result<Void, any Error>) -> Void
  ) {
    guard let audioDeviceID, !audioDeviceID.isEmpty else {
      completionHandler(.failure(CancellationError()))
      return
    }
    let id = engine.input(uid: audioDeviceID)
    let started = engine.subscribe(source: id, raw: true, handler: handler)
    // Any replaced subscription is returned and released after the lock is dropped.
    _ = subscription.withLock { current in
      defer { current = started }
      return current
    }
    completionHandler(.success(()))
  }
  func stop(completionHandler: @escaping @Sendable () -> Void) {
    subscription.withLock { $0.take() }?.cancel()
    completionHandler()
  }
}
