// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import Testing

@Suite("Workspace bundle format")
struct WorkspaceBundleFormatIntegrationTestSuite {
  @Test(
    "LUB-1002: Rejects missing concrete payload with valid envelope ID",
    arguments: ["definition.pb", "preferences.pb", "output_settings.pb"])
  func rejectsMissingConcretePayloadWithValidEnvelopeID(file: String) throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let package = root.appendingPathComponent("MissingPayload.ldtxworkspace")
    let workspace = makeWorkspace()
    try WorkspaceBundleWriterV4().write(workspace, to: package)
    try expectEqual(WorkspaceBundleReaderV4(at: package).read(), workspace)
    let url = package.appendingPathComponent(file)
    if file == "output_settings.pb" {
      try installLegacyOutput(workspace, at: package)
    }
    let bytes = try Data(contentsOf: url)
    let stripped: Data
    switch file {
    case "definition.pb":
      var envelope = try Ldtx_Envelope_WorkspaceDefinitionEnvelope(serializedBytes: bytes)
      envelope.workspaceDefinition = nil
      stripped = try envelope.serializedData()
    case "preferences.pb":
      var envelope = try Ldtx_Envelope_WorkspacePreferencesEnvelope(serializedBytes: bytes)
      envelope.workspacePreferences = nil
      stripped = try envelope.serializedData()
    default:
      var envelope = try Ldtx_Envelope_WorkspaceOutputSettingsEnvelope(serializedBytes: bytes)
      envelope.workspaceOutputSettings = nil
      stripped = try envelope.serializedData()
    }
    try stripped.write(to: url)
    #expect {
      try WorkspaceBundleReaderV4(at: package).read()
    } throws: { error in
      let error = error as NSError
      return error.domain == NSCocoaErrorDomain
        && error.code == CocoaError.fileReadCorruptFile.rawValue
    }
  }

  private func installLegacyOutput(_ workspace: WorkspaceV4Bundle, at package: URL) throws {
    var envelope = Ldtx_Envelope_WorkspaceOutputSettingsEnvelope()
    envelope.externalIDAsUUID = workspace.outputSettingsExternalID.flatMap(UUID.init(uuidString:))
    envelope.workspaceOutputSettings = .workspaceOutputSettingsV4(workspace.outputSettings)
    try envelope.serializedData().write(to: package.appendingPathComponent("output_settings.pb"))
    try FileManager.default.removeItem(at: package.appendingPathComponent("output_settings.json"))
  }

  @Test("LUB-1002: Migrate output only on save", arguments: [false, true])
  func migrateOutput(individual: Bool) throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    var workspace = makeWorkspace()
    workspace.outputSettings.recordingEnabled = false
    workspace.outputSettings.youtubeEnabled = true
    workspace.outputSettings.youtubeSettings = .with { $0.ingestMode = .dualRtmps }
    workspace.outputSettings.twitchEnabled = true
    workspace.outputSettings.twitchSettings = .with {
      $0.mode = .dualFormat
      $0.canvas = .portrait
      $0.maximumVideoTracks = 5
      $0.maximumAggregateBitrateKbps = 20_000
    }
    try WorkspaceBundleWriterV4().write(workspace, to: root)
    try installLegacyOutput(workspace, at: root)
    try writeFormatInfo(to: root, bundleVersion: "4.1")
    let validator = WorkspaceBundleValidatorV4(at: root)
    let legacy = root.appendingPathComponent("output_settings.pb")
    let json = root.appendingPathComponent("output_settings.json")
    let original = try Data(contentsOf: legacy)
    let reader = WorkspaceBundleReaderV4(at: root)
    let loaded = try reader.read()
    try expectEqual(Data(contentsOf: legacy), original)
    expectTrue(!FileManager.default.fileExists(atPath: json.path))
    expectEqual(loaded, workspace)
    try expectEqual(validator.validate(), "4.1")
    if individual {
      let writer = try require(WorkspaceBundleWriterV4(at: root))
      let id = try require(loaded.outputSettingsExternalID.flatMap(UUID.init(uuidString:)))
      _ = try writer.write(outputSettings: loaded.outputSettings, externalID: id)
    } else {
      try WorkspaceBundleWriterV4().write(loaded, to: root)
    }
    expectTrue(!FileManager.default.fileExists(atPath: legacy.path))
    try expectEqual(validator.validate(), "4.2")
    try expectEqual(reader.read(), workspace)
    let text = try String(contentsOf: json, encoding: .utf8)
    expectTrue(text.contains("dualRTMPS") && text.contains("dualFormat"))
    try original.write(to: legacy)
    let edited = text.replacingOccurrences(of: "dualFormat", with: "standard")
    try Data(edited.utf8).write(to: json)
    try expectEqual(reader.read().outputSettings.twitchSettings?.mode, .standard)
    for invalid in [
      "{", text.replacingOccurrences(of: "dualFormat", with: "typo"),
      text.replacingOccurrences(of: "maximumVideoTracks", with: "wrongKey"),
    ] {
      try Data(invalid.utf8).write(to: json)
      #expect(throws: Error.self) { try reader.read() }
    }
    try FileManager.default.removeItem(at: json)
    try FileManager.default.createDirectory(at: json, withIntermediateDirectories: false)
    try writeFormatInfo(to: root, bundleVersion: "4.1")
    #expect(throws: Error.self) { try WorkspaceBundleWriterV4().write(loaded, to: root) }
    try expectEqual(validator.validate(), "4.1")
    try expectEqual(Data(contentsOf: legacy), original)
  }

  @Test("LUB-1002: Preserve unset fields, empty settings and unknown mode numbers")
  func outputPresence() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    var workspace = makeWorkspace()
    workspace.outputSettings = .with {
      $0.recordingSettings = .with { $0.recordsLandscape = true }
      $0.youtubeSettings = .init()
      $0.twitchSettings = .with { $0.mode = .unrecognized(42) }
    }
    try WorkspaceBundleWriterV4().write(workspace, to: root)
    try expectEqual(WorkspaceBundleReaderV4(at: root).read(), workspace)
  }

  private struct Metadata<BundleVersion: Codable>: Codable {
    var packageType = "BNDL"
    var workspaceVersion = 4
    var workspaceBundleVersion: BundleVersion?

    enum CodingKeys: String, CodingKey {
      case packageType = "CFBundlePackageType"
      case workspaceVersion = "LDTXWorkspaceVersion"
      case workspaceBundleVersion = "LDTXWorkspaceBundleVersion"
    }
  }

  private func encodeMetadata<T: Codable>(_ metadata: Metadata<T>) throws -> Data {
    let encoder = PropertyListEncoder()
    encoder.outputFormat = .xml
    return try encoder.encode(metadata)
  }

  @Test("LUB-1002: Writer initialization creates XML Info.plist metadata")
  func writerInitializationCreatesXMLInfoPlist() throws {
    let rootURL = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: rootURL) }
    let packageURL = rootURL.appendingPathComponent("Workspace.ldtxworkspace", isDirectory: true)

    let writer = try require(WorkspaceBundleWriterV4(at: packageURL))
    expectEqual(writer.bundleURL, packageURL)
    let infoData = try Data(contentsOf: packageURL.appendingPathComponent("Info.plist"))
    let infoXML = String(decoding: infoData, as: UTF8.self)
    expectTrue(infoXML.hasPrefix("<?xml"))
    try expectEqual(WorkspaceBundleValidatorV4(at: packageURL).validate(), "4.2")
  }

  @Test("LUB-1002: generates a UUID version 7 identifier")
  func generatesUUIDv7WhenWritingDefinition() throws {
    let rootURL = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: rootURL) }
    let packageURL = rootURL.appendingPathComponent("Workspace.ldtxworkspace", isDirectory: true)
    var writer = try require(WorkspaceBundleWriterV4(at: packageURL))
    let identifier = writer.makeExternalID()
    try expectEqual(
      writer.write(
        definition: Ldtx_Workspace_V4_WorkspaceDefinitionV4(), externalID: identifier), identifier)

    expectEqual(identifier.uuidString.lowercased().split(separator: "-")[2].first, "7")
  }

  @Test("LUB-1002: writes protobuf, JSON and format metadata")
  func writesPackageDocuments() throws {
    let rootURL = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: rootURL) }
    let packageURL = rootURL.appendingPathComponent("Workspace.ldtxworkspace", isDirectory: true)

    let workspace = makeWorkspace()
    let reader = WorkspaceBundleReaderV4(at: packageURL)
    var writer = try require(WorkspaceBundleWriterV4(at: packageURL))
    try writeWorkspace(workspace, using: &writer)

    try expectEqual(reader.read(), workspace)
    let infoData = try Data(contentsOf: packageURL.appendingPathComponent("Info.plist"))
    let info = try PropertyListDecoder().decode(Metadata<String>.self, from: infoData)
    expectEqual(info.packageType, "BNDL")
    expectEqual(info.workspaceVersion, 4)
    expectEqual(info.workspaceBundleVersion, "4.2")
    try expectEqual(WorkspaceBundleValidatorV4(at: packageURL).validate(), "4.2")
    let selectedReader = makeWorkspaceBundleReader(at: packageURL)
    guard case .v4(let v4Reader) = selectedReader else {
      Issue.record("Expected the V4 reader")
      return
    }
    try expectEqual(v4Reader.read(), workspace)
    expectTrue(
      FileManager.default.fileExists(
        atPath: packageURL.appendingPathComponent("definition.pb").path
      ))
    expectTrue(
      FileManager.default.fileExists(
        atPath: packageURL.appendingPathComponent(
          "preferences.pb"
        ).path
      ))
  }

  @Test("LUB-1002: Reader gates decoded documents on Workspace integrity diagnostics")
  func readerValidatesWorkspaceIntegrity() throws {
    let rootURL = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: rootURL) }
    let packageURL = rootURL.appendingPathComponent("Workspace.ldtxworkspace", isDirectory: true)
    var writer = try require(WorkspaceBundleWriterV4(at: packageURL))
    var invalidDefinition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    var invalidComponent = Ldtx_Workspace_V4_FillSolidColorComponent()
    invalidComponent.internalID = 0
    var componentWrapper = Ldtx_Workspace_V4_VideoComponentWrapper()
    componentWrapper.videoComponent = .solidColorFill(invalidComponent)
    invalidDefinition.videoComponents = [componentWrapper]
    let definitionID = writer.makeExternalID()
    let preferencesID = writer.makeExternalID()
    try expectEqual(
      writer.write(definition: invalidDefinition, externalID: definitionID), definitionID)
    try expectEqual(
      writer.write(
        preferences: Ldtx_Workspace_V4_WorkspacePreferencesV4(), externalID: preferencesID),
      preferencesID)

    try writer.write(outputSettings: .init(), externalID: writer.makeExternalID())
    #expect(throws: WorkspaceV4ValidationError.self) {
      try WorkspaceBundleReaderV4(at: packageURL).read()
    }
  }

  @Test("LUB-1002: refuses to open a package in an unsupported format")
  func rejectsUnsupportedFormat() throws {
    let rootURL = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: rootURL) }
    let packageURL = rootURL.appendingPathComponent("Workspace.ldtxworkspace", isDirectory: true)
    try FileManager.default.createDirectory(at: packageURL, withIntermediateDirectories: true)
    try Data("{}".utf8).write(
      to: packageURL.appendingPathComponent("workspace.json")
    )

    expectTrue(readerFactoryFailed(at: packageURL))
  }

  @Test("LUB-1002: factory selects Reader from logical Workspace version")
  func factorySelectsReaderFromWorkspaceVersion() throws {
    let rootURL = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: rootURL) }
    let packageURL = rootURL.appendingPathComponent("Workspace.ldtxworkspace", isDirectory: true)
    try FileManager.default.createDirectory(at: packageURL, withIntermediateDirectories: true)
    try writeFormatInfo(to: packageURL, version: 5)
    try Data().write(to: packageURL.appendingPathComponent("definition.pb"))
    try Data().write(to: packageURL.appendingPathComponent("preferences.pb"))

    expectTrue(readerFactoryFailed(at: packageURL))
  }

  @Test("LUB-1002: rejects V4 metadata with an incorrect bundle package type")
  func rejectsIncorrectBundlePackageType() throws {
    let rootURL = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: rootURL) }
    let packageURL = rootURL.appendingPathComponent("Workspace.ldtxworkspace", isDirectory: true)
    try FileManager.default.createDirectory(at: packageURL, withIntermediateDirectories: true)
    let infoData = try encodeMetadata(
      Metadata(packageType: "APPL", workspaceBundleVersion: "4.0"))
    try infoData.write(to: packageURL.appendingPathComponent("Info.plist"))

    guard case .v4(let reader) = makeWorkspaceBundleReader(at: packageURL) else {
      Issue.record("Expected the V4 reader selected by bundle version")
      return
    }
    #expect(throws: CocoaError.self) {
      try reader.read()
    }
  }

  @Test(
    "LUB-1002: Reader ignores the bundle version value", arguments: ["4.0", "4.1", "4.2", "99.0"])
  func readerIgnoresBundleVersion(bundleVersion: String) throws {
    let rootURL = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: rootURL) }
    let packageURL = rootURL.appendingPathComponent("Workspace.ldtxworkspace", isDirectory: true)
    let workspace = makeWorkspace()
    var writer = try require(WorkspaceBundleWriterV4(at: packageURL))
    try writeWorkspace(workspace, using: &writer)
    try writeFormatInfo(to: packageURL, bundleVersion: bundleVersion)
    try expectEqual(WorkspaceBundleReaderV4(at: packageURL).read(), workspace)
  }

  @Test(
    "LUB-1002: Reader ignores missing and non-string bundle versions", arguments: [false, true])
  func readerIgnoresUnusableBundleVersion(includeValue: Bool) throws {
    let rootURL = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: rootURL) }
    let packageURL = rootURL.appendingPathComponent("Workspace.ldtxworkspace", isDirectory: true)
    let workspace = makeWorkspace()
    var writer = try require(WorkspaceBundleWriterV4(at: packageURL))
    try writeWorkspace(workspace, using: &writer)
    let info = Metadata<Double>(workspaceBundleVersion: includeValue ? 4.0 : nil)
    let data = try encodeMetadata(info)
    try data.write(to: packageURL.appendingPathComponent("Info.plist"))
    try expectEqual(WorkspaceBundleReaderV4(at: packageURL).read(), workspace)
  }

  @Test("LUB-1002: requires a declared format version")
  func requiresFormatVersion() throws {
    let rootURL = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: rootURL) }
    let packageURL = rootURL.appendingPathComponent("Workspace.ldtxworkspace", isDirectory: true)
    try FileManager.default.createDirectory(at: packageURL, withIntermediateDirectories: true)
    try Data().write(to: packageURL.appendingPathComponent("definition.pb"))
    try Data().write(to: packageURL.appendingPathComponent("preferences.pb"))

    expectTrue(readerFactoryFailed(at: packageURL))
  }

  @Test("LUB-1002: rejects a Protobuf package containing a legacy preferences mirror")
  func rejectsMixedPackage() throws {
    let rootURL = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: rootURL) }
    let packageURL = rootURL.appendingPathComponent("Workspace.ldtxworkspace", isDirectory: true)
    let reader = WorkspaceBundleReaderV4(at: packageURL)
    var writer = try require(WorkspaceBundleWriterV4(at: packageURL))
    try writeWorkspace(makeWorkspace(), using: &writer)
    try Data("{}".utf8).write(
      to: packageURL.appendingPathComponent("preferences.json"))

    #expect(throws: CocoaError.self) {
      try reader.read()
    }
    guard case .v4 = makeWorkspaceBundleReader(at: packageURL) else {
      Issue.record("Expected the V4 reader from Info.plist")
      return
    }
  }

  @Test("LUB-1002: recognizes a malformed Protobuf-only package as a V4 candidate")
  func recognizesMalformedV4Candidate() throws {
    let rootURL = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: rootURL) }
    let packageURL = rootURL.appendingPathComponent("Workspace.ldtxworkspace", isDirectory: true)
    try FileManager.default.createDirectory(at: packageURL, withIntermediateDirectories: true)
    try writeFormatInfo(to: packageURL)
    try Data().write(to: packageURL.appendingPathComponent("definition.pb"))
    try Data().write(
      to: packageURL.appendingPathComponent("preferences.pb"))

    let selectedReader = makeWorkspaceBundleReader(at: packageURL)
    guard case .v4(let reader) = selectedReader else {
      Issue.record("Expected the V4 reader")
      return
    }
    #expect(throws: Error.self) {
      try reader.read()
    }
  }

  @Test("LUB-1002: reader factory reports a missing package metadata file")
  func readerFactoryRejectsMissingPackage() throws {
    let rootURL = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: rootURL) }
    let missingURL = rootURL.appendingPathComponent("Missing.ldtxworkspace", isDirectory: true)
    expectTrue(readerFactoryFailed(at: missingURL))
  }

  @Test("LUB-1002: package writer persists the independent output settings JSON")
  func outputSettingsRoundTrip() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let destination = root.appendingPathComponent("Workspace.ldtxworkspace")
    let workspace = makeWorkspace()
    try WorkspaceBundleWriterV4().write(workspace, to: destination)
    try expectEqual(WorkspaceBundleReaderV4(at: destination).read(), workspace)
    expectTrue(
      FileManager.default.fileExists(
        atPath: destination.appendingPathComponent("output_settings.json").path))
  }

  @Test(
    "LUB-1002: Package writer rejects invalid envelope IDs",
    arguments: [0, 1, 2],
    [
      "00000000-0000-4000-8000-000000000001",
      "00000000-0000-7000-0000-000000000001",
      "00000000-0000-0000-0000-000000000000",
    ])
  func packageWriterRejectsInvalidEnvelopeIDs(document: Int, identifier: String) throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let destination = root.appendingPathComponent("Invalid.ldtxworkspace")
    var workspace = makeWorkspace()
    switch document {
    case 0: workspace.definitionExternalID = identifier
    case 1: workspace.preferencesExternalID = identifier
    default: workspace.outputSettingsExternalID = identifier
    }
    #expect(throws: WorkspaceV4ValidationError.self) {
      try WorkspaceBundleWriterV4().write(workspace, to: destination)
    }
    expectTrue(!FileManager.default.fileExists(atPath: destination.path))
  }

  @Test(
    "LUB-1002: Low level writer rejects invalid IDs",
    arguments: [0, 1, 2],
    [
      "00000000-0000-4000-8000-000000000001",
      "00000000-0000-7000-0000-000000000001",
      "00000000-0000-0000-0000-000000000000",
    ])
  func lowLevelWriterRejectsInvalidIDs(document: Int, identifier: String) throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let writer = try require(WorkspaceBundleWriterV4(at: root))
    let id = try require(UUID(uuidString: identifier))
    #expect(throws: CocoaError(.fileWriteInvalidFileName)) {
      switch document {
      case 0: _ = try writer.write(definition: .init(), externalID: id)
      case 1: _ = try writer.write(preferences: .init(), externalID: id)
      default: _ = try writer.write(outputSettings: .init(), externalID: id)
      }
    }
    for url in [try writer.definitionURL, try writer.preferencesURL, try writer.outputSettingsURL] {
      expectTrue(!FileManager.default.fileExists(atPath: url.path))
    }
  }

  @Test(
    "LUB-1002: Saving uses assigned model IDs and clearing retains model resources",
    arguments: ["Original.mlmodel", ".Original.mlmodel"])
  func savesExternalModelReference(name: String) throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent(name)
    let data = Data([0, 1, 255])
    try data.write(to: source)
    var workspace = makeWorkspace()
    for id: Int64 in [163843, 229379] {
      workspace.definition.visions.append(
        .with {
          $0.vision = .ldtxSceneDetectorVision(
            .with {
              $0.internalID = id
              $0.displayName = "Classifier \(id)"
              $0.videoComponentInternalID = 65539
              $0.modelInternalID = 294915
            })
        })
    }
    workspace.visionModels = [294915: source]
    let bundle = root.appendingPathComponent("Workspace.ldtxworkspace")
    try WorkspaceBundleWriterV4().write(workspace, to: bundle)
    expectEqual(workspace.visionModels[294915], source)
    let embedded = bundle.appendingPathComponent("VisionModels/294915/\(name)")
    try expectEqual(Data(contentsOf: embedded), data)
    let loaded = try WorkspaceBundleReaderV4(at: bundle).read()
    expectEqual(loaded.definition, workspace.definition)
    expectEqual(Set(loaded.visionModels.keys), [294915])
    expectEqual(
      loaded.visionModels[294915]?.resolvingSymlinksInPath(), embedded.resolvingSymlinksInPath())
    try FileManager.default.removeItem(at: source)
    var edited = loaded
    edited.definition.displayName = "Edited after removing the source"
    try WorkspaceBundleWriterV4().write(edited, to: bundle)
    try expectEqual(WorkspaceBundleReaderV4(at: bundle).read().definition, edited.definition)
    var cleared = loaded
    guard case .ldtxSceneDetectorVision(var detector) = cleared.definition.visions[1].vision else {
      Issue.record("Expected detector")
      return
    }
    detector.modelInternalID = nil
    cleared.definition.visions[1].vision = .ldtxSceneDetectorVision(detector)
    try WorkspaceBundleWriterV4().write(cleared, to: bundle)
    try expectEqual(Data(contentsOf: embedded), data)
    try expectEqual(WorkspaceBundleReaderV4(at: bundle).read().visionModels, loaded.visionModels)
  }

  @Test(
    "LUB-1002: Model packages copy their native directory tree through save and reload",
    arguments: ["Classifier.mlpackage", ".Classifier.mlpackage"])
  func nativeModelPackageRoundTrip(name: String) throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent(name)
    try FileManager.default.createDirectory(
      at: source.appendingPathComponent("Data"), withIntermediateDirectories: true)
    try Data("{}".utf8).write(to: source.appendingPathComponent("Manifest.json"))
    try Data([1, 2, 3]).write(to: source.appendingPathComponent("Data/model.bin"))
    var workspace = makeWorkspace(referencingModel: 294915)
    workspace.visionModels = [294915: source]
    let bundle = root.appendingPathComponent("Workspace.ldtxworkspace")
    try WorkspaceBundleWriterV4().write(workspace, to: bundle)
    let loaded = try WorkspaceBundleReaderV4(at: bundle).read()
    let embedded = try require(loaded.visionModels[294915])
    expectEqual(embedded.lastPathComponent, name)
    try FileManager.default.removeItem(at: source)
    try WorkspaceBundleWriterV4().write(loaded, to: bundle)
    try expectEqual(
      Data(contentsOf: embedded.appendingPathComponent("Data/model.bin")), Data([1, 2, 3]))
    let copied = root.appendingPathComponent("Copy.ldtxworkspace")
    try WorkspaceBundleWriterV4().write(loaded, to: copied)
    try expectEqual(
      Data(
        contentsOf: copied.appendingPathComponent(
          "VisionModels/294915/\(name)/Data/model.bin")), Data([1, 2, 3]))
  }

  @Test("LUB-1002: The first supported basename is selected and survives saving onto itself")
  func selectsFirstModelWithinID() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("Z.mlmodel")
    try Data([1]).write(to: source)
    var workspace = makeWorkspace()
    workspace.definition.visions.append(
      .with {
        $0.vision = .ldtxSceneDetectorVision(
          .with {
            $0.internalID = 163843
            $0.displayName = "Classifier"
            $0.videoComponentInternalID = 65539
            $0.modelInternalID = 294915
          })
      })
    workspace.visionModels = [294915: source]
    let bundle = root.appendingPathComponent("Workspace.ldtxworkspace")
    try WorkspaceBundleWriterV4().write(workspace, to: bundle)
    let first = bundle.appendingPathComponent("VisionModels/294915/A.mlmodel")
    try Data([2]).write(to: first)
    try Data([3]).write(to: bundle.appendingPathComponent("VisionModels/294915/000.txt"))
    let loaded = try WorkspaceBundleReaderV4(at: bundle).read()
    expectEqual(
      loaded.visionModels[294915]?.resolvingSymlinksInPath(), first.resolvingSymlinksInPath())
    guard case .ldtxSceneDetectorVision(let detector) = workspace.definition.visions.last?.vision
    else {
      Issue.record("Expected detector")
      return
    }
    expectEqual(
      WorkspaceModelFiles.modelURL(
        for: detector,
        in: loaded.visionModels)?.resolvingSymlinksInPath(), first.resolvingSymlinksInPath())
    try WorkspaceBundleWriterV4().write(loaded, to: bundle)
    try expectEqual(Data(contentsOf: first), Data([2]))
    try expectEqual(
      WorkspaceBundleReaderV4(at: bundle).read().visionModels[294915]?.resolvingSymlinksInPath(),
      first.resolvingSymlinksInPath())
  }

  @Test("LUB-1002: Writes a complete package that does not depend on its model sources")
  func writesSelfContainedPackage() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("Classifier.mlmodel")
    try Data([7]).write(to: source)
    var workspace = makeWorkspace(referencingModel: 294915)
    workspace.visionModels = [294915: source]
    let original = root.appendingPathComponent("Original.ldtxworkspace")
    try WorkspaceBundleWriterV4().write(workspace, to: original)
    let loaded = try WorkspaceBundleReaderV4(at: original).read()
    let destination = root.appendingPathComponent("Saved.ldtxworkspace")
    try WorkspaceBundleWriterV4().write(loaded, to: destination)
    try FileManager.default.removeItem(at: original)
    try FileManager.default.removeItem(at: source)
    try expectEqual(
      Set(FileManager.default.contentsOfDirectory(atPath: destination.path)),
      ["Info.plist", "VisionModels", "definition.pb", "output_settings.json", "preferences.pb"])
    let saved = try WorkspaceBundleReaderV4(at: destination).read()
    expectEqual(saved.definition, loaded.definition)
    expectEqual(saved.preferences, loaded.preferences)
    expectEqual(saved.outputSettings, loaded.outputSettings)
    try expectEqual(saved.visionModels[294915].map { try Data(contentsOf: $0) }, Data([7]))
  }

  @Test("LUB-1002: Staged models live outside the package and keep their first copy per ID")
  func stagesModelsOutsideThePackage() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("Classifier.mlmodel")
    try Data([1]).write(to: source)
    let cache = root.appendingPathComponent("Cache")
    let staged = try WorkspaceModelFiles.stage([294915: source], in: cache)
    let copy = try require(staged[294915])
    expectEqual(copy.lastPathComponent, "Classifier.mlmodel")
    expectTrue(copy.path.hasPrefix(cache.path))
    try expectEqual(Data(contentsOf: copy), Data([1]))
    try Data([99]).write(to: source)
    try expectEqual(WorkspaceModelFiles.stage([294915: source], in: cache), staged)
    try FileManager.default.removeItem(at: source)
    try expectEqual(WorkspaceModelFiles.stage([294915: source], in: cache), staged)
    try expectEqual(Data(contentsOf: copy), Data([1]))
  }

  @Test("LUB-1002: Invalid or missing model references fail before changing the destination")
  func invalidModelReferencesDoNotWrite() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    var workspace = makeWorkspace()
    workspace.definition.visions.append(
      .with {
        $0.vision = .ldtxSceneDetectorVision(
          .with {
            $0.internalID = 163843
            $0.displayName = "Classifier"
            $0.videoComponentInternalID = 65539
            $0.modelInternalID = 294915
          })
      })
    let bundle = root.appendingPathComponent("Invalid.ldtxworkspace")
    #expect(throws: (any Error).self) { try WorkspaceBundleWriterV4().write(workspace, to: bundle) }
    workspace.visionModels[294915] = root.appendingPathComponent("Missing.mlmodel")
    #expect(throws: (any Error).self) { try WorkspaceBundleWriterV4().write(workspace, to: bundle) }
    expectTrue(!FileManager.default.fileExists(atPath: bundle.path))
    let source = root.appendingPathComponent("Valid.mlmodel")
    try Data([1]).write(to: source)
    workspace.visionModels = [-1: source]
    #expect(throws: (any Error).self) { try WorkspaceBundleValidatorV4.validate(workspace) }
  }

  @Test("LUB-1002: Model resources reject unsupported types, incomplete packages and symlinks")
  func rejectsUnsafeModelSources() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    var workspace = makeWorkspace()
    let unsupported = root.appendingPathComponent("Classifier.txt")
    try Data([1]).write(to: unsupported)
    workspace.visionModels = [294915: unsupported]
    #expect(throws: (any Error).self) { try WorkspaceBundleValidatorV4.validate(workspace) }
    let directory = root.appendingPathComponent("Directory.mlmodel")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    workspace.visionModels = [294915: directory]
    #expect(throws: (any Error).self) { try WorkspaceBundleValidatorV4.validate(workspace) }
    let package = root.appendingPathComponent("Classifier.mlpackage")
    try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
    workspace.visionModels = [294915: package]
    #expect(throws: (any Error).self) { try WorkspaceBundleValidatorV4.validate(workspace) }
    try Data("{}".utf8).write(to: package.appendingPathComponent("Manifest.json"))
    try FileManager.default.createSymbolicLink(
      at: package.appendingPathComponent("outside"), withDestinationURL: unsupported)
    #expect(throws: (any Error).self) { try WorkspaceBundleValidatorV4.validate(workspace) }
  }

  @Test("LUB-1002: Model resources reject symlink destination directories")
  func rejectsUnsafeModelDestinations() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("Classifier.mlmodel")
    try Data([1]).write(to: source)
    var workspace = makeWorkspace(referencingModel: 294915)
    workspace.visionModels = [294915: source]
    let outside = root.appendingPathComponent("Outside")
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    let bundle = root.appendingPathComponent("Workspace.ldtxworkspace")
    try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
    let models = bundle.appendingPathComponent("VisionModels")
    try FileManager.default.createSymbolicLink(at: models, withDestinationURL: outside)
    #expect(throws: (any Error).self) { try WorkspaceBundleWriterV4().write(workspace, to: bundle) }
    try expectTrue(FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
    try FileManager.default.removeItem(at: models)
    try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
      at: models.appendingPathComponent("294915"), withDestinationURL: outside)
    #expect(throws: (any Error).self) { try WorkspaceBundleWriterV4().write(workspace, to: bundle) }
    try expectTrue(FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
  }

  @Test("LUB-1002: Saving keeps assigned images by ID and removes cleared ones")
  func savesImagesByID() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("Background.png")
    let data = Data([137, 80, 78, 71])
    try data.write(to: source)
    var workspace = makeWorkspace()
    workspace.definition.videoComponents.append(makeImage(id: 163843, imageID: 294915))
    workspace.images = [294915: source]
    let bundle = root.appendingPathComponent("Workspace.ldtxworkspace")
    try WorkspaceBundleWriterV4().write(workspace, to: bundle)
    let embedded = bundle.appendingPathComponent("Images/294915/Background.png")
    try expectEqual(Data(contentsOf: embedded), data)
    let loaded = try WorkspaceBundleReaderV4(at: bundle).read()
    expectEqual(loaded.definition, workspace.definition)
    expectEqual(
      loaded.images[294915]?.resolvingSymlinksInPath(), embedded.resolvingSymlinksInPath())
    guard case .image(let image) = loaded.definition.videoComponents.last?.videoComponent else {
      Issue.record("Expected an Image")
      return
    }
    expectEqual(
      WorkspaceImageFiles.imageURL(for: image, in: loaded.images)?.resolvingSymlinksInPath(),
      embedded.resolvingSymlinksInPath())
    try FileManager.default.removeItem(at: source)
    var cleared = loaded
    cleared.definition.videoComponents[cleared.definition.videoComponents.count - 1] = makeImage(
      id: 163843, imageID: nil)
    try WorkspaceBundleWriterV4().write(cleared, to: bundle)
    // Nothing refers to the image any more, so the package no longer carries it.
    expectTrue(!FileManager.default.fileExists(atPath: embedded.path))
    try expectEqual(Set(WorkspaceBundleReaderV4(at: bundle).read().images.keys), [])
  }

  @Test(
    "LUB-1002: Image references and resources are validated",
    arguments: [
      ImageValidationCase(imageID: 294915, resource: .file("Background.jpeg"), issue: nil),
      ImageValidationCase(imageID: nil, resource: nil, issue: nil),
      ImageValidationCase(imageID: 294915, resource: nil, issue: "missingImage"),
      ImageValidationCase(imageID: -1, resource: nil, issue: "invalidImageID"),
      ImageValidationCase(
        imageID: 294915, resource: .file("Background.gif"), issue: "invalidImageResource"),
      ImageValidationCase(
        imageID: 294915, resource: .directory("Folder.png"), issue: "invalidImageResource"),
      ImageValidationCase(
        imageID: 294915, resource: .symlink("Link.png"), issue: "invalidImageResource"),
    ])
  func validatesImages(_ testCase: ImageValidationCase) throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    var workspace = makeWorkspace()
    workspace.definition.videoComponents.append(makeImage(id: 163843, imageID: testCase.imageID))
    switch testCase.resource {
    case .file(let name):
      let url = root.appendingPathComponent(name)
      try Data([1]).write(to: url)
      workspace.images = [294915: url]
    case .directory(let name):
      let url = root.appendingPathComponent(name)
      try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
      workspace.images = [294915: url]
    case .symlink(let name):
      let target = root.appendingPathComponent("Target.png")
      try Data([1]).write(to: target)
      let url = root.appendingPathComponent(name)
      try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
      workspace.images = [294915: url]
    case nil:
      break
    }
    let issues = WorkspaceBundleValidatorV4.validationIssues(in: workspace)
    if let issue = testCase.issue {
      expectTrue(issues.contains { "\($0.error)".hasPrefix(issue) })
      #expect(throws: (any Error).self) {
        try WorkspaceBundleWriterV4().write(
          workspace, to: root.appendingPathComponent("Invalid.ldtxworkspace"))
      }
      expectTrue(
        !FileManager.default.fileExists(
          atPath: root.appendingPathComponent("Invalid.ldtxworkspace").path))
    } else {
      expectTrue(issues.isEmpty)
    }
  }

  struct ImageValidationCase: Sendable, CustomTestStringConvertible {
    enum Resource: Sendable {
      case file(String)
      case directory(String)
      case symlink(String)
    }
    var imageID: Int64?
    var resource: Resource?
    var issue: String?
    var testDescription: String {
      "image \(imageID.map(String.init) ?? "absent"), \(resource.map { "\($0)" } ?? "no resource") -> \(issue ?? "no issue")"
    }
  }

  private func makeImage(id: Int64, imageID: Int64?) -> Ldtx_Workspace_V4_VideoComponentWrapper {
    .with {
      $0.videoComponent = .image(
        .with {
          $0.internalID = id
          $0.displayName = "Image \(id)"
          if let imageID { $0.imageInternalID = imageID }
        })
    }
  }

  /// A workspace whose Scene Detector refers to `modelID`, so that saving keeps that model.
  private func makeWorkspace(referencingModel modelID: Int64) -> WorkspaceV4Bundle {
    var workspace = makeWorkspace()
    workspace.definition.visions.append(
      .with {
        $0.vision = .ldtxSceneDetectorVision(
          .with {
            $0.internalID = 163843
            $0.displayName = "Classifier"
            $0.videoComponentInternalID = 65539
            $0.modelInternalID = modelID
          })
      })
    return workspace
  }

  private func makeWorkspace() -> WorkspaceV4Bundle {
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.displayName = "Unite"
    definition.audioDevices = [
      .with {
        $0.internalID = 32771
        $0.displayName = "Microphone"
      }
    ]
    definition.videoComponents = [
      .with {
        $0.videoComponent = .vfxSource(
          .with {
            $0.internalID = 65539
            $0.displayName = "Camera"
            $0.deviceWidth = 1920
            $0.deviceHeight = 1080
          })
      }
    ]
    definition.visions = [
      .with {
        $0.vision = .ocrVision(
          .with {
            $0.internalID = 98307
            $0.displayName = "OCR"
            $0.videoComponentInternalID = 65539
          })
      }
    ]
    definition.canvasConfiguration = .with { $0.ptsMasterVfxSourceInternalID = 65539 }
    return WorkspaceV4Bundle(
      definitionExternalID: "0198f4b4-1fa3-7000-8000-000000000001",
      preferencesExternalID: "0198f4b4-1fa3-7000-8000-000000000002",
      definition: definition,
      preferences: Ldtx_Workspace_V4_WorkspacePreferencesV4(),
      outputSettingsExternalID: "0198f4b4-1fa3-7000-8000-000000000003",
      outputSettings: .with {
        $0.recordingEnabled = true
        $0.recordingSettings = .with {
          $0.recordsLandscape = true
          $0.customFields["game"] = "Unite"
        }
      }
    )
  }

  private func writeWorkspace(
    _ workspace: WorkspaceV4Bundle, using writer: inout WorkspaceBundleWriterV4
  )
    throws
  {
    let definitionExternalID =
      try workspace.definitionExternalID.map {
        try require(UUID(uuidString: $0))
      } ?? writer.makeExternalID()
    let preferencesExternalID =
      try workspace.preferencesExternalID.map {
        try require(UUID(uuidString: $0))
      } ?? writer.makeExternalID()
    try expectEqual(
      writer.write(definition: workspace.definition, externalID: definitionExternalID),
      definitionExternalID)
    try expectEqual(
      writer.write(preferences: workspace.preferences, externalID: preferencesExternalID),
      preferencesExternalID)
    let outputIDString = try require(workspace.outputSettingsExternalID)
    let outputID = try require(UUID(uuidString: outputIDString))
    try expectEqual(
      writer.write(outputSettings: workspace.outputSettings, externalID: outputID), outputID)
    expectEqual(definitionExternalID.uuidString.lowercased(), workspace.definitionExternalID)
    expectEqual(preferencesExternalID.uuidString.lowercased(), workspace.preferencesExternalID)
  }

  private func readerFactoryFailed(at bundleURL: URL) -> Bool {
    if case .failure = makeWorkspaceBundleReader(at: bundleURL) { return true }
    return false
  }

  private func writeFormatInfo(
    to bundleURL: URL,
    version: Int = 4,
    bundleVersion: String = "4.2"
  ) throws {
    let data = try encodeMetadata(
      Metadata(workspaceVersion: version, workspaceBundleVersion: bundleVersion))
    try data.write(to: bundleURL.appendingPathComponent("Info.plist"))
  }

  private func makeTemporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString, isDirectory: true
    )
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }
}

