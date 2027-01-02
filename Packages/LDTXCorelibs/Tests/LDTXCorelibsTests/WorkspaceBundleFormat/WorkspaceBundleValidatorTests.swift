// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import Testing

#if os(Linux)
  import FoundationEssentials
#else
  import Foundation
#endif

@Suite("Workspace V4 integrity validation")
struct WorkspaceBundleValidatorV4UnitTestSuite {
  @Test("LUB-1002: Only Flexible requires a positive even capture size")
  func screenCaptureDimensions() {
    for (width, height, valid): (UInt32?, UInt32?, Bool) in [
      (nil, nil, true), (nil, 2, false), (2, nil, false), (0, 2, false), (2, 0, false),
      (3, 2, false), (2, 3, false), (2, 2, true), (3840, 2160, true),
    ] {
      var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
      var flexible = Ldtx_Workspace_V4_ScreenCaptureVideoComponent()
      flexible.internalID = 32771
      flexible.displayName = "Flexible"
      flexible.width = width
      flexible.height = height
      var direct = Ldtx_Workspace_V4_DirectScreenCaptureVideoComponent()
      direct.internalID = 32772
      direct.displayName = "Direct"
      definition.videoComponents = [
        .with { $0.videoComponent = .screenCaptureVideo(flexible) },
        .with { $0.videoComponent = .directScreenCaptureVideo(direct) },
      ]
      let issues = WorkspaceBundleValidatorV4.validationIssues(in: definition, preferences: .init())
      expectEqual(issues.count, valid ? 0 : 1)
    }
  }

  private func clock(in definition: Ldtx_Workspace_V4_WorkspaceDefinitionV4)
    -> Ldtx_Workspace_V4_ClockComponent
  {
    guard case .clock(let value) = definition.videoComponents[0].videoComponent else {
      preconditionFailure("Invalid clock fixture")
    }
    return value
  }

  private func editClock(
    _ definition: inout Ldtx_Workspace_V4_WorkspaceDefinitionV4,
    _ edit: (inout Ldtx_Workspace_V4_ClockComponent) -> Void
  ) {
    var value = clock(in: definition)
    edit(&value)
    definition.videoComponents[0].videoComponent = .clock(value)
  }

  @Test("LUB-1002: Clock requires a positive font size without unit interval restriction")
  func clockRequiresAPositiveFontSizeWithoutUnitIntervalRestriction() {
    for (num, den, valid): (Int32, UInt32, Bool) in [
      (48, 1, true), (97, 2, true),
      (0, 1, false), (-1, 1, false), (48, 0, false),
    ] {
      let definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4.with {
        $0.videoComponents = [
          .with {
            $0.videoComponent = .clock(
              .with {
                $0.internalID = 1
                $0.displayName = "Clock"
                $0.fontSize = .with { $0.set(num: num, den: den) }
              })
          }
        ]
      }
      expectEqual(
        WorkspaceBundleValidatorV4.validationIssues(
          in: definition,
          preferences: .init()
        ).isEmpty, valid)
    }
  }
  @Test("LUB-1002: Clock outline geometry boundaries") func clockOutlineGeometryBoundaries() {
    for count in 0...3 {
      for (num, den, valid): (Int32, UInt32, Bool) in [
        (0, 1, true), (1, 2, true), (Int32.max, 1, true),
        (-1, 1, false), (1, 0, false),
      ] {
        var definition = clockDefinition()
        editClock(&definition) {
          $0.outlines = Array(
            repeating: .with { $0.thickness = .with { $0.set(num: num, den: den) } }, count: count)
        }
        expectEqual(
          WorkspaceBundleValidatorV4.validationIssues(in: definition, preferences: .init()).isEmpty,
          (count <= 2 && (count == 0 || valid)))
      }
    }
  }

  private func clockDefinition() -> Ldtx_Workspace_V4_WorkspaceDefinitionV4 {
    .with {
      $0.videoComponents = [
        .with {
          $0.videoComponent = .clock(
            .with {
              $0.internalID = 1
              $0.displayName = "Clock"
              $0.fontSize = .with { $0.set(num: 48, den: 1) }
              $0.outlines = [.init(), .init()]
            })
        }
      ]
    }
  }

  private var clockColorTargets:
    [(String, WritableKeyPath<Ldtx_Workspace_V4_ClockComponent, Ldtx_Workspace_V4_Color?>)]
  {
    [
      ("foreground_extended_srgb_color", \.foregroundExtendedSrgbColor),
      ("outlines[0].extended_srgb_color", \.outlines[0].extendedSrgbColor),
      ("outlines[1].extended_srgb_color", \.outlines[1].extendedSrgbColor),
    ]
  }

