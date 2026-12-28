// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import AVFoundation
import AudioToolbox
import CoreMedia
import CoreVideo
@testable import LDTXAudioKit
@testable import LDTXMP4
import Testing

extension OutputTestSuite.AVAssetWriterLifecycleIntegrationTestSuite {
  @Suite
  struct H264VideoEncoderIntegrationTestSuite {
    @Test("LUB-1061: Asset writer lifecycle gate holds starts until finish completes")
    func testAssetWriterLifecycleGateHoldsStartsUntilFinishCompletes() {
      let finishEntered = DispatchSemaphore(value: 0)
      let releaseFinish = DispatchSemaphore(value: 0)
      let finishCompleted = DispatchSemaphore(value: 0)
      let startEntered = DispatchSemaphore(value: 0)

      AVAssetWriterLifecycleGate.finish(
        {
          finishEntered.signal()
          await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
              releaseFinish.wait()
              continuation.resume()
            }
          }
        },
        completion: { finishCompleted.signal() })
      assertEqual(finishEntered.wait(timeout: .now() + 1), .success)

      DispatchQueue.global().async {
        AVAssetWriterLifecycleGate.start { startEntered.signal() }
      }
      assertEqual(startEntered.wait(timeout: .now() + 0.05), .timedOut)

      releaseFinish.signal()
      assertEqual(finishCompleted.wait(timeout: .now() + 1), .success)
      assertEqual(startEntered.wait(timeout: .now() + 1), .success)
    }

    @Test("LUB-1061: Muxed segment timing ignores empty track at zero")
    func testMuxedSegmentTimingIgnoresEmptyTrackAtZero() throws {
      let timing = try unwrap(
        MuxedPassthroughSegmentedMP4Writer.segmentTiming(
          trackTimings: [
            MuxedPassthroughTrackTiming(
              earliestPresentationTimeSeconds: 0, durationSeconds: 0),
            MuxedPassthroughTrackTiming(
              earliestPresentationTimeSeconds: 2_170.915, durationSeconds: 0.002),
          ]))

      assertEqual(timing.earliestPresentationTimeSeconds, 2_170.915)
      assertEqual(timing.durationSeconds, 0.002)
    }

    @Test("LUB-1061: Muxed segment timing rejects tracks without effective media")
    func testMuxedSegmentTimingRejectsTracksWithoutEffectiveMedia() {
      assertNil(
        MuxedPassthroughSegmentedMP4Writer.segmentTiming(
          trackTimings: [
            MuxedPassthroughTrackTiming(
              earliestPresentationTimeSeconds: 0, durationSeconds: 0),
            MuxedPassthroughTrackTiming(
              earliestPresentationTimeSeconds: .nan, durationSeconds: 1),
          ]))
    }

    @Test("LUB-1061: Muxed writer omits only explicitly empty track reports")
    func testMuxedWriterOmitsOnlyExplicitlyEmptyTrackReports() {
      assertTrue(
        MuxedPassthroughSegmentedMP4Writer.containsOnlyEmptyTracks([
          MuxedPassthroughTrackTiming(
            earliestPresentationTimeSeconds: 0, durationSeconds: 0)
        ]))
      assertFalse(MuxedPassthroughSegmentedMP4Writer.containsOnlyEmptyTracks([]))
      assertFalse(
        MuxedPassthroughSegmentedMP4Writer.containsOnlyEmptyTracks([
          MuxedPassthroughTrackTiming(
            earliestPresentationTimeSeconds: .nan, durationSeconds: .nan)
        ]))
      assertFalse(
        MuxedPassthroughSegmentedMP4Writer.containsOnlyEmptyTracks([
          MuxedPassthroughTrackTiming(
            earliestPresentationTimeSeconds: 2_170.915, durationSeconds: 0.002)
        ]))
    }

    @Test("LUB-1061: Passthrough pending sample limit allows its boundaries")
    func testPassthroughPendingSampleLimitAllowsItsBoundaries() {
      assertFalse(
        SegmentedMP4PendingMediaLimit.isExceeded(
          count: 10_000,
          earliestPresentationTime: .zero,
          latestPresentationTime: CMTime(seconds: 30, preferredTimescale: 600)))
    }

    @Test("LUB-1061: Passthrough pending sample limit rejects excess count and duration")
    func testPassthroughPendingSampleLimitRejectsExcessCountAndDuration() {
      assertTrue(
        SegmentedMP4PendingMediaLimit.isExceeded(
          count: 10_001,
          earliestPresentationTime: .zero,
          latestPresentationTime: .zero))
      assertTrue(
        SegmentedMP4PendingMediaLimit.isExceeded(
          count: 1,
          earliestPresentationTime: .zero,
          latestPresentationTime: CMTime(seconds: 30.001, preferredTimescale: 1_000)))
    }

    @Test("LUB-1061: High42 codec validation allows constraint flags")
    func testHigh42CodecValidationAllowsConstraintFlags() {
      assertTrue(H264VideoEncoder.isHigh42CodecString("avc1.64002a"))
      assertTrue(H264VideoEncoder.isHigh42CodecString("avc1.640c2a"))
      assertFalse(H264VideoEncoder.isHigh42CodecString("avc1.4d002a"))
      assertFalse(H264VideoEncoder.isHigh42CodecString("avc1.640029"))
      assertFalse(H264VideoEncoder.isHigh42CodecString("avc1.invalid"))
    }

    @Test("LUB-1061: Bit rate validation follows the H.264 profile")
    func testBitRateValidationFollowsProfile() throws {
      var configuration = H264VideoEncoderConfiguration(
        width: 1_920, height: 1_080, frameRate: 60, bitRate: 50_000_000)
      try configuration.validate()
      configuration.bitRate += 1
      #expect {
        try configuration.validate()
      } throws: {
        guard case .invalidConfiguration = $0 as? H264VideoEncoderError else { return false }
        return true
      }
      configuration.profile = .high
      try configuration.validate()
    }

    @Test(
      "LUB-1061: Encoder encodes a scaled rendition in the chosen profile",
      arguments: [
        (1_280, 720, H264VideoEncoderProfile.high, "avc1.64"),
        (640, 360, H264VideoEncoderProfile.main, "avc1.4d"),
      ])
    func testEncoderEncodesScaledRenditionInProfile(
      width: Int, height: Int, profile: H264VideoEncoderProfile, codecPrefix: String
    ) async throws {
      let output = H264EncoderOutput()
      let encoder = try H264VideoEncoder(
        configuration: H264VideoEncoderConfiguration(
          width: width, height: height, frameRate: 30, bitRate: 800_000,
          profile: profile, sourceWidth: 1_920, sourceHeight: 1_080)
      ) { output.append($0) }
      let source = try makePixelBuffer(width: 1_920, height: 1_080)
      for index in 0..<8 {
        encoder.encode(
          pixelBuffer: source,
          presentationTime: CMTime(value: CMTimeValue(index), timescale: 30),
          duration: CMTime(value: 1, timescale: 30),
          forceKeyFrame: index == 5)
      }
      try await finish(encoder)

      let samples = try output.sampleBuffers()
      assertEqual(samples.count, 8)
      for sample in samples {
        let dimensions = CMVideoFormatDescriptionGetDimensions(try unwrap(sample.formatDescription))
        assertEqual(Int(dimensions.width), width)
        assertEqual(Int(dimensions.height), height)
        let codec = try H264VideoEncoder.codecString(from: sample)
        assertTrue(codec.hasPrefix(codecPrefix))
        assertTrue(codec.hasSuffix("2a"))
      }
      assertTrue(isKeyFrame(samples[5]))
      assertFalse(isKeyFrame(samples[4]))
    }

    @Test("LUB-1061: Encoder rejects frames that are not its source size")
    func testEncoderRejectsFramesThatAreNotItsSourceSize() async throws {
      let output = H264EncoderOutput()
      let encoder = try H264VideoEncoder(
        configuration: H264VideoEncoderConfiguration(
          width: 640, height: 360, frameRate: 30, bitRate: 500_000,
          sourceWidth: 1_920, sourceHeight: 1_080)
      ) { output.append($0) }

      encoder.encode(
        pixelBuffer: try makePixelBuffer(width: 640, height: 360),
        presentationTime: .zero,
        duration: CMTime(value: 1, timescale: 30))
      try await finish(encoder)

      assertThrowsError(try output.sampleBuffers())
    }

    @Test("LUB-1061: Codec validation checks the profile and level 4.2")
    func testCodecValidationChecksProfileAndLevel() {
      assertTrue(H264VideoEncoder.isCodecString("avc1.4d402a", matching: .main))
      assertFalse(H264VideoEncoder.isCodecString("avc1.64002a", matching: .main))
      assertFalse(H264VideoEncoder.isCodecString("avc1.4d401f", matching: .main))
      assertTrue(H264VideoEncoder.isCodecString("avc1.64002a", matching: .high))
    }

    @Test("LUB-1061: H264 configuration rejects renditions larger than their source")
    func testH264ConfigurationRejectsRenditionsLargerThanTheirSource() {
      assertNoThrow(
        try H264VideoEncoderConfiguration(
          width: 1_280, height: 720, frameRate: 60, bitRate: 3_500_000,
          sourceWidth: 1_920, sourceHeight: 1_080
        ).validate())
      assertThrowsError(
        try H264VideoEncoderConfiguration(
          width: 1_920, height: 1_080, frameRate: 60, bitRate: 3_500_000,
          sourceWidth: 1_280, sourceHeight: 720
        ).validate())
      assertThrowsError(
        try H264VideoEncoderConfiguration(
          width: 640, height: 360, frameRate: 30, bitRate: 500_000,
          sourceWidth: 1_919, sourceHeight: 1_080
        ).validate())
    }

    @Test("LUB-1061: Encoder accepts video range NV12 input")
    func testEncoderAcceptsVideoRangeNV12Input() async throws {
      let output = H264EncoderOutput()
      let encoder = try H264VideoEncoder(
        configuration: H264VideoEncoderConfiguration(
          width: 320, height: 180, frameRate: 30, bitRate: 800_000)
      ) { output.append($0) }
      let pixelBuffer = try makePixelBuffer(width: 320, height: 180)
      assertEqual(
        CVPixelBufferGetPixelFormatType(pixelBuffer),
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)

      encoder.encode(
        pixelBuffer: pixelBuffer,
        presentationTime: .zero,
        duration: CMTime(value: 1, timescale: 30))
      try await finish(encoder)

      assertEqual(try output.sampleBuffers().count, 1)
    }

    @Test("LUB-1061: Encoder signals video range")
    func testEncoderSignalsVideoRange() async throws {
      let output = H264EncoderOutput()
      let encoder = try H264VideoEncoder(
        configuration: H264VideoEncoderConfiguration(
          width: 320, height: 180, frameRate: 30, bitRate: 800_000)
      ) { output.append($0) }

      encoder.encode(
        pixelBuffer: try makePixelBuffer(width: 320, height: 180),
        presentationTime: .zero,
        duration: CMTime(value: 1, timescale: 30))
      try await finish(encoder)

      let sampleBuffer = try unwrap(try output.sampleBuffers().first)
      assertFalse(H264VideoEncoder.isFullRangeStream(sampleBuffer))
      assertEqual(try spsVideoFullRangeFlag(sampleBuffer), false)
    }

    @Test("LUB-1061: Encoder rejects full range NV12 input")
    func testEncoderRejectsFullRangeNV12Input() async throws {
      let output = H264EncoderOutput()
      let encoder = try H264VideoEncoder(
        configuration: H264VideoEncoderConfiguration(
          width: 320, height: 180, frameRate: 30, bitRate: 800_000)
      ) { output.append($0) }

      encoder.encode(
        pixelBuffer: try makePixelBuffer(
          width: 320, height: 180, pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
        presentationTime: .zero,
        duration: CMTime(value: 1, timescale: 30))
      try await finish(encoder)

      assertThrowsError(try output.sampleBuffers())
    }

    @Test("LUB-1061: H264 configuration validates high42 envelope")
    func testH264ConfigurationValidatesHigh42Envelope() throws {
      assertNoThrow(
        try H264VideoEncoderConfiguration(
          width: 1_920, height: 1_080, frameRate: 60, bitRate: 6_000_000
        ).validate())

      let invalid = [
        H264VideoEncoderConfiguration(
          width: 1_919, height: 1_080, frameRate: 60, bitRate: 6_000_000),
        H264VideoEncoderConfiguration(
          width: 1_920, height: 1_080, frameRate: 65, bitRate: 6_000_000),
        H264VideoEncoderConfiguration(
          width: 1_920, height: 1_080, frameRate: 60, bitRate: 62_500_001),
      ]
      for configuration in invalid {
        assertThrowsError(try configuration.validate())
      }
    }

    @Test("LUB-1061: AAC encoder represents priming and remainder as trim metadata")
    func testAACEncoderRepresentsPrimingAndRemainderAsTrimMetadata() throws {
      let inputStartFrame = 48_000
      let inputFrameCount = 48_000
      let first = try makeAudioSample(startFrame: inputStartFrame, frameCount: 1_024)
      let encoder = try AACAudioEncoder(
        inputFormatDescription: try unwrap(first.formatDescription))
      var encoded = try encoder.encode(first)
      for relativeFrame in stride(from: 1_024, to: inputFrameCount, by: 1_024) {
        encoded.append(
          contentsOf: try encoder.encode(
            try makeAudioSample(
              startFrame: inputStartFrame + relativeFrame,
              frameCount: min(1_024, inputFrameCount - relativeFrame))))
      }
      encoded.append(contentsOf: try encoder.finish())

      let firstEncoded = try unwrap(encoded.first)
      let lastEncoded = try unwrap(encoded.last)
      let startTrim = trimDuration(
        firstEncoded,
        key: kCMSampleBufferAttachmentKey_TrimDurationAtStart)
      let endTrim = trimDuration(
        lastEncoded,
        key: kCMSampleBufferAttachmentKey_TrimDurationAtEnd)
      let encodedFrameCount = encoded.reduce(0) {
        $0 + CMSampleBufferGetNumSamples($1) * 1_024
      }

      assertEqual(startTrim.value, 2_112)
      assertEqual(startTrim.timescale, 48_000)
      assertEqual(
        firstEncoded.presentationTimeStamp.seconds + startTrim.seconds,
        1,
        accuracy: 1.0 / 48_000)
      assertEqual(
        encodedFrameCount - Int(startTrim.seconds * 48_000) - Int(endTrim.seconds * 48_000),
        inputFrameCount)
    }

    @Test("LUB-1061: AAC encoder publishes audio specific config")
    func testAACEncoderPublishesAudioSpecificConfig() throws {
      let input = try makeAudioSample(startFrame: 0, frameCount: 1_024)
      let encoder = try AACAudioEncoder(
        inputFormatDescription: try unwrap(input.formatDescription))

      var cookieSize = 0
      let cookie = CMAudioFormatDescriptionGetMagicCookie(
        encoder.outputFormatDescription,
        sizeOut: &cookieSize)

      assertNotNil(cookie)
      assertGreaterThan(cookieSize, 0)
    }

    @Test("LUB-1061: AAC encoder accepts continuous presentation times")
    func testAACEncoderAcceptsContinuousPresentationTimes() throws {
      let first = try makeAudioSample(startFrame: 48_000, frameCount: 1_024)
      let encoder = try AACAudioEncoder(
        inputFormatDescription: try unwrap(first.formatDescription))

      assertNoThrow(try encoder.encode(first))
      assertNoThrow(try encoder.encode(makeAudioSample(startFrame: 49_024, frameCount: 1_024)))
    }

    @Test("LUB-1061: AAC encoder accepts small presentation time rounding difference")
    func testAACEncoderAcceptsSmallPresentationTimeRoundingDifference() throws {
      let first = try makeAudioSample(startFrame: 0, frameCount: 1_024)
      let encoder = try AACAudioEncoder(
        inputFormatDescription: try unwrap(first.formatDescription))

      _ = try encoder.encode(first)
      assertNoThrow(try encoder.encode(makeAudioSample(startFrame: 1_025, frameCount: 1_024)))
    }

    @Test("LUB-1061: AAC encoder rejects accumulated presentation time drift")
    func testAACEncoderRejectsAccumulatedPresentationTimeDrift() throws {
      let first = try makeAudioSample(startFrame: 0, frameCount: 1_024)
      let encoder = try AACAudioEncoder(
        inputFormatDescription: try unwrap(first.formatDescription))

      _ = try encoder.encode(first)
      _ = try encoder.encode(makeAudioSample(startFrame: 1_025, frameCount: 1_024))
      _ = try encoder.encode(makeAudioSample(startFrame: 2_050, frameCount: 1_024))
      assertThrowsError(try encoder.encode(makeAudioSample(startFrame: 3_075, frameCount: 1_024)))
    }

    @Test("LUB-1061: AAC encoder rejects presentation time gap")
    func testAACEncoderRejectsPresentationTimeGap() throws {
      let first = try makeAudioSample(startFrame: 0, frameCount: 1_024)
      let encoder = try AACAudioEncoder(
        inputFormatDescription: try unwrap(first.formatDescription))

      _ = try encoder.encode(first)
      assertThrowsError(try encoder.encode(makeAudioSample(startFrame: 1_034, frameCount: 1_024))) {
        guard case AACAudioEncoderError.discontinuousPresentationTime(_, _, let deltaFrames) = $0
        else { return fail("unexpected error: \($0)") }
        assertEqual(deltaFrames, 10, accuracy: 0.001)
      }
    }

    @Test("LUB-1061: AAC encoder rejects presentation time overlap")
    func testAACEncoderRejectsPresentationTimeOverlap() throws {
      let first = try makeAudioSample(startFrame: 0, frameCount: 1_024)
      let encoder = try AACAudioEncoder(
        inputFormatDescription: try unwrap(first.formatDescription))

      _ = try encoder.encode(first)
      assertThrowsError(try encoder.encode(makeAudioSample(startFrame: 1_014, frameCount: 1_024))) {
        guard case AACAudioEncoderError.discontinuousPresentationTime(_, _, let deltaFrames) = $0
        else { return fail("unexpected error: \($0)") }
        assertEqual(deltaFrames, -10, accuracy: 0.001)
      }
    }

    @Test("LUB-1061: PCM writer without samples or positive end does not fabricate recording")
    func testPCMWriterWithoutSamplesOrPositiveEndDoesNotFabricateRecording() async throws {
      let sample = try makeAudioSample(startFrame: 0, frameCount: 1_024)
      for end in [CMTime?.none, .some(.zero), .some(CMTime(value: -1, timescale: 1))] {
        let output = H264SegmentOutput()
        let writer = try PCMAudioSegmentedMP4Writer(
          formatDescription: try unwrap(sample.formatDescription),
          targetSegmentDurationSeconds: 2
        ) { output.append($0) }
        try await withCheckedThrowingContinuation {
          (continuation: CheckedContinuation<Void, Error>) in
          writer.finish(at: end) { continuation.resume(with: $0) }
        }
        assertTrue(output.values.isEmpty)
      }
    }

    @Test("LUB-1061: PCM writer persists injected append failure")
    func testPCMWriterPersistsInjectedAppendFailure() async throws {
      let first = try makeAudioSample(startFrame: 0, frameCount: 1_024)
      let failureReported = expectation(description: "failure reported")
      let writer = try PCMAudioSegmentedMP4Writer(
        formatDescription: try unwrap(first.formatDescription),
        targetSegmentDurationSeconds: 2,
        onFailure: { _ in failureReported.fulfill() },
        onSegment: { _ in })

      writer.cancel(with: InjectedWriterError())
      await fulfillment(of: [failureReported], timeout: 1)
      do {
        try await finish(writer)
        fail("finish should preserve the append failure")
      } catch {
        assertTrue(error is InjectedWriterError)
      }
    }

    @Test("LUB-1061: PCM writer persists source clock drift")
    func testPCMWriterPersistsSourceClockDrift() async throws {
      try await checkPCMWriterSourceClockDrift(drift: 100)
      try await checkPCMWriterSourceClockDrift(drift: -100)
    }

    private func checkPCMWriterSourceClockDrift(drift: Int64) async throws {
      let output = H264SegmentOutput()
      let first = try makeAudioSample(startFrame: 48_000, frameCount: 512)
      let writer = try PCMAudioSegmentedMP4Writer(
        formatDescription: try unwrap(first.formatDescription),
        targetSegmentDurationSeconds: 2
      ) { output.append($0) }
      for index in 0..<512 {
        let pcm = try makeAudioSample(startFrame: 48_000 + index * 512, frameCount: 512)
        var timing = CMSampleTimingInfo(
          duration: CMTime(value: 1, timescale: 48_000),
          presentationTimeStamp: CMTime(
            value: 48_000_000 + Int64(index * 512) * 1_000 + Int64(index) * drift,
            timescale: 48_000_000), decodeTimeStamp: .invalid)
        var shifted: CMSampleBuffer?
        assertEqual(
          CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault, sampleBuffer: pcm, sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleBufferOut: &shifted), noErr)
        writer.append(try unwrap(shifted))
      }
      try await finish(writer)
      let url = FileManager.default.temporaryDirectory.appendingPathComponent(
        "PCMClockDrift-\(UUID().uuidString).mp4")
      defer { try? FileManager.default.removeItem(at: url) }
      try output.values.reduce(into: Data()) { $0.append($1.data) }.write(to: url)
      let asset = AVURLAsset(url: url)
      let tracks = try await asset.loadTracks(withMediaType: .audio)
      let reader = try AVAssetReader(asset: asset)
      let compressed = AVAssetReaderTrackOutput(
        track: try unwrap(tracks.first), outputSettings: nil)
      reader.add(compressed)
      assertTrue(reader.startReading())
      var packetTimes: [CMTime] = []
      while let sample = compressed.copyNextSampleBuffer() {
        for packet in 0..<CMSampleBufferGetNumSamples(sample) {
          let time = try sample.sampleTimingInfo(at: packet).presentationTimeStamp
          if time.seconds > 1.1 && time.seconds < 6 { packetTimes.append(time) }
        }
      }
      assertEqual(reader.status, .completed)
      assertGreaterThan(packetTimes.count, 100)
      let elapsed = CMTimeSubtract(try unwrap(packetTimes.last), try unwrap(packetTimes.first))
      // Each AAC packet spans two 512-frame input buffers, each shifted by
      // another 0.1 sample. MP4 packet timestamps are rounded to the audio
      // sample clock, so elapsed time may differ by at most one output sample.
      let expected = CMTime(
        value: Int64(packetTimes.count - 1) * (1_024_000 + drift * 2), timescale: 48_000_000)
      assertEqual(elapsed.seconds, expected.seconds, accuracy: 1.0 / 48_000)
    }

    @Test("LUB-1061: Recording clock discards emitted history without changing future mapping")
    func testRecordingClockDiscardsEmittedHistoryWithoutChangingFutureMapping() throws {
      let clock = RecordingPCMClock(sampleRate: 48_000)
      for batch in 0..<100 {
        for index in 0..<32 {
          let frame = (batch * 32 + index) * 512
          _ = try clock.converterSample(
            makeAudioSample(startFrame: frame + 48_000, frameCount: 512))
        }
        assertLessThanOrEqual(clock.retainedAnchorCount, 33)
        let end = CMTime(value: Int64((batch + 1) * 32 * 512 + 48_000), timescale: 48_000)
        assertEqual(CMTimeCompare(try clock.sourceTime(for: end), end), 0)
        clock.discardEmittedHistory()
        assertEqual(clock.retainedAnchorCount, 1)
        assertEqual(CMTimeCompare(try clock.sourceTime(for: end), end), 0)
      }
      assertThrowsError(try clock.sourceTime(for: CMTime(value: 1, timescale: 1)))
    }

    @Test("LUB-1061: PCM writer preserves duration across sample rate changes")
    func testPCMWriterPreservesDurationAcrossSampleRateChanges() async throws {
      for (middleRate, middleChannels) in [
        (48_000, 2), (44_100, 2), (96_000, 2), (48_000, 1), (44_100, 1),
      ] {
        let output = H264SegmentOutput()
        let first = try makeAudioSample(startFrame: 0, frameCount: 1_024)
        let writer = try PCMAudioSegmentedMP4Writer(
          formatDescription: try unwrap(first.formatDescription),
          targetSegmentDurationSeconds: 2
        ) { output.append($0) }
        // Contiguous intervals: 1 second at 48 kHz, 20 at the test rate, 1 at 48 kHz.
        for (rate, startSecond, seconds) in [(48_000, 0, 1), (middleRate, 1, 20), (48_000, 21, 1)] {
          for frame in stride(from: 0, to: rate * seconds, by: 1_024) {
            writer.append(
              try makeAudioSample(
                startFrame: rate * startSecond + frame,
                frameCount: min(1_024, rate * seconds - frame), sampleRate: rate,
                channelCount: startSecond == 1 ? middleChannels : 2))
          }
        }
        try await withCheckedThrowingContinuation {
          (continuation: CheckedContinuation<Void, Error>) in
          writer.finish(at: CMTime(value: 22, timescale: 1)) { continuation.resume(with: $0) }
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
          "PCMRateChange-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        try output.values.reduce(into: Data()) { $0.append($1.data) }.write(to: url)
        let duration = try await AVURLAsset(url: url).load(.duration)
        print("PCM_FORMAT_TEST", middleRate, middleChannels, "duration", duration.seconds)
        assertEqual(duration.seconds, 22, accuracy: 0.1, "Middle sample rate: \(middleRate)")
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let reader = try AVAssetReader(asset: asset)
        let decoded = AVAssetReaderTrackOutput(
          track: try unwrap(tracks.first),
          outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMIsFloatKey: true, AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsNonInterleaved: false,
          ])
        reader.add(decoded)
        assertTrue(reader.startReading())
        let windows = [0.2..<0.8, 5.0..<6.0, 19.0..<20.0, 21.2..<21.8]
        var energy = Array(repeating: 0.0, count: windows.count)
        var counts = Array(repeating: 0, count: windows.count)
        var crossings = Array(repeating: 0, count: windows.count)
        var previous = Array(repeating: Float(0), count: windows.count)
        while let sample = decoded.copyNextSampleBuffer() {
          let block = try unwrap(sample.dataBuffer)
          var values = Array(repeating: Float(0), count: CMBlockBufferGetDataLength(block) / 4)
          assertEqual(
            values.withUnsafeMutableBytes {
              CMBlockBufferCopyDataBytes(
                block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!)
            }, noErr)
          for frame in 0..<(values.count / 2) {
            let time = sample.presentationTimeStamp.seconds + Double(frame) / 48_000
            let value = values[frame * 2]
            for index in windows.indices where windows[index].contains(time) {
              energy[index] += Double(value) * Double(value)
              if counts[index] > 0 && previous[index] <= 0 && value > 0 { crossings[index] += 1 }
              previous[index] = value
              counts[index] += 1
            }
          }
        }
        assertEqual(reader.status, .completed)
        for index in windows.indices {
          assertGreaterThan(counts[index], 20_000)
          assertGreaterThan(sqrt(energy[index] / Double(max(counts[index], 1))), 0.05)
          assertEqual(
            Double(crossings[index]) * 48_000 / Double(max(counts[index], 1)), 440, accuracy: 5)
        }
      }
    }

    @Test("LUB-1061: PCM writer preserves missing input interval")
    func testPCMWriterPreservesMissingInputInterval() async throws {
      let output = H264SegmentOutput()
      let first = try makeAudioSample(startFrame: 0, frameCount: 1_024)
      let writer = try PCMAudioSegmentedMP4Writer(
        formatDescription: try unwrap(first.formatDescription),
        targetSegmentDurationSeconds: 2
      ) { output.append($0) }
      // One second captured, two seconds disconnected, one second captured.
      for range in [0..<48_000, 144_000..<192_000] {
        for start in stride(from: range.lowerBound, to: range.upperBound, by: 1_024) {
          writer.append(
            try makeAudioSample(
              startFrame: start, frameCount: min(1_024, range.upperBound - start)))
        }
      }
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, Error>) in
        writer.finish(at: CMTime(value: 5, timescale: 1)) {
          continuation.resume(with: $0)
        }
      }
      let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("PCMGap-\(UUID().uuidString).mp4")
      defer { try? FileManager.default.removeItem(at: url) }
      try output.values.reduce(into: Data()) { $0.append($1.data) }.write(to: url)
      let duration = try await AVURLAsset(url: url).load(.duration)
      assertEqual(duration.seconds, 5, accuracy: 0.1)
      let asset = AVURLAsset(url: url)
      let tracks = try await asset.loadTracks(withMediaType: .audio)
      let reader = try AVAssetReader(asset: asset)
      let decoded = AVAssetReaderTrackOutput(
        track: try unwrap(tracks.first),
        outputSettings: [
          AVFormatIDKey: kAudioFormatLinearPCM,
          AVLinearPCMIsFloatKey: true, AVLinearPCMBitDepthKey: 32,
          AVLinearPCMIsNonInterleaved: false,
        ])
      reader.add(decoded)
      assertTrue(reader.startReading())
      let windows = [0.2..<0.8, 1.2..<2.8, 3.2..<3.8, 4.2..<4.8]
      var energy = Array(repeating: 0.0, count: windows.count)
      var counts = Array(repeating: 0, count: windows.count)
      while let sample = decoded.copyNextSampleBuffer() {
        let block = try unwrap(sample.dataBuffer)
        var values = Array(repeating: Float(0), count: CMBlockBufferGetDataLength(block) / 4)
        let status = values.withUnsafeMutableBytes {
          CMBlockBufferCopyDataBytes(
            block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!)
        }
        assertEqual(status, noErr)
        for frame in 0..<(values.count / 2) {
          let time = sample.presentationTimeStamp.seconds + Double(frame) / 48_000
          for index in windows.indices where windows[index].contains(time) {
            energy[index] += Double(values[frame * 2]) * Double(values[frame * 2])
            counts[index] += 1
          }
        }
      }
      assertEqual(reader.status, .completed)
      for index in windows.indices {
        assertGreaterThan(counts[index], 0)
        let rms = sqrt(energy[index] / Double(max(counts[index], 1)))
        if index == 0 || index == 2 {
          assertGreaterThan(rms, 0.05, "Captured sound must retain its timeline position")
        } else {
          assertLessThan(rms, 0.001, "Missing input must decode as silence")
        }
      }
    }

    @Test("LUB-1061: Mono recording without input finalizes")
    func testMonoRecordingWithoutInputFinalizes() async throws {
      let output = H264SegmentOutput()
      let sample = try makeAudioSample(startFrame: 0, frameCount: 512, channelCount: 1)
      let writer = try PCMAudioSegmentedMP4Writer(
        formatDescription: unwrap(sample.formatDescription), targetSegmentDurationSeconds: 2
      ) { output.append($0) }
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, Error>) in
        writer.finish(at: CMTime(value: 66, timescale: 1)) { continuation.resume(with: $0) }
      }
      assertGreaterThan(output.values.count, 1)
    }

    @Test("LUB-1061: Mono recording rounds subsample start to sample clock and decodes")
    func testMonoRecordingRoundsSubsampleStartToSampleClockAndDecodes() async throws {
      let output = H264SegmentOutput()
      let first = try makeAudioSample(startFrame: 0, frameCount: 512, channelCount: 1)
      let writer = try PCMAudioSegmentedMP4Writer(
        formatDescription: unwrap(first.formatDescription), targetSegmentDurationSeconds: 2
      ) { output.append($0) }
      for frame in stride(from: 0, to: 48_000, by: 512) {
        let input = try makeAudioSample(
          startFrame: frame, frameCount: min(512, 48_000 - frame), channelCount: 1)
        var timing = CMSampleTimingInfo(
          duration: CMTime(value: 1, timescale: 48_000),
          presentationTimeStamp: CMTimeAdd(
            CMTime(value: Int64(frame), timescale: 48_000),
            CMTime(value: 20_000, timescale: 1_000_000_000)),
          decodeTimeStamp: .invalid)
        var shifted: CMSampleBuffer?
        assertEqual(
          CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault, sampleBuffer: input, sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleBufferOut: &shifted), noErr)
        writer.append(try unwrap(shifted))
      }
      try await finish(writer)
      assertGreaterThan(output.values.count, 1)
      let initialization = try unwrap(output.values.first { $0.kind == .initialization })
      for box in try MP4TimingBox.parse(initialization.data)
      where box.type == MP4TimingBox.fourCC("moov") {
        let movieChildren = try MP4TimingBox.parse(box.payload)
        let movieHeader = try unwrap(
          movieChildren.first { $0.type == MP4TimingBox.fourCC("mvhd") })
        assertEqual(try MP4TimingBox.read(movieHeader.payload, at: 12, bytes: 4), 48_000)
        let audioTrack = try unwrap(movieChildren.first { $0.type == MP4TimingBox.fourCC("trak") })
        let media = try unwrap(
          MP4TimingBox.parse(audioTrack.payload).first { $0.type == MP4TimingBox.fourCC("mdia") })
        let mediaHeader = try unwrap(
          MP4TimingBox.parse(media.payload).first { $0.type == MP4TimingBox.fourCC("mdhd") })
        assertEqual(try MP4TimingBox.read(mediaHeader.payload, at: 12, bytes: 4), 48_000)
      }
      let url = FileManager.default.temporaryDirectory.appendingPathComponent(
        "MonoSubsampleStart-\(UUID().uuidString).mp4")
      defer { try? FileManager.default.removeItem(at: url) }
      try output.values.reduce(into: Data()) { $0.append($1.data) }.write(to: url)
      let asset = AVURLAsset(url: url)
      let tracks = try await asset.loadTracks(withMediaType: .audio)
      let reader = try AVAssetReader(asset: asset)
      let compressed = AVAssetReaderTrackOutput(
        track: try unwrap(tracks.first), outputSettings: nil)
      reader.add(compressed)
      assertTrue(reader.startReading())
      let firstPacket = try unwrap(compressed.copyNextSampleBuffer())
      for segment in output.values {
        for box in try MP4TimingBox.parse(segment.data)
        where box.type == MP4TimingBox.fourCC("moof") {
          for traf in try MP4TimingBox.parse(box.payload)
          where traf.type == MP4TimingBox.fourCC("traf") {
            for tfdt in try MP4TimingBox.parse(traf.payload)
            where tfdt.type == MP4TimingBox.fourCC("tfdt") {
              assertEqual(try MP4TimingBox.read(tfdt.payload, at: 4, bytes: 8), 1)
            }
          }
        }
      }
      while compressed.copyNextSampleBuffer() != nil {}
      assertEqual(reader.status, .completed)
      let pcmReader = try AVAssetReader(asset: asset)
      let pcmOutput = AVAssetReaderTrackOutput(
        track: try unwrap(tracks.first),
        outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
      pcmReader.add(pcmOutput)
      assertTrue(pcmReader.startReading())
      let decoded = try unwrap(pcmOutput.copyNextSampleBuffer())
      // Compressed buffers can start before the source signal because they
      // include AAC priming. Verify the actual decoded PCM placement instead.
      assertLessThanOrEqual(firstPacket.presentationTimeStamp, decoded.presentationTimeStamp)
      // AVAssetReader renders PCM on the sample-rate grid. The small source
      // offset rounds to the nearest AAC sample in the persisted media clock.
      assertGreaterThan(decoded.numSamples, 0)
      while pcmOutput.copyNextSampleBuffer() != nil {}
      assertEqual(pcmReader.status, .completed)

      let clipURL = FileManager.default.temporaryDirectory.appendingPathComponent(
        "MonoSubsampleStartClip-\(UUID().uuidString).mp4")
      defer { try? FileManager.default.removeItem(at: clipURL) }
      let export = try unwrap(
        AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough))
      export.outputURL = clipURL
      export.outputFileType = .mp4
      export.timeRange = CMTimeRange(
        start: CMTime(value: 1, timescale: 4), duration: CMTime(value: 1, timescale: 2))
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        export.exportAsynchronously { continuation.resume() }
      }
      assertEqual(export.status, .completed, "\(String(describing: export.error))")
      let clip = AVURLAsset(url: clipURL)
      let clipAudioTracks = try await clip.loadTracks(withMediaType: .audio)
      let clipReader = try AVAssetReader(asset: clip)
      let clipPCM = AVAssetReaderTrackOutput(
        track: try unwrap(clipAudioTracks.first),
        outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
      clipReader.add(clipPCM)
      assertTrue(clipReader.startReading())
      var decodedFrames = 0
      while let sample = clipPCM.copyNextSampleBuffer() {
        decodedFrames += CMSampleBufferGetNumSamples(sample)
      }
      assertEqual(clipReader.status, .completed)
      assertGreaterThan(decodedFrames, 20_000)
    }

    @Test("LUB-1061: PCM writer preserves small presentation start offset")
    func testPCMWriterPreservesSmallPresentationStartOffset() async throws {
      let output = H264SegmentOutput()
      let first = try makeAudioSample(startFrame: 48_000, frameCount: 1_024)
      let writer = try PCMAudioSegmentedMP4Writer(
        formatDescription: try unwrap(first.formatDescription),
        targetSegmentDurationSeconds: 2
      ) { output.append($0) }
      writer.append(first)
      for startFrame in stride(from: 49_024, to: 192_000, by: 1_024) {
        writer.append(
          try makeAudioSample(
            startFrame: startFrame,
            frameCount: min(1_024, 192_000 - startFrame)
          )
        )
      }
      try await finish(writer)

      let firstMedia = try unwrap(
        output.values.first {
          if case .media = $0.kind { return true }
          return false
        }
      )
      assertEqual(firstMedia.earliestPresentationTimeSeconds ?? -1, 0.956, accuracy: 0.002)
    }

    @Test("LUB-1061: Manual passthrough writer produces playable audio video fragments")
    func testManualPassthroughWriterProducesPlayableAudioVideoFragments() async throws {
      let encoded = H264EncoderOutput()
      let encoder = try H264VideoEncoder(
        configuration: H264VideoEncoderConfiguration(
          width: 320, height: 180, frameRate: 30, bitRate: 800_000
        ).withUnboundedBacklog()
      ) { encoded.append($0) }
      for index in 0..<101 {
        // Every keyframe, including intentionally short 0.2- and 1-second GOPs,
        // must become exactly one independently decodable media segment.
        if index == 6 || index == 36 || index == 96 { encoder.requestKeyFrame() }
        encoder.encode(
          pixelBuffer: try makePixelBuffer(width: 320, height: 180),
          presentationTime: CMTime(value: CMTimeValue(index), timescale: 30),
          duration: CMTime(value: 1, timescale: 30))
      }
      try await finish(encoder)

      let videoSamples = try encoded.sampleBuffers()
      let firstVideo = try unwrap(videoSamples.first)
      let encodedNALUnits = try videoSamples.map(nalUnits)
      // The still source leaves the encoder below its bit rate, so it adds filler data.
      assertTrue(encodedNALUnits.contains { $0.contains(where: isFillerData) })
      assertTrue(isKeyFrame(videoSamples[6]))
      assertTrue(isKeyFrame(videoSamples[36]))
      assertTrue(isKeyFrame(videoSamples[96]))
      let firstAudio = try makeAudioSample(startFrame: 0, frameCount: 1_024)
      let audioEncoder = try AACAudioEncoder(
        inputFormatDescription: try unwrap(firstAudio.formatDescription))
      var audioSamples = try audioEncoder.encode(firstAudio)
      for startFrame in stride(from: 1_024, to: 192_000, by: 1_024) {
        audioSamples.append(
          contentsOf: try audioEncoder.encode(
            try makeAudioSample(
              startFrame: startFrame, frameCount: min(1_024, 192_000 - startFrame))))
      }
      audioSamples.append(contentsOf: try audioEncoder.finish())

      let segments = H264SegmentOutput()
      let writer = try MuxedPassthroughSegmentedMP4Writer(
        videoFormatDescription: try unwrap(firstVideo.formatDescription),
        audioFormatDescription: audioEncoder.outputFormatDescription
      ) { segments.append($0) }
      // Deliver the tracks separately to exercise the cross-batch watermark. The
      // writer must not flush at a video keyframe before earlier audio arrives.
      writer.append(video: videoSamples, audio: [])
      writer.append(video: [], audio: audioSamples)
      try await finish(writer)

      let mediaSegments = segments.values.filter {
        if case .media = $0.kind { return true }
        return false
      }
      let keyFrameCount = videoSamples.filter(isKeyFrame).count
      assertEqual(mediaSegments.count, keyFrameCount)
      var output = try unwrap(
        segments.values.first { $0.kind == .initialization }?.data)
      for segment in mediaSegments { output.append(segment.data) }

      let url = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString).appendingPathExtension("mp4")
      try output.write(to: url)
      defer { try? FileManager.default.removeItem(at: url) }
      let asset = AVURLAsset(url: url)
      let videoTracks = try await asset.loadTracks(withMediaType: .video)
      let audioTracks = try await asset.loadTracks(withMediaType: .audio)
      assertEqual(videoTracks.count, 1)
      assertEqual(audioTracks.count, 1)

      let compressedVideoReader = try AVAssetReader(asset: asset)
      let compressedVideoOutput = AVAssetReaderTrackOutput(
        track: try unwrap(videoTracks.first), outputSettings: nil)
      compressedVideoReader.add(compressedVideoOutput)
      assertTrue(compressedVideoReader.startReading())
      var writtenSamples: [CMSampleBuffer] = []
      while let sample = compressedVideoOutput.copyNextSampleBuffer() {
        if CMSampleBufferGetNumSamples(sample) > 0 { writtenSamples.append(sample) }
      }
      assertEqual(compressedVideoReader.status, .completed)
      assertEqual(
        try writtenSamples.map(nalUnits),
        encodedNALUnits.map { $0.filter { !isFillerData($0) } })
      assertEqual(
        writtenSamples.map(\.presentationTimeStamp.seconds),
        videoSamples.map(\.presentationTimeStamp.seconds))
      assertEqual(writtenSamples.map(isKeyFrame), videoSamples.map(isKeyFrame))

      let audioReader = try AVAssetReader(asset: asset)
      let compressedAudioOutput = AVAssetReaderTrackOutput(
        track: try unwrap(audioTracks.first),
        outputSettings: nil)
      assertTrue(audioReader.canAdd(compressedAudioOutput))
      audioReader.add(compressedAudioOutput)
      assertTrue(audioReader.startReading())
      let firstCompressedAudio = try unwrap(compressedAudioOutput.copyNextSampleBuffer())
      assertEqual(
        trimDuration(
          firstCompressedAudio,
          key: kCMSampleBufferAttachmentKey_TrimDurationAtStart
        ).seconds,
        2_112.0 / 48_000,
        accuracy: 1.0 / 48_000)

      let reader = try AVAssetReader(asset: asset)
      let videoOutput = AVAssetReaderTrackOutput(
        track: try unwrap(videoTracks.first),
        outputSettings: [
          kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
      assertTrue(reader.canAdd(videoOutput))
      reader.add(videoOutput)
      assertTrue(reader.startReading())
      var decodedFrameCount = 0
      while videoOutput.copyNextSampleBuffer() != nil {
        decodedFrameCount += 1
      }
      assertEqual(reader.status, .completed, reader.error?.localizedDescription ?? "")
      assertGreaterThan(decodedFrameCount, 0)
    }

    @Test("LUB-1061: Heavy video toolbox preserves large PTS in sdr1080p60 CBR contract")
    func testHeavyVideoToolboxPreservesLargePTSInSDR1080p60CBRContract() async throws {
      let output = H264EncoderOutput()
      let encoder = try H264VideoEncoder(
        configuration: H264VideoEncoderConfiguration(
          width: 1_920,
          height: 1_080,
          frameRate: 60,
          bitRate: 6_000_000,
          keyFrameIntervalSeconds: 2,
          requiresHardwareAcceleration: true
        ).withUnboundedBacklog()
      ) { result in
        output.append(result)
      }

      let startFrame = CMTimeValue(60 * 60 * 60 * 36)
      for index in 0..<150 {
        encoder.encode(
          pixelBuffer: try makePixelBuffer(width: 1_920, height: 1_080),
          presentationTime: CMTime(value: startFrame + CMTimeValue(index), timescale: 60),
          duration: CMTime(value: 1, timescale: 60)
        )
      }
      try await finish(encoder)

      let sampleBuffers = try output.sampleBuffers()
      let keyFrameIndices = sampleBuffers.indices.filter { isKeyFrame(sampleBuffers[$0]) }
      assertEqual(sampleBuffers.count, 150)
      assertEqual(
        sampleBuffers.first?.presentationTimeStamp, CMTime(value: startFrame, timescale: 60))
      for pair in zip(sampleBuffers, sampleBuffers.dropFirst()) {
        assertTrue(pair.0.presentationTimeStamp.isValid)
        assertGreaterThan(pair.1.presentationTimeStamp, pair.0.presentationTimeStamp)
      }
      assertEqual(keyFrameIndices.first, 0)
      assertGreaterThanOrEqual(keyFrameIndices.count, 2)
      for pair in zip(keyFrameIndices, keyFrameIndices.dropFirst()) {
        assertLessThanOrEqual(pair.1 - pair.0, 120)
      }
      assertTrue(
        H264VideoEncoder.isCodecString(
          try H264VideoEncoder.codecString(from: sampleBuffers[0]), matching: .main))
      let encodedBytes = sampleBuffers.reduce(0) {
        $0 + ($1.dataBuffer.map(CMBlockBufferGetDataLength) ?? 0)
      }
      let measuredBitRate = Double(encodedBytes * 8) / (Double(sampleBuffers.count) / 60)
      // Hardware rate control needs a longer stream for a precise convergence measurement.
      // This short contract test catches a missing/ineffective CBR setting without pretending
      // to replace the device-matrix soak measurement.
      assertEqual(measuredBitRate, 6_000_000, accuracy: 1_500_000)
    }

    @Test("LUB-1061: Encoder produces AVCC without frame reordering and can force key frame")
    func testEncoderProducesAVCCWithoutFrameReorderingAndCanForceKeyFrame() async throws {
      let output = H264EncoderOutput()
      let encoder = try H264VideoEncoder(
        configuration: H264VideoEncoderConfiguration(
          width: 320,
          height: 180,
          frameRate: 30,
          bitRate: 800_000
        ).withUnboundedBacklog()
      ) { result in
        output.append(result)
      }

      for index in 0..<3 {
        if index == 1 {
          encoder.requestKeyFrame()
        }
        encoder.encode(
          pixelBuffer: try makePixelBuffer(width: 320, height: 180),
          presentationTime: CMTime(value: CMTimeValue(index), timescale: 30),
          duration: CMTime(value: 1, timescale: 30)
        )
      }
      try await finish(encoder)

      let sampleBuffers = try output.sampleBuffers()
      assertEqual(sampleBuffers.count, 3)
      assertTrue(isKeyFrame(sampleBuffers[0]))
      assertTrue(isKeyFrame(sampleBuffers[1]))

      for (index, sampleBuffer) in sampleBuffers.enumerated() {
        assertEqual(
          sampleBuffer.presentationTimeStamp, CMTime(value: CMTimeValue(index), timescale: 30))
        let decodeTime = sampleBuffer.decodeTimeStamp
        assertTrue(!decodeTime.isValid || decodeTime == sampleBuffer.presentationTimeStamp)
        try assertContainsValidAVCCAccessUnit(sampleBuffer)
      }
      try assertContainsH264ParameterSets(sampleBuffers[0])
      assertTrue(
        H264VideoEncoder.isCodecString(
          try H264VideoEncoder.codecString(from: sampleBuffers[0]), matching: .main))
    }

    @Test("LUB-1061: Encoder keeps key frame interval within two seconds")
    func testEncoderKeepsKeyFrameIntervalWithinTwoSeconds() async throws {
      let output = H264EncoderOutput()
      let encoder = try H264VideoEncoder(
        configuration: H264VideoEncoderConfiguration(
          width: 320,
          height: 180,
          frameRate: 30,
          bitRate: 800_000,
          keyFrameIntervalSeconds: 2
        ).withUnboundedBacklog()
      ) { result in
        output.append(result)
      }

      for index in 0..<70 {
        encoder.encode(
          pixelBuffer: try makePixelBuffer(width: 320, height: 180),
          presentationTime: CMTime(value: CMTimeValue(index), timescale: 30),
          duration: CMTime(value: 1, timescale: 30))
      }
      try await finish(encoder)

      let sampleBuffers = try output.sampleBuffers()
      let keyFrameIndices = sampleBuffers.indices.filter { isKeyFrame(sampleBuffers[$0]) }
      assertEqual(sampleBuffers.count, 70)
      assertGreaterThanOrEqual(keyFrameIndices.count, 2)
      assertEqual(keyFrameIndices.first, 0)
      assertTrue(keyFrameIndices.contains(60))
      for pair in zip(keyFrameIndices, keyFrameIndices.dropFirst()) {
        assertLessThanOrEqual(pair.1 - pair.0, 60)
      }
      assertLessThanOrEqual(69 - (try unwrap(keyFrameIndices.last)), 60)
    }

    /// Presentation times that vary by up to 1.5 ms, as the Program clock's do.
    private func jitteredPresentationTime(_ index: Int) -> CMTime {
      let earlyMicroseconds = CMTimeValue(index * 7 % 16) * 100
      return CMTime(
        value: CMTimeValue(index) * 1_000_000 / 60 - earlyMicroseconds + 10_000_000,
        timescale: 1_000_000)
    }

    @Test(
      "LUB-1061: Encoder keeps a constant key frame interval when frame times vary",
      arguments: [false, true])
    func testEncoderKeepsConstantKeyFrameIntervalWhenFrameTimesVary(
      forcesKeyFrames: Bool
    ) async throws {
      let indices = try await keyFrameIndices(
        frames: Array(0..<600), forcedKeyFrameInterval: forcesKeyFrames ? 120 : nil)
      assertEqual(indices, [0, 120, 240, 360, 480])
    }

    @Test("LUB-1061: Encoder limits the key frame interval in time when frames are missing")
    func testEncoderLimitsKeyFrameIntervalInTimeWhenFramesAreMissing() async throws {
      let frames = Array(0..<10) + Array(70..<200)
      let keyFrames = try await keyFrameIndices(frames: frames, forcedKeyFrameInterval: nil)
        .map { frames[$0] }
      assertEqual(keyFrames.count, 2)
      assertEqual(keyFrames.first, 0)
      assertLessThanOrEqual(try unwrap(keyFrames.last), 151)
    }

    /// Encodes the frames with those indices of a 60 fps clip and returns the positions of the
    /// key frames in the output.
    private func keyFrameIndices(
      frames: [Int], forcedKeyFrameInterval: Int?
    ) async throws -> [Int] {
      let output = H264EncoderOutput()
      let encoder = try H264VideoEncoder(
        configuration: H264VideoEncoderConfiguration(
          width: 320, height: 180, frameRate: 60, bitRate: 800_000
        ).withUnboundedBacklog()
      ) { output.append($0) }
      let source = try makePixelBuffer(width: 320, height: 180)
      for index in frames {
        encoder.encode(
          pixelBuffer: source, presentationTime: jitteredPresentationTime(index),
          forceKeyFrame: forcedKeyFrameInterval.map { index.isMultiple(of: $0) } ?? false)
      }
      try await finish(encoder)
      let samples = try output.sampleBuffers()
      assertEqual(samples.count, frames.count)
      return samples.indices.filter { isKeyFrame(samples[$0]) }
    }

    private func finish(_ encoder: H264VideoEncoder) async throws {
      try await withCheckedThrowingContinuation { continuation in
        encoder.finish { result in
          continuation.resume(with: result)
        }
      }
    }

    private func finish(_ writer: PCMAudioSegmentedMP4Writer) async throws {
      try await withCheckedThrowingContinuation { continuation in
        writer.finish { continuation.resume(with: $0) }
      }
    }

    private func finish(_ writer: MuxedPassthroughSegmentedMP4Writer) async throws {
      try await withCheckedThrowingContinuation { continuation in
        writer.finish { continuation.resume(with: $0) }
      }
    }

    private func makeAudioSample(
      startFrame: Int, frameCount: Int, sampleRate: Int = 48_000, channelCount: Int = 2
    ) throws
      -> CMSampleBuffer
    {
      var data = Data(count: frameCount * channelCount * MemoryLayout<Float32>.size)
      data.withUnsafeMutableBytes { bytes in
        let samples = bytes.bindMemory(to: Float32.self)
        for frame in 0..<frameCount {
          let value = Float32(
            sin(2 * Double.pi * 440 * Double(startFrame + frame) / Double(sampleRate)) * 0.2)
          for channel in 0..<channelCount { samples[frame * channelCount + channel] = value }
        }
      }
      var block: CMBlockBuffer?
      assertEqual(
        CMBlockBufferCreateWithMemoryBlock(
          allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count,
          blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
          dataLength: data.count, flags: 0, blockBufferOut: &block),
        kCMBlockBufferNoErr)
      let unwrappedBlock = try unwrap(block)
      data.withUnsafeBytes {
        assertEqual(
          CMBlockBufferReplaceDataBytes(
            with: $0.baseAddress!, blockBuffer: unwrappedBlock, offsetIntoDestination: 0,
            dataLength: data.count),
          kCMBlockBufferNoErr)
      }
      var stream = AudioStreamBasicDescription(
        mSampleRate: Double(sampleRate), mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        mBytesPerPacket: UInt32(channelCount * 4), mFramesPerPacket: 1,
        mBytesPerFrame: UInt32(channelCount * 4),
        mChannelsPerFrame: UInt32(channelCount), mBitsPerChannel: 32, mReserved: 0)
      var format: CMAudioFormatDescription?
      assertEqual(
        CMAudioFormatDescriptionCreate(
          allocator: kCFAllocatorDefault, asbd: &stream, layoutSize: 0, layout: nil,
          magicCookieSize: 0, magicCookie: nil, extensions: nil,
          formatDescriptionOut: &format),
        noErr)
      var timing = CMSampleTimingInfo(
        duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
        presentationTimeStamp: CMTime(
          value: CMTimeValue(startFrame), timescale: CMTimeScale(sampleRate)),
        decodeTimeStamp: .invalid)
      var sample: CMSampleBuffer?
      assertEqual(
        CMSampleBufferCreateReady(
          allocator: kCFAllocatorDefault, dataBuffer: unwrappedBlock,
          formatDescription: try unwrap(format), sampleCount: frameCount,
          sampleTimingEntryCount: 1, sampleTimingArray: &timing,
          sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample),
        noErr)
      return try unwrap(sample)
    }

    private func trimDuration(_ sample: CMSampleBuffer, key: CFString) -> CMTime {
      guard
        let attachment = CMGetAttachment(sample, key: key, attachmentModeOut: nil),
        CFGetTypeID(attachment) == CFDictionaryGetTypeID()
      else { return .zero }
      return CMTimeMakeFromDictionary((attachment as! CFDictionary))
    }

    private func makePixelBuffer(
      width: Int, height: Int,
      pixelFormat: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    ) throws -> CVPixelBuffer {
      var pixelBuffer: CVPixelBuffer?
      let status = CVPixelBufferCreate(
        kCFAllocatorDefault,
        width,
        height,
        pixelFormat,
        [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
        &pixelBuffer
      )
      assertEqual(status, kCVReturnSuccess)
      return try unwrap(pixelBuffer)
    }

    /// Reads `video_full_range_flag` from the SPS VUI, or nil when the SPS has no signal type.
    private func spsVideoFullRangeFlag(_ sampleBuffer: CMSampleBuffer) throws -> Bool? {
      let formatDescription = try unwrap(sampleBuffer.formatDescription)
      var pointer: UnsafePointer<UInt8>?
      var size = 0
      assertEqual(
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
          formatDescription, parameterSetIndex: 0, parameterSetPointerOut: &pointer,
          parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil),
        noErr)
      var reader = H264BitReader(
        rbsp: H264BitReader.removeEmulationPrevention(
          Array(UnsafeBufferPointer(start: try unwrap(pointer), count: size)).dropFirst()))
      let profile = try reader.bits(8)
      _ = try reader.bits(16)
      _ = try reader.ue()
      if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(profile) {
        let chromaFormat = try reader.ue()
        if chromaFormat == 3 { _ = try reader.bits(1) }
        _ = try reader.ue()
        _ = try reader.ue()
        _ = try reader.bits(1)
        if try reader.bits(1) == 1 {
          for index in 0..<(chromaFormat == 3 ? 12 : 8) {
            guard try reader.bits(1) == 1 else { continue }
            var last = 8
            var next = 8
            for _ in 0..<(index < 6 ? 16 : 64) where next != 0 {
              next = (last + (try reader.se()) + 256) % 256
              last = next == 0 ? last : next
            }
          }
        }
      }
      _ = try reader.ue()
      let pocType = try reader.ue()
      if pocType == 0 {
        _ = try reader.ue()
      } else if pocType == 1 {
        _ = try reader.bits(1)
        _ = try reader.se()
        _ = try reader.se()
        for _ in 0..<(try reader.ue()) { _ = try reader.se() }
      }
      _ = try reader.ue()
      _ = try reader.bits(1)
      _ = try reader.ue()
      _ = try reader.ue()
      if try reader.bits(1) == 0 { _ = try reader.bits(1) }
      _ = try reader.bits(1)
      if try reader.bits(1) == 1 {
        for _ in 0..<4 { _ = try reader.ue() }
      }
      guard try reader.bits(1) == 1 else { return nil }
      if try reader.bits(1) == 1, try reader.bits(8) == 255 { _ = try reader.bits(32) }
      if try reader.bits(1) == 1 { _ = try reader.bits(1) }
      guard try reader.bits(1) == 1 else { return nil }
      _ = try reader.bits(3)
      return try reader.bits(1) == 1
    }

    private func nalUnits(_ sampleBuffer: CMSampleBuffer) throws -> [Data] {
      var data = try unwrap(sampleBuffer.dataBuffer).dataBytes()
      var units: [Data] = []
      while data.count > 4 {
        let length = data.prefix(4).reduce(0) { $0 << 8 | Int($1) }
        units.append(Data(data.dropFirst(4).prefix(length)))
        data = Data(data.dropFirst(4 + length))
      }
      assertTrue(data.isEmpty)
      return units
    }

    private func isFillerData(_ unit: Data) -> Bool { unit.first.map { $0 & 0x1F } == 12 }

    private func isKeyFrame(_ sampleBuffer: CMSampleBuffer) -> Bool {
      guard
        let attachments = CMSampleBufferGetSampleAttachmentsArray(
          sampleBuffer,
          createIfNecessary: false
        ) as? [[CFString: Any]],
        let first = attachments.first
      else {
        return true
      }
      return (first[kCMSampleAttachmentKey_NotSync] as? Bool) != true
    }

    private func assertContainsValidAVCCAccessUnit(_ sampleBuffer: CMSampleBuffer) throws {
      let dataBuffer = try unwrap(sampleBuffer.dataBuffer)
      let byteCount = CMBlockBufferGetDataLength(dataBuffer)
      assertGreaterThan(byteCount, 4)
      var bytes = [UInt8](repeating: 0, count: byteCount)
      assertEqual(
        CMBlockBufferCopyDataBytes(
          dataBuffer,
          atOffset: 0,
          dataLength: byteCount,
          destination: &bytes
        ),
        kCMBlockBufferNoErr
      )
      let firstNALUnitLength = bytes.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
      assertGreaterThan(firstNALUnitLength, 0)
      assertLessThanOrEqual(firstNALUnitLength, byteCount - 4)
    }

    private func assertContainsH264ParameterSets(_ sampleBuffer: CMSampleBuffer) throws {
      let formatDescription = try unwrap(sampleBuffer.formatDescription)
      var parameterSetCount = 0
      var nalUnitHeaderLength: Int32 = 0
      let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
        formatDescription,
        parameterSetIndex: 0,
        parameterSetPointerOut: nil,
        parameterSetSizeOut: nil,
        parameterSetCountOut: &parameterSetCount,
        nalUnitHeaderLengthOut: &nalUnitHeaderLength
      )
      assertEqual(status, noErr)
      assertGreaterThanOrEqual(parameterSetCount, 2)
      assertEqual(nalUnitHeaderLength, 4)
    }
  }
}

