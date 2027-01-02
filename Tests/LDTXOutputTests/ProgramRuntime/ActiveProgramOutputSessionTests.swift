// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import AudioToolbox
import CoreMedia
import CoreVideo
import Foundation
import LDTXCapture
import LDTXCorelibs
import LDTXMP4
import LDTXProgramRendering
@testable import LDTXProgramRuntime
import LDTXRecording
import Synchronization
import Testing
import VideoToolbox

extension OutputTestSuite {
  @MainActor
  @Suite
  struct ActiveProgramOutputSessionIntegrationTestSuite {
    @Test(
      "LUB-1087: Screen capture reaches preview and both encoded video subscribers",
      arguments: [0, 1, 2])
    func screenCaptureOutput(offset: Int) async throws {
      var source: CVPixelBuffer?
      let attributes: [CFString: Any] = [
        kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true,
      ]
      CVPixelBufferCreate(
        nil, 320, 180, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        attributes as CFDictionary, &source)
      let buffer = try unwrap(source)
      CVPixelBufferLockBaseAddress(buffer, [])
      let bars: [[UInt8]] = [[180, 128, 128], [63, 102, 240], [173, 42, 26], [32, 240, 118]]
      for plane in 0...1 {
        let base = try unwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, plane))
        for row in 0..<(180 >> plane) {
          let bytes = base.advanced(by: row * CVPixelBufferGetBytesPerRowOfPlane(buffer, plane))
            .assumingMemoryBound(to: UInt8.self)
          for x in 0..<320 {
            bytes[x] = bars[x / 80][plane == 0 ? 0 : 1 + x % 2]
          }
        }
      }
      CVPixelBufferUnlockBaseAddress(buffer, [])
      for (key, value) in [
        kCVImageBufferColorPrimariesKey: kCVImageBufferColorPrimaries_ITU_R_709_2,
        kCVImageBufferTransferFunctionKey: kCVImageBufferTransferFunction_ITU_R_709_2,
        kCVImageBufferYCbCrMatrixKey: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
        kCVImageBufferChromaLocationTopFieldKey: kCVImageBufferChromaLocation_Left,
      ] {
        CVBufferSetAttachment(buffer, key, value, .shouldPropagate)
      }
      let settings = try unwrap(
        ScreenVideoSettings(width: 320, height: 180, frameRate: 30, showsCursor: false))
      let writer = ScreenVideoFrameWriter(settings: settings)
      let firstCopy = try writer.copy(buffer, time: .zero)
      let frames = ScreenVideoFrameStore()
      let slot = ScreenVideoSlot()
      frames.install(slot, for: 1)
      slot.publish(firstCopy)
      var program = ProgramRuntimeConfiguration(
        composite: CompositeProgramDefinition(steps: [
          CompositeProgramStep(
            id: "v4-1", component: .inputCameraDevice(.init(destinationX: Float(offset))))
        ]), audioChannels: [], canvasWidth: 320, canvasHeight: 180,
        outputWidth: 320, outputHeight: 180, frameRate: 30, timeSeconds: 0,
        videoPTSMasterCameraID: nil, cameraIDsByInputKey: [:],
        screenCaptureIDsByInputKey: ["v4-1": 1], cameraInputColorOverrides: [:],
        backgroundRemovalInputKeys: [])
      program.screenFrames = frames

