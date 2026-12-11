// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXWorkspaceAppletModel
import LDTXWorkspaceAppletService
import LDTXWorkspaceAppletStore
@testable import LDTXWorkspaceAppletUI
import Testing

extension OutputTestSuite {
  @Suite
  struct OutputSettingsModelUnitTestSuite {
    @Test("LUB-1066: Sdr1080p60 accepts positive canvas bit rates")
    func sdr1080p60AcceptsPositiveCanvasBitRates() {
      expectTrue(ProgramOutputConfiguration.sdr1080p60.isSupportedOutputProfile)
      var configuration = ProgramOutputConfiguration.sdr1080p60
      configuration.videoBitRate = 9_000_000
      expectTrue(configuration.isSupportedOutputProfile)
      configuration.videoBitRate = 0
      expectTrue(!configuration.isSupportedOutputProfile)
      configuration.videoBitRate = 9_000_000
      configuration.portraitVideoBitRate = 0
      expectTrue(!configuration.isSupportedOutputProfile)
    }

    @MainActor
    @Test("LUB-1066: All disabled destination is preserved for start time validation")
    func allDisabledDestinationIsPreservedForStartTimeValidation() {
      let model = OutputDestination(recordsLocally: false, streamsToYouTube: false)

      expectTrue(model.enabledCaptureOutputMode == nil)
      expectEqual(model.normalized(), model)
    }

    @Test("LUB-1066: Enabling output folder override requires a selected folder")
    func enablingOutputFolderOverrideRequiresASelectedFolder() {
      let original = OutputDestination(recordsLocally: true)

      expectEqual(
        OutputFolderOverrideSelection.applying(
          enabled: true,
          selectedURL: nil,
          to: original
        ), nil)
    }

    @Test("LUB-1066: Output folder override selection and removal are atomic")
    func outputFolderOverrideSelectionAndRemovalAreAtomic() throws {
      let original = OutputDestination(recordsLocally: true)
      let selected = try require(
        OutputFolderOverrideSelection.applying(
          enabled: true,
          selectedURL: URL(fileURLWithPath: "/tmp/old/../recordings", isDirectory: true),
          to: original
        ))

      expectTrue(selected.overridesOutputFolder)
      expectEqual(selected.outputFolderPath, "/tmp/recordings")

      let disabled = try require(
        OutputFolderOverrideSelection.applying(
          enabled: false,
          selectedURL: nil,
          to: selected
        ))
      expectTrue(!disabled.overridesOutputFolder)
      expectTrue(disabled.outputFolderPath == nil)
    }

    @MainActor
    @Test("LUB-1066: Runtime service selection is derived from destination")
    func runtimeServiceSelectionIsDerivedFromDestination() {
      var model = OutputDestination(recordsLocally: true, streamsToYouTube: false)

      expectEqual(model.enabledCaptureOutputMode, .record)

      model.streamsToYouTube = true
      expectEqual(model.enabledCaptureOutputMode, .youtubeAndRecord)
    }
  }
}
