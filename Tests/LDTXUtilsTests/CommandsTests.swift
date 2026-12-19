// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import LDTXCorelibs
@testable import LDTXUtils
import LDTXWorkspaceAppletModel
import LDTXWorkspaceAppletService
import LDTXWorkspaceAppletStore
import Testing

@Suite("LDTX Workspace CLI commands", .serialized)
struct CommandsSystemTestSuite {
  private struct Metadata: Encodable {
    let packageType = "BNDL"
    let workspaceVersion = 4
    let workspaceBundleVersion = "4.1"

    enum CodingKeys: String, CodingKey {
      case packageType = "CFBundlePackageType"
      case workspaceVersion = "LDTXWorkspaceVersion"
      case workspaceBundleVersion = "LDTXWorkspaceBundleVersion"
    }
  }

  @Test("LUB-1039: tokenizes options, combined values, and positional arguments")
  func tokenizesCommandLineArguments() {
    expectEqual(
      parseArgs(["--name=Studio", "--strict", "workspace.ldtxworkspace", "--", "--literal"][...]),
      [
        .opt(key: "--name", value: "Studio", combined: true),
        .opt(key: "--strict", value: "workspace.ldtxworkspace", combined: false),
        .posArg("--literal"),
      ])
  }

  @Test("LUB-1039: accepts boolean flags before positional arguments")
  func acceptsFlagsBeforePositionals() throws {
    let command = try RecordCommand.Verify.parse(["--strict", "record.ldtxrecord"])
    expectTrue(command.strict)
    expectEqual(command.path, "record.ldtxrecord")
  }