      // Delay a black preview until both destinations have subscribed to
      // the screen. Their first decoded key frame must contain the bars.
      let runtime = makeProgramRuntime()
      var preview = program
      preview.composite = .init()
      preview.screenCaptureIDsByInputKey = [:]
      runtime.updateProgram(preview)
      let resume = DispatchSemaphore(value: 0)
      runtime.drainRendering { resume.wait() }
      runtime.startPreview()
      defer {
        resume.signal()
        runtime.stopPreview()
      }
      _ = try unwrap(runtime.clock.tickNow())
      runtime.updateProgram(program)
      let recording = SampleBufferSpy()
      let publishing = SampleBufferSpy()
      let hub = ProgramOutputMediaHub()
      let a = hub.subscribe(mainVideo: recording.receive, mainAudioMix: { _ in })
      let b = hub.subscribe(mainVideo: publishing.receive, mainAudioMix: { _ in })
      defer {
        hub.unsubscribe(a)
        hub.unsubscribe(b)
      }
      let mixer = ProgramMainAudioMixerSpy()
      let session = ActiveProgramOutputSession(
        currentProgramRuntime: runtime, mediaHub: hub,
        audioMixer: mixer)
      session.start(
        programPreferences: .init(), audioDeviceIDsByInputKey: [:],
        eventHandler: { _ in }, failureHandler: { fail("\($0)") },
        completionHandler: {
          resume.signal()
          if case .failure(let error) = $0 { fail("\(error)") }
        })
      await expectTrue(waitUntil { mixer.isStartPending })
      mixer.completeStart()
      await expectTrue(
        waitUntil { recording.sampleBuffer != nil && publishing.sampleBuffer != nil })
      func previewLuma() -> UInt8? {
        guard let preview = runtime.latestFrame()?.pixelBuffer,
          CVPixelBufferLockBaseAddress(preview, .readOnly) == kCVReturnSuccess
        else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(preview, .readOnly) }
        return CVPixelBufferGetBaseAddressOfPlane(preview, 0)?.load(
          fromByteOffset: offset, as: UInt8.self)
      }
      await expectTrue(waitUntil { previewLuma() == 180 })
      let firstPreview = try unwrap(runtime.latestFrame()?.pixelBuffer)
      assertEqual(firstPreview === firstCopy.pixelBuffer, offset == 0)
      if offset.isMultiple(of: 2) {
        let tag = try unwrap(
          CVBufferCopyAttachment(firstPreview, kCVImageBufferChromaLocationTopFieldKey, nil))
        assertTrue(CFEqual(tag, kCVImageBufferChromaLocation_Left))
      }
      frames.install(nil, for: 1)
      await expectTrue(waitUntil { previewLuma() == 16 })
      let replacement = ScreenVideoSlot()
      frames.install(replacement, for: 1)
      let nextCopy = try writer.copy(buffer, time: .zero)
      replacement.publish(nextCopy)
      await expectTrue(waitUntil { previewLuma() == 180 })
      let nextPreview = try unwrap(runtime.latestFrame()?.pixelBuffer)
      assertEqual(nextPreview === nextCopy.pixelBuffer, offset == 0)
      assertTrue(nextPreview !== firstPreview)
      for subscriber in [recording, publishing] {
        let previous = subscriber.sampleBuffer?.presentationTimeStamp ?? .zero
        await expectTrue(
          waitUntil { (subscriber.sampleBuffer?.presentationTimeStamp ?? .zero) > previous })
      }
      await withCheckedContinuation { continuation in session.stop { continuation.resume() } }
      for subscriber in [recording, publishing] {
        try checkScreenKeyframe(unwrap(subscriber.firstSample), bars: bars, offset: offset)
        let sample = try unwrap(subscriber.sampleBuffer)
        assertTrue(sample.totalSampleSize > 0)
        let format = try unwrap(sample.formatDescription)
        assertEqual(CMFormatDescriptionGetMediaSubType(format), kCMVideoCodecType_H264)
      }
    }

    private func checkScreenKeyframe(_ sample: CMSampleBuffer, bars: [[UInt8]], offset: Int) throws
    {
      let format = try unwrap(sample.formatDescription)
      let attributes = [
        kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
      ]
      var decoder: VTDecompressionSession?
      let status = VTDecompressionSessionCreate(
        allocator: nil, formatDescription: format, decoderSpecification: nil,
        imageBufferAttributes: attributes as CFDictionary, outputCallback: nil,
        decompressionSessionOut: &decoder)
      assertEqual(status, noErr)
      let session = try unwrap(decoder)
      defer { VTDecompressionSessionInvalidate(session) }
      let errors = Mutex<[Double]>([])
      let result = VTDecompressionSessionDecodeFrame(
        session, sampleBuffer: sample, flags: [], infoFlagsOut: nil
      ) { status, _, buffer, _, _ in
        guard status == noErr, let buffer,
          CVPixelBufferGetWidth(buffer) == 320, CVPixelBufferGetHeight(buffer) == 180,
          CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess
        else { return }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        var sums = [0, 0, 0]
        for plane in 0...1 {
          guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { return }
          for row in 0..<(180 >> plane) {
            let bytes = base.advanced(by: row * CVPixelBufferGetBytesPerRowOfPlane(buffer, plane))
              .assumingMemoryBound(to: UInt8.self)
            for x in 0..<320 {
              let channel = plane == 0 ? 0 : 1 + x % 2
              let pixel = plane == 0 ? x : x & ~1
              let expected =
                pixel < offset
                ? (plane == 0 ? 16 : 128)
                : Int(bars[(pixel - offset) / 80][channel])
              sums[channel] += abs(Int(bytes[x]) - expected)
            }
          }
        }
        errors.withLock {
          $0 = [Double(sums[0]) / 57600, Double(sums[1]) / 14400, Double(sums[2]) / 14400]
        }
      }
      assertEqual(result, noErr)
      let meanErrors = errors.withLock { $0 }
      print("Screen keyframe mean absolute errors Y/Cb/Cr: \(meanErrors)")
      assertEqual(meanErrors.count, 3)
      assertTrue(meanErrors.allSatisfy { $0 <= 4 })
    }

    @Test("LUB-1055: Audio reconfiguration waits for mixer completion")
    func audioReconfigurationWaitsForMixerCompletion() async throws {
      let runtime = makeProgramRuntime()
      runtime.updateProgram(Self.outputConfiguration(audioChannels: []))
      let mixer = ProgramMainAudioMixerSpy()
      let session = ActiveProgramOutputSession(
        currentProgramRuntime: runtime, mediaHub: ProgramOutputMediaHub(), audioMixer: mixer)
      let started = expectation(description: "session started")
      session.start(
        programPreferences: .init(), audioDeviceIDsByInputKey: [:],
        eventHandler: { _ in }, failureHandler: { _ in },
        completionHandler: { _ in started.fulfill() })
      await expectTrue(waitUntil { mixer.isStartPending })
      mixer.completeStart()
      await fulfillment(of: [started], timeout: 2)
      var completed = false
      let reconfiguration = Task {
        await withCheckedContinuation { continuation in
          let accepted = session.reconfigureAudio(
            programPreferences: .init(), audioDeviceIDsByInputKey: [:],
            completionHandler: { continuation.resume() })
          if !accepted { continuation.resume() }
        }
        completed = true
      }
      await expectTrue(waitUntil { mixer.isStartPending })
      expectTrue(!completed)
      mixer.completeStart()
      await reconfiguration.value
      expectTrue(completed)
      await withCheckedContinuation { continuation in session.stop { continuation.resume() } }
    }

    @Test("LUB-1026: Start requires the shared program state")
    func startRequiresTheSharedProgramState() async {
      let session = ActiveProgramOutputSession(
        currentProgramRuntime: makeProgramRuntime(),
        mediaHub: ProgramOutputMediaHub(),
        captureSessionCoordinator: WorkspaceCaptureSessionCoordinator()
      )
      let rejected = expectation(description: "start rejected")

      session.start(
        programPreferences: ProgramPreferences(),
        audioDeviceIDsByInputKey: [:],
        eventHandler: { _ in },
        failureHandler: { _ in },
        completionHandler: { result in
          guard case .failure(let error as ActiveProgramOutputSessionError) = result,
            case .missingProgramConfiguration = error
          else {
            fail("Expected a missing shared Program configuration error")
            rejected.fulfill()
            return
          }
          rejected.fulfill()
        }
      )

      await fulfillment(of: [rejected], timeout: 1)
    }

    @Test("LUB-1026: Start accepts an empty audio mix") func startAcceptsAnEmptyAudioMix() async {
      let runtime = makeProgramRuntime()
      runtime.updateProgram(Self.outputConfiguration(audioChannels: []))
      let mixer = ProgramMainAudioMixerSpy()
      let session = ActiveProgramOutputSession(
        currentProgramRuntime: runtime,
        mediaHub: ProgramOutputMediaHub(),
        audioMixer: mixer)
      let started = expectation(description: "empty mix started")
      session.start(
        programPreferences: ProgramPreferences(), audioDeviceIDsByInputKey: [:],
        eventHandler: { _ in }, failureHandler: { error in fail("\(error)") },
        completionHandler: { result in
          if case .failure(let error) = result { fail("\(error)") }
          started.fulfill()
        })
      let pending = await waitUntil { mixer.isStartPending }
      assertTrue(pending)
      mixer.completeStart()
      await fulfillment(of: [started], timeout: 2)
      assertTrue(session.isRunning)
      await withCheckedContinuation { continuation in session.stop { continuation.resume() } }
    }

    @Test(
      "LUB-1026: Stopped dual session rejects start exactly once",
      arguments: [(true, true), (true, false), (false, true)])
    func stoppedDualSessionRejectsStartExactlyOnce(enabled: (Bool, Bool)) async {
      let landscape = makeProgramRuntime()
      landscape.updateProgram(Self.outputConfiguration())
      let portrait = makeProgramRuntime()
      portrait.updateProgram(Self.outputConfiguration())
      let session = ActiveDualProgramOutputSession(
        landscapeRuntime: landscape, portraitRuntime: portrait,
        captureSessionCoordinator: WorkspaceCaptureSessionCoordinator(),
        runsLandscape: enabled.0, runsPortrait: enabled.1)
      await withCheckedContinuation { continuation in session.stop { continuation.resume() } }
      var completions = 0
      session.start(
        programPreferences: .init(), audioDeviceIDsByInputKey: [:],
        eventHandler: { _ in }, failureHandler: { _ in },
        completionHandler: { result in
          completions += 1
          guard case .failure = result else {
            Issue.record("A stopped session must reject startup")
            return
          }
        })
      expectEqual(completions, 1)
      expectTrue(!session.isRunning)
    }

    @Test(
      "LUB-1088: Recheck destinations once after all mixers are ready and before either Canvas runs",
      .timeLimit(.minutes(1)), arguments: [(true, true), (true, false), (false, true)])
    func validateBeforeActivation(enabled: (Bool, Bool)) async {
      let landscape = makeProgramRuntime()
      landscape.updateProgram(Self.outputConfiguration())
      let portrait = makeProgramRuntime()
      portrait.updateProgram(Self.outputConfiguration())
      let session = ActiveDualProgramOutputSession(
        landscapeRuntime: landscape, portraitRuntime: portrait,
        captureSessionCoordinator: WorkspaceCaptureSessionCoordinator(),
        runsLandscape: enabled.0, runsPortrait: enabled.1,
        vodAudioMixCanvas: enabled.1 ? .portrait : .landscape)
      let expected = NSError(domain: "Destinations", code: 1)
      var changed = false
      var checks = 0
      var events: [String] = []
      var errors: [NSError] = []
      let completed = expectation(description: "Activation rejected")
      session.start(
        programPreferences: .init(), audioDeviceIDsByInputKey: [:],
        validateBeforeActivation: {
          checks += 1
          expectTrue(!session.landscape.isRunning && !session.portrait.isRunning)
          if changed { throw expected }
        },
        eventHandler: { events.append($0) },
        failureHandler: { _ in Issue.record("Rejected settings are not an output failure") },
        completionHandler: { result in
          if case .failure(let error) = result { errors.append(error as NSError) }
          completed.fulfill()
        })
      // The mixer completions have not returned to the MainActor yet.
      changed = true
      await fulfillment(of: [completed], timeout: 5)
      expectEqual(checks, 1)
      expectEqual(errors, [expected])
      expectTrue(events.isEmpty)
      expectTrue(!session.landscape.isRunning && !session.portrait.isRunning)
      await withCheckedContinuation { continuation in session.stop { continuation.resume() } }
    }

    @Test(
      "LUB-1088: A Canvas preparation failure cancels its waiting peer",
      .timeLimit(.minutes(1)), arguments: [false, true])
    func cancelPendingActivation(failLandscape: Bool) async {
      let landscape = makeProgramRuntime()
      landscape.updateProgram(Self.outputConfiguration())
      let portrait = makeProgramRuntime()
      portrait.updateProgram(Self.outputConfiguration())
      let session = ActiveDualProgramOutputSession(
        landscapeRuntime: landscape, portraitRuntime: portrait,
        captureSessionCoordinator: WorkspaceCaptureSessionCoordinator(),
        encodesLandscapeMainVideo: !failLandscape, encodesPortraitMainVideo: failLandscape)
      let completed = expectation(description: "Preparation failed")
      var completions = 0
      session.start(
        programPreferences: .init(), audioDeviceIDsByInputKey: [:],
        validateBeforeActivation: { Issue.record("Both Canvases must be ready") },
        eventHandler: { _ in Issue.record("A Canvas started") },
        failureHandler: { _ in Issue.record("Unexpected output failure") },
        completionHandler: { result in
          completions += 1
          if case .failure(ActiveProgramOutputSessionError.noVideoEncoding) = result {
            completed.fulfill()
          } else {
            Issue.record("Expected a missing encoding")
          }
        })
      await fulfillment(of: [completed], timeout: 5)
      expectEqual(completions, 1)
      expectTrue(!session.landscape.isRunning && !session.portrait.isRunning)
      await withCheckedContinuation { continuation in session.stop { continuation.resume() } }
    }

    @Test(
      "LUB-1026: Dual stop during native startup completes once and drains both canvases",
      .timeLimit(.minutes(1)))
    func dualStopDuringNativeStartupCompletesOnceAndDrainsBothCanvases() async {
      let landscape = makeProgramRuntime()
      landscape.updateProgram(Self.outputConfiguration())
      let portrait = makeProgramRuntime()
      portrait.updateProgram(Self.outputConfiguration())
      let session = ActiveDualProgramOutputSession(
        landscapeRuntime: landscape, portraitRuntime: portrait,
        captureSessionCoordinator: WorkspaceCaptureSessionCoordinator())
      let started = expectation(description: "interrupted dual start completed")
      var completions = 0
      var startError: Error?
      session.start(
        programPreferences: .init(), audioDeviceIDsByInputKey: [:],
        eventHandler: { _ in }, failureHandler: { _ in },
        completionHandler: { result in
          completions += 1
          if case .failure(let error) = result { startError = error }
          started.fulfill()
        })
      // No actor suspension occurs between native Start and Stop: both children
      // have entered startup, but their asynchronous mixer completion is pending.
      expectEqual(completions, 0)
      await withCheckedContinuation { continuation in session.stop { continuation.resume() } }
      await fulfillment(of: [started], timeout: 2)
      expectEqual(completions, 1)
      expectTrue(startError is CancellationError)
      expectTrue(!session.landscape.isRunning)
      expectTrue(!session.portrait.isRunning)
      expectTrue(!session.isRunning)
    }

    @Test("LUB-1059: Both renditions start on the same fresh key frame", arguments: [false, true])
    func startDuringKeyFrameDelivery(preview: Bool) async throws {
      let capture = WorkspaceCaptureSessionCoordinator()
      let clock = WorkspaceProgramClock(
        captureSessionCoordinator: capture,
        configuration: .init(
          frameRate: 30, videoPTSMasterCameraID: nil, keyFrameIntervalSeconds: 1),
        runsTimer: false)
      let landscape = ProgramRuntime(captureSessionCoordinator: capture, clock: clock)
      let portrait = ProgramRuntime(captureSessionCoordinator: capture, clock: clock)
      // Use one receiver to choose the order and pause between the two admissions.
      let split = SplitPreviewTick(landscape: landscape, portrait: portrait)
      for runtime in [landscape, portrait] {
        runtime.updateProgram(Self.outputConfiguration())
        guard preview else { continue }
        runtime.startPreview()
        clock.detach(runtime)
      }
      if preview { clock.attach(split) }
      defer {
        if preview {
          split.resume.signal()
          clock.detach(split)
          landscape.stopPreview()
          portrait.stopPreview()
        }
      }
      let wide = ProgramOutputMediaHub()
      let tall = ProgramOutputMediaHub()
      let a = SampleBufferSpy()
      let b = SampleBufferSpy()
      let wideID = wide.subscribe(mainVideo: a.receive, mainAudioMix: { _ in })
      let tallID = tall.subscribe(mainVideo: b.receive, mainAudioMix: { _ in })
      defer {
        wide.unsubscribe(wideID)
        tall.unsubscribe(tallID)
      }
      let rendition = ProgramOutputVideoRendition(
        width: 16, height: 16, frameRate: 30, videoBitRate: 500_000, profile: .main,
        keyFrameIntervalSeconds: 1)
      let session = ActiveDualProgramOutputSession(
        landscapeRuntime: landscape, portraitRuntime: portrait, captureSessionCoordinator: capture,
        landscapeAdditionalVideoEncodings: [.init(mediaHub: wide, rendition: rendition)],
        portraitAdditionalVideoEncodings: [.init(mediaHub: tall, rendition: rendition)],
        encodesLandscapeMainVideo: false, encodesPortraitMainVideo: false)
      let started = expectation(description: "Both renditions started")
      var keyTime: CMTime?
      session.start(
        programPreferences: .init(), audioDeviceIDsByInputKey: [:],
        validateBeforeActivation: {
          guard preview else { return }
          DispatchQueue.global(qos: .userInitiated).async { clock.tickNow() }
          expectEqual(split.halfway.wait(timeout: .now() + 5), .success)
        },
        eventHandler: { _ in
          expectTrue(session.isRunning)
          if !preview { keyTime = clock.tickNow()?.presentationTime }
        }, failureHandler: { fail("\($0)") },
        completionHandler: { result in
          split.resume.signal()
          if case .failure(let error) = result { fail("\(error)") }
          started.fulfill()
        })
      await fulfillment(of: [started], timeout: 5)
      for index in 1...(preview ? 30 : 5) {
        let tick = clock.tickNow()
        if preview && tick?.isKeyFrameTick == true { keyTime = tick?.presentationTime }
        if index.isMultiple(of: 5) {
          await expectTrue(
            waitUntil {
              landscape.latestFrame()?.clockTick == tick
                && portrait.latestFrame()?.clockTick == tick
            })
        }
      }
      await expectTrue(waitUntil { a.firstSample != nil && b.firstSample != nil })
      await withCheckedContinuation { continuation in session.stop { continuation.resume() } }
      let expected = try unwrap(keyTime)
      assertEqual(try unwrap(a.firstSample).presentationTimeStamp, expected)
      assertEqual(try unwrap(b.firstSample).presentationTimeStamp, expected)
    }

    @Test("LUB-1026: Dual start accepts an empty portrait mix")
    func dualStartAcceptsAnEmptyPortraitMix() async {
      let landscapeRuntime = makeProgramRuntime()
      landscapeRuntime.updateProgram(Self.outputConfiguration())
      let portraitRuntime = makeProgramRuntime()
      portraitRuntime.updateProgram(Self.outputConfiguration(audioChannels: []))
      let session = ActiveDualProgramOutputSession(
        landscapeRuntime: landscapeRuntime, portraitRuntime: portraitRuntime,
        captureSessionCoordinator: WorkspaceCaptureSessionCoordinator())
      let started = expectation(description: "dual mix started")
      session.start(
        programPreferences: ProgramPreferences(), audioDeviceIDsByInputKey: [:],
        eventHandler: { _ in }, failureHandler: { error in fail("\(error)") },
        completionHandler: { result in
          if case .failure(let error) = result { fail("\(error)") }
          started.fulfill()
        })
      await fulfillment(of: [started], timeout: 2)
      assertTrue(session.isRunning)
      await withCheckedContinuation { continuation in session.stop { continuation.resume() } }
    }

    @Test("LUB-1026: Program preferences update main mixer during start and while running")
    func programPreferencesUpdateMainMixerDuringStartAndWhileRunning() async {
      let mixer = ProgramMainAudioMixerSpy()
      let channel = ProgramAudioChannel(component: .silentAudio)
      let runtime = makeProgramRuntime()
      runtime.updateProgram(Self.outputConfiguration(audioChannels: [channel]))
      let session = ActiveProgramOutputSession(
        currentProgramRuntime: runtime,
        mediaHub: ProgramOutputMediaHub(),
        audioMixer: mixer
      )
      let started = expectation(description: "output started")
      session.start(
        programPreferences: ProgramPreferences(),
        audioDeviceIDsByInputKey: [:],
        eventHandler: { _ in },
        failureHandler: { error in fail("Unexpected output failure: \(error)") },
        completionHandler: { result in
          if case .failure(let error) = result { fail("Unexpected start failure: \(error)") }
          started.fulfill()
        }
      )
      let didStartMixer = await waitUntil { mixer.isStartPending }
      assertTrue(didStartMixer)
      let mutedDuringStart = ProgramPreferences(audioChannelGainsByName: [channel.name: 0])
      session.updateProgramPreferences(mutedDuringStart)

      mixer.completeStart()
      await fulfillment(of: [started], timeout: 2)
      assertEqual(mixer.gainUpdates.last, mutedDuringStart)

      let runningPreferences = ProgramPreferences(audioChannelGainsByName: [channel.name: 0.5])
      session.updateProgramPreferences(runningPreferences)
      assertEqual(mixer.gainUpdates.last, runningPreferences)

      await withCheckedContinuation { continuation in
        session.stop { continuation.resume() }
      }
    }

    @Test("LUB-1026: Audio output is published without a gate")
    func audioOutputIsPublishedWithoutAGate() async throws {
      let mixer = ProgramMainAudioMixerSpy()
      let runtime = makeProgramRuntime()
      runtime.updateProgram(Self.outputConfiguration())
      let hub = ProgramOutputMediaHub()
      let deliveredAudio = CallbackSpy()
      let subscription = hub.subscribe(
        mainVideo: { _ in },
        mainAudioMix: { _ in deliveredAudio.receive() },
        outputWillStop: {}
      )
      defer { hub.unsubscribe(subscription) }
      let started = expectation(description: "output started")
      let session = ActiveProgramOutputSession(
        currentProgramRuntime: runtime,
        mediaHub: hub,
        audioMixer: mixer
      )

      session.start(
        programPreferences: ProgramPreferences(),
        audioDeviceIDsByInputKey: [:],
        eventHandler: { _ in },
        failureHandler: { error in fail("Unexpected output failure: \(error)") },
        completionHandler: { result in
          guard case .success = result else {
            return fail("Output session should start")
          }
          started.fulfill()
        }
      )
      let didStartMixer = await waitUntil { mixer.isStartPending }
      assertTrue(didStartMixer)
      mixer.completeStart()
      await fulfillment(of: [started], timeout: 1)
      mixer.emitMainAudioMix(try makeEmptySampleBuffer())
      let didDeliverAudio = await waitUntil { deliveredAudio.count == 1 }
      assertTrue(didDeliverAudio)

      await withCheckedContinuation { continuation in
        session.stop { continuation.resume() }
      }
    }

    @Test("An additional video encoding's hub receives the audio mix and the stop boundary")
    func additionalVideoEncodingHubReceivesAudioAndStop() async throws {
      let mixer = ProgramMainAudioMixerSpy()
      let runtime = makeProgramRuntime()
      runtime.updateProgram(Self.outputConfiguration())
      let mainAudio = CallbackSpy()
      let additionalAudio = CallbackSpy()
      let additionalStop = CallbackSpy()
      let mainHub = ProgramOutputMediaHub()
      let additionalHub = ProgramOutputMediaHub()
      let mainSubscription = mainHub.subscribe(
        mainVideo: { _ in }, mainAudioMix: { _ in mainAudio.receive() }, outputWillStop: {})
      let additionalSubscription = additionalHub.subscribe(
        mainVideo: { _ in }, mainAudioMix: { _ in additionalAudio.receive() },
        outputWillStop: additionalStop.receive)
      defer {
        mainHub.unsubscribe(mainSubscription)
        additionalHub.unsubscribe(additionalSubscription)
      }
      let session = ActiveProgramOutputSession(
        currentProgramRuntime: runtime, mediaHub: mainHub,
        additionalVideoEncodings: [
          ProgramOutputAdditionalVideoEncoding(
            mediaHub: additionalHub, maximumVideoBitRate: 1_000_000)
        ],
        audioMixer: mixer)
      let started = expectation(description: "output started")
      session.start(
        programPreferences: .init(), audioDeviceIDsByInputKey: [:],
        eventHandler: { _ in }, failureHandler: { error in fail("\(error)") },
        completionHandler: { result in
          if case .failure(let error) = result { fail("\(error)") }
          started.fulfill()
        })
      await expectTrue(waitUntil { mixer.isStartPending })
      mixer.completeStart()
      await fulfillment(of: [started], timeout: 2)

      mixer.emitMainAudioMix(try makeEmptySampleBuffer())
      await expectTrue(waitUntil { mainAudio.count == 1 && additionalAudio.count == 1 })

      await withCheckedContinuation { continuation in session.stop { continuation.resume() } }
      await expectTrue(waitUntil { additionalStop.count == 1 })
      expectTrue(!session.isRunning)
    }

    @Test("LUB-1026: Encode a Canvas only when something reads it")
    func encodeACanvasOnlyWhenSomethingReadsIt() async throws {
      let mixer = ProgramMainAudioMixerSpy()
      let runtime = makeProgramRuntime()
      runtime.updateProgram(Self.outputConfiguration())
      let additionalAudio = CallbackSpy()
      let additionalHub = ProgramOutputMediaHub()
      let subscription = additionalHub.subscribe(
        mainVideo: { _ in }, mainAudioMix: { _ in additionalAudio.receive() },
        outputWillStop: {})
      defer { additionalHub.unsubscribe(subscription) }
      let session = ActiveProgramOutputSession(
        currentProgramRuntime: runtime, mediaHub: ProgramOutputMediaHub(),
        additionalVideoEncodings: [
          ProgramOutputAdditionalVideoEncoding(
            mediaHub: additionalHub, maximumVideoBitRate: 1_000_000)
        ],
        encodesMainVideo: false,
        audioMixer: mixer)
      let started = expectation(description: "output started")
      session.start(
        programPreferences: .init(), audioDeviceIDsByInputKey: [:],
        eventHandler: { _ in }, failureHandler: { error in fail("\(error)") },
        completionHandler: { result in
          if case .failure(let error) = result { fail("\(error)") }
          started.fulfill()
        })
      await expectTrue(waitUntil { mixer.isStartPending })
      mixer.completeStart()
      await fulfillment(of: [started], timeout: 2)

      expectTrue(session.isRunning)
      expectTrue(!session.hasMainVideoEncoder)
      mixer.emitMainAudioMix(try makeEmptySampleBuffer())
      await expectTrue(waitUntil { additionalAudio.count == 1 })
      await withCheckedContinuation { continuation in session.stop { continuation.resume() } }
    }

    @Test("LUB-1026: A session with no video encoding refuses to start")
    func sessionWithNoVideoEncodingRefusesToStart() async {
      let runtime = makeProgramRuntime()
      runtime.updateProgram(Self.outputConfiguration())
      let session = ActiveProgramOutputSession(
        currentProgramRuntime: runtime, mediaHub: ProgramOutputMediaHub(),
        encodesMainVideo: false, audioMixer: ProgramMainAudioMixerSpy())
      let finished = expectation(description: "output start finished")
      var startError: Error?
      session.start(
        programPreferences: .init(), audioDeviceIDsByInputKey: [:],
        eventHandler: { _ in }, failureHandler: { _ in },
        completionHandler: { result in
          if case .failure(let error) = result { startError = error }
          finished.fulfill()
        })
      await fulfillment(of: [finished], timeout: 2)
      guard case .noVideoEncoding = startError as? ActiveProgramOutputSessionError else {
        return fail("Expected noVideoEncoding, got \(String(describing: startError))")
      }
      expectTrue(!session.isRunning)
    }

    @Test("LUB-1059: An output session refuses a rendition larger than its Canvas")
    func outputSessionRefusesRenditionLargerThanItsCanvas() async throws {
      let mixer = ProgramMainAudioMixerSpy()
      let runtime = makeProgramRuntime()
      runtime.updateProgram(Self.outputConfiguration())
      let rendition = ProgramOutputVideoRendition(
        width: 32, height: 32, frameRate: 30, videoBitRate: 500_000, profile: .main,
        keyFrameIntervalSeconds: 2)
      let session = ActiveProgramOutputSession(
        currentProgramRuntime: runtime, mediaHub: ProgramOutputMediaHub(),
        additionalVideoEncodings: [
          ProgramOutputAdditionalVideoEncoding(
            mediaHub: ProgramOutputMediaHub(), rendition: rendition)
        ],
        audioMixer: mixer)
      let finished = expectation(description: "output start finished")
      var startError: Error?
      session.start(
        programPreferences: .init(), audioDeviceIDsByInputKey: [:],
        eventHandler: { _ in }, failureHandler: { _ in },
        completionHandler: { result in
          if case .failure(let error) = result { startError = error }
          finished.fulfill()
        })
      await fulfillment(of: [finished], timeout: 2)

      guard
        case .invalidVideoRendition(let refused) = startError as? ActiveProgramOutputSessionError
      else { return fail("Expected invalidVideoRendition, got \(String(describing: startError))") }
      assertEqual(refused, rendition)
      expectTrue(!session.isRunning)
    }

    @Test("LUB-1026: Unavailable recording audio track is presented as a flow interruption")
    func unavailableRecordingAudioTrackIsPresentedAsAFlowInterruption() {
      let error = ProgramOutputFlowInterruptionError.recordingAudioTrackUnavailable("Desk Mic")

      assertEqual(error.errorDialogKind, .recordingAudioTrackUnavailable)
      assertEqual(
        error.localizedDescription,
        "The recording audio track could not be started: Desk Mic"
      )
    }

    @Test("LUB-1067: Workspace media hub delivers same sample to independent services")
    func workspaceMediaHubDeliversSameSampleToIndependentServices() async throws {
      let recording = SampleBufferSpy()
      let service = SampleBufferSpy()
      let hub = ProgramOutputMediaHub()
      _ = hub.subscribe(mainVideo: recording.receive, mainAudioMix: { _ in })
      _ = hub.subscribe(mainVideo: service.receive, mainAudioMix: { _ in })
      var createdSampleBuffer: CMSampleBuffer?
      assertEqual(
        CMSampleBufferCreate(
          allocator: kCFAllocatorDefault,
          dataBuffer: nil,
          dataReady: true,
          makeDataReadyCallback: nil,
          refcon: nil,
          formatDescription: nil,
          sampleCount: 0,
          sampleTimingEntryCount: 0,
          sampleTimingArray: nil,
          sampleSizeEntryCount: 0,
          sampleSizeArray: nil,
          sampleBufferOut: &createdSampleBuffer),
        noErr)
      let sampleBuffer = try unwrap(createdSampleBuffer)

      hub.publishMainVideo(sampleBuffer)

      let didDeliverToBothServices = await waitUntil {
        recording.sampleBuffer != nil && service.sampleBuffer != nil
      }
      assertTrue(didDeliverToBothServices)
      assertTrue(recording.sampleBuffer === sampleBuffer)
      assertTrue(service.sampleBuffer === sampleBuffer)
    }

    @Test("LUB-1067: Workspace media hub broadcasts output stop boundary to subscribers")
    func workspaceMediaHubBroadcastsOutputStopBoundaryToSubscribers() async {
      let first = CallbackSpy()
      let removed = CallbackSpy()
      let hub = ProgramOutputMediaHub()
      _ = hub.subscribe(
        mainVideo: { _ in }, mainAudioMix: { _ in }, outputWillStop: first.receive)
      let removedSubscription = hub.subscribe(
        mainVideo: { _ in }, mainAudioMix: { _ in }, outputWillStop: removed.receive)
      hub.unsubscribe(removedSubscription)

      hub.publishOutputWillStop()

      let didBroadcastStop = await waitUntil { first.count == 1 }
      assertTrue(didBroadcastStop)
      assertEqual(first.count, 1)
      assertEqual(removed.count, 0)
    }

    @Test("LUB-1055: Monitor configures workspace engine without real hardware")
    func monitorConfiguresWorkspaceEngineWithoutRealHardware() async {
      let channel = ProgramAudioChannel(
        component: .inputAudioDevice(InputAudioDeviceComponent()))
      let channels = [channel]
      let monitor = ProgramAudioMonitor(engine: WorkspaceAudioEngine(hardwareEnabled: false))
      let started = expectation(description: "monitor configured")
      let resultSpy = ResultSpy()

      monitor.restart(
        audioChannels: channels,
        inputAudioDeviceMappings: [
          channels.inputAudioDeviceMappingKey(for: channel): "not-a-device"
        ],
        programPreferences: ProgramPreferences(),
        inputPassthroughChannelKeys: [],
        peakMeter: .init(),
        completionHandler: { result in
          resultSpy.receive(result)
          started.fulfill()
        })

      await fulfillment(of: [started], timeout: 1)
      assertTrue(resultSpy.succeeded)
      await withCheckedContinuation { continuation in
        monitor.stop { continuation.resume() }
      }
    }

    @Test("LUB-1026: Stop while starting completes start exactly once")
    func stopWhileStartingCompletesStartExactlyOnce() async {
      let runtime = makeProgramRuntime()
      runtime.updateProgram(Self.outputConfiguration())
      let session = ActiveProgramOutputSession(
        currentProgramRuntime: runtime,
        mediaHub: ProgramOutputMediaHub(),
        captureSessionCoordinator: WorkspaceCaptureSessionCoordinator())
      let startCompleted = expectation(description: "start completed")
      let stopCompleted = expectation(description: "stop completed")
      var startCompletionCount = 0
      var startError: Error?

      session.start(
        programPreferences: ProgramPreferences(),
        audioDeviceIDsByInputKey: [:],
        eventHandler: { _ in },
        failureHandler: { _ in },
        completionHandler: { result in
          startCompletionCount += 1
          if case .failure(let error) = result { startError = error }
          startCompleted.fulfill()
        })

      session.stop { stopCompleted.fulfill() }

      await fulfillment(of: [startCompleted, stopCompleted], timeout: 2)
      try? await Task.sleep(for: .milliseconds(20))
      assertEqual(startCompletionCount, 1)
      assertTrue(startError is CancellationError)
    }

    @Test("LUB-1026: Stop before start makes session terminal")
    func stopBeforeStartMakesSessionTerminal() async {
      let session = ActiveProgramOutputSession(
        currentProgramRuntime: makeProgramRuntime(),
        mediaHub: ProgramOutputMediaHub(),
        captureSessionCoordinator: WorkspaceCaptureSessionCoordinator())

      await withCheckedContinuation { continuation in
        session.stop { continuation.resume() }
      }

      let startRejected = expectation(description: "start rejected")
      session.start(
        programPreferences: ProgramPreferences(),
        audioDeviceIDsByInputKey: [:],
        eventHandler: { _ in },
        failureHandler: { _ in },
        completionHandler: { result in
          guard case .failure(let error) = result else {
            fail("A stopped one-shot session must reject start")
            startRejected.fulfill()
            return
          }
          guard let sessionError = error as? ActiveProgramOutputSessionError,
            case .sessionAlreadyUsed = sessionError
          else {
            fail("Unexpected start rejection: \(error)")
            startRejected.fulfill()
            return
          }
          startRejected.fulfill()
        })

      await fulfillment(of: [startRejected], timeout: 1)
    }

    @Test("LUB-1055: Workspace audio capture is shared and consumer unsubscribe does not stop it")
    func workspaceAudioCaptureIsSharedAndConsumerUnsubscribeDoesNotStopIt() async {
      let capture = DelayedAudioCaptureService()
      let captureStarted = expectation(description: "capture start requested")
      capture.startRequested = { captureStarted.fulfill() }
      let coordinator = WorkspaceCaptureSessionCoordinator(
        captureServiceFactory: { CameraCaptureService() },
        audioCaptureServiceFactory: { capture })
      let firstStarted = expectation(description: "first consumer started")
      let secondStarted = expectation(description: "second consumer started")
      let first = coordinator.subscribeAudio(
        deviceID: "device", failureHandler: { _ in }, sampleHandler: { _ in },
        completionHandler: { _ in firstStarted.fulfill() })
      let second = coordinator.subscribeAudio(
        deviceID: "device", failureHandler: { _ in }, sampleHandler: { _ in },
        completionHandler: { _ in secondStarted.fulfill() })
      await fulfillment(of: [captureStarted], timeout: 1)
      assertEqual(capture.startCount, 1)
      capture.completeStart()
      await fulfillment(of: [firstStarted, secondStarted], timeout: 1)

      coordinator.unsubscribeAudio(first)
      coordinator.unsubscribeAudio(second)
      assertEqual(capture.stopCount, 0)
      assertTrue(capture.isActive)

      let workspaceStopped = expectation(description: "workspace capture stopped")
      coordinator.stopAndReset { workspaceStopped.fulfill() }
      await fulfillment(of: [workspaceStopped], timeout: 1)
      assertEqual(capture.stopCount, 1)
      assertFalse(capture.isActive)
    }

    @Test(
      "LUB-1055: Workspace audio subscribe during shutdown is cancelled once without creating capture"
    ) func workspaceAudioSubscribeDuringShutdownIsCancelledOnceWithoutCreatingCapture() async {
      let capture = DelayedAudioCaptureService()
      let coordinator = WorkspaceCaptureSessionCoordinator(
        captureServiceFactory: { CameraCaptureService() },
        audioCaptureServiceFactory: { capture })
      let firstStarted = expectation(description: "first capture start requested")
      capture.startRequested = { firstStarted.fulfill() }
      _ = coordinator.subscribeAudio(
        deviceID: "device", failureHandler: { _ in }, sampleHandler: { _ in },
        completionHandler: { _ in })
      await fulfillment(of: [firstStarted], timeout: 1)

      let stopped = expectation(description: "workspace stopped")
      coordinator.stopAndReset { stopped.fulfill() }
      let rejected = expectation(description: "shutdown subscription rejected once")
      rejected.expectedFulfillmentCount = 1
      _ = coordinator.subscribeAudio(
        deviceID: "other", failureHandler: { _ in }, sampleHandler: { _ in },
        completionHandler: { result in
          guard case .failure(let error) = result, error is CancellationError else {
            fail("Shutdown subscription must receive CancellationError")
            return
          }
          rejected.fulfill()
        })
      assertEqual(capture.startCount, 1)
      capture.completeStart()
      await fulfillment(of: [rejected, stopped], timeout: 1)
      assertEqual(capture.stopCount, 2)
      assertFalse(capture.isActive)
    }

    @Test("LUB-1055: Workspace audio unsubscribe while starting does not stop capture")
    func workspaceAudioUnsubscribeWhileStartingDoesNotStopCapture() async {
      let capture = DelayedAudioCaptureService()
      let startRequested = expectation(description: "capture start requested")
      capture.startRequested = { startRequested.fulfill() }
      let coordinator = WorkspaceCaptureSessionCoordinator(
        captureServiceFactory: { CameraCaptureService() },
        audioCaptureServiceFactory: { capture })
      let completed = expectation(description: "start completion delivered once")
      completed.expectedFulfillmentCount = 1
      let subscription = coordinator.subscribeAudio(
        deviceID: "device", failureHandler: { _ in }, sampleHandler: { _ in },
        completionHandler: { _ in completed.fulfill() })
      await fulfillment(of: [startRequested], timeout: 1)

      coordinator.unsubscribeAudio(subscription)
      assertEqual(capture.stopCount, 0)
      capture.completeStart()
      await fulfillment(of: [completed], timeout: 1)
      assertTrue(capture.isActive)

      let stopped = expectation(description: "workspace stopped")
      coordinator.stopAndReset { stopped.fulfill() }
      await fulfillment(of: [stopped], timeout: 1)
      assertEqual(capture.stopCount, 1)
    }

    @Test("LUB-1055: Workspace audio start failure completes every subscriber once")
    func workspaceAudioStartFailureCompletesEverySubscriberOnce() async {
      let capture = DelayedAudioCaptureService()
      let coordinator = WorkspaceCaptureSessionCoordinator(
        captureServiceFactory: { CameraCaptureService() },
        audioCaptureServiceFactory: { capture })
      let first = expectation(description: "first completion")
      let second = expectation(description: "second completion")
      first.expectedFulfillmentCount = 1
      second.expectedFulfillmentCount = 1
      _ = coordinator.subscribeAudio(
        deviceID: "device", failureHandler: { _ in }, sampleHandler: { _ in },
        completionHandler: { result in
          if case .success = result { fail("Expected start failure") }
          first.fulfill()
        })
      _ = coordinator.subscribeAudio(
        deviceID: "device", failureHandler: { _ in }, sampleHandler: { _ in },
        completionHandler: { result in
          if case .success = result { fail("Expected start failure") }
          second.fulfill()
        })

      capture.failStart(FakeAudioCaptureError.expected)
      await fulfillment(of: [first, second], timeout: 1)
      assertEqual(capture.startCount, 1)
      assertFalse(capture.isActive)

      let stopped = expectation(description: "workspace stopped")
      coordinator.stopAndReset { stopped.fulfill() }
      await fulfillment(of: [stopped], timeout: 1)
      assertEqual(capture.stopCount, 1)
    }

    @Test("LUB-1055: Workspace audio start failure retires subscribers before retry")
    func workspaceAudioStartFailureRetiresSubscribersBeforeRetry() async throws {
      let capture = DelayedAudioCaptureService()
      let coordinator = WorkspaceCaptureSessionCoordinator(
        captureServiceFactory: { CameraCaptureService() },
        audioCaptureServiceFactory: { capture })
      let failedStart = expectation(description: "first start failure")
      let retiredSubscriberReceivedSample = expectation(description: "retired subscriber sample")
      retiredSubscriberReceivedSample.isInverted = true
      _ = coordinator.subscribeAudio(
        deviceID: "device",
        failureHandler: { _ in },
        sampleHandler: { _ in retiredSubscriberReceivedSample.fulfill() },
        completionHandler: { result in
          if case .success = result { fail("Expected start failure") }
          failedStart.fulfill()
        })

      capture.failStart(FakeAudioCaptureError.expected)
      await fulfillment(of: [failedStart], timeout: 1)
      assertEqual(capture.stopCount, 1)

      let retriedStart = expectation(description: "retry start")
      let retrySubscriberReceivedSample = expectation(description: "retry subscriber sample")
      _ = coordinator.subscribeAudio(
        deviceID: "device",
        failureHandler: { _ in },
        sampleHandler: { _ in retrySubscriberReceivedSample.fulfill() },
        completionHandler: { result in
          if case .failure(let error) = result { fail("Unexpected retry failure: \(error)") }
          retriedStart.fulfill()
        })
      capture.completeStart()
      await fulfillment(of: [retriedStart], timeout: 1)

      capture.emit(try makeEmptySampleBuffer())
      await fulfillment(of: [retrySubscriberReceivedSample], timeout: 1)
      await fulfillment(of: [retiredSubscriberReceivedSample], timeout: 0.05)
    }

    @Test(
      "LUB-1055: Workspace audio runtime failure retires capture and next subscription recreates it"
    ) func workspaceAudioRuntimeFailureRetiresCaptureAndNextSubscriptionRecreatesIt() async {
      let failedCapture = DelayedAudioCaptureService()
      let replacementCapture = DelayedAudioCaptureService()
      let captures = AudioCaptureServiceSequence([failedCapture, replacementCapture])
      let coordinator = WorkspaceCaptureSessionCoordinator(
        captureServiceFactory: { CameraCaptureService() },
        audioCaptureServiceFactory: { captures.next() })
      let firstStarted = expectation(description: "first capture started")
      let runtimeFailure = expectation(description: "runtime failure delivered")
      _ = coordinator.subscribeAudio(
        deviceID: "device",
        failureHandler: { _ in runtimeFailure.fulfill() },
        sampleHandler: { _ in },
        completionHandler: { _ in firstStarted.fulfill() })
      failedCapture.completeStart()
      await fulfillment(of: [firstStarted], timeout: 1)

      var previousFormat = AudioStreamBasicDescription()
      previousFormat.mSampleRate = 44_100
      var currentFormat = AudioStreamBasicDescription()
      currentFormat.mSampleRate = 48_000
      failedCapture.emitRuntimeFailure(
        .audioFormatChanged(
          deviceID: "device", previous: previousFormat, current: currentFormat))
      await fulfillment(of: [runtimeFailure], timeout: 1)
      assertEqual(failedCapture.stopCount, 1)

      let replacementStarted = expectation(description: "replacement capture started")
      _ = coordinator.subscribeAudio(
        deviceID: "device", failureHandler: { _ in }, sampleHandler: { _ in },
        completionHandler: { _ in replacementStarted.fulfill() })
      replacementCapture.completeStart()
      await fulfillment(of: [replacementStarted], timeout: 1)
      assertEqual(replacementCapture.startCount, 1)

      let stopped = expectation(description: "workspace stopped")
      coordinator.stopAndReset { stopped.fulfill() }
      await fulfillment(of: [stopped], timeout: 1)
    }

    @Test(
      "LUB-1055: Retired audio capture rejects stale callback without corrupting dispatch fence")
    func retiredAudioCaptureRejectsStaleCallbackWithoutCorruptingDispatchFence() async throws {
      let capture = DelayedAudioCaptureService()
      let coordinator = WorkspaceCaptureSessionCoordinator(
        captureServiceFactory: { CameraCaptureService() },
        audioCaptureServiceFactory: { capture })
      let started = expectation(description: "capture started")
      let subscription = coordinator.subscribeAudio(
        deviceID: "device", failureHandler: { _ in }, sampleHandler: { _ in },
        completionHandler: { _ in started.fulfill() })
      capture.completeStart()
      await fulfillment(of: [started], timeout: 1)

      var previousFormat = AudioStreamBasicDescription()
      previousFormat.mSampleRate = 44_100
      var currentFormat = AudioStreamBasicDescription()
      currentFormat.mSampleRate = 48_000
      capture.emitRuntimeFailure(
        .audioFormatChanged(
          deviceID: "device", previous: previousFormat, current: currentFormat))

      // The service may already have copied its callback when retirement wins.
      // Rejecting that stale callback must not decrement a dispatch that was
      // never accepted or strand a later unsubscribe completion.
      capture.emit(try makeEmptySampleBuffer())
      let unsubscribeCompletion = CallbackSpy()
      coordinator.unsubscribeAudio(subscription) { unsubscribeCompletion.receive() }
      assertEqual(unsubscribeCompletion.count, 1)
    }

    @Test("LUB-1055: Workspace audio runtime failure during start fails start completion")
    func workspaceAudioRuntimeFailureDuringStartFailsStartCompletion() async {
      let capture = DelayedAudioCaptureService()
      let coordinator = WorkspaceCaptureSessionCoordinator(
        captureServiceFactory: { CameraCaptureService() },
        audioCaptureServiceFactory: { capture })
      let runtimeFailureDelivered = expectation(description: "runtime failure delivered")
      let startCompleted = expectation(description: "start completion failed")
      var previousFormat = AudioStreamBasicDescription()
      previousFormat.mSampleRate = 44_100
      var currentFormat = AudioStreamBasicDescription()
      currentFormat.mSampleRate = 48_000
      let failure = CaptureSessionRuntimeFailure.audioFormatChanged(
        deviceID: "device", previous: previousFormat, current: currentFormat)

      _ = coordinator.subscribeAudio(
        deviceID: "device",
        failureHandler: { received in
          assertEqual(received, failure)
          runtimeFailureDelivered.fulfill()
        },
        sampleHandler: { _ in },
        completionHandler: { result in
          guard case .failure(let error) = result,
            let received = error as? CaptureSessionRuntimeFailure
          else {
            fail("Expected start to fail after the runtime failure")
            startCompleted.fulfill()
            return
          }
          assertEqual(received, failure)
          startCompleted.fulfill()
        })

      capture.emitRuntimeFailure(failure)
      await fulfillment(of: [runtimeFailureDelivered], timeout: 1)
      capture.completeStart()
      await fulfillment(of: [startCompleted], timeout: 1)
      assertEqual(capture.stopCount, 1)
    }

    @Test("LUB-1055: Workspace shutdown waits for runtime failed audio capture to stop")
    func workspaceShutdownWaitsForRuntimeFailedAudioCaptureToStop() async {
      let capture = DelayedAudioCaptureService()
      capture.completesStopImmediately = false
      let coordinator = WorkspaceCaptureSessionCoordinator(
        captureServiceFactory: { CameraCaptureService() },
        audioCaptureServiceFactory: { capture })
      let started = expectation(description: "capture started")
      _ = coordinator.subscribeAudio(
        deviceID: "device", failureHandler: { _ in }, sampleHandler: { _ in },
        completionHandler: { _ in started.fulfill() })
      capture.completeStart()
      await fulfillment(of: [started], timeout: 1)

      var previousFormat = AudioStreamBasicDescription()
      previousFormat.mSampleRate = 44_100
      var currentFormat = AudioStreamBasicDescription()
      currentFormat.mSampleRate = 48_000
      capture.emitRuntimeFailure(
        .audioFormatChanged(
          deviceID: "device", previous: previousFormat, current: currentFormat))
      assertEqual(capture.stopCount, 1)

      let stopped = expectation(description: "workspace stopped after failed capture stops")
      coordinator.stopAndReset { stopped.fulfill() }
      assertFalse(coordinator.isFullyStopped())

      capture.completeStop()
      await fulfillment(of: [stopped], timeout: 1)
      assertTrue(coordinator.isFullyStopped())
    }

    @Test("LUB-1055: Program audio restart stop cancels pending completion exactly once")
    func programAudioRestartStopCancelsPendingCompletionExactlyOnce() async {
      let capture = DelayedAudioCaptureService()
      let startRequested = expectation(description: "capture start requested")
      capture.startRequested = { startRequested.fulfill() }
      let controller = ProgramAudioInputCaptureController(makeCaptureService: { capture })
      let channel = ProgramAudioChannel(
        component: .inputAudioDevice(InputAudioDeviceComponent()))
      let channels = [channel]
      let completion = AudioRestartResultSpy()
      let completionDelivered = expectation(description: "restart completion")

      controller.restart(
        audioChannels: channels,
        inputAudioDeviceMappings: [channels.inputAudioDeviceMappingKey(for: channel): "device"],
        failureHandler: { _ in },
        sampleHandler: { _, _ in },
        completionHandler: {
          completion.receive($0)
          completionDelivered.fulfill()
        })
      await fulfillment(of: [startRequested], timeout: 1)

      controller.stop()
      await fulfillment(of: [completionDelivered], timeout: 1)
      assertEqual(completion.count, 1)
      assertTrue(completion.lastErrorIsCancellation)

      capture.completeStart()
      assertEqual(completion.count, 1)
    }

    @Test("LUB-1055: Program audio restart synchronous nested failure completes exactly once")
    func programAudioRestartSynchronousNestedFailureCompletesExactlyOnce() async {
      let firstCapture = ImmediateAudioCaptureService(result: .success(()))
      let secondCapture = ImmediateAudioCaptureService(
        result: .failure(FakeAudioCaptureError.expected))
      let factory = AudioCaptureServiceSequence([firstCapture, secondCapture])
      let controller = ProgramAudioInputCaptureController(makeCaptureService: { factory.next() })
      let firstChannel = ProgramAudioChannel(
        id: "first",
        component: .inputAudioDevice(InputAudioDeviceComponent()))
      let secondChannel = ProgramAudioChannel(
        id: "second",
        component: .inputAudioDevice(InputAudioDeviceComponent()))
      let channels = [firstChannel, secondChannel]
      let completion = AudioRestartResultSpy()
      let completionDelivered = expectation(description: "restart completion")

      controller.restart(
        audioChannels: channels,
        inputAudioDeviceMappings: [
          channels.inputAudioDeviceMappingKey(for: firstChannel): "first-device",
          channels.inputAudioDeviceMappingKey(for: secondChannel): "second-device",
        ],
        failureHandler: { _ in },
        sampleHandler: { _, _ in },
        completionHandler: {
          completion.receive($0)
          completionDelivered.fulfill()
        })

      await fulfillment(of: [completionDelivered], timeout: 1)
      assertEqual(completion.count, 1)
      assertFalse(completion.succeeded)
      assertFalse(completion.lastErrorIsCancellation)
    }

    @Test("LUB-1060: Session record service has no capture startup and becomes terminal")
    func sessionRecordServiceHasNoCaptureStartupAndBecomesTerminal() async throws {
      let baseDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
      try FileManager.default.createDirectory(
        at: baseDirectory, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: baseDirectory) }

      let service = try SessionRecordService(
        baseDirectory: baseDirectory,
        recordID: "lifecycle-test",
        writerConfiguration: SegmentedMP4WriterConfiguration(
          width: 16, height: 16, frameRate: 30, videoBitRate: 100_000),
        audioTracks: [
          SessionRecordAudioTrack(
            key: "input", deviceID: "device", trackID: "input",
            displayName: "Input", fileNameStem: "InputDevices/Input")
        ],
        failureHandler: { error in fail("Unexpected record failure: \(error)") })
      try service.start()

      let stopCompleted = expectation(description: "record stop completed")
      service.stopPreservingIncompletePackage { result in
        guard case .discarded = result else {
          fail("Expected the package without video to be discarded")
          stopCompleted.fulfill()
          return
        }
        stopCompleted.fulfill()
      }
      await fulfillment(of: [stopCompleted], timeout: 2)

      let repeatedStop = expectation(description: "terminal result returned once to repeat caller")
      service.stop { result in
        guard case .discarded = result else {
          fail("Repeated stop must return the stored terminal result")
          repeatedStop.fulfill()
          return
        }
        repeatedStop.fulfill()
      }
      await fulfillment(of: [repeatedStop], timeout: 1)

      assertThrowsError(try service.start()) { error in
        guard let serviceError = error as? SessionRecordServiceError,
          case .alreadyStarted = serviceError
        else {
          fail("Stopped record service must reject reuse")
          return
        }
      }
    }

    @Test("LUB-1081.1: Session record service reserves its package when created")
    func sessionRecordServiceReservesPackageWhenCreated() async throws {
      let baseDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
      try FileManager.default.createDirectory(
        at: baseDirectory, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: baseDirectory) }

      let service = try SessionRecordService(
        baseDirectory: baseDirectory,
        recordID: "stop-order-test",
        writerConfiguration: SegmentedMP4WriterConfiguration(
          width: 16, height: 16, frameRate: 30, videoBitRate: 100_000),
        audioTracks: [],
        failureHandler: { error in fail("Unexpected record failure: \(error)") })

      try service.start()
      assertTrue(FileManager.default.fileExists(atPath: service.packageDirectory.path))

      let stopped = expectation(description: "record stopped")
      service.stopPreservingIncompletePackage { _ in stopped.fulfill() }
      await fulfillment(of: [stopped], timeout: 2)
      assertFalse(FileManager.default.fileExists(atPath: service.packageDirectory.path))
    }

    @Test("LUB-1060: Pending initial canvas video fails instead of dropping its start")
    func pendingInitialCanvasVideoFailsInsteadOfDroppingItsStart() throws {
      var window = SessionRecordPendingVideoWindow(
        maximumDuration: CMTime(value: 2, timescale: 1))
      let first = try makeTimedSampleBuffer(seconds: 0)
      let second = try makeTimedSampleBuffer(seconds: 2)

      assertTrue(window.append(first))
      assertTrue(window.append(second))
      let retained = window.drain()
      assertEqual(retained.count, 2)
      assertTrue(retained[0] === first)

      assertTrue(window.append(first))
      assertFalse(window.append(try makeTimedSampleBuffer(seconds: 3)))
      assertTrue(window.drain().isEmpty)
      assertTrue(window.append(first))
      assertTrue(window.drain().isEmpty)
    }

    @Test("LUB-1081.2: Session record service shifts a colliding record ID by a millisecond")
    func sessionRecordServiceShiftsCollidingRecordID() throws {
      let baseDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
      try FileManager.default.createDirectory(
        at: baseDirectory, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: baseDirectory) }
      let configuration = SegmentedMP4WriterConfiguration(
        width: 16, height: 16, frameRate: 30, videoBitRate: 100_000)
      let date = Date(timeIntervalSince1970: 1_797_000_000.643)
      func make() throws -> SessionRecordService {
        try SessionRecordService.withUniqueRecordID(date: date) { recordID in
          try SessionRecordService(
            baseDirectory: baseDirectory, recordID: recordID,
            writerConfiguration: configuration, audioTracks: [], failureHandler: { _ in })
        }
      }
      let first = try make()
      let second = try make()
      let third = try make()
      assertEqual(
        first.packageDirectory.deletingPathExtension().lastPathComponent,
        SessionRecordService.makeRecordID(date: date))
      assertEqual(
        second.packageDirectory.deletingPathExtension().lastPathComponent,
        SessionRecordService.makeRecordID(date: date.addingTimeInterval(0.001)))
      assertEqual(
        third.packageDirectory.deletingPathExtension().lastPathComponent,
        SessionRecordService.makeRecordID(date: date.addingTimeInterval(0.002)))
      assertThrowsError(
        try SessionRecordService(
          baseDirectory: baseDirectory, recordID: SessionRecordService.makeRecordID(date: date),
          writerConfiguration: configuration, audioTracks: [], failureHandler: { _ in })
      ) { error in
        guard case .recordingPackageAlreadyExists? = error as? SessionRecordServiceError else {
          fail("Expected the package reservation collision, got \(error)")
          return
        }
      }
    }

    @Test("LUB-1060: Session record service normal stop without first video is benign")
    func sessionRecordServiceNormalStopWithoutFirstVideoIsBenign() async throws {
      let baseDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
      try FileManager.default.createDirectory(
        at: baseDirectory, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: baseDirectory) }

      let service = try SessionRecordService(
        baseDirectory: baseDirectory,
        recordID: "missing-video-stop-test",
        writerConfiguration: SegmentedMP4WriterConfiguration(
          width: 16, height: 16, frameRate: 30, videoBitRate: 100_000),
        audioTracks: [],
        firstVideoAccepted: { _ in fail("A recording without video must not publish its URL") },
        failureHandler: { error in fail("Unexpected record failure: \(error)") })
      try service.start()

      let stopped = expectation(description: "normal stop preserves the empty recording")
      service.stop { result in
        guard case .discarded = result else {
          fail("Expected normal stop without video to discard the empty package")
          stopped.fulfill()
          return
        }
        stopped.fulfill()
      }
      await fulfillment(of: [stopped], timeout: 1)
      assertFalse(FileManager.default.fileExists(atPath: service.packageDirectory.path))
    }

    private func makeProgramRuntime() -> ProgramRuntime {
      ProgramRuntime(captureSessionCoordinator: WorkspaceCaptureSessionCoordinator())
    }

    private func waitUntil(
      timeout: TimeInterval = 2,
      condition: () -> Bool
    ) async -> Bool {
      let deadline = Date().addingTimeInterval(timeout)
      while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
      }
      return condition()
    }

    private static func outputConfiguration(
      audioChannels: [ProgramAudioChannel] = [ProgramAudioChannel(component: .silentAudio)]
    ) -> ProgramRuntimeConfiguration {
      ProgramRuntimeConfiguration(
        composite: CompositeProgramDefinition(),
        audioChannels: audioChannels,
        canvasWidth: 16,
        canvasHeight: 16,
        outputWidth: 16,
        outputHeight: 16,
        frameRate: 30,
        timeSeconds: 0,
        videoPTSMasterCameraID: nil,
        cameraIDsByInputKey: [:],
        cameraInputColorOverrides: [:],
        backgroundRemovalInputKeys: []
      )
    }

    private func expectation(description: String) -> TestExpectation {
      TestExpectation(description: description)
    }

    private func fulfillment(of expectations: [TestExpectation], timeout: TimeInterval) async {
      let deadline = DispatchTime.now() + timeout
      for expectation in expectations {
        let fulfilled = await withCheckedContinuation { continuation in
          DispatchQueue.global().async {
            continuation.resume(returning: expectation.wait(until: deadline))
          }
        }
        if expectation.isInverted {
          if fulfilled {
            Issue.record(TestFailure("Unexpected fulfillment: \(expectation.description)"))
          }
        } else if !fulfilled {
          Issue.record(TestFailure("Timed out waiting for \(expectation.description)"))
        }
      }
    }
  }
}

