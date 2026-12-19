// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import CoreMedia
import Foundation
import LDTXCapture
import LDTXCorelibs
@testable import LDTXProgramRuntime
import Synchronization
import Testing

@Suite(.tags(.easy))
struct AudioEngineFailureUnitTestSuite {
  private static func postFailures(_ failures: [String: Int32], of engine: WorkspaceAudioEngine) {
    NotificationCenter.default.post(
      name: WorkspaceAudioEngine.statusDidChange, object: engine.statusIdentifier,
      userInfo: ["failures": failures])
  }

  @Test("LUB-1055: An observed audio source failure is reported once")
  func observedFailureIsReportedOnce() {
    let engine = WorkspaceAudioEngine(hardwareEnabled: false)
    let reported = Mutex<[CaptureSessionRuntimeFailure]>([])
    let observation = AudioEngineFailureObservation(
      engine: engine, sources: ["mic", "Engine"]
    ) { failure in reported.withLock { $0.append(failure) } }

    Self.postFailures(["other-mic": -1], of: engine)
    Self.postFailures(["mic": 0], of: engine)
    Self.postFailures(["mic": -10], of: engine)
    Self.postFailures(["Engine": -20], of: engine)
    observation.cancel()

    expectEqual(reported.withLock { $0 }, [.audioEngineFailed(source: "mic", status: -10)])
  }

  @Test("LUB-1055: The output audio mixer reports a failure of a mapped audio device")
  func mainAudioMixerReportsMappedDeviceFailure() {
    let coordinator = WorkspaceCaptureSessionCoordinator(
      captureServiceFactory: { IdleCameraCapture() },
      audioCaptureServiceFactory: { IdleAudioCapture() })
    let mixer = ProgramMainAudioMixer(captureSessionCoordinator: coordinator)
    let reported = Mutex<[CaptureSessionRuntimeFailure]>([])
    mixer.start(
      audioChannels: [], inputAudioDeviceMappings: ["v4-3": "mic"],
      programPreferences: ProgramPreferences(),
      failureHandler: { failure in reported.withLock { $0.append(failure) } },
      completionHandler: { _ in })

    Self.postFailures(["mic": -10], of: coordinator.audioEngine)
    mixer.stop {}
    Self.postFailures(["mic": -11], of: coordinator.audioEngine)

    expectEqual(reported.withLock { $0 }, [.audioEngineFailed(source: "mic", status: -10)])
  }

  @Test("LUB-1055: A recording audio capture reports its device failure")
  func nativeAudioCaptureReportsDeviceFailure() {
    let engine = WorkspaceAudioEngine(hardwareEnabled: false)
    let capture = NativeAudioCapture(engine: engine)
    let reported = Mutex<[CaptureSessionRuntimeFailure]>([])
    capture.startAudioCapture(
      audioDeviceID: "mic",
      failureHandler: { failure in reported.withLock { $0.append(failure) } },
      handler: { _ in }, completionHandler: { _ in })

    Self.postFailures(["Engine": -20], of: engine)
    capture.stop {}

    expectEqual(reported.withLock { $0 }, [.audioEngineFailed(source: "Engine", status: -20)])
  }
}

private struct IdleCameraCapture: CameraCaptureStreaming {
  func startCameraCapture(
    cameraID: String, targetWidth: Int, targetHeight: Int, frameRate: Int,
    failureHandler: @escaping @Sendable (CaptureSessionRuntimeFailure) -> Void,
    configurationHandler: (@Sendable (String) -> Void)?,
    handler: @escaping @Sendable (CMSampleBuffer, CameraCaptureSampleKind) -> Void,
    completionHandler: @escaping @Sendable (Result<Void, any Error>) -> Void
  ) { completionHandler(.success(())) }

  func stop(completionHandler: @escaping @Sendable () -> Void) { completionHandler() }
}

private final class IdleAudioCapture: ProgramAudioCaptureStreaming {
  func startAudioCapture(
    audioDeviceID: String?,
    failureHandler: @escaping @Sendable (CaptureSessionRuntimeFailure) -> Void,
    handler: @escaping @Sendable (CMSampleBuffer) -> Void,
    completionHandler: @escaping @Sendable (Result<Void, any Error>) -> Void
  ) { completionHandler(.success(())) }

  func stop(completionHandler: @escaping @Sendable () -> Void) { completionHandler() }
}