private final class TestExpectation: @unchecked Sendable {
  let description: String
  var isInverted = false
  private let semaphore = DispatchSemaphore(value: 0)
  private let lock = NSLock()
  private var fulfillmentCount = 0

  init(description: String) { self.description = description }

  var fulfilled: Bool { lock.withLock { fulfillmentCount > 0 } }

  func fulfill() {
    lock.withLock { fulfillmentCount += 1 }
    semaphore.signal()
  }

  func wait(until deadline: DispatchTime) -> Bool {
    semaphore.wait(timeout: deadline) == .success
  }
}

private struct TestFailure: Error, CustomStringConvertible {
  let description: String
  init(_ description: String) { self.description = description }
}

private func expectation(description: String) -> TestExpectation {
  TestExpectation(description: description)
}

private func fulfillment(of expectations: [TestExpectation], timeout: TimeInterval) async {
  let deadline = DispatchTime.now() + timeout
  for expectation in expectations {
    let fulfilled = await Task.detached { expectation.wait(until: deadline) }.value
    if expectation.isInverted {
      if fulfilled {
        Issue.record(TestFailure("Unexpectedly fulfilled \(expectation.description)"))
      }
    } else if !fulfilled {
      Issue.record(TestFailure("Timed out waiting for \(expectation.description)"))
    }
  }
}