private final class TestExpectation: @unchecked Sendable {
  let description: String
  var isInverted = false
  var expectedFulfillmentCount = 1
  private let semaphore = DispatchSemaphore(value: 0)
  private let lock = NSLock()
  private var fulfillmentCount = 0

  init(description: String) { self.description = description }

  func fulfill() {
    let shouldSignal = lock.withLock { () -> Bool in
      fulfillmentCount += 1
      return fulfillmentCount <= expectedFulfillmentCount
    }
    if shouldSignal { semaphore.signal() }
  }

  func wait(until deadline: DispatchTime) -> Bool {
    for _ in 0..<expectedFulfillmentCount {
      if semaphore.wait(timeout: deadline) != .success { return false }
    }
    return true
  }
}

private struct TestFailure: Error, CustomStringConvertible {
  let description: String
  init(_ description: String) { self.description = description }
}

private func assertEqual<Value: Equatable>(_ actual: Value, _ expected: Value) {
  if actual != expected { Issue.record(TestFailure("Expected \(expected), got \(actual)")) }
}

private func assertTrue(_ value: Bool) {
  if !value { Issue.record(TestFailure("Expected true")) }
}

private func assertFalse(_ value: Bool) {
  if value { Issue.record(TestFailure("Expected false")) }
}

private func fail(_ message: String = "Test failed") {
  Issue.record(TestFailure(message))
}

