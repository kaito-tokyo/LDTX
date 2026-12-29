// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

#if os(Linux)
  import FoundationEssentials
#else
  import Foundation
#endif

public struct WorkspaceBundleWriterV4 {
  public let bundleURL: URL?
  private var randomNumberGenerator: any RandomNumberGenerator

  /// Creates a writer whose destination is supplied when writing a bundle.
  public init(randomNumberGenerator: any RandomNumberGenerator = SystemRandomNumberGenerator()) {
    bundleURL = nil
    self.randomNumberGenerator = randomNumberGenerator
  }

  public init?(
    at bundleURL: URL,
    randomNumberGenerator: any RandomNumberGenerator = SystemRandomNumberGenerator(),
    fileManager: FileManager = .default
  ) {
    do { try Self.preparePackage(at: bundleURL, fileManager: fileManager) } catch { return nil }
    self.bundleURL = bundleURL
    self.randomNumberGenerator = randomNumberGenerator
  }

  public var definitionURL: URL {
    get throws {
      guard let bundleURL else { throw CocoaError(.fileWriteInvalidFileName) }
      return bundleURL.appending(path: "definition.pb", directoryHint: .notDirectory)
    }
  }

  public var preferencesURL: URL {
    get throws {
      guard let bundleURL else { throw CocoaError(.fileWriteInvalidFileName) }
      return bundleURL.appending(path: "preferences.pb", directoryHint: .notDirectory)
    }
  }

  public func write(
    definition: Ldtx_Workspace_V4_WorkspaceDefinitionV4,
    externalID: UUID
  ) throws -> UUID {
    let data = try Self.encode(definition: definition, externalID: externalID)
    try data.write(to: definitionURL, options: .atomic)
    return externalID
  }

  public func write(
    preferences: Ldtx_Workspace_V4_WorkspacePreferencesV4,
    externalID: UUID
  ) throws -> UUID {
    let data = try Self.encode(preferences: preferences, externalID: externalID)
    try data.write(to: preferencesURL, options: .atomic)
    return externalID
  }

  public var outputSettingsURL: URL {
    get throws {
      guard let bundleURL else { throw CocoaError(.fileWriteInvalidFileName) }
      return bundleURL.appending(
        path: WorkspaceOutputSettingsJSON.fileName, directoryHint: .notDirectory)
    }
  }

