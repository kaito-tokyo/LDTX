// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import CoreImage
import Foundation
import LDTXCorelibs
@testable import LDTXWorkspaceAppletService
import Testing

@MainActor
@Suite(.tags(.medium), .timeLimit(.minutes(1)))
struct ManualOCRIntegrationTestSuite {
  enum Completion: CaseIterable {
    case success, failure, deleted, deletedFromEditor, closed, stopped, changedPackage, paused
  }

  @Test("LUB-1045: A stopped Vision feature does not restart on synchronization")
  func stoppedFeatureDoesNotRestart() async {
    let vision = Ldtx_Workspace_V4_OcrVision.with { $0.internalID = 11 }
    let feature = WorkspaceV4VisionFeature(
      scheduler: WorkspaceVisionScheduler(now: { 0 }, random: { _ in 0 }, automaticTimer: false),
      recognizeText: { _, _ in "unexpected" })
    let context = WorkspaceV4VisionFeatureContext(
      vision: { $0 == 11 ? vision : nil },
      frameForVision: { _ in .init(image: CIImage(color: .white)) },
      reportResult: { _, _ in }, reportFailure: { _, _ in })
    let visions: [Ldtx_Workspace_V4_VisionWrapper] = [.with { $0.vision = .ocrVision(vision) }]
    feature.synchronize(visions: visions, context: context)
    expectTrue(feature.canRunOCR(visionInternalID: 11))

    await feature.stop()
    feature.synchronize(visions: visions, context: context)

    expectTrue(!feature.canRunOCR(visionInternalID: 11))
  }

  @Test("LUB-1045: Unavailable frame can be retried") func unavailableFrameCanBeRetried() async {
    let vision = Ldtx_Workspace_V4_OcrVision.with { $0.internalID = 11 }
    var unavailable = true
    var failures = 0
    var results = 0
    let feature = WorkspaceV4VisionFeature(
      scheduler: WorkspaceVisionScheduler(now: { 0 }, random: { _ in 0 }, automaticTimer: false),
      recognizeText: { _, _ in "recovered" })
    let context = WorkspaceV4VisionFeatureContext(
      vision: { $0 == 11 ? vision : nil },
      frameForVision: { _ in
        if unavailable { throw WorkspaceVisionFeatureError.frameUnavailable }
        return .init(image: CIImage(color: .white))
      },
      reportResult: { _, _ in results += 1 },
      reportFailure: { _, _ in failures += 1 })
    feature.synchronize(visions: [.with { $0.vision = .ocrVision(vision) }], context: context)
    feature.runOCR(visionInternalID: 11)
    while !feature.canRunOCR(visionInternalID: 11) { await Task.yield() }
    expectEqual(failures, 1)
    expectEqual(results, 0)
    unavailable = false
    feature.runOCR(visionInternalID: 11)
    while !feature.canRunOCR(visionInternalID: 11) { await Task.yield() }
    expectEqual(results, 1)
    expectEqual(feature.resultsByVisionInternalID[11], "recovered")
    await feature.stop()
  }

  @Test("LUB-1045: Recognition backend failure is reported and can be retried")
  func recognitionBackendFailureIsReportedAndCanBeRetried() async {
    let vision = Ldtx_Workspace_V4_OcrVision.with { $0.internalID = 11 }
    let backendFailure = NSError(
      domain: "ManualOCRTestBackend", code: 11,
      userInfo: [NSLocalizedDescriptionKey: "No available recognition backend."])
    var failing = true
    var results: [String] = []
    var failures: [NSError] = []
    var archives = 0
    let feature = WorkspaceV4VisionFeature(
      scheduler: WorkspaceVisionScheduler(now: { 0 }, random: { _ in 0 }, automaticTimer: false),
      recognizeText: { _, _ in
        if failing { throw backendFailure }
        return "recovered recognition"
      })
    var context = WorkspaceV4VisionFeatureContext(
      vision: { $0 == 11 ? vision : nil },
      frameForVision: { _ in .init(image: CIImage(color: .white)) },
      reportResult: { _, text in results.append(text) },
      reportFailure: { _, error in failures.append(error as NSError) },
      archiveResult: { _, _, _ in archives += 1 })
    context.recordingPackageURL = { URL(fileURLWithPath: "/tmp/backend-failure.ldtxrecord") }
    feature.synchronize(visions: [.with { $0.vision = .ocrVision(vision) }], context: context)
    feature.runOCR(visionInternalID: 11)
    while !feature.canRunOCR(visionInternalID: 11) { await Task.yield() }
    expectEqual(failures.count, 1)
    expectTrue(failures.first === backendFailure)
    expectTrue(results.isEmpty)
    expectTrue(feature.resultsByVisionInternalID[11] == nil)
    expectEqual(archives, 0)
    failing = false
    feature.runOCR(visionInternalID: 11)
    while !feature.canRunOCR(visionInternalID: 11) { await Task.yield() }
    expectEqual(results, ["recovered recognition"])
    expectEqual(archives, 1)
    expectEqual(failures.count, 1)
    await feature.stop()
  }