private func unwrap<Value>(_ value: Value?) throws -> Value { try require(value) }

private func assertThrowsError<Value>(
  _ expression: @autoclosure () throws -> Value,
  _ handler: (Error) -> Void = { _ in }
) {
  do {
    _ = try expression()
    Issue.record(TestFailure("Expected an error"))
  } catch {
    handler(error)
  }
}

private func makeEmptySampleBuffer() throws -> CMSampleBuffer {
  var sampleBuffer: CMSampleBuffer?
  let status = CMSampleBufferCreate(
    allocator: kCFAllocatorDefault,
    dataBuffer: nil,
    dataReady: true,
    makeDataReadyCallback: nil,
    refcon: nil,
    formatDescription: nil,
    sampleCount: 0,
    sampleTimingEntryCount: 0,
    sampleTimingArray: nil,
    sampleSizeEntryCount: 0,
    sampleSizeArray: nil,
    sampleBufferOut: &sampleBuffer)
  assertEqual(status, noErr)
  return try unwrap(sampleBuffer)
}

private func makeTimedSampleBuffer(seconds: Int64) throws -> CMSampleBuffer {
  var timing = CMSampleTimingInfo(
    duration: .invalid, presentationTimeStamp: CMTime(value: seconds, timescale: 1),
    decodeTimeStamp: .invalid)
  var sampleBuffer: CMSampleBuffer?
  let status = CMSampleBufferCreate(
    allocator: kCFAllocatorDefault,
    dataBuffer: nil,
    dataReady: true,
    makeDataReadyCallback: nil,
    refcon: nil,
    formatDescription: nil,
    sampleCount: 0,
    sampleTimingEntryCount: 1,
    sampleTimingArray: &timing,
    sampleSizeEntryCount: 0,
    sampleSizeArray: nil,
    sampleBufferOut: &sampleBuffer)
  assertEqual(status, noErr)
  return try unwrap(sampleBuffer)
}