  public func write(
    outputSettings: Ldtx_Workspace_V4_WorkspaceOutputSettingsV4,
    externalID: UUID
  ) throws -> UUID {
    let data = try Self.encode(outputSettings: outputSettings, externalID: externalID)
    let url = try outputSettingsURL
    let infoURL = url.deletingLastPathComponent().appendingPathComponent("Info.plist")
    var info = try WorkspaceBundleInfoV4(data: Data(contentsOf: infoURL))
    guard info.workspaceVersion == 4, info.packageType == "BNDL" else {
      throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: infoURL])
    }
    let upgrade = info.workspaceBundleVersion != WorkspaceBundleInfoV4.currentBundleVersion
    info.values["LDTXWorkspaceBundleVersion"] = WorkspaceBundleInfoV4.currentBundleVersion
    try Self.writeOutputSettings(data, to: url, metadata: upgrade ? info.encodedData() : nil)
    return externalID
  }

  /// Writes a complete package from `workspace` alone.
  ///
  /// The destination is treated as a new location: it is never read, and
  /// `Info.plist`, every model in `workspace.visionModels`, every image in `workspace.images`,
  /// all three
  /// documents, and `launcher.json` when the launcher has entries are written to it; an empty
  /// launcher removes any `launcher.json` already there. Model and image sources must stay readable for the
  /// duration of the write and must not be inside the package being replaced.
  /// Validation and serialization finish before the destination changes.
  public func write(_ workspace: WorkspaceV4Bundle, to destination: URL) throws {
    try WorkspaceBundleValidatorV4.validate(workspace)
    let definitionData = try Self.encode(
      definition: workspace.definition,
      externalID: Self.envelopeIdentifier(workspace.definitionExternalID))
    let preferencesData = try Self.encode(
      preferences: workspace.preferences,
      externalID: Self.envelopeIdentifier(workspace.preferencesExternalID))
    let outputSettingsData = try Self.encode(
      outputSettings: workspace.outputSettings,
      externalID: Self.envelopeIdentifier(workspace.outputSettingsExternalID))
    let launcherData =
      workspace.launcher.entries.isEmpty
      ? nil : try workspace.launcher.encodedData()
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
    let metadata = try WorkspaceBundleInfoV4().encodedData()
    // Only referenced files are written, and the package's other ones are removed. The document
    // keeps earlier entries in memory, with staged copies, so that Undo can restore them.
    let modelIDs = Self.referencedModelIDs(workspace.definition)
    let imageIDs = Self.referencedImageIDs(workspace.definition)
    try WorkspaceModelFiles.write(
      workspace.visionModels.filter { modelIDs.contains($0.key) }, to: destination)
    try WorkspaceImageFiles.write(
      workspace.images.filter { imageIDs.contains($0.key) }, to: destination)
    try definitionData.write(
      to: destination.appendingPathComponent("definition.pb"), options: .atomic)
    try preferencesData.write(
      to: destination.appendingPathComponent("preferences.pb"), options: .atomic)
    let launcherURL = destination.appendingPathComponent(WorkspaceLauncher.fileName)
    if let launcherData {
      try launcherData.write(to: launcherURL, options: .atomic)
    } else if FileManager.default.fileExists(atPath: launcherURL.path) {
      // An empty launcher has no file; a stale one would bring deleted links back on read.
      try FileManager.default.removeItem(at: launcherURL)
    }
    try Self.writeOutputSettings(
      outputSettingsData,
      to: destination.appendingPathComponent(WorkspaceOutputSettingsJSON.fileName),
      metadata: metadata)
  }

  private static func writeOutputSettings(_ data: Data, to url: URL, metadata: Data?) throws {
    try data.write(to: url, options: .atomic)
    if let metadata {
      try metadata.write(
        to: url.deletingLastPathComponent().appendingPathComponent("Info.plist"), options: .atomic)
    }
    let legacy = url.deletingLastPathComponent()
      .appendingPathComponent(WorkspaceOutputSettingsJSON.legacyFileName)
    // Never remove a directory or follow a link at the old file name.
    let manager = FileManager.default
    if manager.fileExists(atPath: legacy.path),
      try manager.attributesOfItem(atPath: legacy.path)[.type] as? FileAttributeType == .typeRegular
    {
      try manager.removeItem(at: legacy)
    }
  }

  /// The image IDs that Image Video Components refer to.
  static func referencedImageIDs(_ definition: Ldtx_Workspace_V4_WorkspaceDefinitionV4)
    -> Set<Int64>
  {
    Set(
      definition.videoComponents.compactMap {
        guard case .image(let image) = $0.videoComponent else { return nil }
        return image.imageInternalID
      })
  }

  /// The model IDs that Scene Detector Visions refer to.
  static func referencedModelIDs(_ definition: Ldtx_Workspace_V4_WorkspaceDefinitionV4)
    -> Set<Int64>
  {
    Set(
      definition.visions.compactMap {
        guard case .ldtxSceneDetectorVision(let vision) = $0.vision else { return nil }
        return vision.modelInternalID
      })
  }

  private static func preparePackage(at url: URL, fileManager: FileManager = .default) throws {
    try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
    let infoURL = url.appendingPathComponent("Info.plist")
    if !fileManager.fileExists(atPath: infoURL.path) {
      try WorkspaceBundleInfoV4().encodedData().write(to: infoURL, options: .atomic)
    }
  }

  private static func envelopeIdentifier(_ identifier: String?) throws -> UUID {
    guard let identifier else { return makeExternalID() }
    guard let uuid = UUID(uuidString: identifier) else {
      throw CocoaError(.fileWriteInvalidFileName)
    }
    try validateExternalID(uuid)
    return uuid
  }

  private static func encode(definition: Ldtx_Workspace_V4_WorkspaceDefinitionV4, externalID: UUID)
    throws -> Data
  {
    try validateExternalID(externalID)
    var envelope = Ldtx_Envelope_WorkspaceDefinitionEnvelope()
    envelope.externalIDAsUUID = externalID
    envelope.workspaceDefinition = .workspaceDefinitionV4(definition)
    return try envelope.serializedData()
  }

  private static func encode(
    preferences: Ldtx_Workspace_V4_WorkspacePreferencesV4, externalID: UUID
  ) throws -> Data {
    try validateExternalID(externalID)
    var envelope = Ldtx_Envelope_WorkspacePreferencesEnvelope()
    envelope.externalIDAsUUID = externalID
    envelope.workspacePreferences = .workspacePreferencesV4(preferences)
    return try envelope.serializedData()
  }

  private static func encode(
    outputSettings: Ldtx_Workspace_V4_WorkspaceOutputSettingsV4, externalID: UUID
  ) throws -> Data {
    try validateExternalID(externalID)
    return try WorkspaceOutputSettingsJSON(externalID: externalID, settings: outputSettings)
      .encodedData()
  }

  private static func validateExternalID(_ identifier: UUID) throws {
    guard identifier.uuid.6 >> 4 == 7, identifier.uuid.8 & 0xc0 == 0x80 else {
      throw CocoaError(.fileWriteInvalidFileName)
    }
  }

  public mutating func makeExternalID() -> UUID {
    Self.makeExternalID(using: &randomNumberGenerator)
  }

  /// Generates an envelope identifier without creating a package on disk.
  public static func makeExternalID() -> UUID {
    var generator: any RandomNumberGenerator = SystemRandomNumberGenerator()
    return makeExternalID(using: &generator)
  }

  private static func makeExternalID(using randomNumberGenerator: inout any RandomNumberGenerator)
    -> UUID
  {
    let milliseconds = UInt64(Date().timeIntervalSince1970 * 1_000)
    let randomA = UInt16(truncatingIfNeeded: randomNumberGenerator.next())
    let randomB = randomNumberGenerator.next() & 0x3fff_ffff_ffff_ffff
    var bytes = [UInt8](repeating: 0, count: 16)
    for (index, shift) in stride(from: 40, through: 0, by: -8).enumerated() {
      bytes[index] = UInt8((milliseconds >> shift) & 0xff)
    }
    bytes[6] = 0x70 | UInt8((randomA >> 8) & 0x0f)
    bytes[7] = UInt8(randomA & 0xff)
    bytes[8] = 0x80 | UInt8((randomB >> 56) & 0x3f)
    for index in 0..<7 {
      bytes[index + 9] = UInt8((randomB >> (48 - index * 8)) & 0xff)
    }
    return UUID(
      uuid: (
        bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7], bytes[8],
        bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
      ))
  }
}
