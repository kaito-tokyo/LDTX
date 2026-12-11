// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import LDTXMessages
import Testing

@Suite
struct WrapperAttributesUnitTestSuite {
  @Test("LUB-1000: Unspecified ingest uses only landscape RTMPS")
  func unspecifiedIngestUsesOnlyLandscapeRTMPS() {
    let mode =
      Ldtx_Workspace_V4_WorkspaceOutputSettingsV4().youtubeSettings?.ingestMode ?? .unspecified
    expectTrue(mode.usesLandscapeRTMPS)
    expectTrue(!mode.usesPortraitRTMPS)
  }

  @Test("LUB-1000: Preserves presence for every video component kind")
  func preservesPresenceForEveryVideoComponentKind() throws {
    let definitions: [Ldtx_Workspace_V4_VideoComponentWrapper.VideoComponent] = [
      .solidColorFill(.init()), .linearGradientFill(.init()),
      .radialGradientFill(.init()), .conicGradientFill(.init()),
      .vfxSource(.init()), .clock(.init()), .testPattern(.init()), .dynamicText(.init()),
      .webWidget(.init()),
      .solidColorFill(
        .with {
          $0.internalID = 0
          $0.displayName = ""
        }),
      .linearGradientFill(
        .with {
          $0.internalID = 0
          $0.displayName = ""
        }),
      .radialGradientFill(
        .with {
          $0.internalID = 0
          $0.displayName = ""
        }),
      .conicGradientFill(
        .with {
          $0.internalID = 0
          $0.displayName = ""
        }),
      .vfxSource(
        .with {
          $0.internalID = 0
          $0.displayName = ""
        }),
      .clock(
        .with {
          $0.internalID = 0
          $0.displayName = ""
        }),
      .testPattern(
        .with {
          $0.internalID = 0
          $0.displayName = ""
        }),
      .dynamicText(
        .with {
          $0.internalID = 0
          $0.displayName = ""
        }),
      .webWidget(
        .with {
          $0.internalID = 0
          $0.displayName = ""
        }),
    ]
    let empty = Ldtx_Workspace_V4_VideoComponentWrapper()
    expectTrue(empty.internalID == nil)
    expectTrue(empty.displayName == nil)
    for (index, value) in definitions.enumerated() {
      var wrapper = empty
      wrapper.videoComponent = value
      expectEqual(wrapper.internalID, (index < 9 ? nil : 0))
      expectEqual(wrapper.displayName, (index < 9 ? nil : ""))
      try expectEqual(
        Ldtx_Workspace_V4_VideoComponentWrapper(serializedBytes: wrapper.serializedData()), wrapper)
    }
  }

  @Test("LUB-1000: Reads values and preserves independent field presence")
  func readsValuesAndPreservesIndependentFieldPresence() {
    var wrapper = Ldtx_Workspace_V4_VideoComponentWrapper()
    wrapper.videoComponent = .clock(.with { $0.internalID = 42 })
    expectEqual(wrapper.internalID, 42)
    expectTrue(wrapper.displayName == nil)
    wrapper.videoComponent = .clock(.with { $0.displayName = "Clock" })
    expectTrue(wrapper.internalID == nil)
    expectEqual(wrapper.displayName, "Clock")
  }

  @Test("LUB-1000: Preserves vision presence") func preservesVisionPresence() {
    var wrapper = Ldtx_Workspace_V4_VisionWrapper()
    expectTrue(wrapper.internalID == nil)
    expectTrue(wrapper.displayName == nil)
    wrapper.vision = .ocrVision(.init())
    expectTrue(wrapper.internalID == nil)
    expectTrue(wrapper.displayName == nil)
    wrapper.vision = .ocrVision(
      .with {
        $0.internalID = 0
        $0.displayName = ""
      })
    expectEqual(wrapper.internalID, 0)
    expectEqual(wrapper.displayName, "")
    wrapper.vision = .ocrVision(
      .with {
        $0.internalID = 42
        $0.displayName = "OCR"
      })
    expectEqual(wrapper.internalID, 42)
    expectEqual(wrapper.displayName, "OCR")
  }
}