private func wait(for expectations: [TestExpectation], timeout: TimeInterval) {
  let deadline = Date().addingTimeInterval(timeout)
  for expectation in expectations {
    if expectation.isInverted {
      while !expectation.fulfilled && Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.001))
      }
      if expectation.fulfilled {
        Issue.record(TestFailure("Unexpectedly fulfilled \(expectation.description)"))
      }
    } else {
      while !expectation.wait(until: .now()) && Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.001))
      }
      if !expectation.fulfilled {
        Issue.record(TestFailure("Timed out waiting for \(expectation.description)"))
      }
    }
  }
}

private func assertEqual<Value: Equatable>(_ actual: Value, _ expected: Value, _: String? = nil) {
  if actual != expected { Issue.record(TestFailure("Expected \(expected), got \(actual)")) }
}

private func assertEqual<Value: BinaryFloatingPoint>(
  _ actual: Value, _ expected: Value, accuracy: Value, _: String? = nil
) {
  if abs(actual - expected) > accuracy {
    Issue.record(TestFailure("Expected \(expected) +/- \(accuracy), got \(actual)"))
  }
}

private func assertTrue(_ value: Bool, _: String? = nil) {
  if !value { Issue.record(TestFailure("Expected true")) }
}

private func assertFalse(_ value: Bool, _: String? = nil) {
  if value { Issue.record(TestFailure("Expected false")) }
}

