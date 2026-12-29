// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import AppKit
import LDTXBackgroundSegmentation
import LDTXCorelibs
import LDTXDeviceRegistry
import LDTXProgramRuntime
import LDTXRTMPS
import LDTXTaskQueue
@testable import LDTXWorkspaceAppletController
import LDTXWorkspaceAppletModel
@testable import LDTXWorkspaceAppletUI
import Observation
import Security
import SwiftUI
import Testing
import os

extension AppUIComponentTestSuite.Shard2 {
  @Suite("keep-window-controls-local", .serialized)
  @MainActor
  struct WorkspaceWindowControlsIntegrationTestSuite {
    @Test("LUB-1066: A missing stream key stays assigned until another choice")
    func missingStreamKeyStaysAssigned() throws {
      let suite = "StreamKeyAssignment.\(UUID())"
      let defaults = try require(UserDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let data = WorkspaceAppletData(
        userDefaults: defaults,
        streamKeyKeychainOperations: .init(
          copyMatching: { _, _ in errSecItemNotFound }, add: { _, _ in errSecSuccess },
          update: { _, _ in errSecItemNotFound }, delete: { _ in errSecItemNotFound }))
      var assignment: String? = "restored"
      let assigned = Binding<String?>(get: { assignment }, set: { assignment = $0 })
      let inspector = WorkspaceOutputInspector(
        outputSettings: .constant(.init()), canvasConfiguration: .constant(.init()),
        externalID: UUID(),
        isOutputActive: false, appletData: data, reportError: { _ in })
      _ = inspector.body
      expectEqual(assignment, "restored")
      #expect(throws: WorkspaceSelectionError.self) {
        try inspector.selectStreamKey("missing", assignment: assigned)
      }
      expectEqual(assignment, "restored")
      try inspector.selectStreamKey(nil, assignment: assigned)
      expectTrue(assignment == nil)
    }

    @Test("LUB-1066: Hosted stream key dropdowns keep saved assignments while candidates load")
    func hostedStreamKeyDropdownsKeepAssignments() async throws {
      let suite = "StreamKeyDropdown.\(UUID())"
      let defaults = try require(UserDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let stored = OSAllocatedUnfairLock<Data?>(initialState: nil)
      let data = WorkspaceAppletData(
        userDefaults: defaults,
        streamKeyKeychainOperations: .init(
          copyMatching: { _, result in
            guard let data = stored.withLock({ $0 }) else { return errSecItemNotFound }
            result?.pointee = data as CFData
            return errSecSuccess
          },
          add: { _, _ in errSecSuccess }, update: { _, _ in errSecSuccess },
          delete: { _ in errSecItemNotFound }))
      let externalID = UUID()
      data.landscapeYouTubeLiveStreamIDs[externalID] = "main"
      data.portraitYouTubeLiveStreamIDs[externalID] = "deleted"
      var errors: [String] = []
      var settings = Ldtx_Workspace_V4_WorkspaceOutputSettingsV4()
      // The inspector shows the YouTube section only when YouTube is the streaming choice.
      settings.youtubeEnabled = true
      settings.youtubeSettings = .with { $0.ingestMode = .dualRtmps }
      let hosting = NSHostingView(
        rootView: WorkspaceOutputInspector(
          outputSettings: .constant(settings), canvasConfiguration: .constant(.init()),
          externalID: externalID, isOutputActive: false,
          appletData: data, reportError: { errors.append($0.localizedDescription) }
        )
        .frame(width: 480, height: 800))
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 480, height: 800),
        styleMask: .titled, backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      defer { window.close() }
      window.contentView = hosting
      func settle() async {
        await settleWorkspaceToolbar(window)
        hosting.layoutSubtreeIfNeeded()
      }
      func popUpTitles(_ root: NSObject) -> [String] {
        workspaceAXElements(in: root, role: .popUpButton).compactMap {
          workspaceAXObject($0, "accessibilityValue") as? String
        }
      }

      // The Keychain is empty: both saved IDs render as Unavailable and stay saved.
      await settle()
      expectTrue(data.youtubeStreamKeyConfigurations.isEmpty)
      expectEqual(popUpTitles(hosting).filter { $0 == "Unavailable" }.count, 2)
      expectEqual(data.landscapeYouTubeLiveStreamIDs[externalID], "main")
      expectEqual(data.portraitYouTubeLiveStreamIDs[externalID], "deleted")

      // Settings saves a configuration: the dropdown resolves it without a write.
      stored.withLock {
        $0 = try? JSONEncoder().encode([
          YouTubeRTMPSStreamKeyConfiguration(
            id: "main", name: "Main Channel", streamURL: "rtmps://a.rtmps.youtube.com/live2",
            streamKey: "key-1")
        ])
      }
      _ = try data.loadYouTubeStreamKeyConfigurations()
      await settle()
      expectTrue(popUpTitles(hosting).contains("Main Channel"))
      expectEqual(popUpTitles(hosting).filter { $0 == "Unavailable" }.count, 1)
      expectEqual(data.landscapeYouTubeLiveStreamIDs[externalID], "main")
      expectEqual(data.portraitYouTubeLiveStreamIDs[externalID], "deleted")
      expectTrue(errors.isEmpty)
    }

