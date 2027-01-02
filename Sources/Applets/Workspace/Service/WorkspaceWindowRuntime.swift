// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreImage
import CoreML
import CoreVideo
import Foundation
import LDTXBackgroundSegmentation
import LDTXCorelibs
import LDTXProgramRuntime
import LDTXRichText
import LDTXTaskQueue
import LDTXVision
import LDTXWorkspaceAppletModel
import OSLog
import Observation

/// Projects the authoritative Workspace UI state into preview and output runtimes.
@MainActor
@Observable
public final class WorkspaceWindowRuntime {
  public let persistenceCoordinator: WorkspaceV4PersistenceCoordinator
  public let captureSessionCoordinator: WorkspaceCaptureSessionCoordinator
  public let screenCaptures = WorkspaceScreenCaptures()
  private let physicalDeviceIDsProvider: () -> [Int64: WorkspacePhysicalDeviceID]
  @ObservationIgnored private var componentFrameRenderer: VideoComponentFrameRenderer?
  private let localStateProvider: () -> WorkspaceLocalState
  private let selectProgramHandler: (Int64?) -> Void
  public private(set) var landscapeRuntime: ProgramRuntime?
  public private(set) var portraitRuntime: ProgramRuntime?
  public private(set) var recordingState: WorkspaceRecordingState = .idle
  public private(set) var variableStore: [LDTXVariableKey: String]
  private var variableStoreGeneration = UUID()
  /// One Web Widget runtime per Web Widget component, shared by both canvases.
  @ObservationIgnored public let webWidgets: WebWidgetSessionPool
  @ObservationIgnored let landscapeOverlays: ProgramOverlayProducer
  @ObservationIgnored let portraitOverlays: ProgramOverlayProducer
  /// The decoded images of Image Video Components, shared by both canvases.
  @ObservationIgnored let images = ProgramImageStore()
  @ObservationIgnored private var isShutDown = false
  var visionArchiveHandler: ((Int64, String) -> Void)?
  var visionArchiveTimedHandler: ((Int64, String, UInt64?, URL) -> Void)?
  var visionArchiveTimelineProvider: (() -> UInt64?)?
  var visionArchivePackageURL: URL?
  /// The latest projection failure of each Canvas, keyed by its preferences target. A Canvas
  /// whose projection fails keeps its previous Program; the failure is reported once per
  /// distinct message, and again only after a projection succeeds.
  @ObservationIgnored private var projectionFailures: [String: String] = [:]
  @ObservationIgnored private var unreportedProjectionFailures: [any Error] = []
  /// Receives projection failures. Failures before it is set are delivered when it is set.
  @ObservationIgnored public var projectionFailureHandler: ((any Error) -> Void)? {
    didSet {
      guard let projectionFailureHandler else { return }
      let failures = unreportedProjectionFailures
      unreportedProjectionFailures = []
      failures.forEach(projectionFailureHandler)
    }
  }

  public init(
    persistence: WorkspaceV4PersistenceCoordinator,
    captureSessionCoordinator: WorkspaceCaptureSessionCoordinator,
    physicalDeviceIDs: @escaping () -> [Int64: WorkspacePhysicalDeviceID] = { [:] },
    localState: @escaping () -> WorkspaceLocalState = { .init() },
    selectProgram: @escaping (Int64?) -> Void = { _ in }
  ) {
    self.persistenceCoordinator = persistence
    self.captureSessionCoordinator = captureSessionCoordinator
    self.physicalDeviceIDsProvider = physicalDeviceIDs
    self.localStateProvider = localState
    self.selectProgramHandler = selectProgram
    let webWidgets = WebWidgetSessionPool(audioEngine: captureSessionCoordinator.audioEngine)
    self.webWidgets = webWidgets
    landscapeOverlays = ProgramOverlayProducer(webWidgets: webWidgets.board)
    portraitOverlays = ProgramOverlayProducer(webWidgets: webWidgets.board)
    variableStore = [LDTXVariableKey: String](definition: persistence.runtimeWorkspace.definition)
    screenCaptures.synchronize(persistence.runtimeWorkspace.definition)
    persistence.runtimeWorkspaceAdopted = { [weak self] workspace in
      guard let self else { return }
      screenCaptures.synchronize(workspace.definition)
      variableStore = [LDTXVariableKey: String](definition: workspace.definition)
      variableStoreGeneration = UUID()
    }
    observeVariableChanges()
  }