private func assertNil<Value>(_ value: Value?, _: String? = nil) {
  if value != nil { Issue.record(TestFailure("Expected nil")) }
}

private func assertNotNil<Value>(_ value: Value?, _: String? = nil) {
  if value == nil { Issue.record(TestFailure("Expected non-nil value")) }
}

private func assertGreaterThan<Value: Comparable>(
  _ actual: Value, _ expected: Value, _: String? = nil
) {
  if actual <= expected {
    Issue.record(TestFailure("Expected \(actual) to be greater than \(expected)"))
  }
}

private func assertGreaterThanOrEqual<Value: Comparable>(
  _ actual: Value, _ expected: Value, _: String? = nil
) {
  if actual < expected {
    Issue.record(TestFailure("Expected \(actual) to be at least \(expected)"))
  }
}

private func assertLessThan<Value: Comparable>(_ actual: Value, _ expected: Value, _: String? = nil)
{
  if actual >= expected {
    Issue.record(TestFailure("Expected \(actual) to be less than \(expected)"))
  }
}

private func assertLessThanOrEqual<Value: Comparable>(
  _ actual: Value, _ expected: Value, _: String? = nil
) {
  if actual > expected { Issue.record(TestFailure("Expected \(actual) to be at most \(expected)")) }
}

private func assertNoThrow<Value>(_ expression: @autoclosure () throws -> Value) {
  do { _ = try expression() } catch { Issue.record(error) }
}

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