    @Test("LUB-1085: Output pickers keep their values and remove actions while locked")
    func outputPickerActions() async throws {
      let externalID = UUID()
      let suite = "OutputPickerActions.\(externalID)"
      let defaults = try require(UserDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let data = WorkspaceAppletData(
        userDefaults: defaults,
        streamKeyKeychainOperations: .init(
          copyMatching: { _, _ in errSecItemNotFound }, add: { _, _ in errSecSuccess },
          update: { _, _ in errSecItemNotFound }, delete: { _ in errSecItemNotFound }))
      var settings = Ldtx_Workspace_V4_WorkspaceOutputSettingsV4()
      settings.youtubeEnabled = true
      settings.youtubeSettings = .with { $0.ingestMode = .dualRtmps }
      func inspector(locked: Bool) -> some View {
        WorkspaceOutputInspector(
          outputSettings: .constant(settings), canvasConfiguration: .constant(.init()),
          externalID: externalID, isOutputActive: locked, appletData: data,
          reportError: { _ in Issue.record("Unexpected inspector error") }
        )
        .frame(width: 480, height: 800)
      }
      let hosting = NSHostingView(rootView: inspector(locked: false))
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 480, height: 800),
        styleMask: .titled, backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      defer { window.close() }
      window.contentView = hosting
      for locked in [false, true] {
        hosting.rootView = inspector(locked: locked)
        await settleWorkspaceToolbar(window)
        let buttons = workspaceAXElements(in: hosting, role: .popUpButton)
        func actions(for value: String) throws -> [String] {
          let button = try require(
            buttons.first {
              (workspaceAXObject($0, "accessibilityValue") as? String) == value
            })
          let actions =
            workspaceAXObject(button, "accessibilityCustomActions")
            as? [NSAccessibilityCustomAction]
          return actions?.map(\.name) ?? []
        }
        let streaming = ["Off", "YouTube", "Twitch", "YouTube + Twitch"]
        let ingest = ["Landscape RTMPS", "Portrait RTMPS", "Dual RTMPS"]
        let streamingActions = try actions(for: "YouTube")
        let ingestActions = try actions(for: "Dual RTMPS")
        expectEqual(streamingActions, locked ? [] : streaming.map { "Set Streaming to \($0)" })
        expectEqual(ingestActions, locked ? [] : ingest.map { "Set YouTube Ingest to \($0)" })
      }
    }

    @Test("LUB-1085: The open Output inspector reads the current status after a rejected start")
    func openInspectorStatusAfterRejectedStart() async throws {
      let document = WorkspaceDocument()
      document.inspectorSelector = .workspaceOutput
      let window = makeWorkspaceTestWindow(document: document)
      defer { window.close() }
      window.orderFront(nil)
      let root = try require(window.contentView)
      func checkStatus(_ expected: String) async throws {
        await settleWorkspaceToolbar(window)
        let status = try require(
          workspaceAXElements(in: root, role: .staticText).first {
            workspaceAXObject($0, "accessibilityIdentifier") as? String == "output.status"
          })
        expectEqual(workspaceAXObject(status, "accessibilityValue") as? String, expected)
        let range = NSRange(location: 0, length: expected.utf16.count)
        let speech = (status as AnyObject).accessibilityAttributedString?(for: range)
        expectEqual(speech?.string, expected)
      }
      try await checkStatus("Output idle")
      document.outputFailureMessage = "diagnostic"
      document.requestsOutputStatus = true
      try await checkStatus("Output idle. Start failed. Check Issues.")
      expectTrue(!document.requestsOutputStatus)
      document.outputFailureMessage = nil
      try await checkStatus("Output idle")
    }

    @Test("LUB-1066: Stream keys cannot change during output")
    func streamKeyIsLockedDuringOutput() throws {
      var assignment: String? = "restored"
      let assigned = Binding<String?>(get: { assignment }, set: { assignment = $0 })
      let inspector = WorkspaceOutputInspector(
        outputSettings: .constant(.init()), canvasConfiguration: .constant(.init()),
        externalID: UUID(),
        isOutputActive: true, appletData: WorkspaceAppletData(), reportError: { _ in })
      #expect(throws: WorkspaceSelectionError.self) {
        try inspector.selectStreamKey(nil, assignment: assigned)
      }
      expectEqual(assignment, "restored")
    }
    private static var controller: NSDocumentController {
      UIComponentTestEnvironment.documentController
    }
    init() { _ = Self.controller }

    @Test("LUB-1049: Operations fail safely when a runtime is unavailable")
    func programInspectorRejectsSelectionWithoutRuntime() {
      let service = WorkspaceDocument(definition: .init(), preferences: .init())
      let actions = WorkspaceProgramActions(
        document: service, appletData: WorkspaceAppletData())
      #expect(throws: WorkspaceSelectionError.self) { try actions.selectProgram(internalID: 1) }

    }

    @Test("LUB-1049: Program choices wrap beside a fixed Edit Programs button")
    func programSwitcherWrapsBesideFixedEditButton() {
      let accessory = CGSize(width: 30, height: 20)
      let items = Array(repeating: CGSize(width: 100, height: 20), count: 5)
      func arrange(_ width: CGFloat?) -> WorkspaceProgramSwitcherLayout.Arrangement {
        WorkspaceProgramSwitcherLayout.arrange(
          accessory: accessory, items: items, width: width, spacing: 6, rowSpacing: 4)
      }
      // Unconstrained, every Program shares one row after the accessory.
      let ideal = arrange(nil)
      expectEqual(ideal.size, CGSize(width: 30 + 6 + 5 * 100 + 4 * 6, height: 20))
      expectEqual(Set(ideal.items.map(\.minY)), [0])
      // 36 + 100 + 6 + 100 = 242 fits two Programs a row; the third starts a new row.
      let wrapped = arrange(260)
      expectEqual(wrapped.size, CGSize(width: 260, height: 3 * 20 + 2 * 4))
      expectEqual(wrapped.accessory, CGRect(x: 0, y: 0, width: 30, height: 20))
      expectEqual(wrapped.items.map(\.minX), [36, 142, 36, 142, 36])
      expectEqual(wrapped.items.map(\.minY), [0, 0, 24, 24, 48])
      expectTrue(wrapped.items.allSatisfy { $0.maxX <= 260 })
      // The accessory never moves, however many Programs there are.
      let fewer = WorkspaceProgramSwitcherLayout.arrange(
        accessory: accessory, items: [items[0]], width: 260, spacing: 6, rowSpacing: 4)
      expectEqual(fewer.accessory, wrapped.accessory)
    }

    @Test("LUB-1049: A Program Switcher too narrow for its choices keeps a one-row minimum")
    func programSwitcherMinimumSizeStaysOneRow() {
      let accessory = CGSize(width: 30, height: 20)
      let items = [CGSize(width: 100, height: 20), CGSize(width: 400, height: 20)]
      let minimum = WorkspaceProgramSwitcherLayout.arrange(
        accessory: accessory, items: items, width: 0, spacing: 6, rowSpacing: 4)
      expectEqual(minimum.size, CGSize(width: 30, height: 20))
      // A name wider than a row takes a row of its own, narrowed to fit.
      let narrow = WorkspaceProgramSwitcherLayout.arrange(
        accessory: accessory, items: items, width: 200, spacing: 6, rowSpacing: 4)
      expectEqual(narrow.items[1], CGRect(x: 36, y: 24, width: 164, height: 20))
    }

