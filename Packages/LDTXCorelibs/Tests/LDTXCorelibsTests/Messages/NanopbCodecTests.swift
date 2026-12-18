// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import LDTXMessages
import Testing

#if os(Linux)
  import FoundationEssentials
#else
  import Foundation
#endif

@Suite
struct NanopbCodecUnitTestSuite {
  @Test("Oneof cases retain their native enum representation in binary and Codable")
  func oneofRoundTrips() throws {
    func check<T: NanopbMessage>(_ value: T) throws {
      try expectEqual(T(serializedBytes: value.serializedData()), value)
      try expectEqual(JSONDecoder().decode(T.self, from: JSONEncoder().encode(value)), value)
    }
    for value: Ldtx_Workspace_V4_VideoComponentWrapper.VideoComponent in [
      .solidColorFill(.init()), .linearGradientFill(.init()), .radialGradientFill(.init()),
      .conicGradientFill(.init()), .vfxSource(.init()), .clock(.init()),
      .testPattern(.init()), .dynamicText(.init()), .webWidget(.init()),
    ] {
      try check(Ldtx_Workspace_V4_VideoComponentWrapper.with { $0.videoComponent = value })
    }
    for value: Ldtx_Workspace_V4_VisionWrapper.Vision in [
      .ocrVision(.init()), .ldtxSceneDetectorVision(.init()), .liveTranscriptionVision(.init()),
      .liveTranscriptionVision(
        .with {
          $0.internalID = 3
          $0.displayName = "書き起こし"
          $0.audioInputDeviceInternalID = 2
          $0.model = .dictationTranscriber
          $0.locale = "ja-JP"
          $0.maximumTextLength = 80
        }),
    ] {
      try check(Ldtx_Workspace_V4_VisionWrapper.with { $0.vision = value })
    }
    try check(
      Ldtx_Workspace_V4_VisionTriggerWrapper.with { $0.trigger = .intervalTrigger(.init()) })
    try check(Ldtx_Workspace_V4_VideoEffectWrapper.with { $0.videoEffect = .custom(.init()) })
    try check(
      Ldtx_Workspace_V4_VideoEffectWrapper.with { $0.videoEffect = .backgroundRemoval(.init()) })
    try check(
      Ldtx_Envelope_WorkspaceDefinitionEnvelope.with {
        $0.workspaceDefinition = .workspaceDefinitionV4(.init())
      })
    try check(
      Ldtx_Envelope_WorkspacePreferencesEnvelope.with {
        $0.workspacePreferences = .workspacePreferencesV4(.init())
      })
    try check(
      Ldtx_Envelope_WorkspaceOutputSettingsEnvelope.with {
        $0.workspaceOutputSettings = .workspaceOutputSettingsV4(.init())
      })
  }

  @Test("Absence differs from explicit scalar, bytes and empty message values")
  func optionalPresence() throws {
    func roundTrip<T: NanopbMessage>(_ value: T) throws {
      try expectEqual(T(serializedBytes: value.serializedData()), value)
      try expectEqual(JSONDecoder().decode(T.self, from: JSONEncoder().encode(value)), value)
    }
    let absent = Ldtx_Workspace_V4_WorkspaceOutputSettingsV4()
    let present = Ldtx_Workspace_V4_WorkspaceOutputSettingsV4.with {
      $0.recordingEnabled = false
      $0.recordingSettings = .init()
    }
    expectTrue(absent != present)
    try roundTrip(absent)
    try roundTrip(present)
    try roundTrip(Ldtx_Envelope_WorkspaceDefinitionEnvelope.with { $0.externalID = Data() })
    try roundTrip(
      Ldtx_Workspace_V4_Rational32.with {
        $0.num = 0
        $0.den = 0
      })
  }

  @Test("Map entries apply map defaults and last duplicate key wins")
  func mapDefaults() throws {
    // ProgramPreferences.audio_channel_muted is field 2. Empty entry => 0:false.
    let empty = try Ldtx_Workspace_V4_ProgramPreferences(serializedBytes: Data([0x12, 0]))
    expectEqual(empty.audioChannelMuted, [0: false])
    let first = Ldtx_Workspace_V4_ProgramPreferences.with { $0.audioChannelMuted[7] = true }
    let last = Ldtx_Workspace_V4_ProgramPreferences.with { $0.audioChannelMuted[7] = false }
    let decoded = try Ldtx_Workspace_V4_ProgramPreferences(
      serializedBytes: first.serializedData() + last.serializedData())
    expectEqual(decoded, last)
  }

  @Test("Failed encoding releases previously constructed C fields")
  func failedEncoding() throws {
    for _ in 0..<32 {
      let value = Ldtx_Workspace_V4_VfxSourceComponent.with {
        $0.displayName = String(repeating: "allocated", count: 100)
        $0.effects = [
          .with { $0.videoEffect = .custom(.with { $0.json = "allocated" }) },
          .with {
            $0.videoEffect = .backgroundRemoval(.with { $0.model = .unrecognized(Int.max) })
          },
        ]
      }
      #expect(throws: NanopbError.self) { try value.serializedData() }
    }
  }

