// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import Testing

@Suite
struct WorkspaceBundleWriterIntegrationTestSuite {
  @Test("LUB-1002: Custom persists and legacy Direct reopens as Auto")
  func screenCaptureRoundTrip() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let program = LdtxInternalID.make(milliseconds: 3, sub: 1)
    let legacy = LdtxInternalID.make(milliseconds: 2, sub: 5)
    let definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4.with {
      $0.programs = [
        .with {
          $0.internalID = program
          $0.displayName = "Program"
        }
      ]
      $0.videoComponents = [
        .with {
          $0.videoComponent = .screenCaptureVideo(
            .with {
              $0.internalID = LdtxInternalID.make(milliseconds: 1, sub: 4)
              $0.displayName = "画面"
              $0.width = 1920
              $0.height = 1080
            })
        },
        .with {
          $0.videoComponent = .directScreenCaptureVideo(
            .with {
              $0.internalID = legacy
              $0.displayName = "等倍"
              $0.hidesCursor = true
            })
        },
      ]
    }
    let workspace = WorkspaceV4Bundle(
      definitionExternalID: WorkspaceBundleWriterV4.makeExternalID().uuidString.lowercased(),
      preferencesExternalID: WorkspaceBundleWriterV4.makeExternalID().uuidString.lowercased(),
      definition: definition,
      preferences: .with {
        $0.landscapeProgramPreferences[program] = .with {
          $0.videoLayerInternalIds = [legacy]
          $0.videoLayerTransforms[legacy] = .with {
            $0.translationX = .with { $0.set(num: -12, den: 1920) }
            $0.scaleX = .with { $0.set(num: 3, den: 1) }
          }
        }
        $0.portraitProgramPreferences = $0.landscapeProgramPreferences
      })
    try WorkspaceBundleWriterV4().write(workspace, to: url)
    let migratedBundle = try WorkspaceBundleReaderV4(at: url).read()
    let loaded = migratedBundle.definition
    for canvas in [
      migratedBundle.preferences.landscapeProgramPreferences,
      migratedBundle.preferences.portraitProgramPreferences,
    ] {
      let transform = canvas[program]?.videoLayerTransforms[65539]
      expectEqual(transform?.translationX?.num, -12)
      expectTrue(transform?.scaleX == nil)
    }
    let normalized = try WorkspaceInternalIDNormalizerV4.normalize(workspace)
    expectEqual(loaded.videoComponents.first, normalized.definition.videoComponents.first)
    expectEqual(loaded.videoComponents.compactMap(\.displayName), ["画面", "等倍"])
    expectEqual(loaded.videoComponents.compactMap(\.internalID), [32771, 65539])
    expectEqual(loaded.videoComponents[0].renderingSize?.width, 1920)
    guard case .screenCaptureVideo(let migrated) = loaded.videoComponents[1].videoComponent else {
      Issue.record("Expected legacy Direct to load as Screen Capture Video")
      return
    }
    expectTrue(migrated.usesAutomaticSize && migrated.hidesCursor == true)
    try WorkspaceBundleWriterV4().write(migratedBundle, to: url)
    let reopened = try WorkspaceBundleReaderV4(at: url).read()
    expectEqual(reopened.definition, loaded)
    expectTrue(loaded.videoComponents.allSatisfy { !$0.canBeVisionInput })
  }

  @Test("LUB-1002: Direct ignores old dimensions and omits them on the next save")
  func directDiscardsLegacyDimensions() throws {
    let direct = Ldtx_Workspace_V4_DirectScreenCaptureVideoComponent.with {
      $0.internalID = 32771
      $0.displayName = "Native"
      $0.hidesCursor = true
    }
    let current = try direct.serializedData()
    // Former fields 3 and 4 encoded a fixed 640 × 360 capture.
    let legacy = current + Data([0x18, 0x80, 0x05, 0x20, 0xe8, 0x02])
    let decoded = try Ldtx_Workspace_V4_DirectScreenCaptureVideoComponent(serializedBytes: legacy)
    expectEqual(decoded, direct)
    let saved = try decoded.serializedData()
    expectEqual(saved, current)
  }

  @Test("LUB-1002: Imports clock without font size and discards reserved geometry")
  func importsClockWithoutFontSizeAndDiscardsReservedGeometry() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let workspace = WorkspaceV4Bundle(
      definitionExternalID: WorkspaceBundleWriterV4.makeExternalID().uuidString.lowercased(),
      preferencesExternalID: WorkspaceBundleWriterV4.makeExternalID().uuidString.lowercased(),
      definition: .init(), preferences: .init())
    try WorkspaceBundleWriterV4().write(workspace, to: url)
    let definitionURL = url.appendingPathComponent("definition.pb")
    var envelope = try Ldtx_Envelope_WorkspaceDefinitionEnvelope(
      serializedBytes: Data(contentsOf: definitionURL))
    let legacy = Data([0x1a, 0x04, 0x08, 0x02, 0x10, 0x0c, 0x22, 0x04, 0x08, 0x04, 0x10, 0x36])
    var clock = try Ldtx_Workspace_V4_ClockComponent(serializedBytes: legacy)
    clock.internalID = 32771
    clock.displayName = "Legacy Clock"
    envelope.workspaceDefinition = .workspaceDefinitionV4(
      .with { $0.videoComponents = [.with { $0.videoComponent = .clock(clock) }] })
    let bytes = try envelope.serializedData()
    try bytes.write(to: definitionURL)
    let imported = try WorkspaceBundleReaderV4(at: url).read()
    guard case .clock(let result) = imported.definition.videoComponents[0].videoComponent else {
      Issue.record("Expected clock")
      return
    }
    expectTrue(result.fontSize == nil)
    expectEqual(result, clock)
    try expectEqual(Data(contentsOf: definitionURL), bytes)
    try WorkspaceBundleWriterV4().write(imported, to: url)
    try expectEqual(WorkspaceBundleReaderV4(at: url).read().definition, imported.definition)
  }

  private struct Metadata: Codable {
    var packageType: String
    var workspaceVersion: Int
    var workspaceBundleVersion: String
    var customMetadata: String?

    enum CodingKeys: String, CodingKey {
      case packageType = "CFBundlePackageType"
      case workspaceVersion = "LDTXWorkspaceVersion"
      case workspaceBundleVersion = "LDTXWorkspaceBundleVersion"
      case customMetadata = "CustomMetadata"
    }
  }

  @Test("LUB-1002: Rewrites package metadata and keeps envelope identifiers")
  func rewritesMetadataAndKeepsEnvelopeIdentifiers() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let original = root.appendingPathComponent("Original.ldtxworkspace")
    let snapshot = WorkspaceV4Bundle(
      definitionExternalID: WorkspaceBundleWriterV4.makeExternalID().uuidString.lowercased(),
      preferencesExternalID: WorkspaceBundleWriterV4.makeExternalID().uuidString.lowercased(),
      definition: .init(), preferences: .init())
    try WorkspaceBundleWriterV4().write(snapshot, to: original)
    let infoURL = original.appendingPathComponent("Info.plist")
    let decoder = PropertyListDecoder()
    var info = try decoder.decode(Metadata.self, from: Data(contentsOf: infoURL))
    info.customMetadata = "Preserved"
    let encoder = PropertyListEncoder()
    encoder.outputFormat = .xml
    try encoder.encode(info).write(to: infoURL)
    let resourceURL = original.appendingPathComponent("Resources/image.bin")
    try FileManager.default.createDirectory(
      at: resourceURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let resource = Data([0, 1, 2, 255])
    try resource.write(to: resourceURL)
    var changed = snapshot
    changed.definition.displayName = "Edited"
    try WorkspaceBundleWriterV4().write(changed, to: original)
    let reloaded = try WorkspaceBundleReaderV4(at: original).read()
    let copiedInfo = try decoder.decode(Metadata.self, from: Data(contentsOf: infoURL))
    expectTrue(copiedInfo.customMetadata == nil)
    expectEqual(copiedInfo.packageType, "BNDL")
    expectEqual(copiedInfo.workspaceVersion, 4)
    expectEqual(copiedInfo.workspaceBundleVersion, "4.2")
    expectEqual(reloaded.definition.displayName, "Edited")
    expectEqual(reloaded.definitionExternalID, snapshot.definitionExternalID)
    expectEqual(reloaded.preferencesExternalID, snapshot.preferencesExternalID)
    try expectEqual(
      Data(contentsOf: original.appendingPathComponent("Resources/image.bin")), resource)
  }

  @Test("LUB-1002: Partial save leaves other files untouched and retries after failure")
  func partialSaveLeavesOtherFilesUntouchedAndRetriesAfterFailure() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    var workspace = WorkspaceV4Bundle(
      definitionExternalID: WorkspaceBundleWriterV4.makeExternalID().uuidString.lowercased(),
      preferencesExternalID: WorkspaceBundleWriterV4.makeExternalID().uuidString.lowercased(),
      definition: .init(), preferences: .init())
    try WorkspaceBundleWriterV4().write(workspace, to: url)
    let info = url.appendingPathComponent("Info.plist")
    let resource = url.appendingPathComponent("unknown.bin")
    try Data("Resource".utf8).write(to: resource)
    let oldInfo = try Data(contentsOf: info)
    let oldResourceAttributes = try FileManager.default.attributesOfItem(atPath: resource.path)
    let preferences = url.appendingPathComponent("preferences.pb")
    let oldPreferences = try Data(contentsOf: preferences)
    try FileManager.default.removeItem(at: preferences)
    try FileManager.default.createDirectory(at: preferences, withIntermediateDirectories: false)
    workspace.definition.displayName = "Updated"
    #expect(throws: (any Error).self) { try WorkspaceBundleWriterV4().write(workspace, to: url) }
    try expectEqual(Data(contentsOf: info), oldInfo)
    try expectEqual(Data(contentsOf: resource), Data("Resource".utf8))
    try expectEqual(
      FileManager.default.attributesOfItem(atPath: resource.path)[.systemFileNumber]
        as? NSNumber, oldResourceAttributes[.systemFileNumber] as? NSNumber)
    try FileManager.default.removeItem(at: preferences)
    try oldPreferences.write(to: preferences)
    try WorkspaceBundleWriterV4().write(workspace, to: url)
    let saved = try WorkspaceBundleReaderV4(at: url).read()
    expectEqual(saved.definition, workspace.definition)
    expectEqual(saved.preferences, workspace.preferences)
    expectEqual(saved.definitionExternalID, workspace.definitionExternalID)
    expectEqual(saved.preferencesExternalID, workspace.preferencesExternalID)
    try expectEqual(Data(contentsOf: info), oldInfo)
    try expectEqual(
      FileManager.default.attributesOfItem(atPath: resource.path)[.systemFileNumber]
        as? NSNumber, oldResourceAttributes[.systemFileNumber] as? NSNumber)
  }
}