  @Test(
    "LUB-1002: Clock rejects nonfinite color channels",
    arguments: [Float.nan, .infinity, -.infinity])
  func clockRejectsNonfiniteColorChannels(_ value: Float) throws {
    let channels: [(String, WritableKeyPath<Ldtx_Workspace_V4_Color, Float?>)] = [
      ("red", \.red), ("green", \.green), ("blue", \.blue), ("alpha", \.alpha),
    ]
    for (target, colorKey) in clockColorTargets {
      for (channel, channelKey) in channels {
        var definition = clockDefinition()
        editClock(&definition) { $0[keyPath: colorKey] = .with { $0[keyPath: channelKey] = value } }
        let bytes = try definition.serializedData()
        let issues = WorkspaceBundleValidatorV4.validationIssues(
          in: definition, preferences: .init())
        expectEqual(issues.count, 1)
        expectEqual(issues.first?.error, .invalidColor)
        expectEqual(issues.first?.entityID, 1)
        expectEqual(
          issues.first?.path, "definition.video_components[0].clock." + target + "." + channel)
        #expect(throws: WorkspaceV4ValidationError.self) {
          try WorkspaceBundleValidatorV4.validate(definition)
        }
        try expectEqual(definition.serializedData(), bytes)
      }
    }
  }

  @Test("LUB-1002: Clock rejects out of range alpha", arguments: [Float(-0.01), 1.01])
  func clockRejectsOutOfRangeAlpha(_ alpha: Float) {
    for (target, key) in clockColorTargets {
      var definition = clockDefinition()
      editClock(&definition) { $0[keyPath: key] = .with { $0.alpha = alpha } }
      let issues = WorkspaceBundleValidatorV4.validationIssues(in: definition, preferences: .init())
      expectEqual(issues.count, 1)
      expectEqual(issues.first?.error, .invalidColor)
      expectEqual(issues.first?.entityID, 1)
      expectEqual(issues.first?.path, "definition.video_components[0].clock." + target + ".alpha")
    }
  }

  @Test("LUB-1002: Clock accepts extended RGB and alpha boundaries", arguments: [Float(0), 0.5, 1])
  func clockAcceptsExtendedRGBAndAlphaBoundaries(_ alpha: Float) throws {
    var definition = clockDefinition()
    for (_, key) in clockColorTargets {
      editClock(&definition) {
        $0[keyPath: key] = .with {
          $0.red = -0.25
          $0.green = 1.5
          $0.blue = .greatestFiniteMagnitude
          $0.alpha = alpha
        }
      }
    }
    let bytes = try definition.serializedData()
    try WorkspaceBundleValidatorV4.validate(definition)
    try expectEqual(definition.serializedData(), bytes)
  }

  @Test("LUB-1002: Clock accepts absent and ordinary colors without changing presence")
  func clockAcceptsAbsentAndOrdinaryColorsWithoutChangingPresence() throws {
    var definition = clockDefinition()
    let clock = clock(in: definition)
    expectTrue((clock.foregroundExtendedSrgbColor == nil))
    expectTrue(clock.foregroundExtendedSrgbColor == nil)
    expectTrue(clock.outlines.allSatisfy { ($0.extendedSrgbColor == nil) })
    let bytes = try definition.serializedData()
    try WorkspaceBundleValidatorV4.validate(definition)
    try expectEqual(definition.serializedData(), bytes)
    for (_, key) in clockColorTargets {
      editClock(&definition) {
        $0[keyPath: key] = .with {
          $0.red = 0
          $0.green = 0.5
          $0.blue = 1
          $0.alpha = 1
        }
      }
    }
    try WorkspaceBundleValidatorV4.validate(definition)
  }

  @Test("LUB-1002: Clock collects every color issue alongside geometry issues")
  func clockCollectsEveryColorIssueAlongsideGeometryIssues() {
    var definition = clockDefinition()
    editClock(&definition) { $0.foregroundExtendedSrgbColor = .with { $0.red = .nan } }
    editClock(&definition) { $0.fontSize = .with { $0.set(num: 0, den: 1) } }
    editClock(&definition) { $0.outlines.append(.init()) }
    editClock(&definition) { $0.outlines[0].thickness = .with { $0.set(num: 1, den: 0) } }
    editClock(&definition) { $0.outlines[1].thickness = .with { $0.set(num: -1, den: 1) } }
    for index in 0..<3 {
      editClock(&definition) { $0.outlines[index].extendedSrgbColor = .with { $0.alpha = 2 } }
    }
    let issues = WorkspaceBundleValidatorV4.validationIssues(in: definition, preferences: .init())
    expectEqual(
      issues.map(\.path),
      [
        "foreground_extended_srgb_color.red", "font_size", "outlines",
        "outlines[0].extended_srgb_color.alpha", "outlines[0].thickness.den",
        "outlines[1].extended_srgb_color.alpha", "outlines[1].thickness",
        "outlines[2].extended_srgb_color.alpha",
      ].map { "definition.video_components[0].clock." + $0 })
    expectEqual(
      issues.map(\.error),
      [
        .invalidColor, .invalidClockGeometry, .invalidClockGeometry,
        .invalidColor, .invalidRational, .invalidColor, .invalidClockGeometry, .invalidColor,
      ])
    expectTrue(issues.allSatisfy { $0.entityID == 1 })
  }

  @Test("LUB-1002: Clock accepts large nonnegative outline thickness")
  func clockAcceptsLargeNonnegativeOutlineThickness() throws {
    var definition = clockDefinition()
    editClock(&definition) { $0.outlines[1].thickness = .with { $0.set(num: .max, den: 1) } }
    try WorkspaceBundleValidatorV4.validate(definition)
  }

  @Test(
    "LUB-1002: Validate the input and language of a Live Transcription Vision",
    arguments: [
      (Int64?(2), "ja-JP", WorkspaceV4IntegrityError?.none),
      (nil, "ja-JP", .missingVisionAudioInputDevice),
      (99, "ja-JP", .missingTranscriptionAudioInputDevice(99)),
      (2, "", .missingTranscriptionLocale),
    ])
  func validatesLiveTranscriptionVision(
    input: Int64?, locale: String, expected: WorkspaceV4IntegrityError?
  ) {
    let bundle = WorkspaceV4Bundle(
      definition: .with {
        $0.audioDevices = [
          .with {
            $0.internalID = 2
            $0.displayName = "Mic"
          }
        ]
        $0.visions = [
          .with {
            $0.vision = .liveTranscriptionVision(
              .with {
                $0.internalID = 3
                $0.displayName = "Transcript"
                $0.audioInputDeviceInternalIDIfPresent = input
                $0.locale = locale
              })
          }
        ]
      }, preferences: .init())
    let issues = WorkspaceBundleValidatorV4.validationIssues(in: bundle).filter {
      $0.path.hasPrefix("definition.visions[0].live_transcription_vision")
    }
    expectTrue(issues.map(\.error) == (expected.map { [$0] } ?? []))
    expectTrue(issues.allSatisfy { $0.entityID == 3 })
  }

  @Test("LUB-1002: Rejects generated overlays as OCR inputs")
  func rejectsGeneratedOverlaysAsOCRInputs() {
    var bundle = WorkspaceV4Bundle(
      definition: .with {
        $0.visions = [
          .with {
            $0.vision = .ocrVision(
              .with {
                $0.internalID = 3
                $0.videoComponentInternalID = 1
              })
          }
        ]
      }, preferences: .init())
    let unsupported: [Ldtx_Workspace_V4_VideoComponentWrapper] = [
      .with { $0.videoComponent = .dynamicText(.with { $0.internalID = 1 }) },
      .with { $0.videoComponent = .clock(.with { $0.internalID = 1 }) },
      .with { $0.videoComponent = .solidColorFill(.with { $0.internalID = 1 }) },
      .with { $0.videoComponent = .testPattern(.with { $0.internalID = 1 }) },
      .with { $0.videoComponent = .webWidget(.with { $0.internalID = 1 }) },
    ]
    for component in unsupported {
      bundle.definition.videoComponents = [component]
      expectTrue(
        WorkspaceBundleValidatorV4.validationIssues(in: bundle).contains {
          $0.error == .unsupportedVisionInput
            && $0.path == "definition.visions[0].ocr_vision.video_component_internal_id"
        })
    }
    bundle.definition.videoComponents = [
      .with {
        $0.videoComponent = .vfxSource(
          .with {
            $0.internalID = 1
            $0.deviceWidth = 1920
            $0.deviceHeight = 1080
          })
      }
    ]
    expectTrue(
      !WorkspaceBundleValidatorV4.validationIssues(in: bundle).contains {
        $0.error == .unsupportedVisionInput
      })
  }

  @Test("LUB-1002: Validates opaque rich text presence without interpreting contents")
  func validatesOpaqueRichTextPresenceWithoutInterpretingContents() throws {
    var bundle = WorkspaceV4Bundle(
      definition: .with {
        $0.videoComponents = [
          .with {
            $0.videoComponent = .dynamicText(
              .with {
                $0.internalID = 7
                $0.displayName = "Text"
                $0.width = .with { $0.set(num: 1, den: 2) }
                $0.height = .with { $0.set(num: 1, den: 10) }
                $0.rtfdDocument = Data("opaque RTFD".utf8)
              })
          }
        ]
      }, preferences: .init())
    expectTrue(
      !WorkspaceBundleValidatorV4.validationIssues(in: bundle).contains {
        $0.error == .invalidVariableMacro
      })
    guard case .dynamicText(var text) = bundle.definition.videoComponents[0].videoComponent else {
      Issue.record("Expected text")
      return
    }
    text.rtfdDocument = Data()
    bundle.definition.videoComponents[0].videoComponent = .dynamicText(text)
    expectTrue(
      WorkspaceBundleValidatorV4.validationIssues(in: bundle).contains {
        $0.error == .invalidVariableMacro
      })
    text.rtfdDocument = Data([1])
    bundle.definition.videoComponents[0].videoComponent = .dynamicText(text)
    expectTrue(
      !WorkspaceBundleValidatorV4.validationIssues(in: bundle).contains {
        $0.error == .invalidVariableMacro
      })
  }

  @Test("LUB-1002: Dynamic text round trips and validates geometry")
  func dynamicTextRoundTripsAndValidatesGeometry() throws {
    let wrapper = Ldtx_Workspace_V4_VideoComponentWrapper.with {
      $0.videoComponent = .dynamicText(
        .with {
          $0.internalID = 7
          $0.displayName = "Result"
          $0.rtfdDocument = Data([1, 2, 3])
          $0.width = .with { $0.set(num: 1, den: 2) }
          $0.height = .with { $0.set(num: 1, den: 10) }
        })
    }
    try expectEqual(
      Ldtx_Workspace_V4_VideoComponentWrapper(serializedBytes: wrapper.serializedData()), wrapper)
    var bundle = WorkspaceV4Bundle(
      definition: .with { $0.videoComponents = [wrapper] }, preferences: .init())
    expectTrue(
      !WorkspaceBundleValidatorV4.validationIssues(in: bundle).contains {
        $0.error == .invalidDynamicTextGeometry
      })
    guard case .dynamicText(var text) = bundle.definition.videoComponents[0].videoComponent else {
      Issue.record("Expected text")
      return
    }
    text.width = .with { $0.set(num: 0, den: 1) }
    bundle.definition.videoComponents[0].videoComponent = .dynamicText(text)
    expectTrue(
      WorkspaceBundleValidatorV4.validationIssues(in: bundle).contains {
        $0.error == .invalidDynamicTextGeometry
          && $0.path == "definition.video_components[0].dynamic_text.width"
      })
    text.width = .with { $0.set(num: 1, den: 0) }
    bundle.definition.videoComponents[0].videoComponent = .dynamicText(text)
    expectTrue(
      WorkspaceBundleValidatorV4.validationIssues(in: bundle).contains {
        $0.error == .invalidRational
      })
  }

  private func webWidgetIssues(
    _ edit: (inout Ldtx_Workspace_V4_WebWidgetComponent) -> Void
  ) -> [WorkspaceV4ValidationIssue] {
    var widget = Ldtx_Workspace_V4_WebWidgetComponent.with {
      $0.internalID = 7
      $0.displayName = "Widget"
      $0.url = "https://example.com/widget"
      $0.viewportWidth = 1920
      $0.viewportHeight = 1080
    }
    edit(&widget)
    let bundle = WorkspaceV4Bundle(
      definition: .with {
        $0.videoComponents = [.with { $0.videoComponent = .webWidget(widget) }]
      }, preferences: .init())
    return WorkspaceBundleValidatorV4.validationIssues(in: bundle)
  }

  @Test("LUB-1002: Web Widget round trips with explicit presence")
  func webWidgetRoundTripsWithExplicitPresence() throws {
    let wrapper = Ldtx_Workspace_V4_VideoComponentWrapper.with {
      $0.videoComponent = .webWidget(
        .with {
          $0.internalID = 7
          $0.displayName = "Widget"
          $0.url = "https://example.com/widget?id=1"
          $0.viewportWidth = 800
          $0.viewportHeight = 600
        })
    }
    let decoded = try Ldtx_Workspace_V4_VideoComponentWrapper(
      serializedBytes: wrapper.serializedData())
    expectEqual(decoded, wrapper)
    guard case .webWidget(let widget) = decoded.videoComponent else {
      Issue.record("Expected web widget")
      return
    }
    expectTrue(widget.frameRate == nil)
    expectTrue(widget.loopbackFetchAccess == nil)
    expectEqual(widget.loopbackFetchPorts, [])
    expectEqual(decoded.internalID, 7)
    expectEqual(decoded.displayName, "Widget")
    expectTrue(!decoded.canBeVisionInput)
    expectTrue(decoded.renderingSize == nil)
  }

  @Test(
    "LUB-1002: Web Widget URLs must be absolute https or http URLs with a host",
    arguments: [
      ("https://example.com/widget", true),
      ("http://example.com", true),
      ("HTTPS://EXAMPLE.COM/a", true),
      ("http://127.0.0.1:8080/overlay.html", true),
      (nil, false),
      ("", false),
      ("ftp://example.com/widget", false),
      ("file:///Users/example/widget.html", false),
      ("/widget.html", false),
      ("example.com/widget", false),
      ("https://", false),
      ("javascript:alert(1)", false),
    ] as [(String?, Bool)])
  func webWidgetURLsMustBeAbsoluteHttpsOrHttpURLsWithAHost(url: String?, valid: Bool) {
    let issues = webWidgetIssues { $0.url = url }
    expectEqual(
      issues.contains {
        $0.error == .invalidWebWidgetURL
          && $0.path == "definition.video_components[0].web_widget.url" && $0.entityID == 7
      }, !valid)
  }

  @Test(
    "LUB-1002: Web Widget viewport stays within 1...4096 and the pixel budget",
    arguments: [
      (1920, 1080, true),
      (1, 1, true),
      (4096, 2048, true),
      (4096, 1, true),
      (1, 4096, true),
      (nil, 1080, false),
      (1920, nil, false),
      (0, 1080, false),
      (1920, 0, false),
      (4097, 1080, false),
      (1920, 4097, false),
      (4096, 2049, false),
      (4096, 4096, false),
    ] as [(UInt32?, UInt32?, Bool)])
  func webWidgetViewportStaysWithinRangeAndThePixelBudget(
    width: UInt32?, height: UInt32?, valid: Bool
  ) {
    let issues = webWidgetIssues {
      $0.viewportWidth = width
      $0.viewportHeight = height
    }
    expectEqual(issues.contains { $0.error == .invalidWebWidgetGeometry }, !valid)
    expectTrue(issues.allSatisfy { $0.error == .invalidWebWidgetGeometry })
  }

  @Test("LUB-1002: Web Widget geometry issues name the offending field")
  func webWidgetGeometryIssuesNameTheOffendingField() {
    let path = "definition.video_components[0].web_widget"
    expectEqual(webWidgetIssues { $0.viewportWidth = 0 }.map(\.path), [path + ".viewport_width"])
    expectEqual(
      webWidgetIssues { $0.viewportHeight = nil }.map(\.path), [path + ".viewport_height"])
    expectEqual(
      webWidgetIssues {
        $0.viewportWidth = 4096
        $0.viewportHeight = 4096
      }.map(\.path), [path])
  }

  @Test(
    "LUB-1002: Web Widget frame rate is absent or within 1...60",
    arguments: [
      (nil, true), (1, true), (30, true), (60, true), (0, false), (61, false),
    ] as [(UInt32?, Bool)])
  func webWidgetFrameRateIsAbsentOrWithinRange(frameRate: UInt32?, valid: Bool) {
    let issues = webWidgetIssues { $0.frameRate = frameRate }
    expectEqual(
      issues.contains {
        $0.error == .invalidWebWidgetFrameRate
          && $0.path == "definition.video_components[0].web_widget.frame_rate"
      }, !valid)
    expectEqual(issues.isEmpty, valid)
  }

  @Test("LUB-1002: Web Widget loopback access round trips")
  func webWidgetLoopbackAccessRoundTrips() throws {
    let widget = Ldtx_Workspace_V4_WebWidgetComponent.with {
      $0.internalID = 7
      $0.loopbackFetchAccess = .listedPorts
      $0.loopbackFetchPorts = [50021, 8080]
    }
    let decoded = try Ldtx_Workspace_V4_WebWidgetComponent(
      serializedBytes: widget.serializedData())
    expectEqual(decoded, widget)
  }

  @Test(
    "LUB-1002: Web Widget loopback access is a known mode with distinct ports in 1...65535",
    arguments: [
      (nil, [], true), (.denied, [], true), (.listedPorts, [50021, 80], true),
      (.allPorts, [50021], true), (.unrecognized(9), [], false), (.listedPorts, [0], false),
      (.listedPorts, [65536], false), (.listedPorts, [8080, 8080], false),
    ] as [(Ldtx_Workspace_V4_WebWidgetLoopbackFetchAccess?, [UInt32], Bool)])
  func webWidgetLoopbackAccessIsValidated(
    access: Ldtx_Workspace_V4_WebWidgetLoopbackFetchAccess?, ports: [UInt32], valid: Bool
  ) {
    let issues = webWidgetIssues {
      $0.loopbackFetchAccess = access
      $0.loopbackFetchPorts = ports
    }
    expectTrue(issues.allSatisfy { $0.error == .invalidWebWidgetLoopbackFetch })
    expectEqual(issues.isEmpty, valid)
  }

  @Test("LUB-1002: Channel gains use the supported decibel range")
  func channelGainsUseTheSupportedDecibelRange() throws {
    let definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4.with {
      $0.displayName = "Test"
      $0.audioDevices = [
        .with {
          $0.internalID = 1
          $0.displayName = "Microphone"
        }
      ]
    }
    var bundle = WorkspaceV4Bundle(definition: definition, preferences: .init())
    for (numerator, valid): (Int32, Bool) in [
      (-801, false), (-800, true),
      (0, true), (200, true), (201, false), (1000, false),
    ] {
      bundle.preferences.audioChannelGainsDecibels[1, default: .init()].set(num: numerator, den: 10)
      let bytes = try bundle.preferences.serializedData()
      let issues = WorkspaceBundleValidatorV4.validationIssues(in: bundle)
      expectEqual(issues.contains { $0.error == .invalidAudioChannelGain }, !valid)
      if !valid {
        expectTrue(
          issues.contains {
            $0.error == .invalidAudioChannelGain
              && $0.path == "preferences.audio_channel_gains_decibels[1]"
          })
      }
      try expectEqual(bundle.preferences.serializedData(), bytes)
    }
  }

  @Test("LUB-1002: ROI defaults use input pixels without mutating stored presence")
  func roiDefaultsUseInputPixelsWithoutMutatingStoredPresence() throws {
    var roi = Ldtx_Workspace_V4_VisionRegionOfInterest()
    let full = try roi.resolved(inputSize: (1920, 1080))
    expectTrue(full.x?.num == 0 && full.x?.den == 1920)
    expectTrue(full.y?.num == 0 && full.y?.den == 1080)
    expectTrue(full.width?.num == 1920 && full.width?.den == 1920)
    expectTrue(full.height?.num == 1080 && full.height?.den == 1080)
    roi.width = .with { $0.set(num: 1, den: 2) }
    roi.width?.den = nil
    let bytes = try roi.serializedData()
    try expectEqual(roi.resolved(inputSize: (1920, 1080)).width?.double, 1.0 / 1920)
    try WorkspaceBundleValidatorV4.validateRegionOfInterest(roi, inputSize: (1920, 1080))
    try expectEqual(roi.serializedData(), bytes)
    roi.width?.num = nil
    roi.width?.den = 1920
    try expectEqual(roi.resolved(inputSize: (1920, 1080)).width?.double, 1)
    roi.width?.den = 0
    #expect(throws: WorkspaceV4ValidationError.self) {
      try WorkspaceBundleValidatorV4.validateRegionOfInterest(roi, inputSize: (1920, 1080))
    }
  }

  @Test("LUB-1002: Bundle validation uses referenced input size for absent ROI fields")
  func bundleValidationUsesReferencedInputSizeForAbsentRoiFields() throws {
    let definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4.with {
      $0.videoComponents = [
        .with {
          $0.videoComponent = .vfxSource(
            .with {
              $0.internalID = 1
              $0.displayName = "Camera"
              $0.deviceWidth = 1920
              $0.deviceHeight = 1080
            })
        }
      ]
      $0.visions = [
        .with {
          $0.vision = .ldtxSceneDetectorVision(
            .with {
              $0.internalID = 3
              $0.displayName = "Detector"
              $0.videoComponentInternalID = 1
              $0.regionOfInterest = .with {
                $0.width = .with { $0.num = 320 }
                $0.height = .with { $0.num = 180 }
              }
            })
        }
      ]
    }
    try WorkspaceBundleValidatorV4.validate(definition)
    guard case .ldtxSceneDetectorVision(let vision) = definition.visions[0].vision else {
      Issue.record("Expected detector")
      return
    }
    let roi = try require(vision.regionOfInterest)
    let resolved = try roi.resolved(inputSize: (1920, 1080))
    expectTrue(
      resolved.width?.double == 1.0 / 6
        && resolved.height?.double == 1.0 / 6)
    expectTrue((roi.width?.den == nil) && (roi.height?.den == nil))
  }

  @Test("LUB-1002: Reports missing layer at each referencing map")
  func reportsMissingLayerAtEachReferencingMap() {
    let definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4.with {
      $0.programs = [
        .with {
          $0.internalID = 1
          $0.displayName = "Program"
        }
      ]
    }
    var bundle = WorkspaceV4Bundle(definition: definition, preferences: .init())
    bundle.preferences.landscapeProgramPreferences[1, default: .init()].videoLayerHidden[3] = true
    bundle.preferences.landscapeProgramPreferences[1, default: .init()].videoLayerTransforms[5] =
      .init()
    bundle.preferences.landscapeProgramPreferences[1, default: .init()].videoLayerHidden[7] = true
    bundle.preferences.landscapeProgramPreferences[1, default: .init()].videoLayerTransforms[7] =
      .init()
    let paths = WorkspaceBundleValidatorV4.validationIssues(in: bundle).filter {
      if case .missingVideoLayer = $0.error { return true }
      return false
    }.map(\.path).sorted()
    expectEqual(
      paths,
      [
        "preferences.Landscape[1].video_layer_hidden[3]",
        "preferences.Landscape[1].video_layer_hidden[7]",
        "preferences.Landscape[1].video_layer_transforms[5]",
        "preferences.Landscape[1].video_layer_transforms[7]",
      ])
  }

  @Test("LUB-1002: Rejects unsupported and zero sized scene detector inputs")
  func rejectsUnsupportedAndZeroSizedSceneDetectorInputs() {
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.visions = [
      .with {
        $0.vision = .ldtxSceneDetectorVision(
          .with {
            $0.internalID = 3
            $0.displayName = "Detector"
            $0.videoComponentInternalID = 1
          })
      }
    ]
    definition.videoComponents = [
      .with {
        $0.videoComponent = .solidColorFill(
          .with {
            $0.internalID = 1
            $0.displayName = "Fill"
          })
      }
    ]
    var bundle = WorkspaceV4Bundle(definition: definition, preferences: .init())
    expectTrue(
      WorkspaceBundleValidatorV4.validationIssues(in: bundle).contains {
        $0.error == .unsupportedVisionInput
      })
    bundle.definition.videoComponents = [
      .with {
        $0.videoComponent = .vfxSource(
          .with {
            $0.internalID = 1
            $0.displayName = "Camera"
            $0.deviceWidth = 0
            $0.deviceHeight = 1080
          })
      }
    ]
    expectTrue(
      WorkspaceBundleValidatorV4.validationIssues(in: bundle).contains {
        $0.error == .invalidVisionInputSize
      })
    guard case .vfxSource(var source) = bundle.definition.videoComponents[0].videoComponent else {
      Issue.record("Expected source")
      return
    }
    source.deviceWidth = 1920
    bundle.definition.videoComponents[0].videoComponent = .vfxSource(source)
    expectTrue(
      !WorkspaceBundleValidatorV4.validationIssues(in: bundle).contains {
        $0.error == .invalidVisionInputSize
      })
  }

  @Test("LUB-1002: Rejects master volume outside supported range")
  func rejectsMasterVolumeOutsideSupportedRange() {
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.programs = [
      .with {
        $0.internalID = 1
        $0.displayName = "Program"
      }
    ]
    var bundle = WorkspaceV4Bundle(definition: definition, preferences: .init())
    for value in [Int32(-810), 201] {
      bundle.preferences.landscapeProgramPreferences[1, default: .init()]
        .audioMasterVolumeDecibels = .with { $0.set(num: value, den: 10) }
      expectTrue(
        WorkspaceBundleValidatorV4.validationIssues(in: bundle).contains {
          $0.error == .invalidMasterVolume
        })
    }
  }
  @Test("LUB-1002.9: Audio preferences may be keyed by a Web Widget")
  func acceptsWebWidgetAudioPreferences() throws {
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.programs = [
      .with {
        $0.internalID = 1
        $0.displayName = "Main"
      }
    ]
    definition.videoComponents = [
      .with {
        $0.videoComponent = .webWidget(
          .with {
            $0.internalID = 31
            $0.displayName = "Widget"
            $0.url = "https://example.com/widget"
            $0.viewportWidth = 320
            $0.viewportHeight = 180
            $0.capturesAudio = true
          })
      },
      .with {
        $0.videoComponent = .solidColorFill(
          .with {
            $0.internalID = 40
            $0.displayName = "Fill"
          })
      },
    ]
    var preferences = Ldtx_Workspace_V4_WorkspacePreferencesV4()
    for id: Int64 in [31, 40] {
      preferences.audioChannelGainsDecibels[id] = .with {
        $0.num = -6
        $0.den = 1
      }
    }
    preferences.landscapeProgramPreferences[1] = .with {
      $0.audioChannelMuted[31] = true
      $0.audioChannelMuted[40] = true
    }
    for id: Int64 in [31, 40] {
      preferences.audioChannelMuted[id] = true
      preferences.setAudioChannel(id, joins: false, mix: .vod)
    }
    let workspace = WorkspaceV4Bundle(definition: definition, preferences: preferences)
    var missing: [Int64] = []
    do {
      try WorkspaceBundleValidatorV4.validate(workspace)
    } catch let error as WorkspaceV4ValidationError {
      for diagnostic in error.diagnostics {
        if case .missingAudioInputDevice(let id) = diagnostic.error { missing.append(id) }
      }
    }
    #expect(missing == [40, 40, 40, 40])
  }

  @Test("LUB-1002: rejects a Workspace gain referencing a missing audio input")
  func rejectsDanglingAudioGain() throws {
    var preferences = Ldtx_Workspace_V4_WorkspacePreferencesV4()
    preferences.audioChannelGainsDecibels[99] = .with {
      $0.num = -6
      $0.den = 1
    }
    let workspace = WorkspaceV4Bundle(definition: .init(), preferences: preferences)
    #expect(
      performing: {
        try WorkspaceBundleValidatorV4.validate(workspace)
      },
      throws: {
        ($0 as? WorkspaceV4ValidationError)?.diagnostics.contains {
          $0.error == .missingAudioInputDevice(99)
        } == true
      })
  }

  @Test("LUB-1002: rejects a Program that references a missing video layer")
  func rejectsMissingVideoLayer() {
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    var program = Ldtx_Workspace_V4_ProgramDefinition()
    program.internalID = 1
    program.displayName = "Main"
    definition.programs = [program]

    #expect(
      performing: {
        try WorkspaceBundleValidatorV4.validate(
          WorkspaceV4Bundle(
            definition: definition,
            preferences: .with {
              $0.landscapeProgramPreferences[1] = .with { $0.videoLayerInternalIds = [99] }
            }))
      },
      throws: {
        ($0 as? WorkspaceV4ValidationError)?.diagnostics.contains {
          $0.error == .missingVideoLayer(99)
        } == true
      })
  }

  @Test("LUB-1002: allows an unassigned VFX Source")
  func allowsUnassignedVFXSource() throws {
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.videoComponents = [
      .with {
        $0.videoComponent = .vfxSource(
          .with {
            $0.internalID = 1
            $0.displayName = "Camera"
          })
      }
    ]
    try WorkspaceBundleValidatorV4.validate(definition)
  }

  @Test("LUB-1002: PTS master must reference a VFX Source")
  func rejectsNonVFXTimingMaster() {
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.videoComponents = [
      .with {
        $0.videoComponent = .testPattern(
          .with {
            $0.internalID = 1
            $0.displayName = "Pattern"
          })
      }
    ]
    definition.canvasConfiguration = .with { $0.ptsMasterVfxSourceInternalID = 1 }
    #expect(
      performing: {
        try WorkspaceBundleValidatorV4.validate(definition)
      },
      throws: {
        ($0 as? WorkspaceV4ValidationError)?.diagnostics.contains {
          $0.error == .missingVfxSource(1)
        } == true
      })
  }

  @Test("LUB-1002: rejects entity IDs reused across resource kinds")
  func rejectsCrossKindDuplicateInternalID() {
    var input = Ldtx_Workspace_V4_VideoComponentWrapper()
    input.videoComponent = .vfxSource(.with { $0.internalID = 1 })
    var program = Ldtx_Workspace_V4_ProgramDefinition()
    program.internalID = 1
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.videoComponents = [input]
    definition.programs = [program]

    #expect(
      performing: {
        try WorkspaceBundleValidatorV4.validate(definition)
      },
      throws: {
        ($0 as? WorkspaceV4ValidationError)?.diagnostics.contains {
          $0.error == .duplicateInternalID
        } == true
      })
  }

  @Test("LUB-1002: reports only internal ID issues for editing")
  func reportsOnlyInternalIDIssues() {
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.audioDevices = [
      .with { $0.internalID = 4 },
      .with { $0.displayName = "Microphone" },
    ]
    definition.programs = [.with { $0.internalID = 4 }]

    // The empty names are drafts that editing passes through, so they are not reported here.
    let issues = WorkspaceBundleValidatorV4.internalIDIssues(in: definition)
    #expect(
      issues.map(\.path) == [
        "definition.audio_devices[0].internal_id",
        "definition.audio_devices[1].internal_id",
        "definition.programs[0].internal_id",
      ])
    #expect(
      issues.map(\.error) == [.duplicateInternalID, .invalidInternalID, .duplicateInternalID])
  }

  @Test("LUB-1002: rejects an OCR Vision without a video component")
  func rejectsVisionWithMissingVideoInput() {
    var vision = Ldtx_Workspace_V4_OcrVision()
    vision.internalID = 2
    vision.videoComponentInternalID = 1
    var wrapper = Ldtx_Workspace_V4_VisionWrapper()
    wrapper.vision = .ocrVision(vision)
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.visions = [wrapper]

    #expect(
      performing: {
        try WorkspaceBundleValidatorV4.validate(definition)
      },
      throws: {
        ($0 as? WorkspaceV4ValidationError)?.diagnostics.contains {
          $0.error == .missingVideoComponent(1)
        } == true
      })
  }

  @Test("LUB-1002: rejects dangling program preferences in both maps")
  func rejectsDanglingProgramPreferences() {
    for target in [
      \Ldtx_Workspace_V4_WorkspacePreferencesV4.landscapeProgramPreferences,
      \Ldtx_Workspace_V4_WorkspacePreferencesV4.portraitProgramPreferences,
    ] {
      var preferences = Ldtx_Workspace_V4_WorkspacePreferencesV4()
      preferences[keyPath: target][99] = .init()
      let workspace = WorkspaceV4Bundle(
        definition: Ldtx_Workspace_V4_WorkspaceDefinitionV4(),
        preferences: preferences
      )

      #expect(
        performing: {
          try WorkspaceBundleValidatorV4.validate(workspace)
        },
        throws: {
          ($0 as? WorkspaceV4ValidationError)?.diagnostics.contains {
            $0.error == .missingProgram(99)
          } == true
        })
    }
  }

  @Test("LUB-1002: rejects an unsupported output profile")
  func rejectsUnsupportedOutputProfile() {
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.canvasConfiguration = .with { $0.landscapeProfileID = "custom-4k" }

    #expect(
      performing: {
        try WorkspaceBundleValidatorV4.validate(definition)
      },
      throws: {
        ($0 as? WorkspaceV4ValidationError)?.diagnostics.contains {
          $0.error == .unsupportedOutputProfile("custom-4k")
        } == true
      })
  }

  @Test(
    "LUB-1002: negative and zero entity IDs cannot be persisted", arguments: [Int64.min, -1, 0])
  func rejectsNonpositiveID(_ id: Int64) {
    let definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4.with {
      $0.programs = [.with { $0.internalID = id }]
    }
    #expect(
      performing: {
        try WorkspaceBundleValidatorV4.validate(definition)
      },
      throws: {
        ($0 as? WorkspaceV4ValidationError)?.diagnostics.contains { $0.error == .invalidInternalID }
          == true
      })
  }

  @Test("LUB-1002: negative references cannot be persisted")
  func rejectsNegativeReference() {
    let definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4.with {
      $0.programs = [
        .with {
          $0.internalID = 1
          $0.displayName = "Main"
        }
      ]
    }
    let preferences = Ldtx_Workspace_V4_WorkspacePreferencesV4.with {
      $0.landscapeProgramPreferences[1] = .with { $0.videoLayerInternalIds = [-1] }
    }
    #expect(
      performing: {
        try WorkspaceBundleValidatorV4.validate(
          WorkspaceV4Bundle(
            definition: definition, preferences: preferences))
      },
      throws: {
        ($0 as? WorkspaceV4ValidationError)?.diagnostics.contains {
          $0.error == .missingVideoLayer(-1)
        } == true
      })
  }

  @Test("LUB-1002: rejects duplicate video layers in one Program")
  func rejectsDuplicateVideoLayers() {
    var video = Ldtx_Workspace_V4_VfxSourceComponent()
    video.internalID = 1
    video.displayName = "Camera"
    var input = Ldtx_Workspace_V4_VideoComponentWrapper()
    input.videoComponent = .vfxSource(video)
    var program = Ldtx_Workspace_V4_ProgramDefinition()
    program.internalID = 2
    program.displayName = "Main"
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.videoComponents = [input]
    definition.programs = [program]

    #expect(
      performing: {
        try WorkspaceBundleValidatorV4.validate(
          WorkspaceV4Bundle(
            definition: definition,
            preferences: .with {
              $0.landscapeProgramPreferences[2] = .with { $0.videoLayerInternalIds = [1, 1] }
            }))
      },
      throws: {
        ($0 as? WorkspaceV4ValidationError)?.diagnostics.contains {
          $0.error == .duplicateVideoLayer(2)
        } == true
      })
  }
  @Test("LUB-1002: collects definition and preferences issues in both canvases")
  func collectsAllSaveIssues() {
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.audioDevices = [
      .with {
        $0.internalID = 1
        $0.displayName = "Main"
      }
    ]
    definition.programs = [
      .with {
        $0.internalID = 2
        $0.displayName = "Main"
      }
    ]
    definition.videoComponents = [
      .with {
        $0.videoComponent = .testPattern(
          .with {
            $0.internalID = 3
            $0.displayName = "Pattern"
          })
      }
    ]
    var preferences = Ldtx_Workspace_V4_WorkspacePreferencesV4()
    preferences.audioChannelGainsDecibels[99] = .with {
      $0.num = 0
      $0.den = 1
    }
    preferences.landscapeProgramPreferences[2, default: .init()].videoLayerTransforms[3] = .with {
      $0.leftInset = .with {
        $0.num = 11
        $0.den = 10
      }
    }
    preferences.portraitProgramPreferences[2, default: .init()].videoLayerTransforms[3] = .with {
      $0.bottomInset = .with {
        $0.num = -1
        $0.den = 1
      }
    }
    let issues = WorkspaceBundleValidatorV4.validationIssues(
      in: WorkspaceV4Bundle(definition: definition, preferences: preferences))
    expectEqual(issues.count, 5)
    expectEqual(
      issues.map { $0.error },
      [
        .duplicateDisplayName("Main"), .duplicateDisplayName("Main"), .missingAudioInputDevice(99),
        .invalidBasicTransform, .invalidBasicTransform,
      ])
    expectTrue(issues[3].path.contains("Landscape"))
    expectTrue(issues[4].path.contains("Portrait"))
  }

  @Test("LUB-1002: retained preferences reference existing components rather than membership")
  func allowsDetachedLayerPreferences() throws {
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.programs = [
      .with {
        $0.internalID = 1
        $0.displayName = "Main"
      }
    ]
    definition.videoComponents = [
      .with {
        $0.videoComponent = .testPattern(
          .with {
            $0.internalID = 2
            $0.displayName = "Pattern"
          })
      }
    ]
    var preferences = Ldtx_Workspace_V4_WorkspacePreferencesV4()
    preferences.landscapeProgramPreferences[1, default: .init()].videoLayerHidden[2] = true
    preferences.portraitProgramPreferences[1, default: .init()].videoLayerTransforms[2] = .with {
      $0.translationX = .with {
        $0.num = 1
        $0.den = 2
      }
      $0.scaleX = .with {
        $0.num = 2
        $0.den = 1
      }
    }
    try WorkspaceBundleValidatorV4.validate(
      WorkspaceV4Bundle(definition: definition, preferences: preferences))
    definition.videoComponents = []
    #expect(
      performing: {
        try WorkspaceBundleValidatorV4.validate(
          WorkspaceV4Bundle(definition: definition, preferences: preferences))
      },
      throws: {
        ($0 as? WorkspaceV4ValidationError)?.diagnostics.contains {
          $0.error == .missingVideoLayer(2)
        } == true
      })
  }

  @Test("LUB-1002: transform range validation preserves boundary and identity values")
  func validatesTransformRanges() throws {
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.programs = [
      .with {
        $0.internalID = 1
        $0.displayName = "Main"
      }
    ]
    definition.videoComponents = [
      .with {
        $0.videoComponent = .testPattern(
          .with {
            $0.internalID = 2
            $0.displayName = "Pattern"
          })
      }
    ]
    let cases: [(Ldtx_Workspace_V4_BasicTransform, Bool)] = [
      (.init(), true),
      (
        .with {
          $0.translationX = .with {
            $0.num = 1
            $0.den = 1
          }
          $0.translationY = .with {
            $0.num = 1
            $0.den = 1
          }
          $0.scaleX = .with {
            $0.num = 2
            $0.den = 1
          }
        }, true
      ),
      (
        .with {
          $0.translationX = .with {
            $0.num = 11
            $0.den = 10
          }
        }, true
      ),
      (
        .with {
          $0.translationY = .with {
            $0.num = -1
            $0.den = 10
          }
        }, true
      ),
      (
        .with {
          $0.scaleX = .with {
            $0.num = -1
            $0.den = 1
          }
        }, true
      ),
      (
        .with {
          $0.topInset = .with {
            $0.num = 11
            $0.den = 10
          }
        }, false
      ),
    ]
    for (transform, valid) in cases {
      var preferences = Ldtx_Workspace_V4_WorkspacePreferencesV4()
      preferences.landscapeProgramPreferences[1, default: .init()].videoLayerTransforms[2] =
        transform
      let workspace = WorkspaceV4Bundle(definition: definition, preferences: preferences)
      if valid {
        try WorkspaceBundleValidatorV4.validate(workspace)
      } else {
        #expect(
          performing: {
            try WorkspaceBundleValidatorV4.validate(workspace)
          },
          throws: {
            ($0 as? WorkspaceV4ValidationError)?.diagnostics.contains {
              $0.error == .invalidBasicTransform
            } == true
          })
      }
    }
  }

  @Test("LUB-1002: extended sRGB allowsRGB outside the unit interval but constrains alpha")
  func validatesExtendedSRGBComponents() throws {
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4.with {
      $0.videoComponents = [
        .with {
          $0.videoComponent = .solidColorFill(
            .with {
              $0.internalID = 1
              $0.displayName = "Fill"
              $0.extendedSrgbColor = .with {
                $0.red = -0.25
                $0.green = 1.5
                $0.blue = 0
                $0.alpha = 0.8
              }
            })
        }
      ]
    }
    let bytes = try definition.serializedData()
    try WorkspaceBundleValidatorV4.validate(definition)
    try expectEqual(definition.serializedData(), bytes)
    guard case .solidColorFill(var fill) = definition.videoComponents[0].videoComponent else {
      Issue.record("Expected fill")
      return
    }
    fill.extendedSrgbColor?.alpha = 1.5
    definition.videoComponents[0].videoComponent = .solidColorFill(fill)
    #expect(
      performing: {
        try WorkspaceBundleValidatorV4.validate(definition)
      },
      throws: {
        ($0 as? WorkspaceV4ValidationError)?.diagnostics.contains { $0.error == .invalidColor }
          == true
      })
  }

}