    @Test("LUB-1049: The Program Switcher grows taller instead of scrolling")
    func programSwitcherGrowsTallerWhenNarrow() {
      _ = NSApplication.shared
      let programs = (1...6).map { index in
        var program = Ldtx_Workspace_V4_ProgramDefinition()
        program.internalID = Int64(index)
        program.displayName = "Program Number \(index)"
        return program
      }
      let state = WorkspaceDocument(definition: .init(), preferences: .init())
      state.editWorkspace(undoManager: nil) { $0.definition.programs = programs }
      let controller = NSHostingController(
        rootView: WorkspaceProgramSwitcherBar(
          actions: WorkspaceProgramActions(document: state, appletData: WorkspaceAppletData())))
      let wide = controller.sizeThatFits(in: CGSize(width: 4000, height: 1000))
      let narrow = controller.sizeThatFits(in: CGSize(width: 320, height: 1000))
      expectTrue(wide.height <= 40)
      expectTrue(narrow.width <= 320)
      expectTrue(narrow.height > wide.height)
      // The bar's minimum stays one row, so it never raises the Content pane's minimum size.
      let minimum = controller.sizeThatFits(in: .zero)
      expectTrue(minimum.height <= 40)
    }

    @Test("LUB-1049: Program lists key each Program by its checked internal ID")
    func programListsKeyByCheckedInternalID() {
      var first = Ldtx_Workspace_V4_ProgramDefinition()
      first.internalID = 22
      first.displayName = "First"
      var missing = Ldtx_Workspace_V4_ProgramDefinition()
      missing.displayName = "Missing"
      var last = Ldtx_Workspace_V4_ProgramDefinition()
      last.internalID = 11
      last.displayName = "Last"
      var reported: [Int] = []
      let list = IdentifiedProgram.list([first, missing, last]) { reported.append($0) }
      // Workspace order is kept, and a Program without an ID is reported by position and left out.
      expectEqual(list.map(\.id), [22, 11])
      expectEqual(list.map(\.definition.displayName), ["First", "Last"])
      expectEqual(reported, [1])
      var none: [Int] = []
      _ = IdentifiedProgram.list([first, last]) { none.append($0) }
      expectEqual(none, [])
    }

    @Test("LUB-1049: An empty Program Switcher remains visible")
    func emptyProgramSwitcherHasVisibleContent() {
      _ = NSApplication.shared
      let state = WorkspaceDocument(definition: .init(), preferences: .init())
      let empty = NSHostingView(
        rootView: WorkspaceProgramSwitcherBar(
          actions: WorkspaceProgramActions(document: state, appletData: WorkspaceAppletData())))
      expectTrue(empty.fittingSize.width > 0)
      expectTrue(empty.fittingSize.height > 0)
      expectTrue(empty.fittingSize.height <= 40)
    }

