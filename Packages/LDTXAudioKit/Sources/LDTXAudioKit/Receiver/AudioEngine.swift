// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreAudio
import CoreMedia
import Foundation

public enum AudioEngineError: Error, LocalizedError, Equatable {
  /// The engine did not confirm that it stopped within the timeout.
  case stopTimedOut

  public var errorDescription: String? {
    switch self {
    case .stopTimedOut: "The audio engine did not stop in time."
    }
  }
}

// @unchecked Sendable: `native` is a `let` handle to the C++ engine, whose C API serializes every
// call onto its own worker, and `subscriptions` is read and written only while holding `lock`.
public final class AudioEngine: @unchecked Sendable {
  public final class Subscription: Sendable {
    fileprivate let engine: AudioEngine
    fileprivate let token: LDTXAudioID
    fileprivate init(engine: AudioEngine, token: LDTXAudioID) {
      self.engine = engine
      self.token = token
    }
    public func cancel() { engine.cancel(self) }
  }

  private let native: OpaquePointer
  private let lock = NSLock()
  private var subscriptions: [LDTXAudioID: Unmanaged<CallbackBox>] = [:]

  public init(hardwareEnabled: Bool = true) {
    guard let native = LDTXAudioCreate(hardwareEnabled) else {
      preconditionFailure("Unable to create audio engine")
    }
    self.native = native
  }

  deinit {
    // Destroy the engine first: its callbacks may still run until it is gone, and they use the
    // callback boxes, which are released only afterwards.
    LDTXAudioDestroy(native)
    lock.lock()
    let values = subscriptions.values
    subscriptions.removeAll()
    lock.unlock()
    for value in values { value.release() }
  }

  public func addInput(uid: String, sampleRate: Double = 48_000, channels: UInt32 = 2)
    -> LDTXAudioID
  {
    uid.withCString { LDTXAudioAddInput(native, $0, 0, sampleRate, channels) }
  }

  public func hasActiveInput(uid: String) -> Bool {
    uid.withCString { LDTXAudioHasActiveInput(native, $0) }
  }

  public static func defaultInputUID() -> String? {
    var device = AudioDeviceID(kAudioObjectUnknown)
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDefaultInputDevice,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    guard
      AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
      device != kAudioObjectUnknown
    else { return nil }
    var uid: Unmanaged<CFString>?
    address.mSelector = kAudioDevicePropertyDeviceUID
    size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &uid) == noErr,
      let uid
    else { return nil }
    return uid.takeRetainedValue() as String
  }

  public func subscribe(
    input: LDTXAudioID,
    handler: @escaping @Sendable (CMSampleBuffer) -> Void
  ) -> Subscription {
    let box = CallbackBox(handler)
    let unmanaged = Unmanaged.passRetained(box)
    let token = LDTXAudioSubscribe(
      native, input, true,
      { context, sample in
        guard let context, let sample else { return }
        let box = Unmanaged<CallbackBox>.fromOpaque(context).takeUnretainedValue()
        box.handler(sample)
      }, unmanaged.toOpaque())
    lock.lock()
    subscriptions[token] = unmanaged
    lock.unlock()
    return Subscription(engine: self, token: token)
  }

  private func cancel(_ subscription: Subscription) {
    lock.lock()
    guard let box = subscriptions.removeValue(forKey: subscription.token) else {
      lock.unlock()
      return
    }
    lock.unlock()
    LDTXAudioUnsubscribe(native, subscription.token)
    box.release()
  }

  /// Stops the engine and waits for it to confirm, failing with ``AudioEngineError/stopTimedOut``
  /// when it does not confirm within `timeout`.
  public func stop(timeout: DispatchTimeInterval = .seconds(5)) throws {
    let semaphore = DispatchSemaphore(value: 0)
    // The completion owns a reference, so a confirmation after the timeout is still safe.
    LDTXAudioStop(
      native,
      { context in
        guard let context else { return }
        Unmanaged<DispatchSemaphore>.fromOpaque(context).takeRetainedValue().signal()
      }, Unmanaged.passRetained(semaphore).toOpaque())
    guard semaphore.wait(timeout: .now() + timeout) == .success else {
      throw AudioEngineError.stopTimedOut
    }
  }

  private final class CallbackBox: Sendable {
    let handler: @Sendable (CMSampleBuffer) -> Void
    init(_ handler: @escaping @Sendable (CMSampleBuffer) -> Void) { self.handler = handler }
  }
}
