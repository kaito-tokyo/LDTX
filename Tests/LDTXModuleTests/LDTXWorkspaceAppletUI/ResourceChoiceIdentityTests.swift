// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
@testable import LDTXWorkspaceAppletUI
import Testing

@Suite("Resource choice identity", .tags(.easy))
@MainActor
struct ResourceChoiceIdentityUnitTestSuite {
  @Test("LUB-1048: PTS master choices key VFX Sources by checked internal ID")
  func ptsMasterChoicesKeyByCheckedInternalID() {
    var missing = WorkspaceResourceFactory.makeVFXSource(id: 0, name: "Missing")
    if case .vfxSource(var component) = missing.videoComponent {
      component.internalID = nil
      missing.videoComponent = .vfxSource(component)
    }
    let components = [
      WorkspaceResourceFactory.makeVFXSource(id: 22, name: "Camera"),
      WorkspaceResourceFactory.makeClock(id: 33, name: "Clock"),
      missing,
      WorkspaceResourceFactory.makeVFXSource(id: 11, name: "Screen"),
    ]
    var reported: [Int] = []
    let choices = WorkspaceCanvasInspector.ptsMasterCandidates(components) {
      reported.append($0)
    }
    // Workspace order is kept, other kinds are not offered, and a component without an ID is
    // reported by its position among all Video Components and left out.
    expectEqual(choices.map(\.id), [22, 11])
    expectEqual(choices.map(\.definition.displayName), ["Camera", "Screen"])
    expectEqual(reported, [2])
  }

  @Test("LUB-1048: Live Transcription inputs key devices by checked internal ID")
  func liveTranscriptionInputsKeyByCheckedInternalID() {
    var missing = WorkspaceResourceFactory.makeAudioInput(id: 0, name: "Missing")
    missing.internalID = nil
    let devices = [
      missing,
      WorkspaceResourceFactory.makeAudioInput(id: 44, name: "Microphone"),
    ]
    var reported: [Int] = []
    let choices = LiveTranscriptionAudioInputDropdown.choices(devices) { reported.append($0) }
    expectEqual(choices.map(\.id), [44])
    expectEqual(choices.map(\.definition.displayName), ["Microphone"])
    expectEqual(reported, [0])
  }
}
