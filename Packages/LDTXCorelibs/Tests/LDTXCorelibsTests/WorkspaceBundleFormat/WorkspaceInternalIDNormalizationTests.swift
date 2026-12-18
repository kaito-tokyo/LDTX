// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import Testing

@Suite("Workspace internal ID normalization")
struct WorkspaceInternalIDNormalizationIntegrationTestSuite {
  private let milliseconds: Int64 = 1_800_000_000_000

  private func legacy(_ offset: Int64, sub: Int64) -> Int64 {
    LdtxInternalID.make(milliseconds: milliseconds + offset, sub: sub)
  }

  private func entity(_ offset: Int64) -> Int64 {
    LdtxInternalID.make(milliseconds: milliseconds + offset)
  }

  @Test("LdtxInternalID packs milliseconds and sub number around the low bit")
  func layout() {
    let id = LdtxInternalID.make(milliseconds: milliseconds, sub: 0x2a)
    expectEqual(id, (milliseconds << 15) | (0x2a << 1) | 1)
    expectEqual(LdtxInternalID.milliseconds(of: id), milliseconds)
    expectEqual(LdtxInternalID.sub(of: id), 0x2a)
    expectEqual(LdtxInternalID.entityID(of: id), (milliseconds << 15) | 3)
    expectTrue(!LdtxInternalID.isEntityID(id))
    expectTrue(LdtxInternalID.isEntityID(LdtxInternalID.entityID(of: id)))
    expectTrue(!LdtxInternalID.isEntityID(0))
  }

  @Test("Reading rewrites legacy IDs and every reference to them to sub number 1")
  func rewritesLegacyIDs() throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let image = root.appendingPathComponent("Background.png")
    try Data([137, 80, 78, 71]).write(to: image)
    let audio = legacy(1, sub: 0x1234)
    let camera = legacy(2, sub: 7)
    let picture = legacy(3, sub: 9)
    let imageID = legacy(4, sub: 0x3fff)
    let program = legacy(5, sub: 2)
    let ocr = legacy(6, sub: 5)
    let transcription = legacy(7, sub: 0)
    let workspace = WorkspaceV4Bundle(
      definitionExternalID: WorkspaceBundleWriterV4.makeExternalID().uuidString.lowercased(),
      preferencesExternalID: WorkspaceBundleWriterV4.makeExternalID().uuidString.lowercased(),
      definition: .with {
        $0.audioDevices = [
          .with {
            $0.internalID = audio
            $0.displayName = "Microphone"
          }
        ]
        $0.videoComponents = [
          .with {
            $0.videoComponent = .vfxSource(
              .with {
                $0.internalID = camera
                $0.displayName = "Camera"
                $0.deviceWidth = 1920
                $0.deviceHeight = 1080
              })
          },
          .with {
            $0.videoComponent = .image(
              .with {
                $0.internalID = picture
                $0.displayName = "Picture"
                $0.imageInternalID = imageID
              })
          },
        ]
        $0.programs = [
          .with {
            $0.internalID = program
            $0.displayName = "Main"
          }
        ]
        $0.visions = [
          .with {
            $0.vision = .ocrVision(
              .with {
                $0.internalID = ocr
                $0.displayName = "OCR"
                $0.videoComponentInternalID = camera
              })
          },
          .with {
            $0.vision = .liveTranscriptionVision(
              .with {
                $0.internalID = transcription
                $0.displayName = "Captions"
                $0.audioInputDeviceInternalID = audio
                $0.locale = "ja-JP"
              })
          },
        ]
        $0.canvasConfiguration = .with { $0.ptsMasterVfxSourceInternalID = camera }
      },
      preferences: .with {
        $0.audioChannelGainsDecibels[audio] = .with { $0.set(num: -10, den: 10) }
        $0.audioChannelMuted[audio] = true
        $0.landscapeProgramPreferences[program] = .with {
          $0.videoLayerInternalIds = [camera, picture]
          $0.videoLayerHidden[picture] = true
          $0.videoLayerTransforms[camera] = .init()
        }
      },
      outputSettingsExternalID: WorkspaceBundleWriterV4.makeExternalID().uuidString.lowercased(),
      images: [imageID: image])
    let bundle = root.appendingPathComponent("Workspace.ldtxworkspace")
    try WorkspaceBundleWriterV4().write(workspace, to: bundle)

    let loaded = try WorkspaceBundleReaderV4(at: bundle).read()

