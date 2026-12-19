// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0
import AppKit
import LDTXCorelibs
import LDTXRichText
import LDTXWorkspaceAppletModel
@testable import LDTXWorkspaceAppletService
@testable import LDTXWorkspaceAppletUI
import Testing

@MainActor @Suite(.tags(.medium)) struct WorkspaceRichTextIntegrationTestSuite {
  @Test("LUB-1005: Dynamic text projects attributed variable values")
  func dynamicTextProjectsAttributedVariableValues() throws {
    let content = NSMutableAttributedString(
      string: "結果：",
      attributes: [.font: NSFont.boldSystemFont(ofSize: 24), .foregroundColor: NSColor.red])
    content.append(
      NSAttributedString(
        attachment: try LDTXVariableReference(id: "11", sel: "text", body: "ignored()").attachment()
      ))
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.visions = [.with { $0.vision = .ocrVision(.with { $0.internalID = 11 }) }]
    definition.videoComponents = [
      .with {
        $0.videoComponent = .dynamicText(
          .with {
            $0.internalID = 2
            $0.width = .with { $0.set(num: 1, den: 2) }
            $0.height = .with { $0.set(num: 1, den: 10) }
            $0.rtfdDocument = try! LDTXRichTextDocument(content).rtfd
          })
      }
    ]
    let original = definition
    let values = [LDTXVariableKey(visionID: 11, item: .text): "勝利 <b>literal</b>"]
    let components = WorkspaceV4RenderGraph.componentsByInternalID(
      definition, variableStore: values)
    guard case .textOverlay(let overlay) = components[2] else {
      Issue.record("Missing text overlay")
      return
    }
    let resolved = try LDTXRichTextDocument(rtfd: require(overlay.resolvedRTFD))
    try expectEqual(resolved.attributedString().string, "結果：勝利 <b>literal</b>")
    expectEqual(definition, original)
    expectEqual(definition.videoComponents[0].canBeVisionInput, false)
    try definition.validateRichTextDocuments()
    guard case .dynamicText(var text) = definition.videoComponents[0].videoComponent else {
      Issue.record("Missing dynamic text")
      return
    }
    text.rtfdDocument = Data("<macro/>".utf8)
    definition.videoComponents[0].videoComponent = .dynamicText(text)
    #expect(throws: (any Error).self) { try definition.validateRichTextDocuments() }
  }

  @Test("LUB-1005: Dynamic Text variables must name an item of an existing Vision")
  func dynamicTextVariablesMustNameAnExistingVisionItem() throws {
    func definition(visionID: Int64, sel: String) throws -> Ldtx_Workspace_V4_WorkspaceDefinitionV4
    {
      let content = NSAttributedString(
        attachment: try LDTXVariableReference(id: "11", sel: sel).attachment())
      return .with {
        $0.visions = [.with { $0.vision = .ocrVision(.with { $0.internalID = visionID }) }]
        $0.videoComponents = [
          .with {
            $0.videoComponent = .dynamicText(
              .with {
                $0.internalID = 2
                $0.rtfdDocument = try! LDTXRichTextDocument(content).rtfd
              })
          }
        ]
      }
    }
    try definition(visionID: 11, sel: "text").validateRichTextDocuments()
    #expect(throws: WorkspaceRichTextUnknownVariableError(key: .init(id: "11", sel: "text"))) {
      try definition(visionID: 12, sel: "text").validateRichTextDocuments()
    }
    #expect(throws: WorkspaceRichTextUnknownVariableError(key: .init(id: "11", sel: "label"))) {
      try definition(visionID: 11, sel: "label").validateRichTextDocuments()
    }
  }

  @Test("Dynamic Text variables follow their Vision to sub number 1")
  func dynamicTextVariablesFollowTheirVisionToSubNumberOne() throws {
    let milliseconds: Int64 = 1_800_000_000_000
    let legacyVision = LdtxInternalID.make(milliseconds: milliseconds, sub: 5)
    let vision = LdtxInternalID.entityID(of: legacyVision)
    let unknown = LdtxInternalID.make(milliseconds: milliseconds + 1, sub: 7)
    let content = NSMutableAttributedString(string: "OCR: ")
    for id in [legacyVision, vision, unknown] {
      content.append(
        NSAttributedString(
          attachment: try LDTXVariableReference(id: String(id), sel: "text", body: "b")
            .attachment()))
    }
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4.with {
      $0.visions = [.with { $0.vision = .ocrVision(.with { $0.internalID = vision }) }]
      $0.videoComponents = [
        .with {
          $0.videoComponent = .dynamicText(
            .with {
              $0.internalID = LdtxInternalID.make(milliseconds: milliseconds + 2)
              $0.rtfdDocument = try! LDTXRichTextDocument(content).rtfd
            })
        }
      ]
    }
    try definition.normalizeRichTextVariableIDs()
    guard case .dynamicText(let text) = definition.videoComponents[0].videoComponent else {
      Issue.record("Missing dynamic text")
      return
    }
    let document = try LDTXRichTextDocument(rtfd: require(text.rtfdDocument))
    var ids: [String] = []
    _ = try document.expanded { reference in
      ids.append(reference.id)
      expectEqual(reference.body, "b")
      return ""
    }
    expectEqual(ids.sorted(), [String(vision), String(vision), String(unknown)].sorted())
    let unchanged = definition
    try definition.normalizeRichTextVariableIDs()
    expectEqual(definition, unchanged)
  }

  @Test("LUB-1005: New dynamic text contains valid RTFD and bundle preserves bytes")
  func newDynamicTextContainsValidRTFDAndBundlePreservesBytes() throws {
    let component = try WorkspaceResourceFactory.makeDynamicText(id: 33, name: "Text")
    guard case .dynamicText(let text) = component.videoComponent else {
      Issue.record("Missing dynamic text")
      return
    }
    let document = try LDTXRichTextDocument(rtfd: require(text.rtfdDocument))
    try expectEqual(document.attributedString().string, "Dynamic Text")
    let workspace = WorkspaceV4Bundle(
      definition: .with { $0.videoComponents = [component] }, preferences: .init())
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".ldtxworkspace")
    defer { try? FileManager.default.removeItem(at: url) }
    try WorkspaceBundleWriterV4().write(workspace, to: url)
    let restored = try WorkspaceBundleReaderV4(at: url).read()
    guard
      case .dynamicText(let restoredText) = restored.definition.videoComponents[0].videoComponent
    else {
      Issue.record("Missing restored dynamic text")
      return
    }
    expectEqual(restoredText.rtfdDocument, document.rtfd)
    try restored.definition.validateRichTextDocuments()
  }
}