  @Test("LUB-1045: Manual admission and completion", arguments: [false, true], Completion.allCases)
  func manualAdmissionAndCompletion(recording: Bool, completion: Completion) async {
    var vision: Ldtx_Workspace_V4_OcrVision? = .with { $0.internalID = 11 }
    let wrapper = Ldtx_Workspace_V4_VisionWrapper.with { $0.vision = .ocrVision(vision!) }
    var current = true
    var targetExists = true
    var package = recording ? URL(fileURLWithPath: "/tmp/manual-ocr.ldtxrecord") : nil
    var release: CheckedContinuation<Void, Never>?
    var calls = 0
    var results: [String] = []
    var failures = 0
    var archives = 0
    let feature = WorkspaceV4VisionFeature(
      scheduler: WorkspaceVisionScheduler(now: { 0 }, random: { _ in 0 }, automaticTimer: false),
      recognizeText: { _, _ in
        calls += 1
        await withCheckedContinuation { release = $0 }
        if completion == .failure { throw CocoaError(.fileReadUnknown) }
        return "manual result"
      })
    var context = WorkspaceV4VisionFeatureContext(
      vision: { $0 == 11 ? vision : nil },
      frameForVision: { _ in .init(image: CIImage(color: .white)) },
      reportResult: { _, value in results.append(value) },
      reportFailure: { _, _ in failures += 1 },
      archiveResult: { _, _, _ in archives += 1 })
    context.isCurrent = { current }
    context.recordingPackageURL = { package }
    feature.synchronize(visions: [wrapper], context: context)
    expectTrue(feature.canRunOCR(visionInternalID: 11))
    expectTrue(!feature.canRunOCR(visionInternalID: 99))
    feature.runOCR(visionInternalID: 99)
    feature.runOCR(visionInternalID: 11, isCurrent: { targetExists })
    expectTrue(!feature.canRunOCR(visionInternalID: 11))
    feature.runOCR(visionInternalID: 11)
    while release == nil { await Task.yield() }
    expectEqual(calls, 1)
    switch completion {
    case .deleted: vision = nil
    case .deletedFromEditor: targetExists = false
    case .closed: current = false
    case .paused: package = nil
    case .changedPackage: package = URL(fileURLWithPath: "/tmp/next.ldtxrecord")
    default: break
    }
    var stopStarted = false
    var drained = false
    let stop: Task<Void, Never>? =
      completion == .stopped
      ? Task {
        stopStarted = true
        await feature.stop()
        drained = true
      } : nil
    if stop != nil {
      while !stopStarted { await Task.yield() }
      expectTrue(!drained)
    }
    release?.resume()
    if let stop {
      await stop.value
    } else {
      while !feature.canRunOCR(visionInternalID: 11) { await Task.yield() }
      await feature.stop()
    }
    let publishes = completion == .success || completion == .changedPackage || completion == .paused
    expectEqual(results, (publishes ? ["manual result"] : []))
    expectEqual(failures, (completion == .failure ? 1 : 0))
    expectEqual(archives, (recording && completion == .success ? 1 : 0))
    expectTrue(!feature.canRunOCR(visionInternalID: 11))
    feature.runOCR(visionInternalID: 11)
    expectEqual(calls, 1)
  }
}
