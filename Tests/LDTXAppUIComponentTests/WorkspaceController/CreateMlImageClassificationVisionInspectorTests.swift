// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import AppKit
import Foundation
import LDTXCorelibs
@testable import LDTXWorkspaceAppletController
import LDTXWorkspaceAppletModel
@testable import LDTXWorkspaceAppletUI
import SwiftUI
import Testing

extension AppUIComponentTestSuite.Shard1 {
  @Suite("Create ML Image Classifier UI", .serialized)
  @MainActor
  struct LdtxSceneDetectorVisionIntegrationTestSuite {
    @Test("LUB-1048: Model information uses persisted copy")
    func modelInformationUsesPersistedCopy() {
      let source = URL(fileURLWithPath: "/missing/source.mlpackage")
      let embedded = URL(fileURLWithPath: "/workspace/VisionModels/98307/source.mlpackage")
      var inspector = LdtxSceneDetectorVisionInspector(
        videoComponents: [], inputSize: nil, vision: .constant(.init()),
        modelURL: .constant(source), persistedModelURL: embedded)
      expectEqual(inspector.modelInformationURL, embedded)
      inspector.persistedModelURL = nil
      expectEqual(inspector.modelInformationURL, source)
    }

    @Test("LUB-1048: Classifier addition rejects zero sized input")
    func classifierAdditionRejectsZeroSizedInput() throws {
      let store = WorkspaceDocument(definition: .init(), preferences: .init())
      store.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.videoComponents = [
          WorkspaceResourceFactory.makeVFXSource(id: 32771, name: "Source")
        ]
      }
      var draft = WorkspaceAddDraft()
      draft.name = "Scene"
      draft.visionKind = .createMlImageClassifier
      draft.videoComponentID = 32771
      #expect(throws: (any Error).self) {
        try WorkspaceResourceAddition.add(
          sheet: .vision, draft: draft, devices: [], stateService: store)
      }
      expectTrue(store.workspaceDefinition.visions.isEmpty)
      store.editWorkspace(undoManager: nil) { workspace in
        guard case .vfxSource(var source) = workspace.definition.videoComponents[0].videoComponent
        else {
          Issue.record("Missing source")
          return
        }
        source.deviceWidth = 1920
        workspace.definition.videoComponents[0].videoComponent = .vfxSource(source)
      }
      store.editWorkspace(undoManager: nil) { workspace in
        guard case .vfxSource(var source) = workspace.definition.videoComponents[0].videoComponent
        else {
          Issue.record("Missing source")
          return
        }
        source.deviceHeight = 1080
        workspace.definition.videoComponents[0].videoComponent = .vfxSource(source)
      }
      _ = try WorkspaceResourceAddition.add(
        sheet: .vision, draft: draft, devices: [], stateService: store)
      expectEqual(store.workspaceDefinition.visions.count, 1)
    }

    @Test("LUB-1048: Revert validation follows output state")
    func revertValidationFollowsOutputState() {
      let store = WorkspaceDocument(definition: .init(), preferences: .init())
      let window = makeWorkspaceTestWindow(stateService: store, dispatcher: ToolbarDispatcher())
      defer { window.close() }
      let responder = WorkspaceDocumentActions(stateService: store)
      for selector in [
        #selector(WorkspaceDocumentActions.revertDocumentToSaved(_:)),
        #selector(WorkspaceDocumentActions.browseDocumentVersions(_:)),
      ] {
        let item = NSMenuItem(title: "Revert", action: selector, keyEquivalent: "")
        for state: WorkspaceRecordingState in [.starting, .recording, .pausing, .stopping] {
          store.recordingState = state
          store.isOutputActive = state.isOutputActive
          expectTrue(!responder.validateUserInterfaceItem(item))
        }
        store.recordingState = .idle
        store.isOutputActive = false
        expectTrue(responder.validateUserInterfaceItem(item))
      }
    }

    init() { _ = UIComponentTestEnvironment.documentController }

    @Test("LUB-1048: Inspector inference admits the selected Vision and publishes its result")
    func inspectorInference() async throws {
      let store = WorkspaceDocument(definition: .init(), preferences: .init())
      store.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.videoComponents = [
          .with {
            $0.videoComponent = .vfxSource(
              .with {
                $0.internalID = 229379
                $0.deviceWidth = 1920
                $0.deviceHeight = 1080
              })
          }
        ]
      }
      store.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.visions = [
          WorkspaceResourceFactory.makeLdtxSceneDetectorVision(
            id: 65539, name: "Scene", componentID: 229379)
        ]
      }
      store.inspectorSelector = .init(kind: .ldtxSceneDetectorVision, internalID: 65539)
      let dispatcher = ToolbarDispatcher()
      let context = InferenceDocumentContext()
      let window = makeWorkspaceTestWindow(
        stateService: store, dispatcher: dispatcher, documentContext: context)
      defer { window.close() }
      await settleWorkspaceToolbar(window)
      let items = try require(window.toolbar).items
      // The primary toolbar side holds only the Inspector toggle.
      expectTrue(!items.contains { $0.itemIdentifier.rawValue == "workspace.runInference" })
      func canRun() -> Bool {
        store.canRunInference(
          document: context, workspace: context.runtimeWorkspace, hasRuntimeActions: true)
      }
      expectTrue(!canRun())
      store.setVisionModelURL(
        URL(fileURLWithPath: "/tmp/model.mlmodel"), for: 65539, undoManager: nil)
      expectTrue(!canRun())
      context.adopt(store)
      // Source and persisted URLs differ, but both refer to the same model ID.
      store.editWorkspace(undoManager: nil) { workspace in
        workspace.visionModels[163843] = URL(fileURLWithPath: "/tmp/model.mlmodel")
      }
      expectTrue(canRun())
      expectTrue(
        !store.canRunInference(
          document: context, workspace: context.runtimeWorkspace, hasRuntimeActions: false))
      window.runInference()
      await settleWorkspaceToolbar(window)
      expectEqual(store.visionResults[65539], "Test classification")
      store.inspectorSelector = .init(kind: .workspaceCanvas)
      expectTrue(!canRun())
    }

    @Test(
      "LUB-1048: Inference discards obsolete results and failures",
      arguments: ["model", "input", "roi", "failure"])
    func discardObsoleteInference(change: String) async throws {
      let store = WorkspaceDocument(definition: .init(), preferences: .init())
      store.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.videoComponents = [229379, 294915].map { id in
          .with {
            $0.videoComponent = .vfxSource(
              .with {
                $0.internalID = Int64(id)
                $0.deviceWidth = 1920
                $0.deviceHeight = 1080
              })
          }
        }
      }
      store.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.visions = [
          WorkspaceResourceFactory.makeLdtxSceneDetectorVision(
            id: 65539, name: "Scene", componentID: 229379)
        ]
      }
      store.inspectorSelector = .init(kind: .ldtxSceneDetectorVision, internalID: 65539)
      store.setVisionModelURL(
        URL(fileURLWithPath: "/tmp/model.mlmodel"), for: 65539, undoManager: nil)
      let dispatcher = ToolbarDispatcher()
      let context = InferenceDocumentContext()
      context.adopt(store)
      var completion: CheckedContinuation<String, any Error>?
      dispatcher.classificationHandler = {
        try await withCheckedThrowingContinuation { completion = $0 }
      }
      let window = makeWorkspaceTestWindow(
        stateService: store, dispatcher: dispatcher, documentContext: context)
      defer { window.close() }
      window.runInference()
      await settleWorkspaceToolbar(window)
      let pending = try require(completion)
      switch change {
      case "input":
        store.editWorkspace(undoManager: nil) { workspace in
          guard case .ldtxSceneDetectorVision(var vision) = workspace.definition.visions[0].vision
          else {
            Issue.record("Missing classifier")
            return
          }
          vision.videoComponentInternalID = 294915
          workspace.definition.visions[0].vision = .ldtxSceneDetectorVision(vision)
        }
      case "roi":
        store.editWorkspace(undoManager: nil) { workspace in
          guard case .ldtxSceneDetectorVision(var vision) = workspace.definition.visions[0].vision
          else {
            Issue.record("Missing classifier")
            return
          }
          var roi = vision.regionOfInterest ?? .init()
          roi.x = .with { $0.set(num: 1, den: 10) }
          vision.regionOfInterest = roi
          workspace.definition.visions[0].vision = .ldtxSceneDetectorVision(vision)
        }
      default:
        store.setVisionModelURL(
          URL(fileURLWithPath: "/tmp/replacement.mlmodel"), for: 65539, undoManager: nil)
      }
      if change == "failure" {
        pending.resume(throwing: CocoaError(.fileReadUnknown))
      } else {
        pending.resume(returning: "Obsolete result")
      }
      await settleWorkspaceToolbar(window)
      expectTrue(store.visionResults[65539] == nil)
      expectTrue(store.visionFailureMessages[65539] == nil)
    }

    @Test("LUB-1048: ROI editing preserves absent fields for image-size defaults")
    func roiNumeratorDefaults() throws {
      var rational: Ldtx_Workspace_V4_Rational32? = nil
      let binding = Binding(get: { rational }, set: { rational = $0 })
      let numerator = RegionOfInterestEditor.numeratorBinding(binding)
      expectTrue(numerator.wrappedValue == nil && rational == nil)
      numerator.wrappedValue = 320
      expectTrue(rational?.num == 320 && rational?.den == nil)
      var region = Ldtx_Workspace_V4_VisionRegionOfInterest()
      region.x = rational
      try expectEqual(region.resolved(inputSize: (1920, 1080)).x?.double, 1.0 / 6)
      rational?.den = 1080
      numerator.wrappedValue = 180
      expectEqual(rational?.den, 1080)
      numerator.wrappedValue = nil
      expectTrue(rational?.num == nil && rational?.den == 1080)
    }

    @Test("LUB-1048: Classifier Inspector receives the resolved input size")
    func fractionDefaultsAndValidation() throws {
      let source = WorkspaceResourceFactory.makeVFXSource(id: 229379, name: "Camera")
      var configuredSource = source
      guard case .vfxSource(var sourceValue) = source.videoComponent else {
        Issue.record("Missing source")
        return
      }
      sourceValue.deviceWidth = 1280
      sourceValue.deviceHeight = 720
      configuredSource.videoComponent = .vfxSource(sourceValue)
      let videoComponents = [
        configuredSource, WorkspaceResourceFactory.makeSolidColor(id: 262147, name: "Fill"),
      ]
      let vision: Ldtx_Workspace_V4_LdtxSceneDetectorVision = .with {
        $0.videoComponentInternalID = 229379
      }
      let inspector = LdtxSceneDetectorVisionInspector(
        videoComponents: videoComponents, inputSize: configuredSource.renderingSize,
        vision: .constant(vision),
        modelURL: .constant(nil))
      expectEqual(inspector.inputSize?.width, 1280)
      expectEqual(inspector.inputSize?.height, 720)
      let value: Ldtx_Workspace_V4_Rational32 = .with { $0.set(num: 1, den: 7) }
      let fields = RationalFractionInput.fields(for: value, defaultDenominator: 1920)
      expectEqual(fields.numerator, "1")
      expectEqual(fields.denominator, "7")

    }

    @Test("LUB-1048: Nested ROI bindings update the Store directly")
    func immediateROIBindings() throws {
      let store = WorkspaceDocument(definition: .init(), preferences: .init())
      store.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.visions = [
          WorkspaceResourceFactory.makeLdtxSceneDetectorVision(
            id: 65539, name: "Scene", componentID: 32771)
        ]
      }
      let boundStore = Bindable(wrappedValue: store)
      let binding = try require(boundStore.ldtxSceneDetectorVision(internalID: 65539))
      let width = binding.regionOfInterest.defaulting(to: .init()).width.defaulting(to: .init())
      width.num.wrappedValue = 3
      width.den.wrappedValue = 4
      guard case .ldtxSceneDetectorVision(let updated) = store.workspaceDefinition.visions[0].vision
      else {
        Issue.record("Missing classifier")
        return
      }
      expectEqual(updated.regionOfInterest?.width?.double, 0.75)
    }

    @Test("LUB-1048: Classifier added through the sheet flow saves and reopens with its settings")
    func addAndSaveClassifier() async throws {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: root) }
      let document = WorkspaceDocument()
      defer { document.close() }
      let store = document.stateService
      store.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.videoComponents = [
          WorkspaceResourceFactory.makeVFXSource(id: 32771, name: "Source")
        ]
      }
      store.editWorkspace(undoManager: nil) { workspace in
        guard case .vfxSource(var source) = workspace.definition.videoComponents[0].videoComponent
        else {
          Issue.record("Missing source")
          return
        }
        source.deviceWidth = 1920
        workspace.definition.videoComponents[0].videoComponent = .vfxSource(source)
      }
      store.editWorkspace(undoManager: nil) { workspace in
        guard case .vfxSource(var source) = workspace.definition.videoComponents[0].videoComponent
        else {
          Issue.record("Missing source")
          return
        }
        source.deviceHeight = 1080
        workspace.definition.videoComponents[0].videoComponent = .vfxSource(source)
      }
      var draft = WorkspaceAddDraft()
      draft.name = "Scene"
      draft.visionKind = .createMlImageClassifier
      draft.videoComponentID = 32771
      let id = try WorkspaceResourceAddition.add(
        sheet: .vision, draft: draft, devices: [], stateService: store)
      expectEqual(store.inspectorSelector, .init(kind: .ldtxSceneDetectorVision, internalID: id))
      let boundStore = Bindable(wrappedValue: store)
      let binding = try require(boundStore.ldtxSceneDetectorVision(internalID: id))
      binding.wrappedValue.regionOfInterest = .with {
        $0.x = .with { $0.set(num: 2, den: 10) }
        $0.y = .with { $0.set(num: 1, den: 10) }
        $0.width = .with { $0.set(num: 5, den: 10) }
        $0.height = .with { $0.set(num: 6, den: 10) }
      }
      let url = root.appendingPathComponent("Classifier.ldtxworkspace")
      try await saveWorkspaceDocument(document, to: url)
      let reopened = try await loadWorkspaceDocument(at: url)
      defer { reopened.close() }
      expectEqual(
        reopened.stateService.workspaceDefinition.visions, store.workspaceDefinition.visions)
      expectEqual(binding.wrappedValue.videoComponentInternalID, 32771)
      guard case .intervalTrigger(let trigger) = binding.wrappedValue.triggers.first?.trigger else {
        Issue.record("Missing interval trigger")
        return
      }
      expectEqual(trigger.intervalSeconds?.double, 5)
    }

    @Test(
      "LUB-1048: Invalid classifier ROI is rejected; bindings do not overwrite a different Vision")
    func rejectInvalidRegionAndRemovedBinding() throws {
      let store = WorkspaceDocument(definition: .init(), preferences: .init())
      store.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.visions = [
          WorkspaceResourceFactory.makeLdtxSceneDetectorVision(
            id: 65539, name: "Scene", componentID: 32771)
        ]
      }
      let boundStore = Bindable(wrappedValue: store)
      let binding = try require(boundStore.ldtxSceneDetectorVision(internalID: 65539))
      let invalidRegion: Ldtx_Workspace_V4_VisionRegionOfInterest = .with {
        $0.x = .with { $0.set(num: 8, den: 10) }
        $0.y = .with { $0.set(num: 0, den: 10) }
        $0.width = .with { $0.set(num: 5, den: 10) }
        $0.height = .with { $0.set(num: 10, den: 10) }
      }
      #expect(throws: (any Error).self) {
        try WorkspaceBundleValidatorV4.validateRegionOfInterest(invalidRegion)
      }
      store.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.visions = [
          WorkspaceResourceFactory.makeOcrVision(id: 65539, name: "OCR", componentID: 32771)
        ]
      }
      binding.wrappedValue.displayName = "Removed classifier"
      expectEqual(store.workspaceDefinition.visions.first?.displayName, "OCR")
      expectTrue(boundStore.ldtxSceneDetectorVision(internalID: 65539) == nil)
    }
  }
}