  var physicalDeviceIDs: [Int64: WorkspacePhysicalDeviceID] { physicalDeviceIDsProvider() }
  var isRunning: Bool { !isShutDown }

  public var workspace: WorkspaceV4Bundle { persistenceCoordinator.runtimeWorkspace }
  public var definition: Ldtx_Workspace_V4_WorkspaceDefinitionV4 { workspace.definition }
  public var preferences: Ldtx_Workspace_V4_WorkspacePreferencesV4 { workspace.preferences }
  public var url: URL? { persistenceCoordinator.url }

  public func installComponentFrameRenderer(_ renderer: VideoComponentFrameRenderer) {
    componentFrameRenderer = renderer
  }

  public func shutdown() {
    isShutDown = true
    screenCaptures.shutdown()
    webWidgets.retireAll()
    landscapeOverlays.stop()
    portraitOverlays.stop()
    releaseImages()
    componentFrameRenderer?.retainComponents([])
  }

  private func releaseImages() {
    for target in [WorkspaceCanvasTarget.landscape, .portrait] {
      images.retain([], owner: Self.imageOwner(target))
    }
  }

  private static func imageOwner(_ target: WorkspaceCanvasTarget) -> String {
    target.preferences == WorkspaceCanvasTarget.landscape.preferences ? "landscape" : "portrait"
  }

  private static let shutdownLogger = Logger(
    subsystem: "tokyo.kaito.ldtx", category: "WorkspaceRuntimeDrain")

  public func shutdownAndWait(diagnosticID drainID: UUID = UUID()) async -> [NSError] {
    func phase(_ name: String, completed: Bool) {
      Self.shutdownLogger.notice(
        "workspace runtime drain id=\(drainID, privacy: .public) phase=\(name, privacy: .public) completed=\(completed)"
      )
    }
    phase("rendering", completed: false)
    isShutDown = true
    let failures = await screenCaptures.shutdownAndWait()
    for runtime in [landscapeRuntime, portraitRuntime].compactMap({ $0 }) {
      await withCheckedContinuation { continuation in
        runtime.drainRendering { continuation.resume() }
      }
    }
    phase("rendering", completed: true)
    phase("overlays", completed: false)
    webWidgets.retireAll()
    releaseImages()
    for overlay in [landscapeOverlays, portraitOverlays] {
      await withCheckedContinuation { continuation in
        overlay.stop { continuation.resume() }
      }
    }
    phase("overlays", completed: true)
    phase("components", completed: false)
    if let componentFrameRenderer {
      await withCheckedContinuation { continuation in
        componentFrameRenderer.stopAndDrain { continuation.resume() }
      }
    }
    phase("components", completed: true)
    return failures
  }