private final class SplitPreviewTick: WorkspaceProgramClockReceiver {
  let halfway = DispatchSemaphore(value: 0)
  let resume = DispatchSemaphore(value: 0)
  private let landscape: ProgramRuntime
  private let portrait: ProgramRuntime

  init(landscape: ProgramRuntime, portrait: ProgramRuntime) {
    self.landscape = landscape
    self.portrait = portrait
  }

  func programClockDidTick(_ tick: WorkspaceProgramClockTick) {
    landscape.programClockDidTick(tick)
    if tick.index == 0 {
      halfway.signal()
      // Give a racing subscription a chance to finish. A synchronized
      // start waits for this delivery, so it must also be able to time out.
      _ = resume.wait(timeout: .now() + .milliseconds(100))
    }
    portrait.programClockDidTick(tick)
  }
}

private final class SampleBufferSpy: @unchecked Sendable {
  private let lock = NSLock()
  private var storedSampleBuffer: CMSampleBuffer?
  private var first: CMSampleBuffer?
  var firstSample: CMSampleBuffer? { lock.withLock { first } }
  var sampleBuffer: CMSampleBuffer? { lock.withLock { storedSampleBuffer } }
  func receive(_ sampleBuffer: CMSampleBuffer) {
    lock.withLock {
      if first == nil { first = sampleBuffer }
      storedSampleBuffer = sampleBuffer
    }
  }
}

