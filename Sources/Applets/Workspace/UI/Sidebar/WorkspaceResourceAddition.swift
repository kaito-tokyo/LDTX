// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import LDTXWorkspaceAppletModel

enum WorkspaceAddSheet: String, Identifiable {
  case device, videoComponent, vision
  var id: Self { self }
  var title: String {
    switch self {
    case .device: "Add Audio Device"
    case .videoComponent: "Add Video Component"
    case .vision: "Add Vision"
    }
  }
}

enum WorkspaceAddComponentKind: String, CaseIterable, Identifiable {
  case vfxSource = "VFX Source"
  case screenCapture = "Screen Capture Video"
  case solidColor = "Solid Color"
  case linearGradient = "Linear Gradient"
  case radialGradient = "Radial Gradient"
  case conicGradient = "Conic Gradient"
  case clock = "Clock"
  case dynamicText = "Dynamic Text"
  case testPattern = "Test Pattern"
  case webWidget = "Web Widget"
  case image = "Image"
  var id: Self { self }
  var inspectorSelector: (Int64) -> WorkspaceInspectorSelector {
    switch self {
    case .vfxSource: WorkspaceInspectorSelector.vfxVideoComponent
    case .screenCapture:
      WorkspaceInspectorSelector.screenCaptureVideoComponent
    case .solidColor: WorkspaceInspectorSelector.solidColorFillVideoComponent
    case .linearGradient: WorkspaceInspectorSelector.linearGradientFillVideoComponent
    case .radialGradient: WorkspaceInspectorSelector.radialGradientFillVideoComponent
    case .conicGradient: WorkspaceInspectorSelector.conicGradientFillVideoComponent
    case .clock: WorkspaceInspectorSelector.clockVideoComponent
    case .dynamicText: WorkspaceInspectorSelector.dynamicTextVideoComponent
    case .testPattern: WorkspaceInspectorSelector.testPatternVideoComponent
    case .webWidget: WorkspaceInspectorSelector.webWidgetVideoComponent
    case .image: WorkspaceInspectorSelector.imageVideoComponent
    }
  }
  func make(id: Int64, name: String, url: String = "") throws
    -> Ldtx_Workspace_V4_VideoComponentWrapper
  {
    switch self {
    case .vfxSource: WorkspaceResourceFactory.makeVFXSource(id: id, name: name)
    case .screenCapture:
      WorkspaceResourceFactory.makeScreenCapture(
        Ldtx_Workspace_V4_ScreenCaptureVideoComponent.self, id: id, name: name)
    case .solidColor: WorkspaceResourceFactory.makeSolidColor(id: id, name: name)
    case .linearGradient: WorkspaceResourceFactory.makeLinearGradient(id: id, name: name)
    case .radialGradient: WorkspaceResourceFactory.makeRadialGradient(id: id, name: name)
    case .conicGradient: WorkspaceResourceFactory.makeConicGradient(id: id, name: name)
    case .clock: WorkspaceResourceFactory.makeClock(id: id, name: name)
    case .dynamicText: try WorkspaceResourceFactory.makeDynamicText(id: id, name: name)
    case .testPattern: WorkspaceResourceFactory.makeTestPattern(id: id, name: name)
    case .webWidget: WorkspaceResourceFactory.makeWebWidget(id: id, name: name, url: url)
    case .image: WorkspaceResourceFactory.makeImage(id: id, name: name)
    }
  }
}

enum WorkspaceAddVisionKind: String, CaseIterable, Identifiable {
  case ocr = "OCR Vision"
  case createMlImageClassifier = "Create ML Image Classifier"
  case liveTranscription = "Live Transcription"
  var id: Self { self }
  var inspectorSelector: (Int64) -> WorkspaceInspectorSelector {
    switch self {
    case .ocr: WorkspaceInspectorSelector.ocrVision
    case .createMlImageClassifier: WorkspaceInspectorSelector.ldtxSceneDetectorVision
    case .liveTranscription: WorkspaceInspectorSelector.liveTranscriptionVision
    }
  }
  var summary: LocalizedStringResource {
    switch self {
    case .ocr: "Recognize text locally with Apple Vision."
    case .createMlImageClassifier: "Classify images locally with a Create ML model."
    case .liveTranscription:
      "Transcribe speech locally. Words appear as they are heard and are corrected after each sentence."
    }
  }
  /// Whether the Vision analyzes audio instead of a Video Component.
  var usesAudioInput: Bool { self == .liveTranscription }
}

struct WorkspaceAddDraft: Equatable {
  var name = ""
  var physicalDeviceID: WorkspacePhysicalDeviceID?
  var componentKind: WorkspaceAddComponentKind = .vfxSource
  var videoComponentID: Int64?
  /// The Audio Input Device transcribed by a Live Transcription Vision being added.
  var audioDeviceID: Int64?
  var visionKind: WorkspaceAddVisionKind = .ocr
  /// The page URL of a Web Widget being added.
  var url = ""

  /// `url` without surrounding whitespace, as it is saved.
  var trimmedURL: String { url.trimmingCharacters(in: .whitespacesAndNewlines) }
}

struct WorkspaceAddDeviceOption: Identifiable {
  let id: WorkspacePhysicalDeviceID
  let name: String
  var width: UInt32 = 0
  var height: UInt32 = 0
  var isAudio: Bool {
    if case .coreAudioDevice = id { return true }
    return false
  }
}

