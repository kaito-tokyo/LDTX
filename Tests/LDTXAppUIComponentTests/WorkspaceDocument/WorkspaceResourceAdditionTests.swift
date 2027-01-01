// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import LDTXRTMPS
import LDTXWorkspaceAppletModel
@testable import LDTXWorkspaceAppletUI
import Testing

extension AppUIComponentTestSuite.Shard1 {
  @Suite
  @MainActor
  struct WorkspaceResourceAdditionUnitTestSuite {
    @Test("LUB-1050: Program names are reserved across all resource types")
    func programNamesAreReservedAcrossAllResourceTypes() {
      var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
      definition.audioDevices = [WorkspaceResourceFactory.makeAudioInput(id: 1, name: "Program")]
      definition.videoComponents = [
        WorkspaceResourceFactory.makeVFXSource(id: 2, name: "Program 2")
      ]
      definition.visions = [
        .with {
          $0.vision = .ocrVision(
            .with {
              $0.internalID = 3
              $0.displayName = "Program 3"
            })
        }
      ]
      definition.programs = [
        .with {
          $0.internalID = 4
          $0.displayName = "Program 4"
        }
      ]
      let store = WorkspaceDocument(definition: definition, preferences: .init())
      let inspector = WorkspaceProgramActions(
        document: store, appletData: WorkspaceAppletData())
      expectEqual(inspector.uniqueProgramDisplayName("Program"), "Program 5")
      expectEqual(inspector.uniqueProgramDisplayName("Other"), "Other")
    }

    @Test("LUB-1050: Vfx requires an available camera with positive dimensions")
    func vfxRequiresAnAvailableCameraWithPositiveDimensions() {
      let store = WorkspaceDocument()
      var draft = WorkspaceAddDraft()
      draft.name = "Camera"
      let camera = WorkspaceAddDeviceOption(
        id: .avCaptureDevice(uniqueID: "camera"), name: "Camera", width: 1920, height: 1080)
      expectTrue(
        WorkspaceResourceAddition.validationMessage(
          sheet: .videoComponent, draft: draft, devices: [camera], document: store) != nil)
      draft.physicalDeviceID = camera.id
      expectTrue(
        WorkspaceResourceAddition.validationMessage(
          sheet: .videoComponent, draft: draft, devices: [], document: store) != nil)
      var invalidCamera = camera
      invalidCamera.width = 0
      expectTrue(
        WorkspaceResourceAddition.validationMessage(
          sheet: .videoComponent, draft: draft, devices: [invalidCamera], document: store)
          != nil)
      expectTrue(
        WorkspaceResourceAddition.validationMessage(
          sheet: .videoComponent, draft: draft, devices: [camera], document: store) == nil)
    }

    @Test(
      "LUB-1050: Explain which resource is missing when no Vision input is eligible",
      arguments: WorkspaceAddVisionKind.allCases)
    func missingVisionInput(kind: WorkspaceAddVisionKind) {
      let document = WorkspaceDocument()
      var draft = WorkspaceAddDraft()
      draft.visionKind = kind
      let message = WorkspaceResourceAddition.validationMessage(
        sheet: .vision, draft: draft, devices: [], document: document)
      expectTrue(message?.contains(kind.usesAudioInput ? "Audio Device" : "VFX Source") == true)
      document.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.audioDevices = [
          WorkspaceResourceFactory.makeAudioInput(id: 1, name: "Mic")
        ]
        workspace.definition.videoComponents = [
          WorkspaceResourceFactory.makeVFXSource(id: 2, name: "Camera")
        ]
      }
      let next = WorkspaceResourceAddition.validationMessage(
        sheet: .vision, draft: draft, devices: [], document: document)
      switch kind {
      case .ocr: expectEqual(next, "Select a video component.")
      case .createMlImageClassifier: expectEqual(next, message)
      case .liveTranscription: expectEqual(next, "Select an audio input.")
      }
    }