private final class ProgramMainAudioMixerSpy: ProgramMainAudioMixing, @unchecked Sendable {
  private let lock = NSLock()
  private var startCompletion: (@Sendable () -> Void)?
  private var storedGainUpdates: [ProgramPreferences] = []
  private var mainAudioMixHandlers: [UUID: @Sendable (CMSampleBuffer) -> Void] = [:]

  var gainUpdates: [ProgramPreferences] { lock.withLock { storedGainUpdates } }
  var isStartPending: Bool { lock.withLock { startCompletion != nil } }

  func start(
    audioChannels _: [ProgramAudioChannel],
    inputAudioDeviceMappings _: [String: String],
    programPreferences _: ProgramPreferences,
    failureHandler _: @escaping @Sendable (CaptureSessionRuntimeFailure) -> Void,
    completionHandler: @escaping @Sendable () -> Void
  ) {
    lock.withLock { startCompletion = completionHandler }
  }

  func completeStart() {
    let completion = lock.withLock {
      let completion = startCompletion
      startCompletion = nil
      return completion
    }
    completion?()
  }

  func addMainAudioMixHandler(
    _ handler: @escaping @Sendable (CMSampleBuffer) -> Void
  ) -> UUID {
    let id = UUID()
    lock.withLock { mainAudioMixHandlers[id] = handler }
    return id
  }
  func removeMainAudioMixHandler(id: UUID) {
    lock.withLock { mainAudioMixHandlers[id] = nil }
  }
  func emitMainAudioMix(_ sampleBuffer: CMSampleBuffer) {
    let handlers = lock.withLock { Array(mainAudioMixHandlers.values) }
    for handler in handlers { handler(sampleBuffer) }
  }
  func updateGains(
    audioChannels _: [ProgramAudioChannel],
    programPreferences: ProgramPreferences
  ) {
    lock.withLock { storedGainUpdates.append(programPreferences) }
  }
  func noteVideoPresentationTime(_: CMTime) {}
  func stop(completionHandler: @escaping @Sendable () -> Void) { completionHandler() }
}