    @Test(
      "LUB-1049: Program selection resolves current definitions without rewriting restored IDs"
    )
    func programPickerSelectionResolvesDefinitionWithoutRewritingSavedIDs() throws {
      _ = NSApplication.shared
      let suite = "ProgramPicker." + UUID().uuidString
      let defaults = try require(UserDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let data = WorkspaceAppletData(userDefaults: defaults)
      let url = URL(fileURLWithPath: "/tmp/ProgramPicker-\(UUID()).ldtxworkspace")
      let state = WorkspaceDocument(definition: .init(), preferences: .init())
      state.localStateURL = url
      let window = makeWorkspaceTestWindow(
        document: state, appletData: data)
      defer { window.close() }
      let content = window.contentPane
      let inspector = WorkspaceProgramActions(
        document: state, appletData: data)
      expectProgramSelection(inspector.selectedProgramID, equals: nil)
      var first = Ldtx_Workspace_V4_ProgramDefinition()
      first.internalID = 11
      first.displayName = "Same Name"
      var second = first
      second.internalID = 22
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.programs = [first, second]
      }
      expectProgramSelection(inspector.selectedProgramID, equals: 11)
      data.updateState(for: url) { $0.selectedProgramInternalID = 22 }
      // Content and the Inspector resolve the same local selection.
      expectProgramSelection(
        content.appletData.selectedProgram(
          in: content.document.workspaceDefinition, for: content.document.localStateURL)?
          .internalID, equals: 22)
      expectTrue(!inspector.canSelectProgram)
      expectProgramSelection(inspector.selectedProgramID, equals: 22)
      // This standalone Store has no runtime. A rejected selection preserves the saved one.
      #expect(throws: WorkspaceSelectionError.self) { try inspector.selectProgram(internalID: 11) }
      expectProgramSelection(inspector.selectedProgramID, equals: 22)
      expectProgramSelection(data.state(for: url).selectedProgramInternalID, equals: 22)
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.programs = [first]
      }
      expectProgramSelection(inspector.selectedProgramID, equals: 11)
      expectProgramSelection(data.state(for: url).selectedProgramInternalID, equals: 22)
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.programs = []
      }
      expectProgramSelection(inspector.selectedProgramID, equals: nil)
      expectTrue(
        content.appletData.selectedProgram(
          in: content.document.workspaceDefinition, for: content.document.localStateURL)
          == nil)
      expectProgramSelection(data.state(for: url).selectedProgramInternalID, equals: 22)
    }

    @Test("LUB-1049: Sidebar selection starts empty and remains Window local")
    func sidebarSelectionStartsEmptyAndStaysWindowLocal() throws {
      _ = NSApplication.shared
      let state = WorkspaceDocument(definition: .init(), preferences: .init())
      let other = WorkspaceDocument(definition: .init(), preferences: .init())
      let window = makeWorkspaceTestWindow(document: state)
      let second = makeWorkspaceTestWindow(document: other)
      defer {
        window.close()
        second.close()
      }
      expectTrue(state.inspectorSelector == nil)
      state.inspectorSelector = .workspaceCanvas
      expectTrue(state.inspectorSelector != nil)
      expectTrue(other.inspectorSelector == nil)
    }

    @Test("LUB-1049: Physical assignments change only on explicit valid selection")
    func physicalAssignmentsAreDisplayOnlyUntilAnExplicitValidCommit() throws {
      let suite = "WorkspaceSelectionTests." + UUID().uuidString
      let defaults = try require(UserDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let data = WorkspaceAppletData(userDefaults: defaults)
      let state = WorkspaceDocument(definition: .init(), preferences: .init())
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.videoComponents = [
          WorkspaceResourceFactory.makeVFXSource(id: 101, name: "Camera"),
          WorkspaceResourceFactory.makeVFXSource(id: 102, name: "Other Camera"),
        ]
      }
      let unavailable = WorkspacePhysicalDeviceID.avCaptureDevice(uniqueID: "missing-camera")
      data.setPhysicalDeviceID(unavailable, for: 101)
      data.setPhysicalDeviceID(unavailable, for: 102)
      let field = WorkspacePhysicalDeviceField(
        title: "Camera", internalID: 101, isAudio: false, document: state,
        appletData: data, deviceRegistry: DeviceRegistryService())
      let before = state.workspaceDefinition
      _ = field.body
      expectEqual(data.physicalDeviceID(for: 101), unavailable)
      expectEqual(state.workspaceDefinition, before)
      state.isOutputActive = true
      #expect(throws: WorkspaceSelectionError.self) { try field.applySelection(nil) }
      expectEqual(data.physicalDeviceID(for: 101), unavailable)
      state.isOutputActive = false
      try field.applySelection(nil)
      expectTrue(data.physicalDeviceID(for: 101) == nil)
      expectEqual(data.physicalDeviceID(for: 102), unavailable)
      expectTrue(WorkspaceAppletData(userDefaults: defaults).physicalDeviceID(for: 101) == nil)
      #expect(throws: WorkspaceSelectionError.self) { try field.applySelection(unavailable) }
      expectTrue(data.physicalDeviceID(for: 101) == nil)
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.videoComponents.removeAll()
      }
      #expect(throws: WorkspaceSelectionError.self) { try field.applySelection(nil) }
    }

    @Test("LUB-1049: SwiftUI toolbar pane toggles stay Window local")
    func toolbarActionsStayWithinTheirWindow() async throws {
      let first = makeWorkspaceTestWindow()
      let second = makeWorkspaceTestWindow()
      defer {
        first.close()
        second.close()
      }
      first.orderFront(nil)
      await settleWorkspaceToolbar(first)
      let preview = first.contentPane.pairedPreview
      for id in ["workspace.toggleSidebar", "workspace.toggleInspector"] {
        let item = try require(first.toolbar?.items.first { $0.itemIdentifier.rawValue == id })
        try performWorkspaceToolbarAction(item)
        await settleWorkspaceToolbar(first)
        if id == "workspace.toggleSidebar" {
          expectTrue(!first.document.isSidebarVisible)
          expectTrue(second.document.isSidebarVisible)
        } else {
          expectTrue(!first.document.isInspectorVisible)
          expectTrue(second.document.isInspectorVisible)
        }
        try performWorkspaceToolbarAction(item)
        await settleWorkspaceToolbar(first)
      }
      expectTrue(first.contentPane.pairedPreview === preview)
    }

    @Test(
      "LUB-1049: Collapsing a side pane preserves its draft and task results",
      arguments: [true, false])
    func collapsingSidePaneRetainsSubtree(isSidebar: Bool) async throws {
      let state = WorkspaceDocument(definition: .init(), preferences: .init())
      let probe = InspectorDraftProbe()
      let host = NSHostingController(
        rootView: WorkspaceLayout(
          document: state,
          sidebar: isSidebar ? AnyView(InspectorDraftView(probe: probe)) : AnyView(Text("Sidebar")),
          content: Text("Content"),
          inspector: isSidebar
            ? AnyView(Text("Inspector")) : AnyView(InspectorDraftView(probe: probe))))
      let window = NSWindow(contentViewController: host)
      window.isReleasedWhenClosed = false
      window.setContentSize(.init(width: 1062, height: 700))
      window.orderFront(nil)
      defer { window.close() }
      await settleWorkspaceToolbar(window)
      let draft = try require(probe.draft)
      draft.wrappedValue = "-"
      await settleWorkspaceToolbar(window)
      if isSidebar { state.isSidebarVisible = false } else { state.isInspectorVisible = false }
      await settleWorkspaceToolbar(window)
      if isSidebar { state.isSidebarVisible = true } else { state.isInspectorVisible = true }
      await settleWorkspaceToolbar(window)
      expectEqual(probe.draft?.wrappedValue, "-")
      expectEqual(probe.instances.count, 1)
      expectEqual(probe.taskRuns, 1)
    }

    @MainActor
    private final class InspectorDraftProbe {
      var draft: Binding<String>?
      var instances: [UUID] = []
      var taskRuns = 0
    }

    @Test("LUB-1049: Collapsing the sidebar preserves its List scroll position")
    func collapsingSidebarRetainsScrollPosition() async throws {
      let state = WorkspaceDocument(definition: .init(), preferences: .init())
      let host = NSHostingController(
        rootView: WorkspaceLayout(
          document: state,
          sidebar: List(0..<100, id: \.self) { Text("Resource \($0)") },
          content: Text("Content"), inspector: Text("Inspector")))
      let window = NSWindow(contentViewController: host)
      window.isReleasedWhenClosed = false
      window.setContentSize(.init(width: 1062, height: 700))
      window.orderFront(nil)
      defer { window.close() }
      await settleWorkspaceToolbar(window)
      func scrollView(in view: NSView) -> NSScrollView? {
        (view as? NSScrollView) ?? view.subviews.lazy.compactMap { scrollView(in: $0) }.first
      }
      let scroll = try require(scrollView(in: host.view))
      scroll.contentView.scroll(to: .init(x: 0, y: 400))
      scroll.reflectScrolledClipView(scroll.contentView)
      await settleWorkspaceToolbar(window)
      let offset = scroll.contentView.bounds.origin.y
      expectTrue(offset > 0)
      state.isSidebarVisible = false
      await settleWorkspaceToolbar(window)
      state.isSidebarVisible = true
      await settleWorkspaceToolbar(window)
      expectTrue(scrollView(in: host.view) === scroll)
      expectTrue(abs(scroll.contentView.bounds.origin.y - offset) <= 1)
    }

    private struct InspectorDraftView: View {
      let probe: InspectorDraftProbe
      @State private var draft = "0"
      @State private var instance = UUID()

      var body: some View {
        TextField("Numeric draft", text: $draft)
          .onAppear {
            probe.draft = $draft
            probe.instances.append(instance)
          }
          .task { probe.taskRuns += 1 }
      }
    }

    @Test("LUB-1049: Hidden side panes lower the window minimum width")
    func minimumWidthFollowsVisiblePanes() async {
      let state = WorkspaceDocument(definition: .init(), preferences: .init())
      let host = NSHostingController(
        rootView: WorkspaceLayout(
          document: state,
          sidebar: Text("Sidebar"), content: Text("Content"), inspector: Text("Inspector")))
      let window = NSWindow(contentViewController: host)
      window.isReleasedWhenClosed = false
      window.setContentSize(.init(width: 1062, height: 700))
      window.orderFront(nil)
      defer { window.close() }
      // Sidebar ideal 240, Content minimum 320, Inspector ideal 320.
      for (sidebar, inspector, expected): (Bool, Bool, CGFloat) in [
        (true, true, 880), (false, true, 640), (true, false, 560), (false, false, 320),
      ] {
        state.isSidebarVisible = sidebar
        state.isInspectorVisible = inspector
        // Showing and hiding panes animates; the minimum settles when the animation ends.
        for _ in 0..<20 where abs(window.minSize.width - expected) > 10 {
          await settleWorkspaceToolbar(window)
        }
        expectTrue(
          abs(window.minSize.width - expected) <= 10,
          "minimum \(window.minSize.width) for sidebar \(sidebar), inspector \(inspector)")
        window.setContentSize(.init(width: 100, height: 700))
        await settleWorkspaceToolbar(window)
        expectTrue(
          abs(window.contentLayoutRect.width - window.minSize.width) <= 1,
          "width \(window.contentLayoutRect.width), minimum \(window.minSize.width)")
        // Shrinking the window to its minimum never collapses a visible pane.
        expectEqual(state.isSidebarVisible, sidebar)
        expectEqual(state.isInspectorVisible, inspector)
        window.setContentSize(.init(width: 1062, height: 700))
      }
    }

    @Test("LUB-1049: Pane content does not set column minimum heights")
    func paneContentDoesNotSetColumnMinimumHeights() async {
      let state = WorkspaceDocument(definition: .init(), preferences: .init())
      let tall = Color.clear.frame(minHeight: 2000)
      // The split view mirrors each column's minimum size into constraints on its host view.
      let host = NSHostingController(
        rootView: WorkspaceLayout(
          document: state, sidebar: tall, content: tall, inspector: tall))
      let window = NSWindow(contentViewController: host)
      window.isReleasedWhenClosed = false
      window.setContentSize(.init(width: 1062, height: 700))
      window.orderFront(nil)
      defer { window.close() }
      await settleWorkspaceToolbar(window)
      // A column minimum that follows its content can make split view layout loop.
      func minimumHeights(in view: NSView) -> [CGFloat] {
        view.constraints.filter {
          $0.firstItem === view && $0.firstAttribute == .height
            && $0.relation == .greaterThanOrEqual
        }.map(\.constant) + view.subviews.flatMap(minimumHeights)
      }
      let heights = minimumHeights(in: host.view)
      expectTrue(!heights.contains { $0 >= 2000 }, "\(heights)")
    }

    @Test("LUB-1066: An unsaved Workspace disables output without disabling editing")
    func unsavedOutputIsUnavailable() async throws {
      let document = WorkspaceDocument()
      let dispatcher = ToolbarDispatcher()
      let window = makeWorkspaceTestWindow(
        document: document, dispatcher: dispatcher, documentContext: document)
      defer { window.close() }
      await settleWorkspaceToolbar(window)
      let toggle = try require(
        window.toolbar?.items.first {
          $0.itemIdentifier.rawValue == "workspace.startPauseOutput"
        })
      expectTrue(!window.validateToolbarItem(toggle))
      window.toggleOutput()
      await drainWorkspaceTestTasks()
      expectTrue(dispatcher.actions.isEmpty)
      document.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.displayName = "Still editable"
      }
      expectEqual(document.workspaceDefinition.displayName, "Still editable")
      expectTrue(document.fileURL == nil)
    }

    struct OutputControls: Sendable, Codable {
      let state: RecordingStateInput
      let stopEnabled: Bool
      let toggleEnabled: Bool
      let title: String
    }

    @Test(
      "LUB-1066: Output state determines toolbar availability",
      arguments: [
        OutputControls(
          state: .idle, stopEnabled: false, toggleEnabled: true, title: "Start Output"),
        OutputControls(
          state: .starting, stopEnabled: true, toggleEnabled: false, title: "Start Output"),
        OutputControls(
          state: .recording, stopEnabled: true, toggleEnabled: true, title: "Pause Output"),
        OutputControls(
          state: .pausing, stopEnabled: false, toggleEnabled: false, title: "Start Output"),
        OutputControls(
          state: .paused, stopEnabled: true, toggleEnabled: true, title: "Resume Output"),
        OutputControls(
          state: .stopping, stopEnabled: false, toggleEnabled: false, title: "Start Output"),
        OutputControls(
          state: .failed, stopEnabled: false, toggleEnabled: true, title: "Start Output"),
      ])
    func outputControlAvailability(_ data: OutputControls) async throws {
      let state = WorkspaceDocument(definition: .init(), preferences: .init())
      state.recordingState = data.state.value
      let window = makeWorkspaceTestWindow(document: state, dispatcher: ToolbarDispatcher())
      defer { window.close() }
      await settleWorkspaceToolbar(window)
      let items = try require(window.toolbar).items
      let stop = try require(items.first { $0.itemIdentifier.rawValue == "workspace.stopOutput" })
      let toggle = try require(
        items.first { $0.itemIdentifier.rawValue == "workspace.startPauseOutput" })
      expectEqual(window.validateToolbarItem(stop), data.stopEnabled)
      expectEqual(window.validateToolbarItem(toggle), data.toggleEnabled)
      expectEqual(toggle.menuFormRepresentation?.title, data.title)
    }

    struct OutputAction: Sendable, Codable {
      let state: RecordingStateInput
      let item: String
      let expected: [String]
    }

    @Test(
      "LUB-1066: Toolbar actions reach only their owning runtime",
      arguments: [
        OutputAction(state: .idle, item: "workspace.startPauseOutput", expected: ["start"]),
        OutputAction(state: .recording, item: "workspace.startPauseOutput", expected: ["pause"]),
        OutputAction(state: .paused, item: "workspace.stopOutput", expected: ["stop"]),
        OutputAction(state: .pausing, item: "workspace.startPauseOutput", expected: []),
      ])
    func outputAction(_ data: OutputAction) async throws {
      let state = WorkspaceDocument(definition: .init(), preferences: .init())
      state.recordingState = data.state.value
      let dispatcher = ToolbarDispatcher()
      let other = ToolbarDispatcher()
      let first = makeWorkspaceTestWindow(document: state, dispatcher: dispatcher)
      let second = makeWorkspaceTestWindow(dispatcher: other)
      defer {
        first.close()
        second.close()
      }
      await settleWorkspaceToolbar(first)
      let item = try require(
        first.toolbar?.items.first { $0.itemIdentifier.rawValue == data.item })
      try performWorkspaceToolbarAction(item)
      await drainWorkspaceTestTasks()
      expectEqual(dispatcher.actions, data.expected)
      expectTrue(other.actions.isEmpty)
    }

    @Test(
      "LUB-1066: Toolbar start failure remains observable unless the user cancelled",
      arguments: [false, true])
    func toolbarStartFailureIsObservable(cancelled: Bool) async throws {
      let state = WorkspaceDocument(definition: .init(), preferences: .init())
      let dispatcher = ToolbarDispatcher()
      dispatcher.startError = CocoaError(cancelled ? .userCancelled : .fileReadNoSuchFile)
      let window = makeWorkspaceTestWindow(document: state, dispatcher: dispatcher)
      defer { window.close() }
      await settleWorkspaceToolbar(window)
      let item = try require(
        window.toolbar?.items.first { $0.itemIdentifier.rawValue == "workspace.startPauseOutput" })
      try performWorkspaceToolbarAction(item)
      await drainWorkspaceTestTasks()
      expectEqual(dispatcher.actions, ["start"])
      expectEqual(state.outputFailureMessage == nil, cancelled)
      expectEqual(
        state.outputStatusDescription,
        cancelled ? "Output idle" : "Output idle. Start failed. Check Issues.")
    }

    struct ScreenshotState: Sendable, Codable {
      let outputActive: Bool
      let localRecording: Bool
    }

    @Test(
      "LUB-1046: Screenshot action is independent of output mode",
      arguments: [
        ScreenshotState(outputActive: false, localRecording: false),
        ScreenshotState(outputActive: true, localRecording: false),
        ScreenshotState(outputActive: true, localRecording: true),
      ])
    func screenshotToolbarAction(_ data: ScreenshotState) async throws {
      let state = WorkspaceDocument(definition: .init(), preferences: .init())
      state.isOutputActive = data.outputActive
      state.isLocalRecording = data.localRecording
      let dispatcher = ToolbarDispatcher()
      let window = makeWorkspaceTestWindow(document: state, dispatcher: dispatcher)
      defer { window.close() }
      await settleWorkspaceToolbar(window)
      let item = try require(
        window.toolbar?.items.first { $0.itemIdentifier.rawValue == "workspace.captureScreenshots" }
      )
      expectTrue(item.isEnabled)
      try performWorkspaceToolbarAction(item)
      await drainWorkspaceTestTasks()
      expectEqual(dispatcher.actions, ["screenshot"])
    }

    @Test("LUB-1052: Program selection updates only the owning Window runtimes")
    func programSelectionUpdatesOwnedRuntimesAndStaysWindowLocal() async throws {
      let suite = "ProgramSelection.\(UUID())"
      let defaults = try require(UserDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let data = WorkspaceAppletData(userDefaults: defaults)
      let first = WorkspaceDocument()
      let second = WorkspaceDocument()
      defer {
        first.close()
        second.close()
      }
      configureCanvasProfiles(in: first)
      let firstWindow = attachCoordinator(to: first, appletData: data)
      firstWindow.adoptDocumentURL(URL(fileURLWithPath: "/tmp/First-\(UUID()).ldtxworkspace"))
      let a = try firstWindow.windowRuntime.addProgram(displayName: "First")
      let b = try firstWindow.windowRuntime.addProgram(displayName: "Second")
      copyProgramState(from: first, to: second)
      let secondWindow = attachCoordinator(to: second, appletData: data)
      secondWindow.adoptDocumentURL(URL(fileURLWithPath: "/tmp/Second-\(UUID()).ldtxworkspace"))
      let savedRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: savedRoot) }
      try await saveDocumentPair(first, second, under: savedRoot)
      _ = await (try secondWindow.selectProgram(internalID: a)).value
      let landscape = try require(firstWindow.windowRuntime.landscapeRuntime)
      let portrait = try require(firstWindow.windowRuntime.portraitRuntime)
      let definition = first.workspaceDefinition
      first.inspectorSelector = .workspaceCanvas
      _ = await (try firstWindow.selectProgram(internalID: b)).value
      expectTrue(firstWindow.windowRuntime.landscapeRuntime === landscape)
      expectTrue(firstWindow.windowRuntime.portraitRuntime === portrait)
      expectProgramSelection(
        data.state(for: first.localStateURL!).selectedProgramInternalID, equals: b)
      expectProgramSelection(
        data.state(for: second.localStateURL!).selectedProgramInternalID, equals: a)
      // Content is now the live AppKit controller connected to this document.
      expectProgramSelection(
        data.selectedProgram(
          in: first.workspaceDefinition, for: first.localStateURL)?
          .internalID, equals: b)
      expectEqual(first.inspectorSelector, .workspaceCanvas)
      let inspector = WorkspaceProgramActions(
        document: first, appletData: data,
        runtimeActions: { firstWindow })
      expectTrue(inspector.canSelectProgram)
      expectProgramSelection(inspector.selectedProgramID, equals: b)
      expectTrue(second.inspectorSelector == nil)
      expectEqual(first.workspaceDefinition, definition)
      #expect(throws: (any Error).self) { try firstWindow.selectProgram(internalID: Int64.max) }
      _ = await (try firstWindow.selectProgram(internalID: a)).value
      expectProgramSelection(
        data.state(for: first.localStateURL!).selectedProgramInternalID, equals: a)
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: root) }
      let url = root.appendingPathComponent("Selection.ldtxworkspace")
      try await saveWorkspaceDocument(first, to: url)
      _ = await (try firstWindow.selectProgram(internalID: b)).value
      await firstWindow.shutdown()
      first.close()
      let reopened = try await loadWorkspaceDocument(at: url)
      defer { reopened.close() }
      let reopenedWindow = attachCoordinator(to: reopened, appletData: data)
      // Opening an existing file supplies its URL without moving transient window state.
      reopened.localStateURL = nil
      reopenedWindow.adoptDocumentURL(url)
      let reopenedInspector = WorkspaceProgramActions(
        document: reopened, appletData: data,
        runtimeActions: { reopenedWindow })
      expectProgramSelection(data.state(for: url).selectedProgramInternalID, equals: b)
      expectTrue(reopenedInspector.canSelectProgram)
      expectProgramSelection(reopenedInspector.selectedProgramID, equals: b)
      expectProgramSelection(
        data.selectedProgram(
          in: reopened.workspaceDefinition, for: reopened.localStateURL)?
          .internalID, equals: b)
      expectTrue(reopened.inspectorSelector == nil)
      await reopenedWindow.shutdown()
      await secondWindow.shutdown()
    }

    @Test(
      "LUB-1049: Shared device assignments update open Windows and stop after shutdown"
    )
    func sharedAssignmentsUpdateBothWindowsAndStopObservingAfterShutdown() async throws {
      let suite = "WorkspaceDocumentAssignments.\(UUID())"
      let defaults = try require(UserDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let data = WorkspaceAppletData(userDefaults: defaults)
      let first = WorkspaceDocument()
      let second = WorkspaceDocument()
      defer {
        first.close()
        second.close()
      }
      configureCanvasProfiles(in: first)
      let firstWindow = attachCoordinator(to: first, appletData: data)
      let input = try firstWindow.windowRuntime.addVFXSource(displayName: "Camera")
      firstWindow.adoptDocumentURL(URL(fileURLWithPath: "/tmp/First-\(UUID()).ldtxworkspace"))
      let program = try firstWindow.windowRuntime.addProgram(displayName: "Main")
      try firstWindow.windowRuntime.setVideoLayerOrder(
        [input], forProgramInternalID: program, target: .landscape)
      data.updateState(for: first.localStateURL!) {
        $0.selectedProgramInternalID = program
      }
      copyProgramState(from: first, to: second)
      let secondWindow = attachCoordinator(to: second, appletData: data)
      secondWindow.adoptDocumentURL(URL(fileURLWithPath: "/tmp/Second-\(UUID()).ldtxworkspace"))
      data.updateState(for: second.localStateURL!) {
        $0.selectedProgramInternalID = program
      }
      let savedRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: savedRoot) }
      try await saveDocumentPair(first, second, under: savedRoot)
      let firstRuntime = try require(firstWindow.windowRuntime.landscapeRuntime)
      let secondRuntime = try require(secondWindow.windowRuntime.landscapeRuntime)
      data.setPhysicalDeviceID(.avCaptureDevice(uniqueID: "test-camera"), for: input)
      for _ in 0..<100
      where firstRuntime.programState.read({ $0?.cameraIDsByInputKey["v4-\(input)"] })
        != "test-camera"
        || secondRuntime.programState.read({ $0?.cameraIDsByInputKey["v4-\(input)"] })
          != "test-camera"
      {
        try await Task.sleep(for: .milliseconds(10))
      }
      expectEqual(
        firstRuntime.programState.read { $0?.cameraIDsByInputKey["v4-\(input)"] }, "test-camera")
      expectEqual(
        secondRuntime.programState.read { $0?.cameraIDsByInputKey["v4-\(input)"] }, "test-camera")
      firstWindow.adoptDocumentURL(
        URL(fileURLWithPath: "/tmp/MovedAssignments-\(UUID()).ldtxworkspace"))
      try await Task.sleep(for: .milliseconds(20))
      try expectEqual(
        firstWindow.windowRuntime.runtimeProjection(
          programInternalID: program, target: .landscape
        )
        .configuration.cameraIDsByInputKey["v4-\(input)"], "test-camera")
      await firstWindow.shutdown()
      data.setPhysicalDeviceID(nil, for: input)
      for _ in 0..<100
      where secondRuntime.programState.read({ $0?.cameraIDsByInputKey.isEmpty }) != true {
        try await Task.sleep(for: .milliseconds(10))
      }
      expectEqual(
        firstRuntime.programState.read { $0?.cameraIDsByInputKey["v4-\(input)"] }, "test-camera")
      expectEqual(secondRuntime.programState.read { $0?.cameraIDsByInputKey.isEmpty }, true)
      await secondWindow.shutdown()
    }

    @Test("LUB-1049: Dock badges follow AppDelegate's registered coordinators")
    func dockBadgeFollowsRegisteredControllers() async {
      let dockTile = NSApplication.shared.dockTile
      let originalBadge = dockTile.badgeLabel
      defer { dockTile.badgeLabel = originalBadge }
      let appDelegate = AppDelegate()
      let first = WorkspaceDocument()
      let second = WorkspaceDocument()
      let firstCoordinator = appDelegate.workspaceCoordinator(for: first)
      let secondCoordinator = appDelegate.workspaceCoordinator(for: second)
      first.isOutputActive = true
      second.isOutputActive = true
      await drainWorkspaceTestTasks()
      expectEqual(dockTile.badgeLabel, "REC")
      first.isOutputActive = false
      await drainWorkspaceTestTasks()
      expectEqual(dockTile.badgeLabel, "REC")
      second.isOutputActive = false
      await drainWorkspaceTestTasks()
      expectTrue(dockTile.badgeLabel == nil)
      first.isOutputActive = true
      second.isOutputActive = true
      await drainWorkspaceTestTasks()
      expectEqual(dockTile.badgeLabel, "REC")
      await firstCoordinator.shutdown()
      expectTrue(!first.isClosed)
      expectEqual(dockTile.badgeLabel, "REC")
      // This test projects output status without constructing live sessions.
      // Project Stop completion before asking either Workspace to close.
      first.isOutputActive = false
      await firstCoordinator.shutdown()
      expectEqual(dockTile.badgeLabel, "REC")
      second.isOutputActive = false
      await secondCoordinator.shutdown()
      expectTrue(dockTile.badgeLabel == nil)
    }

    @Test(
      "LUB-1050: Sidebar additions affect their own Document and persist only on Save")
    func sidebarAdditionsStayInTheirDocumentAndPersistOnlyOnSave() async throws {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "AddSheets-\(UUID())")
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }
      let url = root.appendingPathComponent("Show.ldtxworkspace")
      let document = WorkspaceDocument(definition: WorkspaceDocument.newWorkspaceDefinition())
      let other = WorkspaceDocument()
      defer {
        document.close()
        other.close()
      }
      try await saveWorkspaceDocument(document, to: url)
      let savedDefinition = document.workspaceDefinition
      let otherDefinition = other.workspaceDefinition
      var draft = WorkspaceAddDraft()
      draft.name = "Camera"
      draft.componentKind = .vfxSource
      let camera = WorkspaceAddDeviceOption(
        id: .avCaptureDevice(uniqueID: "test-camera"), name: "Camera", width: 1920, height: 1080)
      draft.physicalDeviceID = camera.id
      let inputID = try WorkspaceResourceAddition.add(
        sheet: .videoComponent, draft: draft, devices: [camera], document: document
      )
      draft.name = "Color"
      draft.componentKind = .solidColor
      try WorkspaceResourceAddition.add(
        sheet: .videoComponent, draft: draft, devices: [], document: document)
      draft.name = "OCR"
      draft.videoComponentID = inputID
      try WorkspaceResourceAddition.add(
        sheet: .vision, draft: draft, devices: [], document: document)
      expectEqual(other.workspaceDefinition, otherDefinition)
      expectTrue(document.hasTestModelChanges)
      try expectEqual(WorkspaceBundleReaderV4(at: url).read().definition, savedDefinition)
      let expected = document.workspaceDefinition
      try await saveWorkspaceDocument(document, to: url, operation: .saveOperation)
      expectTrue(!document.hasTestModelChanges)
      let reopened = try await loadWorkspaceDocument(at: url)
      defer { reopened.close() }
      expectEqual(reopened.workspaceDefinition, expected)
      guard
        case .ocrVision(let vision) = reopened.workspaceDefinition.visions.first?
          .vision
      else {
        Issue.record("Missing OCR")
        return
      }
      expectEqual(vision.videoComponentInternalID, inputID)
    }

    #if DEBUG
      @Test("LUB-1049: Sidebar Preview uses its provided state")
      func workspaceSidebarUsesPreviewState() {
        let document = WorkspaceSidebarPreviewFixtures.makeUIState()
        let sidebar = WorkspaceSidebar(
          document: document,
          deviceRegistry: DeviceRegistryService(),
          appletData: WorkspaceAppletData())

        expectEqual(document.workspaceDefinition.displayName, "Workspace Sidebar Preview")
        _ = sidebar.body
      }
    #endif

    @Test(
      "LUB-1050: Sidebar additions require a live Document",
      arguments: [WorkspaceAddSheet.device, .videoComponent, .vision])
    func workspaceSidebarRejectsAdditionWithoutLiveDocument(sheet: WorkspaceAddSheet) {
      let document = WorkspaceDocument()
      let definition = document.workspaceDefinition
      let selection = document.inspectorSelector
      let data = WorkspaceAppletData()
      let assignments = data.physicalDeviceIDsByResourceInternalID
      let sidebar = WorkspaceSidebar(
        document: document,
        deviceRegistry: DeviceRegistryService(), appletData: data)
      var draft = WorkspaceAddDraft()
      draft.name = "New component"
      draft.componentKind = .solidColor

      expectTrue(!sidebar.canAddResource)
      do {
        try sidebar.addResource(sheet, draft: draft)
        Issue.record("Addition must require a live document")
      } catch {
        expectEqual(error.localizedDescription, "The Workspace document is unavailable.")
      }
      expectEqual(document.workspaceDefinition, definition)
      expectEqual(document.inspectorSelector, selection)
      expectEqual(data.physicalDeviceIDsByResourceInternalID, assignments)
    }

    private func configureCanvasProfiles(in document: WorkspaceDocument) {
      document.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.canvasConfiguration = .with {
          $0.landscapeProfileID = "sdr-landscape-1080p60"
          $0.portraitProfileID = "sdr-portrait-1080p60"
        }
      }
    }

    private func copyProgramState(from first: WorkspaceDocument, to second: WorkspaceDocument) {
      second.editWorkspace(undoManager: nil) { workspace in
        workspace.definition = first.workspaceDefinition
      }
      second.editWorkspace(undoManager: nil) { workspace in
        workspace.preferences = first.workspacePreferences
      }
    }

    private func attachCoordinator(
      to document: WorkspaceDocument, appletData: WorkspaceAppletData
    ) -> WorkspaceAppletCoordinator {
      let coordinator = WorkspaceAppletCoordinator(
        document: document,
        persistenceCoordinator: document.persistenceCoordinator, appletData: appletData,
        documentContext: document)
      document.addWindowController(coordinator)
      return coordinator
    }

    private func saveDocumentPair(
      _ first: WorkspaceDocument, _ second: WorkspaceDocument, under root: URL
    ) async throws {
      try await saveWorkspaceDocument(first, to: root.appendingPathComponent("First.ldtxworkspace"))
      try await saveWorkspaceDocument(
        second, to: root.appendingPathComponent("Second.ldtxworkspace"))
    }

    private func expectProgramSelection(
      _ actual: Int64?, equals expected: Int64?,
      sourceLocation: SourceLocation = #_sourceLocation()
    ) {
      #expect(actual == expected, sourceLocation: sourceLocation)
    }
  }
}