  private func observeVariableChanges() {
    guard !isShutDown else { return }
    withObservationTracking {
      _ = variableStore
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in
        guard let self, !self.isShutDown else { return }
        self.refreshOverlayContent()
        self.observeVariableChanges()
      }
    }
  }

  private var canvases: [(WorkspaceCanvasTarget, ProgramRuntime?)] {
    [(.landscape, landscapeRuntime), (.portrait, portraitRuntime)]
  }

  private func refreshOverlayContent() {
    guard !isShutDown, let programID = selectedProgramInternalID else { return }
    for (target, runtime) in canvases {
      // A variable update must not apply a pending selection to a Canvas
      // that still has the previous Program.
      if let runtime,
        runtime.programState.read({ $0?.videoLayerProgramName })
          != WorkspaceRuntimeKey.key(for: programID)
      {
        continue
      }
      guard let current = projection(programInternalID: programID, target: target) else { continue }
      overlayProducer(for: target).update(
        configuration: current.configuration, preferences: current.preferences)
    }
  }

  /// The projection of a Program onto one Canvas, or nil after reporting why it failed.
  private func projection(programInternalID: Int64, target: WorkspaceCanvasTarget)
    -> WorkspaceV4RuntimeProjection?
  {
    let key = Self.imageOwner(target)
    do {
      let projection = try runtimeProjection(programInternalID: programInternalID, target: target)
      projectionFailures[key] = nil
      return projection
    } catch is CancellationError {
      return nil
    } catch {
      let message = error.localizedDescription
      guard projectionFailures[key] != message else { return nil }
      projectionFailures[key] = message
      if let projectionFailureHandler {
        projectionFailureHandler(error)
      } else {
        unreportedProjectionFailures.append(error)
      }
      return nil
    }
  }

  public func setRecordingState(_ state: WorkspaceRecordingState) {
    let wasActive = recordingState.isOutputActive
    persistenceCoordinator.setOutputActive(state.isOutputActive)
    recordingState = state
    if wasActive, !state.isOutputActive { updateRuntimes() }
  }

  func replaceWorkspace(_ workspace: WorkspaceV4Bundle) throws {
    try persistenceCoordinator.replaceWorkspaceState(workspace)
  }

  func editWorkspace(
    _ mutation: (inout WorkspaceV4Bundle) throws -> Void
  ) throws {
    var editedWorkspace = persistenceCoordinator.workspace
    try mutation(&editedWorkspace)
    // A change that leaves a resource without a valid, unique internal ID is a bug.
    let issues = WorkspaceInternalID.issuesIntroduced(
      by: editedWorkspace.definition, over: persistenceCoordinator.workspace.definition)
    guard issues.isEmpty else {
      WorkspaceInternalID.reportRejectedChange(issues)
      throw WorkspaceV4ValidationError(diagnostics: issues)
    }
    try replaceWorkspace(editedWorkspace)
    updateRuntimes()
  }
  var selectedProgramInternalID: Int64? {
    get {
      let programs = definition.programs
      guard let selectedID = localStateProvider().selectedProgramInternalID,
        programs.contains(where: { $0.internalID == selectedID })
      else { return programs.first?.internalID }
      return selectedID
    }
    set {
      selectProgramHandler(newValue)
      updateRuntimes()
    }
  }

  var appletLocalState: WorkspaceLocalState { localStateProvider() }

  public func installRuntimes(landscape: ProgramRuntime, portrait: ProgramRuntime) {
    landscapeRuntime = landscape
    portraitRuntime = portrait
    updateRuntimes()
  }

  public func updateRuntimes() {
    guard !isShutDown else { return }
    componentFrameRenderer?.retainComponents(
      Set(
        definition.videoComponents.compactMap {
          $0.internalID
        }))
    webWidgets.synchronize(WorkspaceV4RenderGraph.webWidgetComponents(definition))
    // The Workspace, not either Canvas, owns the frame rate and the PTS master; both Canvases
    // render on the clock it configures.
    let clockConfiguration = WorkspaceV4RenderGraph.clockConfiguration(
      definition: definition, physicalDeviceIDs: physicalDeviceIDsProvider())
    updateCanvases(clockConfiguration)
  }

  public func removeProgram(
    internalID: Int64, applyRuntimeChanges: Bool = true,
    replace: ((WorkspaceV4Bundle) throws -> Void)? = nil
  ) throws {
    var workspace = persistenceCoordinator.workspace
    workspace.definition.programs.removeAll { $0.internalID == internalID }
    guard
      workspace.definition.programs.count
        != persistenceCoordinator.workspace.definition.programs.count
    else {
      throw WorkspaceRuntimeError.missingProgram(internalID)
    }
    guard !workspace.definition.programs.isEmpty else {
      throw WorkspaceRuntimeError.lastProgram
    }
    workspace.preferences.landscapeProgramPreferences.removeValue(forKey: internalID)
    workspace.preferences.portraitProgramPreferences.removeValue(forKey: internalID)
    if let replace { try replace(workspace) } else { try replaceWorkspace(workspace) }
    guard applyRuntimeChanges else { return }
    if selectedProgramInternalID == internalID {
      selectProgramHandler(workspace.definition.programs.first?.internalID)
    }
    updateRuntimes()
  }

  private func updateCanvases(_ timing: WorkspaceProgramClockConfiguration) {
    let programID = selectedProgramInternalID
    var prepared: [(WorkspaceCanvasTarget, WorkspaceV4RuntimeProjection?)] = []
    var updates: [(runtime: ProgramRuntime, projection: WorkspaceV4RuntimeProjection?)] = []
    for (target, runtime) in canvases {
      let next = programID.flatMap { projection(programInternalID: $0, target: target) }
      if let programID, next == nil {
        // Keep a failed Canvas on its current Program. If this is a switch,
        // its peer must stay on that Program too.
        if let active = runtime?.programState.read({ $0?.videoLayerProgramName }),
          active != WorkspaceRuntimeKey.key(for: programID)
        {
          return
        }
        continue
      }
      prepared.append((target, next))
      if let runtime { updates.append((runtime, next)) }
    }

    // Both Workspace Canvases share one clock. Standalone runtimes can own
    // separate clocks, so never nest a publication on a second clock.
    for batch in Dictionary(grouping: updates, by: { ObjectIdentifier($0.runtime.clock) }).values {
      guard let clock = batch.first?.runtime.clock else { continue }
      clock.update(timing) {
        for (runtime, next) in batch {
          if let next {
            runtime.updateProgram(next.configuration, preferences: next.preferences)
          } else {
            runtime.clearProgram()
          }
        }
      }
    }

    // Earlier ticks now own all their inputs. Only now may the producers
    // retire old assets, including those shared across Canvases.
    var owners: [String: Set<URL>] = [:]
    for (target, next) in prepared {
      let owner = Self.imageOwner(target)
      guard let next else {
        overlayProducer(for: target).stop()
        owners[owner] = []
        continue
      }
      owners[owner] = next.configuration.composite.imageURLs
      overlayProducer(for: target).update(
        configuration: next.configuration, preferences: next.preferences)
    }
    images.retain(owners)
  }

  func overlayProducer(for target: WorkspaceCanvasTarget) -> ProgramOverlayProducer {
    target.preferences == WorkspaceCanvasTarget.landscape.preferences
      ? landscapeOverlays : portraitOverlays
  }

  public func synchronizeCaptureInputs(
    availableCameraIDs: Set<String>,
    completionHandler: @escaping @Sendable (Set<String>) -> Void
  ) {
    synchronizeCaptureInputsReportingResult(availableCameraIDs: availableCameraIDs) {
      completionHandler($0.unavailableOrFailedCameraIDs)
    }
  }

  public func synchronizeCaptureInputsReportingResult(
    availableCameraIDs: Set<String>,
    completionHandler:
      @escaping @Sendable (WorkspaceCaptureSessionCoordinator.SynchronizationResult) -> Void
  ) {
    var videoCameraIDs: Set<String> = []
    var audioDeviceIDs: Set<String> = []
    let assignments = physicalDeviceIDsProvider()
    for wrapper in workspace.definition.videoComponents {
      guard case .vfxSource(let source) = wrapper.videoComponent,
        let sourceID = WorkspaceInternalID.checked(source.internalID, of: "VFX Source"),
        case .avCaptureDevice(let id)? = assignments[sourceID], !id.isEmpty
      else { continue }
      videoCameraIDs.insert(id)
    }
    for device in workspace.definition.audioDevices {
      guard let deviceID = WorkspaceInternalID.checked(device.internalID, of: "Audio Input Device"),
        case .coreAudioDevice(let id)? = assignments[deviceID], !id.isEmpty
      else { continue }
      audioDeviceIDs.insert(id)
    }
    let frameRate = workspace.definition.canvasConfiguration?.frameRate ?? 0
    captureSessionCoordinator.synchronizePhysicalInputCaptures(
      videoCameraIDs: videoCameraIDs,
      audioDeviceIDs: audioDeviceIDs,
      availableCameraIDs: availableCameraIDs,
      canvasWidth: 1_920,
      canvasHeight: 1_080,
      frameRate: frameRate == 0 ? 60 : Int(frameRate),
      completionHandler: completionHandler
    )
  }

  /// The Live Transcription context that publishes through the given Vision context.
  ///
  /// The Vision context supplies the variable, result, and failure reporting, so the two
  /// kinds of Vision share the generation guard of the variable store.
  public func liveTranscriptionContext(
    visionContext: WorkspaceV4VisionFeatureContext
  ) -> WorkspaceLiveTranscriptionContext {
    let coordinator = captureSessionCoordinator
    return WorkspaceLiveTranscriptionContext(
      audioDeviceUID: { [weak self] id in
        guard case .coreAudioDevice(let uid)? = self?.physicalDeviceIDsProvider()[id],
          !uid.isEmpty
        else { return nil }
        return uid
      },
      subscribeAudio: { uid, samples, failure in
        let subscription = coordinator.subscribeAudio(
          deviceID: uid,
          failureHandler: { failure($0) },
          sampleHandler: samples,
          completionHandler: { result in
            // Closing the Workspace rejects new subscriptions; that is not a failure.
            if case .failure(let error) = result, !(error is CancellationError) { failure(error) }
          })
        return WorkspaceLiveTranscriptionAudioSubscription { [weak coordinator] in
          coordinator?.unsubscribeAudio(subscription)
        }
      },
      reportText: { id, text in
        visionContext.reportResult(id, text)
        visionContext.reportVariables(id, [.text: text])
      },
      reportFailure: { id, error in visionContext.reportFailure(id, error) },
      reportRecovered: { id in visionContext.reportPreparationRecovered(id) },
      isCurrent: { visionContext.isCurrent() })
  }

  public var visionFeatureContext: WorkspaceV4VisionFeatureContext {
    let generation = variableStoreGeneration
    var context = WorkspaceV4VisionFeatureContext(
      vision: { internalID in
        self.workspace.definition.visions.compactMap {
          wrapper -> Ldtx_Workspace_V4_OcrVision? in
          guard case .ocrVision(let vision)? = wrapper.vision,
            vision.internalID == internalID
          else { return nil }
          return vision
        }.first
      },
      frameForVision: { vision in try await self.frameForVision(vision) },
      // The Workspace document shows results and failures; the runtime keeps only variables.
      reportResult: { _, _ in },
      reportFailure: { internalID, _ in
        guard self.variableStoreGeneration == generation else { return }
        self.variableStore.reset(visionID: internalID)
      },
      archiveResult: { [weak self] internalID, output in
        self?.visionArchiveHandler?(internalID, output)
      },
      recordingTimelineMilliseconds: { [weak self] in
        self?.visionArchiveTimelineProvider?()
      }
    )
    context.archiveTimedResult = { [weak self] internalID, output, timeline, package in
      self?.visionArchiveTimedHandler?(internalID, output, timeline, package)
    }
    context.isCurrent = { [weak self] in self?.variableStoreGeneration == generation }
    context.reportVariables = { [weak self] id, values in
      guard let self, variableStoreGeneration == generation else { return }
      applyVisionVariables(values, visionID: id)
    }
    context.sceneDetector = { [weak self] id in
      guard
        case .ldtxSceneDetectorVision(let vision)? =
          self?.definition.visions.first(where: { $0.internalID == id })?.vision
      else { return nil }
      return vision
    }
    context.recordingPackageURL = { [weak self] in self?.visionArchivePackageURL }
    context.videoComponents = definition.videoComponents
    context.modelURL = { [weak self] id in self?.workspace.visionModels[id] }
    context.frameForSceneDetector = { [weak self] vision in
      guard let self else { throw WorkspaceVisionFeatureError.frameUnavailable }
      return try await frameForSceneDetector(vision)
    }
    return context
  }

  public func visionInputSize(componentID: Int64) throws -> CGSize {
    guard
      let wrapper = definition.videoComponents.first(where: {
        $0.internalID == componentID
      })
    else { throw WorkspaceVisionFeatureError.referencedVideoComponentMissing }
    var width = 1920
    var height = 1080
    switch wrapper.videoComponent {
    case .vfxSource:
      guard case .avCaptureDevice(let cameraID)? = physicalDeviceIDsProvider()[componentID]
      else { throw WorkspaceVisionFeatureError.vfxSourceHasNoPhysicalCamera }
      guard captureSessionCoordinator.latestVisionFrame(forCameraID: cameraID) != nil
      else { throw WorkspaceVisionFeatureError.frameUnavailable }
      guard let size = wrapper.renderingSize, size.width > 0, size.height > 0 else {
        throw WorkspaceVisionFeatureError.frameUnavailable
      }
      width = Int(size.width)
      height = Int(size.height)
    default: break
    }
    return CGSize(width: width, height: height)
  }

  private func frameForVision(
    _ vision: Ldtx_Workspace_V4_OcrVision
  ) async throws -> WorkspaceVisionAnalysisFrame {
    guard let componentID = vision.videoComponentInternalID else {
      throw WorkspaceVisionFeatureError.referencedVideoComponentMissing
    }
    return try await frameForVision(
      componentID: componentID,
      region: vision.regionOfInterest)
  }

  public func classify(
    vision: Ldtx_Workspace_V4_LdtxSceneDetectorVision, service: VisionImageClassifierService
  ) async throws -> String {
    try await classify(
      vision: vision, frameForSceneDetector: { try await self.frameForSceneDetector(vision) },
      classifyResult: { try await service.classifyResult(image: $0) })
  }

  func classify(
    vision: Ldtx_Workspace_V4_LdtxSceneDetectorVision,
    frameForSceneDetector: () async throws -> WorkspaceVisionAnalysisFrame,
    classifyResult: (CIImage) async throws -> VisionClassificationResult
  ) async throws -> String {
    let context = visionFeatureContext
    guard let visionID = WorkspaceInternalID.checked(vision.internalID, of: "Vision") else {
      throw WorkspaceRuntimeError.missingInternalID
    }
    do {
      // Keep archive ownership tied to the request that began before any
      // asynchronous frame/model work could cross a recording Cut.
      let recordingPackageURL = context.recordingPackageURL()
      let recordingTimelineMilliseconds = context.recordingTimelineMilliseconds?()
      let frame = try await frameForSceneDetector()
      let result = try await classifyResult(frame.image)
      guard context.isCurrent() else { throw CancellationError() }
      context.reportResult(visionID, result.displayText)
      context.reportVariables(
        visionID,
        [
          .label: result.topCandidate?.label ?? "",
          .confidence: result.topCandidate.map { String($0.confidence) } ?? "0",
        ])
      if let recordingPackageURL, context.recordingPackageURL() == recordingPackageURL {
        if let archiveTimedResult = context.archiveTimedResult {
          archiveTimedResult(
            visionID, result.displayText, recordingTimelineMilliseconds,
            recordingPackageURL)
        } else {
          context.archiveResult?(visionID, result.displayText)
        }
      }
      return result.displayText
    } catch {
      guard context.isCurrent() else { throw CancellationError() }
      if !(error is CancellationError) { context.reportFailure(visionID, error) }
      throw error
    }
  }

  public func readVariable(_ key: LDTXVariableKey) throws -> String {
    guard let value = variableStore[key] else { throw WorkspaceVariableError.unregisteredKey(key) }
    return value
  }

  private func applyVisionVariables(_ values: [LDTXVariableItem: String], visionID: Int64) {
    let updates = Dictionary(
      uniqueKeysWithValues: values.map {
        (LDTXVariableKey(visionID: visionID, item: $0.key), $0.value)
      })
    // Result producers must publish exactly the items registered by the Definition.
    do {
      try variableStore.update(updates)
    } catch {
      assertionFailure("Invalid Vision variable update: \(error)")
    }
  }

  private func frameForSceneDetector(
    _ vision: Ldtx_Workspace_V4_LdtxSceneDetectorVision
  ) async throws -> WorkspaceVisionAnalysisFrame {
    guard
      let componentID = vision.videoComponentInternalID,
      let size = definition.videoComponents.first(where: {
        $0.internalID == componentID && $0.canBeVisionInput
      })?.renderingSize, size.width > 0, size.height > 0
    else {
      throw WorkspaceVisionFeatureError.referencedVideoComponentMissing
    }
    guard
      case .avCaptureDevice(let cameraID)? =
        physicalDeviceIDsProvider()[componentID]
    else {
      throw WorkspaceVisionFeatureError.vfxSourceHasNoPhysicalCamera
    }
    guard captureSessionCoordinator.latestVisionFrame(forCameraID: cameraID) != nil else {
      throw WorkspaceVisionFeatureError.frameUnavailable
    }
    return try await frameForVision(
      componentID: componentID,
      region: vision.regionOfInterest,
      inputSize: CGSize(width: CGFloat(size.width), height: CGFloat(size.height)))
  }

  private func frameForVision(
    componentID: Int64, region: Ldtx_Workspace_V4_VisionRegionOfInterest?,
    inputSize: CGSize? = nil
  ) async throws -> WorkspaceVisionAnalysisFrame {
    let size = try inputSize ?? visionInputSize(componentID: componentID)
    let width = Int(size.width)
    let height = Int(size.height)
    guard let renderer = componentFrameRenderer else {
      throw WorkspaceVisionFeatureError.frameUnavailable
    }
    let configuration = try WorkspaceV4RenderGraph.componentConfiguration(
      definition: definition, componentID: componentID,
      physicalDeviceIDs: physicalDeviceIDsProvider(), width: width, height: height)
    let frame = try await renderer.render(componentID: componentID, configuration: configuration)
    guard !frame.isPreparingRenderResources else {
      throw WorkspaceVisionFeatureError.frameUnavailable
    }
    let image = CIImage(cvPixelBuffer: frame.pixelBuffer)
    guard let region else { return WorkspaceVisionAnalysisFrame(image: image) }
    let resolved = try region.resolved(inputSize: (UInt32(width), UInt32(height)))
    let rect = resolved.rect(in: image.extent)
    if inputSize != nil {
      guard !rect.isNull, !rect.isEmpty,
        rect.origin.x.isFinite, rect.origin.y.isFinite,
        rect.width.isFinite, rect.height.isFinite, image.extent.contains(rect)
      else {
        throw CocoaError(
          .validationMissingMandatoryProperty,
          userInfo: [
            NSLocalizedDescriptionKey: "The region of interest must be inside the input image."
          ])
      }
    }
    return WorkspaceVisionAnalysisFrame(image: image.cropped(to: rect))
  }

}

extension WorkspaceWindowRuntime: WorkspaceWindowRuntimeProtocol {}

public enum WorkspaceRuntimeError: Error, LocalizedError, Equatable, Sendable {
  case invalidAudioChannelGain
  case invalidAudioMasterVolume
  case missingProgram(Int64)
  case lastProgram
  case missingResource(Int64)
  case resourceInUse(Int64, WorkspaceRemovableResource)
  /// A resource without an internal ID, which is a bug. ``WorkspaceInternalID`` reports it.
  case missingInternalID

  public var errorDescription: String? {
    switch self {
    case .lastProgram: "A Workspace must keep at least one Program."
    case .missingInternalID: "A Workspace resource has no internal ID."
    case .resourceInUse(_, .videoComponent):
      "A Vision reads this Video Component. Delete the Vision or choose another input first."
    case .resourceInUse(_, .audioDevice):
      "A Vision reads this Audio Input Device. Delete the Vision or choose another input first."
    case .resourceInUse(_, .vision):
      "A Dynamic Text shows this Vision. Remove it from the Dynamic Text first."
    default: "The Workspace operation could not be completed: \(self)."
    }
  }
}