private final class CallbackSpy: @unchecked Sendable {
  private let lock = NSLock()
  private var storedCount = 0
  var count: Int { lock.withLock { storedCount } }
  func receive() { lock.withLock { storedCount += 1 } }
}

private final class ResultSpy: @unchecked Sendable {
  private let lock = NSLock()
  private var storedSucceeded = false
  var succeeded: Bool { lock.withLock { storedSucceeded } }
  func receive(_ result: Result<Void, any Error>) {
    lock.withLock {
      if case .success = result { storedSucceeded = true }
    }
  }
}

private final class AudioRestartResultSpy: @unchecked Sendable {
  private let lock = NSLock()
  private var results: [Result<Void, any Error>] = []
  var count: Int { lock.withLock { results.count } }
  var succeeded: Bool {
    lock.withLock {
      guard let result = results.last else { return false }
      if case .success = result { return true }
      return false
    }
  }
  var lastErrorIsCancellation: Bool {
    lock.withLock {
      guard let result = results.last, case .failure(let error) = result else { return false }
      return error is CancellationError
    }
  }
  func receive(_ result: Result<Void, any Error>) { lock.withLock { results.append(result) } }
}

private final class ImmediateAudioCaptureService: ProgramAudioCaptureStreaming, @unchecked Sendable
{
  let result: Result<Void, any Error>