  @Test("C storage handles large variable-length payloads and oneof replacement")
  func allocatedPayloads() throws {
    let text = String(repeating: "日本語🍎", count: 80_000)
    let original = Ldtx_Workspace_V4_OcrVision.with {
      $0.displayName = text
      $0.customWords = (0..<1_000).map { "word-\($0)" }
      $0.recognitionLanguages = ["ja-JP", "en-US"]
    }
    try expectEqual(
      Ldtx_Workspace_V4_OcrVision(serializedBytes: original.serializedData()), original)

    let first = Ldtx_Workspace_V4_VisionWrapper.with { $0.vision = .ocrVision(original) }
    let other = Ldtx_Workspace_V4_VisionWrapper.with {
      $0.vision = .ldtxSceneDetectorVision(.with { $0.displayName = "other" })
    }
    let last = Ldtx_Workspace_V4_VisionWrapper.with {
      $0.vision = .ocrVision(.with { $0.displayName = "last" })
    }
    let bytes = try first.serializedData() + other.serializedData() + last.serializedData()
    let result = try Ldtx_Workspace_V4_VisionWrapper(serializedBytes: bytes)
    expectEqual(result, last)
  }

  @Test("String fields copy from C storage, including NUL and long UTF-8")
  func strings() throws {
    for text in ["", "a\0b", "日本語🍎", String(repeating: "あ", count: 100)] {
      let original = Ldtx_Workspace_V4_ProgramDefinition.with { $0.displayName = text }
      let decoded = try Ldtx_Workspace_V4_ProgramDefinition(
        serializedBytes: original.serializedData())
      expectEqual(decoded, original)
      expectTrue((decoded.displayName != nil))
    }
  }