  @Test("LUB-1039.3: Every executable shares usage, extra commands and errors")
  func executablesShareEntryPoint() async throws {
    let app = LdtxCLI.AdditionalCommand(name: "app") {}
    expectEqual(
      LdtxCLI.usage(executable: "LDTXHelper", additionalCommands: [app]),
      "Usage: LDTXHelper <workspace create|dump|validate|record inspect|verify|remux|app> …")
    await #expect(throws: CLIValidationError("app takes no arguments.")) {
      try await LdtxCLI.run(arguments: ["app", "extra"], additionalCommands: [app])
    }
    await #expect(throws: CLIValidationError("Unknown command: app")) {
      try await LdtxCLI.run(arguments: ["app"])
    }
  }

  @Test("LUB-1039: parses the Workspace command tree")
  func parsesWorkspaceCommands() throws {
    try expectTrue(
      LdtxCLI.parseAsRoot(["workspace", "create", "new.ldtxworkspace"])
        is WorkspaceCommand.Create)
    try expectTrue(
      LdtxCLI.parseAsRoot(["workspace", "dump", "workspace.ldtxworkspace"])
        is WorkspaceCommand.Dump)
    try expectTrue(
      LdtxCLI.parseAsRoot(["workspace", "validate", "workspace.ldtxworkspace"])
        is WorkspaceCommand.Validate)
    #expect(throws: Error.self) {
      try LdtxCLI.parseAsRoot(["workspace", "unknown", "workspace.ldtxworkspace"])
    }
    #expect(throws: Error.self) { try LdtxCLI.parseAsRoot(["workspace", "validate"]) }
  }

  @Test("LUB-1039: creates a default Workspace package")
  func createsDefaultWorkspace() async throws {
    try await withTemporaryDirectory { root in
      let packageURL = root.appendingPathComponent("Default.ldtxworkspace")
      let output = try await captureOutput {
        var command = try WorkspaceCommand.Create.parse([packageURL.path])
        try await command.run()
      }
      let workspace = try WorkspaceBundleReaderV4(at: packageURL).read()
      expectEqual(workspace.definition.displayName, "Default")
      expectEqual(output.stdout, "Created Workspace v4: \(packageURL.path)\n")
      expectTrue(output.stderr.isEmpty)
    }
  }

  @Test("LUB-1039: creates a named Workspace package")
  func createsNamedWorkspace() async throws {
    try await withTemporaryDirectory { root in
      let packageURL = root.appendingPathComponent("Workspace.ldtxworkspace")
      var command = try WorkspaceCommand.Create.parse([packageURL.path, "--name", "Studio"])
      try await command.run()
      try expectEqual(
        WorkspaceBundleReaderV4(at: packageURL).read().definition.displayName, "Studio")
    }
  }

  @Test("LUB-1039: imports definition and preferences JSON")
  func importsJSON() async throws {
    try await withTemporaryDirectory { root in
      let packageURL = root.appendingPathComponent("Imported.ldtxworkspace")
      var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
      definition.displayName = "From JSON"
      var importedProgram = Ldtx_Workspace_V4_ProgramDefinition()
      importedProgram.internalID = 1_376_259
      importedProgram.displayName = "Imported"
      definition.programs = [importedProgram]
      definition.videoComponents = [
        .with {
          $0.videoComponent = .vfxSource(
            .with {
              $0.internalID = 229379
              $0.displayName = "Camera"
              $0.deviceWidth = 1920
              $0.deviceHeight = 1080
            })
        }
      ]
      let definitionURL = root.appendingPathComponent("definition.json")
      try JSONEncoder().encode(definition).write(to: definitionURL)
      var preferences = Ldtx_Workspace_V4_WorkspacePreferencesV4()
      preferences.landscapeProgramPreferences[1_376_259] = .with {
        $0.videoLayerInternalIds = [229379]
        $0.videoLayerHidden[229379] = false
      }
      let preferencesURL = root.appendingPathComponent("preferences.json")
      try JSONEncoder().encode(preferences).write(to: preferencesURL)

      var command = try WorkspaceCommand.Create.parse([
        packageURL.path, "--json", definitionURL.path, "--preferences-json", preferencesURL.path,
        "--name", "Overridden",
      ])
      try await command.run()
      let workspace = try WorkspaceBundleReaderV4(at: packageURL).read()
      expectEqual(workspace.definition.displayName, "Overridden")
      expectTrue(workspace.preferences.landscapeProgramPreferences[1_376_259] != nil)
      expectEqual(workspace.definition.videoComponents, definition.videoComponents)
      expectEqual(workspace.preferences, preferences)
    }
  }

  @Test("Create rejects JSON IDs that share a millisecond part instead of writing them")
  func createRejectsIDsSharingAMillisecond() async throws {
    try await withTemporaryDirectory { root in
      let packageURL = root.appendingPathComponent("Conflict.ldtxworkspace")
      let definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4.with {
        $0.programs = [
          .with {
            $0.internalID = 1
            $0.displayName = "First"
          },
          .with {
            $0.internalID = 2
            $0.displayName = "Second"
          },
        ]
      }
      let definitionURL = root.appendingPathComponent("definition.json")
      try JSONEncoder().encode(definition).write(to: definitionURL)
      var command = try WorkspaceCommand.Create.parse([
        packageURL.path, "--json", definitionURL.path,
      ])
      let error = await #expect(throws: WorkspaceV4ValidationError.self) {
        try await command.run()
      }
      expectEqual(
        error?.diagnostics.map(\.error), [.conflictingInternalID(1), .conflictingInternalID(2)])
      expectTrue(!FileManager.default.fileExists(atPath: packageURL.path))
    }
  }

  @Test("Create writes legacy JSON IDs with sub number 1")
  func createNormalizesLegacyIDs() async throws {
    try await withTemporaryDirectory { root in
      let packageURL = root.appendingPathComponent("Legacy.ldtxworkspace")
      let legacy = LdtxInternalID.make(milliseconds: 1_800_000_000_000, sub: 9)
      let definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4.with {
        $0.programs = [
          .with {
            $0.internalID = legacy
            $0.displayName = "Main"
          }
        ]
      }
      let definitionURL = root.appendingPathComponent("definition.json")
      try JSONEncoder().encode(definition).write(to: definitionURL)
      var command = try WorkspaceCommand.Create.parse([
        packageURL.path, "--json", definitionURL.path,
      ])
      try await command.run()
      let envelope = try Ldtx_Envelope_WorkspaceDefinitionEnvelope(
        serializedBytes: Data(contentsOf: packageURL.appendingPathComponent("definition.pb")))
      guard case .workspaceDefinitionV4(let written) = envelope.workspaceDefinition else {
        Issue.record("Missing definition")
        return
      }
      expectEqual(written.programs.map(\.internalID), [LdtxInternalID.entityID(of: legacy)])
    }
  }

  @Test("LUB-1039: rejects preferences JSON without definition JSON")
  func rejectsPreferencesWithoutDefinition() async throws {
    var command = try WorkspaceCommand.Create.parse([
      "workspace.ldtxworkspace", "--preferences-json", "preferences.json",
    ])
    await expectTrue(asyncThrows { try await command.run() })
  }

  @Test("LUB-1039: does not overwrite an existing package")
  func rejectsExistingPackage() async throws {
    try await withTemporaryDirectory { root in
      let packageURL = root.appendingPathComponent("Existing.ldtxworkspace")
      try writeWorkspace(makeWorkspace(displayName: "Original"), to: packageURL)
      var command = try WorkspaceCommand.Create.parse([packageURL.path])
      await expectTrue(asyncThrows { try await command.run() })
      try expectEqual(
        WorkspaceBundleReaderV4(at: packageURL).read().definition.displayName, "Original")
    }
  }

  @Test("LUB-1039: rejects the removed replace option")
  func rejectsReplaceOption() async throws {
    try await withTemporaryDirectory { root in
      let packageURL = root.appendingPathComponent("Existing.ldtxworkspace")
      try writeWorkspace(makeWorkspace(displayName: "Original"), to: packageURL)
      #expect(throws: (any Error).self) {
        try WorkspaceCommand.Create.parse([
          packageURL.path, "--name", "Replacement", "--replace",
        ])
      }
      try expectEqual(
        WorkspaceBundleReaderV4(at: packageURL).read().definition.displayName, "Original")
    }
  }

  @Test("LUB-1039: removes a partially created package when import fails")
  func removesFailedImport() async throws {
    try await withTemporaryDirectory { root in
      let packageURL = root.appendingPathComponent("Broken.ldtxworkspace")
      let definitionURL = root.appendingPathComponent("broken.json")
      try Data("not-json".utf8).write(to: definitionURL)
      var command = try WorkspaceCommand.Create.parse([
        packageURL.path, "--json", definitionURL.path,
      ])
      await expectTrue(asyncThrows { try await command.run() })
      expectTrue(!FileManager.default.fileExists(atPath: packageURL.path))
    }
  }

  @Test("LUB-1039: dumps all Programs and filters by name")
  func dumpsWorkspace() async throws {
    try await withTemporaryDirectory { root in
      let packageURL = root.appendingPathComponent("Programs.ldtxworkspace")
      try writeWorkspace(makeWorkspaceWithPrograms(), to: packageURL)
      let all = try await captureOutput {
        var command = try WorkspaceCommand.Dump.parse([packageURL.path])
        try command.run()
      }
      let filtered = try await captureOutput {
        var command = try WorkspaceCommand.Dump.parse([packageURL.path, "--program", "Portrait"])
        try command.run()
      }
      let allJSON = try require(
        JSONSerialization.jsonObject(with: Data(all.stdout.utf8)) as? [String: Any])
      let programs = try require(allJSON["programs"] as? [[String: Any]])
      expectEqual(programs.count, 2)
      expectTrue(all.stdout.contains("\n  \"format\" : \"ldtx-workspace-debug-dump-v4\""))
      let filteredJSON = try require(
        JSONSerialization.jsonObject(with: Data(filtered.stdout.utf8)) as? [String: Any])
      let filteredPrograms = try require(filteredJSON["programs"] as? [[String: Any]])
      expectEqual(filteredPrograms.count, 1)
      expectEqual(filteredPrograms[0]["displayName"] as? String, "Portrait")
    }
  }

  @Test("LUB-1039: dump rejects an unknown Program")
  func rejectsUnknownProgram() async throws {
    try await withTemporaryDirectory { root in
      let packageURL = root.appendingPathComponent("Programs.ldtxworkspace")
      try writeWorkspace(makeWorkspaceWithPrograms(), to: packageURL)
      var command = try WorkspaceCommand.Dump.parse([packageURL.path, "--program", "Missing"])
      #expect(throws: Error.self) { try command.run() }
    }
  }

  @Test("LUB-1039: validates a Workspace and preserves its files")
  func validatesWorkspace() async throws {
    try await withTemporaryDirectory { root in
      let packageURL = root.appendingPathComponent("Valid.ldtxworkspace")
      try writeWorkspace(makeWorkspace(displayName: "Valid"), to: packageURL)
      let before = try packageSnapshot(packageURL)
      let output = try await captureOutput {
        var command = try WorkspaceCommand.Validate.parse([packageURL.path])
        try command.run()
      }
      expectEqual(output.stdout, "OK: Workspace v4 \(packageURL.path)\n")
      try expectEqual(packageSnapshot(packageURL), before)
    }
  }

  @Test("LUB-1039: validate rejects malformed, legacy, invalid, and missing packages")
  func rejectsInvalidPackages() async throws {
    try await withTemporaryDirectory { root in
      let missing = root.appendingPathComponent("Missing.ldtxworkspace")
      var missingCommand = try WorkspaceCommand.Validate.parse([missing.path])
      #expect(throws: Error.self) { try missingCommand.run() }

      let legacy = root.appendingPathComponent("Legacy.ldtxworkspace")
      try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
      try Data("{}".utf8).write(
        to: legacy.appendingPathComponent("workspace.json"))
      var legacyCommand = try WorkspaceCommand.Validate.parse([legacy.path])
      #expect(throws: Error.self) { try legacyCommand.run() }

      let malformed = root.appendingPathComponent("Malformed.ldtxworkspace")
      try FileManager.default.createDirectory(at: malformed, withIntermediateDirectories: true)
      try Data().write(
        to: malformed.appendingPathComponent("definition.pb"))
      try Data().write(
        to: malformed.appendingPathComponent("preferences.pb"))
      var malformedCommand = try WorkspaceCommand.Validate.parse([malformed.path])
      #expect(throws: Error.self) { try malformedCommand.run() }

      let invalid = root.appendingPathComponent("Invalid.ldtxworkspace")
      var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
      var program = Ldtx_Workspace_V4_ProgramDefinition()
      program.internalID = 32771
      program.displayName = "Invalid"
      definition.programs = [program]
      try FileManager.default.createDirectory(at: invalid, withIntermediateDirectories: true)
      let encoder = PropertyListEncoder()
      encoder.outputFormat = .xml
      let infoData = try encoder.encode(Metadata())
      try infoData.write(to: invalid.appendingPathComponent("Info.plist"))
      var definitionEnvelope = Ldtx_Envelope_WorkspaceDefinitionEnvelope()
      definitionEnvelope.externalIDAsUUID = try require(
        UUID(uuidString: "0198f4b4-1fa3-7000-8000-000000000001"))
      definitionEnvelope.workspaceDefinition = .workspaceDefinitionV4(definition)
      try definitionEnvelope.serializedData().write(
        to: invalid.appendingPathComponent("definition.pb"))
      var preferencesEnvelope = Ldtx_Envelope_WorkspacePreferencesEnvelope()
      preferencesEnvelope.externalIDAsUUID = try require(
        UUID(uuidString: "0198f4b4-1fa3-7000-8000-000000000002"))
      preferencesEnvelope.workspacePreferences = .workspacePreferencesV4(
        .with {
          $0.landscapeProgramPreferences[32771] = .with { $0.videoLayerInternalIds = [32_735_235] }
        })
      try preferencesEnvelope.serializedData().write(
        to: invalid.appendingPathComponent("preferences.pb"))
      var outputEnvelope = Ldtx_Envelope_WorkspaceOutputSettingsEnvelope()
      outputEnvelope.externalIDAsUUID = UUID(uuidString: "0198f4b4-1fa3-7000-8000-000000000003")
      outputEnvelope.workspaceOutputSettings = .workspaceOutputSettingsV4(.init())
      try outputEnvelope.serializedData().write(
        to: invalid.appendingPathComponent("output_settings.pb"))
      var invalidCommand = try WorkspaceCommand.Validate.parse([invalid.path])
      #expect(throws: Error.self) { try invalidCommand.run() }
    }
  }

  @Test("LUB-1039: Rejects invalid rich text on create and validate")
  func rejectsInvalidRichTextOnCreateAndValidate() async throws {
    try await withTemporaryDirectory { root in
      var workspace = makeWorkspace(displayName: "Invalid RTFD")
      workspace.definition.videoComponents = [
        .with {
          $0.videoComponent = .dynamicText(
            .with {
              $0.internalID = 32771
              $0.displayName = "Invalid RTFD"
              $0.width = .with {
                $0.num = 1
                $0.den = 1
              }
              $0.height = .with {
                $0.num = 1
                $0.den = 1
              }
              $0.rtfdDocument = Data("<macro/>".utf8)
            })
        }
      ]
      let json = root.appendingPathComponent("definition.json")
      try WorkspaceBundleValidatorV4.validate(workspace)
      try JSONEncoder().encode(workspace.definition).write(to: json)
      let created = root.appendingPathComponent("Created.ldtxworkspace")
      var create = try WorkspaceCommand.Create.parse([created.path, "--json", json.path])
      await #expect(throws: (any Error).self) { try await create.run() }
      expectTrue(!FileManager.default.fileExists(atPath: created.path))
      let imported = root.appendingPathComponent("Imported.ldtxworkspace")
      try writeWorkspace(workspace, to: imported)
      var validate = try WorkspaceCommand.Validate.parse([imported.path])
      #expect(throws: (any Error).self) { try validate.run() }
    }
  }

  private func makeWorkspace(displayName: String) -> WorkspaceV4Bundle {
    return WorkspaceV4Bundle(
      definition: Ldtx_Workspace_V4_WorkspaceDefinitionV4.with { $0.displayName = displayName },
      preferences: Ldtx_Workspace_V4_WorkspacePreferencesV4())
  }

  private func writeWorkspace(_ workspace: WorkspaceV4Bundle, to packageURL: URL) throws {
    try WorkspaceBundleValidatorV4.validate(workspace)
    var writer = try require(WorkspaceBundleWriterV4(at: packageURL))
    let definitionExternalID = writer.makeExternalID()
    try writer.write(definition: workspace.definition, externalID: definitionExternalID)
    let preferencesExternalID = writer.makeExternalID()
    try writer.write(preferences: workspace.preferences, externalID: preferencesExternalID)
    try writer.write(outputSettings: workspace.outputSettings, externalID: writer.makeExternalID())
    expectEqual(definitionExternalID.uuidString.lowercased().split(separator: "-")[2].first, "7")
    expectEqual(preferencesExternalID.uuidString.lowercased().split(separator: "-")[2].first, "7")
  }

  private func makeWorkspaceWithPrograms() -> WorkspaceV4Bundle {
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.displayName = "Programs"
    var firstLandscape = Ldtx_Workspace_V4_FillSolidColorComponent()
    firstLandscape.internalID = 327683
    firstLandscape.displayName = "First landscape"
    var firstLandscapeWrapper = Ldtx_Workspace_V4_VideoComponentWrapper()
    firstLandscapeWrapper.videoComponent = .solidColorFill(firstLandscape)
    var firstPortrait = Ldtx_Workspace_V4_FillSolidColorComponent()
    firstPortrait.internalID = 655363
    firstPortrait.displayName = "First portrait"
    var firstPortraitWrapper = Ldtx_Workspace_V4_VideoComponentWrapper()
    firstPortraitWrapper.videoComponent = .solidColorFill(firstPortrait)
    var secondLandscape = Ldtx_Workspace_V4_FillSolidColorComponent()
    secondLandscape.internalID = 983043
    secondLandscape.displayName = "Second landscape"
    var secondLandscapeWrapper = Ldtx_Workspace_V4_VideoComponentWrapper()
    secondLandscapeWrapper.videoComponent = .solidColorFill(secondLandscape)
    var secondPortrait = Ldtx_Workspace_V4_FillSolidColorComponent()
    secondPortrait.internalID = 1_310_723
    secondPortrait.displayName = "Second portrait"
    var secondPortraitWrapper = Ldtx_Workspace_V4_VideoComponentWrapper()
    secondPortraitWrapper.videoComponent = .solidColorFill(secondPortrait)
    definition.videoComponents = [
      firstLandscapeWrapper, firstPortraitWrapper, secondLandscapeWrapper, secondPortraitWrapper,
    ]
    definition.programs = [
      .with {
        $0.internalID = 32771
        $0.displayName = "Landscape"
      },
      .with {
        $0.internalID = 65539
        $0.displayName = "Portrait"
      },
    ]
    let preferences: Ldtx_Workspace_V4_WorkspacePreferencesV4 = .with {
      $0.landscapeProgramPreferences[32771] = .with { $0.videoLayerInternalIds = [327683] }
      $0.portraitProgramPreferences[32771] = .with { $0.videoLayerInternalIds = [655363] }
      $0.landscapeProgramPreferences[65539] = .with { $0.videoLayerInternalIds = [983043] }
      $0.portraitProgramPreferences[65539] = .with { $0.videoLayerInternalIds = [1_310_723] }
    }
    return WorkspaceV4Bundle(definition: definition, preferences: preferences)
  }

  private func packageSnapshot(_ packageURL: URL) throws -> [String: Data] {
    try [
      "definition.pb", "preferences.pb", "output_settings.pb",
    ]
    .reduce(into: [:]) { result, name in
      result[name] = try Data(contentsOf: packageURL.appendingPathComponent(name))
    }
  }

  private func withTemporaryDirectory<T>(_ body: (URL) async throws -> T) async throws -> T {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    let previousApplicationSupport = ProcessInfo.processInfo.environment["LDTX_APPLICATION_SUPPORT"]
    setenv("LDTX_APPLICATION_SUPPORT", url.path, 1)
    defer {
      if let previousApplicationSupport {
        setenv("LDTX_APPLICATION_SUPPORT", previousApplicationSupport, 1)
      } else {
        unsetenv("LDTX_APPLICATION_SUPPORT")
      }
      try? FileManager.default.removeItem(at: url)
    }
    return try await body(url)
  }
}