  init(result: Result<Void, any Error>) { self.result = result }

  func startAudioCapture(
    audioDeviceID: String?,
    failureHandler: @escaping @Sendable (CaptureSessionRuntimeFailure) -> Void,
    handler: @escaping @Sendable (CMSampleBuffer) -> Void,
    completionHandler: @escaping @Sendable (Result<Void, any Error>) -> Void
  ) {
    _ = audioDeviceID
    _ = failureHandler
    _ = handler
    completionHandler(result)
  }

  func stop(completionHandler: @escaping @Sendable () -> Void) { completionHandler() }
}

private final class AudioCaptureServiceSequence: @unchecked Sendable {
  private let lock = NSLock()
  private var services: [any ProgramAudioCaptureStreaming]

  init(_ services: [any ProgramAudioCaptureStreaming]) { self.services = services }

  func next() -> any ProgramAudioCaptureStreaming {
    lock.withLock { services.removeFirst() }
  }
}

private final class DelayedAudioCaptureService: ProgramAudioCaptureStreaming, @unchecked Sendable {
  private struct State {
    var completion: (@Sendable (Result<Void, any Error>) -> Void)?
    var failureHandler: (@Sendable (CaptureSessionRuntimeFailure) -> Void)?
    var sampleHandler: (@Sendable (CMSampleBuffer) -> Void)?
    var isActive = false
    var stopCount = 0
    var stopCompletion: (@Sendable () -> Void)?
    var startCount = 0
  }

  private let lock = NSLock()
  private var state = State()
  var startRequested: (@Sendable () -> Void)?
  var completesStopImmediately = true
  var isActive: Bool { lock.withLock { state.isActive } }
  var stopCount: Int { lock.withLock { state.stopCount } }
  var startCount: Int { lock.withLock { state.startCount } }

  func startAudioCapture(
    audioDeviceID: String?,
    failureHandler: @escaping @Sendable (CaptureSessionRuntimeFailure) -> Void,
    handler: @escaping @Sendable (CMSampleBuffer) -> Void,
    completionHandler: @escaping @Sendable (Result<Void, any Error>) -> Void
  ) {
    _ = audioDeviceID
    lock.withLock {
      state.startCount += 1
      state.completion = completionHandler
      state.failureHandler = failureHandler
      state.sampleHandler = handler
    }
    startRequested?()
  }

  func completeStart() {
    completeStart(with: .success(()))
  }

  func failStart(_ error: any Error) {
    completeStart(with: .failure(error))
  }

  func emitRuntimeFailure(_ failure: CaptureSessionRuntimeFailure) {
    lock.withLock { state.failureHandler }?(failure)
  }

  func emit(_ sampleBuffer: CMSampleBuffer?) {
    guard let sampleBuffer else { return }
    lock.withLock { state.sampleHandler }?(sampleBuffer)
  }

  private func completeStart(with result: Result<Void, any Error>) {
    let completion = lock.withLock { () -> (@Sendable (Result<Void, any Error>) -> Void)? in
      if case .success = result { state.isActive = true }
      let completion = state.completion
      state.completion = nil
      return completion
    }
    completion?(result)
  }

  func stop(completionHandler: @escaping @Sendable () -> Void) {
    let completesImmediately = lock.withLock { () -> Bool in
      state.stopCount += 1
      state.isActive = false
      if !completesStopImmediately {
        state.stopCompletion = completionHandler
        return false
      }
      return true
    }
    if completesImmediately { completionHandler() }
  }

  func completeStop() {
    let completion = lock.withLock { () -> (@Sendable () -> Void)? in
      let completion = state.stopCompletion
      state.stopCompletion = nil
      return completion
    }
    completion?()
  }
}

private enum FakeAudioCaptureError: Error {
  case expected
}