extension WorkspaceBundleFormatIntegrationTestSuite {
  @Test("A legacy launcher.json can be read, edited and saved")
  func launcherRoundTrip() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let destination = root.appendingPathComponent("Workspace.ldtxworkspace")
    let workspace = makeWorkspace()
    try WorkspaceBundleWriterV4().write(workspace, to: destination)
    let launcherURL = destination.appendingPathComponent(WorkspaceLauncher.fileName)
    try Data(
      """
      {"entries":[
        {"name":"YouTube Studio","url":"https://studio.youtube.com/","applicationBundleIdentifier":"com.apple.Safari"},
        {"name":"Chat","url":"https://example.com/chat","color":"purple"},
        {"name":"Calc","url":"","applicationBundleIdentifier":"com.apple.calculator"}
      ]}
      """.utf8
    ).write(to: launcherURL)

    var loaded = try WorkspaceBundleReaderV4(at: destination).read()
    expectEqual(
      loaded.launcher.entries,
      [
        WorkspaceLauncherEntry(
          name: "YouTube Studio", url: "https://studio.youtube.com/",
          applicationBundleIdentifier: "com.apple.Safari"),
        WorkspaceLauncherEntry(name: "Chat", url: "https://example.com/chat", color: .purple),
        WorkspaceLauncherEntry(name: "Calc", applicationBundleIdentifier: "com.apple.calculator"),
      ])
    try #require(loaded.launcher.entries.count == 3)
    loaded.launcher.entries[1].name = "Live Chat"
    try WorkspaceBundleWriterV4().write(loaded, to: destination)
    try expectEqual(WorkspaceBundleReaderV4(at: destination).read(), loaded)
  }

  @Test("Launcher entries have distinct in-memory identities that are neither saved nor compared")
  func launcherEntryIdentityIsTransient() throws {
    let entries = [WorkspaceLauncherEntry(name: "Chat"), WorkspaceLauncherEntry(name: "Chat")]
    expectTrue(entries[0].id != entries[1].id)
    expectEqual(entries[0], entries[1])
    let data = try JSONEncoder().encode(entries[0])
    let keys = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any]).keys
    expectEqual(Set(keys), ["name", "url"])
    let decoded = try JSONDecoder().decode(WorkspaceLauncherEntry.self, from: data)
    expectEqual(decoded, entries[0])
    expectTrue(decoded.id != entries[0].id)
  }

  @Test("Workspace launcher is not written when empty and reads as empty when missing")
  func emptyLauncherIsOmitted() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let destination = root.appendingPathComponent("Workspace.ldtxworkspace")
    try WorkspaceBundleWriterV4().write(makeWorkspace(), to: destination)
    expectTrue(
      !FileManager.default.fileExists(
        atPath: destination.appendingPathComponent(WorkspaceLauncher.fileName).path))
    try expectEqual(WorkspaceBundleReaderV4(at: destination).read().launcher, WorkspaceLauncher())
  }

  @Test("Writing an empty launcher over a package removes its old launcher.json")
  func emptyLauncherReplacesOldLinks() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let destination = root.appendingPathComponent("Workspace.ldtxworkspace")
    var workspace = makeWorkspace()
    workspace.launcher.entries = [WorkspaceLauncherEntry(name: "Chat", url: "https://example.com/")]
    try WorkspaceBundleWriterV4().write(workspace, to: destination)
    workspace.launcher = WorkspaceLauncher()
    try WorkspaceBundleWriterV4().write(workspace, to: destination)
    expectTrue(
      !FileManager.default.fileExists(
        atPath: destination.appendingPathComponent(WorkspaceLauncher.fileName).path))
    try expectEqual(WorkspaceBundleReaderV4(at: destination).read().launcher, WorkspaceLauncher())
  }

  @Test("Workspace launcher never prevents a Workspace from opening")
  func unreadableLauncherIsEmpty() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let destination = root.appendingPathComponent("Workspace.ldtxworkspace")
    let workspace = makeWorkspace()
    try WorkspaceBundleWriterV4().write(workspace, to: destination)
    try Data("not json".utf8).write(
      to: destination.appendingPathComponent(WorkspaceLauncher.fileName))
    try expectEqual(WorkspaceBundleReaderV4(at: destination).read(), workspace)
  }

  @Test("Workspace launcher decodes permissively")
  func launcherDecodesPermissively() {
    let launcher = WorkspaceLauncher.decode(
      Data(
        """
        {
          "version": 99,
          "entries": [
            {"name": "Studio", "url": "https://studio.youtube.com/", "color": "red", "icon": 1},
            42,
            {"url": "https://example.com/", "applicationBundleIdentifier": "", "color": "teal"},
            {"name": 7, "url": "https://example.com/name"},
            "text"
          ]
        }
        """.utf8))
    expectEqual(
      launcher.entries,
      [
        WorkspaceLauncherEntry(name: "Studio", url: "https://studio.youtube.com/", color: .red),
        WorkspaceLauncherEntry(url: "https://example.com/"),
        WorkspaceLauncherEntry(url: "https://example.com/name"),
      ])
    expectEqual(WorkspaceLauncher.decode(Data("{}".utf8)), WorkspaceLauncher())
    expectEqual(WorkspaceLauncher.decode(Data("[]".utf8)), WorkspaceLauncher())
  }

  @Test(
    "Workspace launcher opens only http and https URLs with a host",
    arguments: [
      ("https://studio.youtube.com/", true),
      ("  HTTP://example.com/path  ", true),
      ("", false),
      ("studio.youtube.com", false),
      ("file:///etc/hosts", false),
      ("javascript:alert(1)", false),
      ("https://", false),
    ])
  func launcherOpenableURL(url: String, isOpenable: Bool) {
    expectEqual(WorkspaceLauncherEntry(url: url).openableURL != nil, isOpenable)
  }

  @Test("Workspace launcher entry with an application and no URL opens only the application")
  func launcherApplicationOnly() {
    let application = WorkspaceLauncherEntry(url: "  ", applicationBundleIdentifier: "com.example")
    expectTrue(application.opensApplicationOnly)
    expectTrue(application.isOpenable)
    expectEqual(application.openableURL, nil)

    let empty = WorkspaceLauncherEntry()
    expectTrue(!empty.opensApplicationOnly)
    expectTrue(!empty.isOpenable)

    let link = WorkspaceLauncherEntry(
      url: "https://example.com/", applicationBundleIdentifier: "com.example")
    expectTrue(!link.opensApplicationOnly)
    expectTrue(link.isOpenable)

    let invalid = WorkspaceLauncherEntry(
      url: "not a url", applicationBundleIdentifier: "com.example")
    expectTrue(!invalid.opensApplicationOnly)
    expectTrue(!invalid.isOpenable)
  }
}