    let definition = loaded.definition
    expectEqual(definition.audioDevices.map(\.internalID), [entity(1)])
    expectEqual(definition.videoComponents.map(\.internalID), [entity(2), entity(3)])
    guard case .image(let picture) = definition.videoComponents[1].videoComponent else {
      Issue.record("Expected an Image")
      return
    }
    expectEqual(picture.imageInternalID, entity(4))
    expectEqual(definition.programs.map(\.internalID), [entity(5)])
    expectEqual(definition.visions.map(\.internalID), [entity(6), entity(7)])
    guard case .ocrVision(let ocrVision) = definition.visions[0].vision,
      case .liveTranscriptionVision(let captions) = definition.visions[1].vision
    else {
      Issue.record("Expected OCR and Live Transcription")
      return
    }
    expectEqual(ocrVision.videoComponentInternalID, entity(2))
    expectEqual(captions.audioInputDeviceInternalID, entity(1))
    expectEqual(definition.canvasConfiguration?.ptsMasterVfxSourceInternalID, entity(2))
    expectEqual(Set(loaded.images.keys), [entity(4)])
    expectEqual(Set(loaded.preferences.audioChannelGainsDecibels.keys), [entity(1)])
    expectEqual(Set(loaded.preferences.audioChannelMuted.keys), [entity(1)])
    let preference = try require(loaded.preferences.landscapeProgramPreferences[entity(5)])
    expectEqual(preference.videoLayerInternalIds, [entity(2), entity(3)])
    expectEqual(Set(preference.videoLayerHidden.keys), [entity(3)])
    expectEqual(Set(preference.videoLayerTransforms.keys), [entity(2)])

    // Saving writes the rewritten IDs, and reading them again changes nothing.
    let saved = root.appendingPathComponent("Saved.ldtxworkspace")
    try WorkspaceBundleWriterV4().write(loaded, to: saved)
    try expectTrue(
      FileManager.default.fileExists(
        atPath: saved.appendingPathComponent("Images/\(entity(4))/Background.png").path))
    let reloaded = try WorkspaceBundleReaderV4(at: saved).read()
    expectEqual(reloaded.definition, loaded.definition)
    expectEqual(reloaded.preferences, loaded.preferences)
    expectEqual(Set(reloaded.images.keys), [entity(4)])
  }

  @Test("Reading rejects two IDs that share a millisecond part")
  func rejectsSharedMilliseconds() throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let first = legacy(1, sub: 2)
    let second = legacy(1, sub: 3)
    let workspace = WorkspaceV4Bundle(
      definitionExternalID: WorkspaceBundleWriterV4.makeExternalID().uuidString.lowercased(),
      preferencesExternalID: WorkspaceBundleWriterV4.makeExternalID().uuidString.lowercased(),
      definition: .with {
        $0.audioDevices = [
          .with {
            $0.internalID = first
            $0.displayName = "First"
          },
          .with {
            $0.internalID = second
            $0.displayName = "Second"
          },
        ]
      },
      preferences: .init(),
      outputSettingsExternalID: WorkspaceBundleWriterV4.makeExternalID().uuidString.lowercased())
    let bundle = root.appendingPathComponent("Workspace.ldtxworkspace")
    try WorkspaceBundleWriterV4().write(workspace, to: bundle)

    let error = try #require(throws: WorkspaceV4ValidationError.self) {
      try WorkspaceBundleReaderV4(at: bundle).read()
    }
    expectEqual(
      error.diagnostics,
      [
        .init(
          path: "definition.audio_devices[0].internal_id", entityID: first,
          error: .conflictingInternalID(first)),
        .init(
          path: "definition.audio_devices[1].internal_id", entityID: second,
          error: .conflictingInternalID(second)),
      ])
  }

  @Test("Reading rejects a reference that would come to name a rewritten entity")
  func rejectsReferenceAliasingRewrittenEntity() throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let audio = legacy(1, sub: 2)
    let workspace = WorkspaceV4Bundle(
      definitionExternalID: WorkspaceBundleWriterV4.makeExternalID().uuidString.lowercased(),
      preferencesExternalID: WorkspaceBundleWriterV4.makeExternalID().uuidString.lowercased(),
      definition: .with {
        $0.audioDevices = [
          .with {
            $0.internalID = audio
            $0.displayName = "Microphone"
          }
        ]
      },
      preferences: .with { $0.audioMixMembership[audio] = .init() },
      outputSettingsExternalID: WorkspaceBundleWriterV4.makeExternalID().uuidString.lowercased())
    let bundle = root.appendingPathComponent("Workspace.ldtxworkspace")
    try WorkspaceBundleWriterV4().write(workspace, to: bundle)
    var envelope = try Ldtx_Envelope_WorkspacePreferencesEnvelope(
      serializedBytes: Data(contentsOf: bundle.appendingPathComponent("preferences.pb")))
    envelope.workspacePreferences = .workspacePreferencesV4(
      .with { $0.audioChannelMuted[entity(1)] = true })
    try envelope.serializedData().write(to: bundle.appendingPathComponent("preferences.pb"))

    let error = try #require(throws: WorkspaceV4ValidationError.self) {
      try WorkspaceBundleReaderV4(at: bundle).read()
    }
    expectEqual(
      error.diagnostics.map(\.error), [.conflictingInternalID(entity(1))])
  }

  private func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }
}