private func fail(_ message: String = "Test failed") { Issue.record(TestFailure(message)) }

private func unwrap<Value>(_ value: Value?) throws -> Value { try require(value) }

private struct InjectedWriterError: Error {}

private final class H264EncoderOutput: @unchecked Sendable {
  private let lock = NSLock()
  private var results: [Result<CMSampleBuffer, any Error>] = []

  func append(_ result: Result<CMSampleBuffer, any Error>) {
    lock.withLock {
      results.append(result)
    }
  }

  func sampleBuffers() throws -> [CMSampleBuffer] {
    try lock.withLock {
      try results.map { try $0.get() }
    }
  }
}

private final class H264SegmentOutput: @unchecked Sendable {
  private let lock = NSLock()
  private var segments: [SegmentedMP4Segment] = []

  var values: [SegmentedMP4Segment] { lock.withLock { segments } }

  func append(_ segment: SegmentedMP4Segment) {
    lock.withLock { segments.append(segment) }
  }
}

private struct H264BitReader {
  struct EndOfData: Error {}

  let rbsp: [UInt8]
  var position = 0

  static func removeEmulationPrevention(_ bytes: ArraySlice<UInt8>) -> [UInt8] {
    var output: [UInt8] = []
    var zeros = 0
    for byte in bytes {
      if zeros >= 2, byte == 3 {
        zeros = 0
        continue
      }
      zeros = byte == 0 ? zeros + 1 : 0
      output.append(byte)
    }
    return output
  }

  mutating func bits(_ count: Int) throws -> Int {
    var value = 0
    for _ in 0..<count {
      guard position / 8 < rbsp.count else { throw EndOfData() }
      value = (value << 1) | Int((rbsp[position / 8] >> (7 - UInt8(position % 8))) & 1)
      position += 1
    }
    return value
  }

  mutating func ue() throws -> Int {
    var leadingZeros = 0
    while try bits(1) == 0 { leadingZeros += 1 }
    return (1 << leadingZeros) - 1 + (try bits(leadingZeros))
  }

  mutating func se() throws -> Int {
    let code = try ue()
    return code % 2 == 0 ? -(code / 2) : (code + 1) / 2
  }
}