  @Test("Rejects invalid UTF-8, tags, wire types and truncated fields")
  func malformed() throws {
    let inputs: [[UInt8]] = [
      [0x12, 1, 0xff], [0x12, 2, 0xc0, 0x80], [0x12, 1, 0xc2],
      [0x12, 3, 0xed, 0xa0, 0x80], [0x12, 4, 0xf4, 0x90, 0x80, 0x80],
      [0x12, 2, 0, 0xff],  // Invalid UTF-8 after an embedded NUL must also fail.
      [0], [0x10, 1], [0x12, 5, 0x41],
    ]
    for input in inputs {
      #expect(throws: (any Error).self) {
        _ = try Ldtx_Workspace_V4_ProgramDefinition(serializedBytes: input)
      }
    }
  }

  @Test("nanopb handles Bool and rejects overflowing uint32 fields")
  func scalarDecoders() throws {
    let settings = try Ldtx_Workspace_V4_WorkspaceOutputSettingsV4(
      serializedBytes: Data([8, 2]))
    expectEqual(settings.recordingEnabled, true)
    #expect(throws: (any Error).self) {
      _ = try Ldtx_Workspace_V4_Rational32(
        serializedBytes: Data([16, 0x80, 0x80, 0x80, 0x80, 0x10]))
    }
  }

  @Test("Failed C decoding and Swift conversion release partially populated messages")
  func failedConversions() throws {
    for _ in 0..<32 {
      // Allocate display_name and one custom_words entry before either failure.
      for suffix: [UInt8] in [[0x42, 1, 0xff], [0x42, 3, 0x41]] {
        let bytes: [UInt8] = [0x12, 3, 0x41, 0x42, 0x43, 0x42, 1, 0x61] + suffix
        #expect(throws: (any Error).self) {
          _ = try Ldtx_Workspace_V4_OcrVision(serializedBytes: bytes)
        }
      }
    }
  }

  @Test("Unknown enum values survive the C storage boundary")
  func unknownEnums() throws {
    for rawValue in [777, -1] {
      let value = Ldtx_Workspace_V4_YouTubeOutputSettings.with {
        $0.ingestMode = .unrecognized(rawValue)
      }
      try expectEqual(
        Ldtx_Workspace_V4_YouTubeOutputSettings(serializedBytes: value.serializedData()), value)
      try expectEqual(
        JSONDecoder().decode(
          Ldtx_Workspace_V4_YouTubeOutputSettings.self,
          from: JSONEncoder().encode(value)), value)
    }
  }

  @Test("Twitch output settings round trip with YouTube output settings")
  func twitchOutputSettings() throws {
    let value = Ldtx_Workspace_V4_WorkspaceOutputSettingsV4.with {
      $0.youtubeEnabled = true
      $0.youtubeSettings = .with { $0.ingestMode = .landscapeRtmps }
      $0.twitchEnabled = true
      $0.twitchSettings = .with { $0.canvas = .portrait }
    }
    let decoded = try Ldtx_Workspace_V4_WorkspaceOutputSettingsV4(
      serializedBytes: value.serializedData())
    expectEqual(decoded, value)
    expectEqual(decoded.twitchSettings?.canvas?.usesPortrait, true)
    expectEqual(Ldtx_Workspace_V4_TwitchCanvas.unspecified.usesLandscape, true)
    expectEqual(Ldtx_Workspace_V4_TwitchCanvas.unrecognized(9).usesLandscape, true)
  }

  @Test("Twitch Enhanced Broadcasting settings round trip, and unknown modes are Standard")
  func twitchEnhancedBroadcastingSettings() throws {
    let value = Ldtx_Workspace_V4_WorkspaceOutputSettingsV4.with {
      $0.twitchEnabled = true
      $0.twitchSettings = .with {
        $0.mode = .dualFormat
        $0.maximumVideoTracks = 4
        $0.maximumAggregateBitrateKbps = 10_000
      }
    }
    let decoded = try Ldtx_Workspace_V4_WorkspaceOutputSettingsV4(
      serializedBytes: value.serializedData())
    expectEqual(decoded, value)
    expectEqual(decoded.twitchSettings?.mode?.usesDualFormat, true)
    expectEqual(Ldtx_Workspace_V4_TwitchBroadcastMode.enhancedBroadcasting.usesDualFormat, false)
    expectEqual(
      Ldtx_Workspace_V4_TwitchBroadcastMode.enhancedBroadcasting.usesEnhancedBroadcasting, true)
    expectEqual(Ldtx_Workspace_V4_TwitchBroadcastMode.unspecified.usesEnhancedBroadcasting, false)
    expectEqual(
      Ldtx_Workspace_V4_TwitchBroadcastMode.unrecognized(9).usesEnhancedBroadcasting, false)
  }

  @Test("Known protobuf fixtures preserve explicit default presence")
  func wireFixture() throws {
    let rational = try Ldtx_Workspace_V4_Rational32(
      serializedBytes: [UInt8](arrayLiteral: 8, 3, 16, 7))
    expectEqual(rational.num, -2)
    expectEqual(rational.den, 7)
    try expectEqual(rational.serializedData(), Data([8, 3, 16, 7]))
    let zero = try Ldtx_Workspace_V4_Rational32(serializedBytes: [UInt8](arrayLiteral: 8, 0))
    expectTrue((zero.num != nil))
    expectTrue((zero.den == nil))
    expectTrue(zero.den == nil)
  }

  @Test("Nested messages merge repeated occurrences")
  func mergeMessages() throws {
    // Clock.font_size: first num=48, then den=2.
    let value = try Ldtx_Workspace_V4_ClockComponent(
      serializedBytes:
        Data([0x62, 2, 8, 96, 0x62, 2, 16, 2]))
    expectEqual(value.fontSize?.num, 48)
    expectEqual(value.fontSize?.den, 2)
  }

  @Test("Packed fixed64 and unpacked fields decode equivalently")
  func packed() throws {
    let packed = Data([0x1a, 16, 1, 0, 0, 0, 0, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0])
    let value = try Ldtx_Workspace_V4_ProgramPreferences(serializedBytes: packed)
    expectEqual(value.videoLayerInternalIds, [1, 2])
    try expectEqual(
      Ldtx_Workspace_V4_ProgramPreferences(serializedBytes: value.serializedData()), value)
  }

  @Test("Maps serialize deterministically regardless of insertion order")
  func deterministicMaps() throws {
    // Exercise schema map entries directly through the shared preferences model.
    var a = Ldtx_Workspace_V4_ProgramPreferences()
    var b = Ldtx_Workspace_V4_ProgramPreferences()
    a.audioChannelMuted[9] = true
    a.audioChannelMuted[1] = false
    b.audioChannelMuted[1] = false
    b.audioChannelMuted[9] = true
    try expectEqual(a.serializedData(), b.serializedData())
    try expectEqual(Ldtx_Workspace_V4_ProgramPreferences(serializedBytes: a.serializedData()), a)
  }

  @Test("Codable JSON retains int64 precision, enums, bytes and presence")
  func jsonRoundTrip() throws {
    let original = Ldtx_Workspace_V4_ProgramDefinition.with {
      $0.internalID = Int64.max
      $0.displayName = "日本語"
    }
    let json = try JSONEncoder().encode(original)
    expectTrue(String(decoding: json, as: UTF8.self).contains("9223372036854775807"))
    try expectEqual(
      JSONDecoder().decode(Ldtx_Workspace_V4_ProgramDefinition.self, from: json), original)
    let color = Ldtx_Workspace_V4_Color.with {
      $0.red = 1.25
      $0.alpha = 1
    }
    try expectEqual(
      JSONDecoder().decode(Ldtx_Workspace_V4_Color.self, from: JSONEncoder().encode(color)), color)
    let output = Ldtx_Workspace_V4_YouTubeOutputSettings.with { $0.ingestMode = .dualRtmps }
    try expectEqual(
      JSONDecoder().decode(
        Ldtx_Workspace_V4_YouTubeOutputSettings.self, from: JSONEncoder().encode(output)), output)
    let envelope = Ldtx_Envelope_WorkspaceDefinitionEnvelope.with {
      $0.externalID = Data([0, 0xff, 7])
    }
    try expectEqual(
      JSONDecoder().decode(
        Ldtx_Envelope_WorkspaceDefinitionEnvelope.self, from: JSONEncoder().encode(envelope)),
      envelope)
  }
}