    @Test("LUB-1050: Vision rejects generated inputs", arguments: WorkspaceAddVisionKind.allCases)
    func visionRejectsGeneratedInputs(kind: WorkspaceAddVisionKind) {
      let store = WorkspaceDocument()
      store.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.videoComponents = [
          WorkspaceResourceFactory.makeSolidColor(id: 1, name: "Fill")
        ]
      }
      var draft = WorkspaceAddDraft()
      draft.name = "Vision"
      draft.visionKind = kind
      draft.videoComponentID = 1
      #expect(throws: (any Error).self) {
        try WorkspaceResourceAddition.add(
          sheet: .vision, draft: draft, devices: [], document: store)
      }
      expectTrue(store.workspaceDefinition.visions.isEmpty)
    }

    @Test("LUB-1050: Live Transcription requires a Workspace audio input")
    func liveTranscriptionRequiresAudioInput() throws {
      let store = WorkspaceDocument()
      store.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.audioDevices = [
          WorkspaceResourceFactory.makeAudioInput(id: 1, name: "Mic")
        ]
      }
      var draft = WorkspaceAddDraft()
      draft.name = "Transcript"
      draft.visionKind = .liveTranscription
      #expect(throws: (any Error).self) {
        try WorkspaceResourceAddition.add(
          sheet: .vision, draft: draft, devices: [], document: store)
      }
      expectTrue(store.workspaceDefinition.visions.isEmpty)
      draft.audioDeviceID = 1
      let id = try WorkspaceResourceAddition.add(
        sheet: .vision, draft: draft, devices: [], document: store)
      guard
        case .liveTranscriptionVision(let vision)? = store.workspaceDefinition.visions.first?.vision
      else {
        Issue.record("No Live Transcription Vision was added.")
        return
      }
      expectEqual(vision.internalID, id)
      expectEqual(vision.audioInputDeviceInternalID, 1)
      expectEqual(vision.model, .speechTranscriber)
      expectTrue(!(vision.locale ?? "").isEmpty)
      expectTrue(store.inspectorSelector == .liveTranscriptionVision(id))
      expectTrue(
        WorkspaceBundleValidatorV4.validationIssues(
          in: store.workspaceDefinition, preferences: store.workspacePreferences
        ).isEmpty)
    }

    @Test("LUB-1050: Camera cannot be added as audio device")
    func cameraCannotBeAddedAsAudioDevice() {
      let state = WorkspaceDocument(definition: .init(), preferences: .init())
      let camera = WorkspaceAddDeviceOption(
        id: .avCaptureDevice(uniqueID: "camera"), name: "Camera")
      var draft = WorkspaceAddDraft()
      draft.physicalDeviceID = camera.id
      #expect(throws: (any Error).self) {
        try WorkspaceResourceAddition.add(
          sheet: .device, draft: draft, devices: [camera], document: state)
      }
      expectTrue(state.workspaceDefinition.audioDevices.isEmpty)
    }

    @Test("LUB-1050: Audio discovery failure rejects addition")
    func audioDiscoveryFailureRejectsAddition() {
      let state = WorkspaceDocument(definition: .init(), preferences: .init())
      let audio = WorkspaceAddDeviceOption(id: .coreAudioDevice(uid: "audio"), name: "Audio")
      var draft = WorkspaceAddDraft()
      draft.physicalDeviceID = audio.id
      #expect(throws: (any Error).self) {
        try WorkspaceResourceAddition.add(
          sheet: .device, draft: draft, devices: [audio], document: state,
          audioDiscoveryError: "Audio discovery failed")
      }
      expectTrue(state.workspaceDefinition.audioDevices.isEmpty)
    }

    struct AdditionState: Sendable, Codable {
      let state: RecordingStateInput
      let allowed: Bool
    }

    @Test(
      "LUB-1050: Output state determines resource addition availability",
      arguments: [
        AdditionState(state: .idle, allowed: true),
        AdditionState(state: .paused, allowed: true),
        AdditionState(state: .failed, allowed: true),
        AdditionState(state: .starting, allowed: false),
        AdditionState(state: .recording, allowed: false),
        AdditionState(state: .pausing, allowed: false),
        AdditionState(state: .stopping, allowed: false),
      ])
    func additionAvailability(_ data: AdditionState) {
      let state = WorkspaceDocument(definition: .init(), preferences: .init())
      state.isOutputActive = data.state.value.isOutputActive
      var draft = WorkspaceAddDraft()
      draft.componentKind = .solidColor
      draft.name = "Color"
      expectEqual(
        (WorkspaceResourceAddition.validationMessage(
          sheet: .videoComponent, draft: draft, devices: [], document: state) == nil),
        data.allowed)
    }

    struct DeviceNameInput: Sendable, Codable {
      let input: String
      let expected: String
    }

    @Test(
      "LUB-1050: Audio device addition resolves the supplied display name",
      arguments: [
        DeviceNameInput(input: "", expected: "Microphone"),
        DeviceNameInput(input: "  Voice  ", expected: "Voice"),
      ])
    func deviceNameInput(_ data: DeviceNameInput) throws {
      let state = WorkspaceDocument(definition: .init(), preferences: .init())
      let device = WorkspaceAddDeviceOption(
        id: .coreAudioDevice(uid: "microphone"), name: "Microphone")
      var draft = WorkspaceAddDraft()
      draft.physicalDeviceID = device.id
      draft.name = data.input
      let id = try WorkspaceResourceAddition.add(
        sheet: .device, draft: draft, devices: [device], document: state)
      expectEqual(state.workspaceDefinition.audioDevices.first?.displayName, data.expected)
      expectEqual(state.inspectorSelector, .audioInputDevice(id))
    }

    @Test("LUB-1050: Rejected adds leave definition and selection unchanged")
    func rejectedAddsLeaveDefinitionAndSelectionUnchanged() throws {
      let state = WorkspaceDocument(definition: .init(), preferences: .init())
      var draft = WorkspaceAddDraft()
      draft.componentKind = .solidColor
      draft.name = "  "
      let definition = state.workspaceDefinition
      let selection = state.inspectorSelector
      #expect(throws: (any Error).self) {
        try WorkspaceResourceAddition.add(
          sheet: .videoComponent, draft: draft, devices: [], document: state)
      }
      draft.name = "Solid Color"
      state.isOutputActive = true
      #expect(throws: (any Error).self) {
        try WorkspaceResourceAddition.add(
          sheet: .videoComponent, draft: draft, devices: [], document: state)
      }
      state.isOutputActive = false
      draft.componentKind = .vfxSource
      draft.videoComponentID = 99
      #expect(throws: (any Error).self) {
        try WorkspaceResourceAddition.add(
          sheet: .vision, draft: draft, devices: [], document: state)
      }
      draft.physicalDeviceID = .avCaptureDevice(uniqueID: "disconnected")
      #expect(throws: (any Error).self) {
        try WorkspaceResourceAddition.add(
          sheet: .device, draft: draft, devices: [], document: state)
      }
      expectEqual(state.workspaceDefinition, definition)
      expectEqual(state.inspectorSelector, selection)
    }

    @Test("LUB-1050: Duplicate names are rejected across resource kinds")
    func duplicateNamesAreRejectedAcrossResourceKinds() throws {
      let state = WorkspaceDocument(definition: .init(), preferences: .init())
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.videoComponents = [
          WorkspaceResourceFactory.makeVFXSource(id: 1, name: "Shared")
        ]
      }
      var draft = WorkspaceAddDraft()
      draft.name = " Shared "
      draft.componentKind = .clock
      draft.videoComponentID = 1
      #expect(throws: (any Error).self) {
        try WorkspaceResourceAddition.add(
          sheet: .videoComponent, draft: draft, devices: [], document: state)
      }
      #expect(throws: (any Error).self) {
        try WorkspaceResourceAddition.add(
          sheet: .vision, draft: draft, devices: [], document: state)
      }
      expectEqual(state.workspaceDefinition.videoComponents.count, 1)
      expectTrue(state.workspaceDefinition.visions.isEmpty)
    }

    @Test(
      "LUB-1050: Component uses defaults without placing program layers",
      arguments: WorkspaceAddComponentKind.allCases.filter { $0 != .dynamicText })
    func componentUsesDefaultsWithoutPlacingProgramLayers(kind: WorkspaceAddComponentKind) throws {
      let state = WorkspaceDocument(definition: .init(), preferences: .init())
      var program = Ldtx_Workspace_V4_ProgramDefinition()
      program.internalID = 2
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.programs = [program]
      }
      var draft = WorkspaceAddDraft()
      draft.componentKind = kind
      draft.name = kind.rawValue
      draft.videoComponentID = 1
      draft.url = " https://example.com/widget "
      let camera = WorkspaceAddDeviceOption(
        id: .avCaptureDevice(uniqueID: "camera"), name: "Camera", width: 1920, height: 1080)
      draft.physicalDeviceID = camera.id
      let id = try WorkspaceResourceAddition.add(
        sheet: .videoComponent, draft: draft, devices: [camera], document: state)
      expectEqual(state.inspectorSelector, kind.inspectorSelector(id))
      let component = try require(state.workspaceDefinition.videoComponents.first)
      switch kind {
      case .vfxSource:
        guard case .vfxSource(let value) = component.videoComponent else {
          Issue.record("Wrong component case")
          return
        }

        expectEqual(value.internalID, id)
        expectEqual(value.deviceWidth, 1920)
        expectEqual(value.deviceHeight, 1080)
      case .solidColor:
        guard case .solidColorFill(let value) = component.videoComponent else {
          Issue.record("Wrong component case")
          return
        }
        expectEqual(value.extendedSrgbColor?.alpha, 1)
      case .dynamicText:
        guard case .dynamicText(let value) = component.videoComponent else {
          Issue.record("Wrong component case")
          return
        }

        expectEqual(value.internalID, id)
        expectEqual(value.width?.double, 0.5)
        expectEqual(value.height?.double, 0.1)
        expectEqual(value.rtfdDocument?.isEmpty, false)
      case .linearGradient:
        guard case .linearGradientFill(let value) = component.videoComponent else {
          Issue.record("Wrong component case")
          return
        }

        expectEqual(
          value.endX,
          Ldtx_Workspace_V4_Rational32.with {
            $0.num = 1
            $0.den = 1
          })
      case .radialGradient:
        guard case .radialGradientFill(let value) = component.videoComponent else {
          Issue.record("Wrong component case")
          return
        }

        expectEqual(
          value.outerRadius,
          Ldtx_Workspace_V4_Rational32.with {
            $0.num = 1
            $0.den = 2
          })
      case .conicGradient:
        guard case .conicGradientFill(let value) = component.videoComponent else {
          Issue.record("Wrong component case")
          return
        }

        expectEqual(
          value.centerX,
          Ldtx_Workspace_V4_Rational32.with {
            $0.num = 1
            $0.den = 2
          })
      case .clock:
        guard case .clock(let value) = component.videoComponent else {
          Issue.record("Wrong component case")
          return
        }

        expectEqual(value.showsSeconds, true)
        expectEqual(value.fontSize?.float, 48)
      case .testPattern:
        guard case .testPattern(let value) = component.videoComponent else {
          Issue.record("Wrong component case")
          return
        }
        expectEqual(value.internalID, id)
      case .webWidget:
        guard case .webWidget(let value) = component.videoComponent else {
          Issue.record("Wrong component case")
          return
        }
        expectEqual(value.internalID, id)
        expectEqual(value.url, "https://example.com/widget")
        expectEqual(value.viewportWidth, 1920)
        expectEqual(value.viewportHeight, 1080)
        expectTrue(value.frameRate == nil)
        // The new component saves as it is.
        expectTrue(
          WorkspaceBundleValidatorV4.validationIssues(in: state.workspace)
            .filter { $0.entityID == id }.isEmpty)
      case .screenCapture:
        expectEqual(component.internalID, id)
        expectEqual(component.displayName, kind.rawValue)
        expectEqual(state.inspectorSelector, .screenCaptureVideoComponent(id))
        switch (kind, component.videoComponent) {
        case (.screenCapture, .screenCaptureVideo(let value)):
          expectTrue(value.usesAutomaticSize)
          expectTrue(component.renderingSize == nil)
          expectEqual(value.hidesCursor, false)
        default: Issue.record("Wrong screen component kind")
        }
      case .image:
        guard case .image(let value) = component.videoComponent else {
          Issue.record("Wrong component case")
          return
        }
        expectEqual(value.internalID, id)
        // The Inspector chooses the image; until then the Image draws nothing and saves.
        expectTrue(value.imageInternalID == nil)
        expectTrue(
          WorkspaceBundleValidatorV4.validationIssues(in: state.workspace)
            .filter { $0.entityID == id }.isEmpty)
      }
      expectEqual(state.workspaceDefinition.programs, [program])
    }

    @Test(
      "LUB-1072: A Web Widget is added only with an absolute https or http URL",
      arguments: [
        ("", false), ("example.com", false), ("ftp://example.com/", false),
        ("https://", false), ("file:///tmp/a.html", false), ("http://localhost:8080/", true),
        ("  https://example.com/a  ", true),
      ])
    func webWidgetRequiresAbsoluteURL(url: String, isAccepted: Bool) {
      let state = WorkspaceDocument(definition: .init(), preferences: .init())
      var draft = WorkspaceAddDraft()
      draft.componentKind = .webWidget
      draft.name = "Widget"
      draft.url = url
      let message = WorkspaceResourceAddition.validationMessage(
        sheet: .videoComponent, draft: draft, devices: [], document: state)
      expectEqual((message == nil), isAccepted)
      if !isAccepted { expectEqual(message, "Enter an absolute https or http URL.") }
    }

    @Test("LUB-1050: Vision references chosen input and uses five second trigger")
    func visionReferencesChosenInputAndUsesFiveSecondTrigger() throws {
      let state = WorkspaceDocument(definition: .init(), preferences: .init())
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.videoComponents = [
          WorkspaceResourceFactory.makeVFXSource(id: 7, name: "Camera")
        ]
      }
      var draft = WorkspaceAddDraft()
      draft.name = "OCR"
      draft.videoComponentID = 7
      let id = try WorkspaceResourceAddition.add(
        sheet: .vision, draft: draft, devices: [], document: state)
      guard case .ocrVision(let vision) = state.workspaceDefinition.visions.first?.vision else {
        Issue.record("Missing OCR")
        return
      }
      guard case .intervalTrigger(let trigger) = vision.triggers.first?.trigger else {
        Issue.record("Missing interval trigger")
        return
      }
      expectEqual(vision.videoComponentInternalID, 7)
      expectEqual(
        trigger.intervalSeconds,
        Ldtx_Workspace_V4_Rational32.with {
          $0.num = 5
          $0.den = 1
        })
      expectEqual(state.inspectorSelector, .ocrVision(id))
    }
    @Test("LUB-1050: Resource drafts and sidebar start unselected") @MainActor
    func resourceDraftsAndSidebarStartUnselected() {
      let draft = WorkspaceAddDraft()
      expectTrue(draft.physicalDeviceID == nil)
      expectTrue(draft.videoComponentID == nil)
      let state = WorkspaceDocument(definition: .init(), preferences: .init())
      expectTrue(state.inspectorSelector == nil)
      let before = state.workspaceDefinition
      expectTrue(
        WorkspaceResourceAddition.validationMessage(
          sheet: .device, draft: draft, devices: [], document: state) != nil)
      expectTrue(
        WorkspaceResourceAddition.validationMessage(
          sheet: .vision, draft: draft, devices: [], document: state) != nil)
      expectEqual(state.workspaceDefinition, before)
    }
  }

}