@MainActor
enum WorkspaceResourceAddition {
  static func proposedName(
    sheet: WorkspaceAddSheet, draft: WorkspaceAddDraft, devices: [WorkspaceAddDeviceOption]
  ) -> String {
    let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
    if sheet == .device && name.isEmpty {
      return devices.first { $0.id == draft.physicalDeviceID }?.name
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
    return name
  }

  static func validationMessage(
    sheet: WorkspaceAddSheet, draft: WorkspaceAddDraft, devices: [WorkspaceAddDeviceOption],
    document: WorkspaceDocument, audioDiscoveryError: String? = nil
  ) -> String? {
    if document.isOutputActive { return "Stop output before adding a resource." }
    if sheet == .device, case .coreAudioDevice? = draft.physicalDeviceID,
      let audioDiscoveryError
    {
      return audioDiscoveryError
    }
    if sheet == .device
      && !devices.contains(where: { $0.id == draft.physicalDeviceID && $0.isAudio })
    {
      return "Select an available audio device."
    }
    if sheet == .videoComponent, draft.componentKind == .vfxSource {
      guard
        let device = devices.first(where: {
          $0.id == draft.physicalDeviceID && !$0.isAudio
        }), device.width > 0, device.height > 0
      else {
        return "Select an available camera with a valid image size."
      }
    }
    if sheet == .videoComponent, draft.componentKind == .webWidget,
      !WorkspaceBundleValidatorV4.isValidWebWidgetURL(draft.trimmedURL)
    {
      return "Enter an absolute https or http URL."
    }
    if sheet == .vision, draft.visionKind.usesAudioInput {
      let devices = LiveTranscriptionAudioInputDropdown.choices(
        document.workspaceDefinition.audioDevices)
      guard !devices.isEmpty else {
        return "Add an Audio Device before creating a Live Transcription Vision."
      }
      guard let deviceID = draft.audioDeviceID,
        devices.contains(where: { $0.id == deviceID })
      else {
        return "Select an audio input."
      }
    } else if sheet == .vision {
      let choices = VisionInputVideoComponentDropdown.choices(
        document.workspaceDefinition.videoComponents,
        requiresPositiveSize: draft.visionKind == .createMlImageClassifier)
      guard !choices.isEmpty else {
        return "Add a VFX Source with a valid image size under Video Components first."
      }
      guard let componentID = draft.videoComponentID,
        choices.contains(where: { $0.id == componentID })
      else {
        return "Select a video component."
      }
    }
    let name = proposedName(sheet: sheet, draft: draft, devices: devices)
    if name.isEmpty { return "Enter a name." }
    if existingNames(document.workspaceDefinition).contains(name) {
      return "This name is already in use."
    }
    return nil
  }

  static func add(
    sheet: WorkspaceAddSheet, draft: WorkspaceAddDraft, devices: [WorkspaceAddDeviceOption],
    document: WorkspaceDocument, undoManager: UndoManager? = nil,
    audioDiscoveryError: String? = nil
  ) throws -> Int64 {
    if let message = validationMessage(
      sheet: sheet, draft: draft, devices: devices, document: document,
      audioDiscoveryError: audioDiscoveryError)
    {
      throw AdditionError(message: message)
    }
    let id = WorkspaceInternalIDGenerator.shared.next(in: document.workspace)
    let name = proposedName(sheet: sheet, draft: draft, devices: devices)
    var definition = document.workspaceDefinition
    let inspectorSelector: (Int64) -> WorkspaceInspectorSelector
    switch sheet {
    case .device:
      definition.audioDevices.append(WorkspaceResourceFactory.makeAudioInput(id: id, name: name))
      inspectorSelector = WorkspaceInspectorSelector.audioInputDevice
    case .videoComponent:
      var component = try draft.componentKind.make(id: id, name: name, url: draft.trimmedURL)
      if case .vfxSource(var source) = component.videoComponent,
        let device = devices.first(where: { $0.id == draft.physicalDeviceID && !$0.isAudio })
      {
        source.deviceWidth = device.width
        source.deviceHeight = device.height
        component.videoComponent = .vfxSource(source)
      }
      definition.videoComponents.append(component)
      inspectorSelector = draft.componentKind.inspectorSelector
    case .vision:
      let vision: Ldtx_Workspace_V4_VisionWrapper
      switch draft.visionKind {
      case .ocr:
        vision = WorkspaceResourceFactory.makeOcrVision(
          id: id, name: name, componentID: draft.videoComponentID!)
      case .createMlImageClassifier:
        vision = WorkspaceResourceFactory.makeLdtxSceneDetectorVision(
          id: id, name: name, componentID: draft.videoComponentID!)
      case .liveTranscription:
        vision = WorkspaceResourceFactory.makeLiveTranscriptionVision(
          id: id, name: name, audioDeviceID: draft.audioDeviceID!,
          locale: Locale.current.identifier(.bcp47))
      }
      definition.visions.append(vision)
      inspectorSelector = draft.visionKind.inspectorSelector
    }
    document.editWorkspace(undoManager: undoManager) { workspace in
      workspace.definition = definition
    }
    document.inspectorSelector = inspectorSelector(id)
    return id
  }

  private struct AdditionError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
  }

  static func existingNames(_ definition: Ldtx_Workspace_V4_WorkspaceDefinitionV4) -> Set<
    String
  > {
    var names = Set(
      definition.audioDevices.compactMap(\.displayName)
        + definition.programs.compactMap(\.displayName))
    for component in definition.videoComponents {
      if let name = component.displayName { names.insert(name) }
    }
    for vision in definition.visions {
      if let name = vision.displayName { names.insert(name) }
    }
    return names
  }
}