private struct CapturedOutput {
  var stdout: String
  var stderr: String
}

private func asyncThrows(_ body: () async throws -> Void) async -> Bool {
  do {
    try await body()
    return false
  } catch {
    return true
  }
}

private func captureOutput<T>(_ body: () async throws -> T) async throws -> CapturedOutput {
  let stdoutPipe = Pipe()
  let stderrPipe = Pipe()
  let stdout = dup(STDOUT_FILENO)
  let stderr = dup(STDERR_FILENO)
  dup2(stdoutPipe.fileHandleForWriting.fileDescriptor, STDOUT_FILENO)
  dup2(stderrPipe.fileHandleForWriting.fileDescriptor, STDERR_FILENO)
  func restore() {
    fflush(nil)
    dup2(stdout, STDOUT_FILENO)
    dup2(stderr, STDERR_FILENO)
    close(stdout)
    close(stderr)
  }
  do {
    _ = try await body()
  } catch {
    stdoutPipe.fileHandleForWriting.closeFile()
    stderrPipe.fileHandleForWriting.closeFile()
    restore()
    throw error
  }
  fflush(nil)
  stdoutPipe.fileHandleForWriting.closeFile()
  stderrPipe.fileHandleForWriting.closeFile()
  restore()
  return CapturedOutput(
    stdout: String(decoding: stdoutPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
    stderr: String(decoding: stderrPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
}
