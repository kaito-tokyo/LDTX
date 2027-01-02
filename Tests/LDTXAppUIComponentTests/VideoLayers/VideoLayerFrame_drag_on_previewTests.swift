// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
@testable import LDTXWorkspaceAppletUI
import Testing

extension AppUIComponentTestSuite.Shard1 {
  @Suite("Video layer frames on the preview", .serialized) @MainActor
  struct VideoLayerFrameTestSuite {
    private func transform(
      x: Int32 = 0, y: Int32 = 0, scaleX: Double = 1, scaleY: Double = 1,
      leftInset: Double = 0
    ) throws -> Ldtx_Workspace_V4_BasicTransform {
      func rational(_ value: Double) throws -> Ldtx_Workspace_V4_Rational32 {
        var result = Ldtx_Workspace_V4_Rational32()
        try result.set(decimal: Decimal(value))
        return result
      }
      var result = Ldtx_Workspace_V4_BasicTransform()
      var translationX = Ldtx_Workspace_V4_Rational32()
      translationX.set(num: x, den: 1_920)
      var translationY = Ldtx_Workspace_V4_Rational32()
      translationY.set(num: y, den: 1_080)
      result.translationX = translationX
      result.translationY = translationY
      result.scaleX = .init(value: try rational(scaleX))
      result.scaleY = .init(value: try rational(scaleY))
      result.leftInset = try rational(leftInset)
      return result
    }

    private func frame(
      _ component: Ldtx_Workspace_V4_VideoComponentWrapper.VideoComponent?,
      _ transform: Ldtx_Workspace_V4_BasicTransform,
      width: Double = 1_920, height: Double = 1_080
    ) -> VideoLayerFrame? {
      VideoLayerFrame(
        component: component, transform: transform, canvasWidth: width, canvasHeight: height)
    }

    @Test("LUB-1048: Frames follow the compositor's placement for each kind")
    func framesFollowCompositor() throws {
      let camera = try require(
        frame(.vfxSource(.init()), transform(x: 960, y: 540, scaleX: 0.5, scaleY: 0.25)))
      expectEqual(camera.rect, CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.25))
      let cropped = try require(frame(.vfxSource(.init()), transform(leftInset: 0.5)))
      expectEqual(cropped.rect.width, 0.5)
      let screen = Ldtx_Workspace_V4_VideoComponentWrapper.VideoComponent.screenCaptureVideo(
        .with {
          $0.width = 960
          $0.height = 540
        })
      let placed = try require(
        frame(screen, transform(x: 960, y: 540, scaleX: 2, scaleY: 0.5, leftInset: 0.5)))
      expectEqual(placed.rect, CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.25))
      let mirrored = try require(frame(.vfxSource(.init()), transform(x: 960, scaleX: -0.5)))
      expectEqual(mirrored.rect, CGRect(x: 0, y: 0, width: 0.5, height: 1))

      var dynamicText = Ldtx_Workspace_V4_DynamicTextComponent()
      dynamicText.width = Ldtx_Workspace_V4_Rational32()
      dynamicText.width?.set(num: 1, den: 4)
      dynamicText.height = Ldtx_Workspace_V4_Rational32()
      dynamicText.height?.set(num: 1, den: 8)
      let text = Ldtx_Workspace_V4_VideoComponentWrapper.VideoComponent.dynamicText(dynamicText)
      try expectEqual(
        #require(frame(text, transform())).rect.size, CGSize(width: 0.25, height: 0.125))
      let portrait = try require(frame(text, transform(), width: 1_080, height: 1_920))
      expectTrue(abs(portrait.rect.width - 0.25 * 1_920 / 1_080) < 1e-9)
      expectTrue(abs(portrait.rect.height - 0.125 * 1_080 / 1_920) < 1e-9)

      try expectTrue(frame(.clock(.init()), transform()) == nil)
      let clock = try require(
        VideoLayerFrame(
          component: .clock(.init()), transform: transform(x: 960, scaleX: 2, scaleY: 0.5),
          canvasWidth: 1_920, canvasHeight: 1_080,
          measuredSize: CGSize(width: 192, height: 108)))
      expectEqual(clock.rect, CGRect(x: 0.5, y: 0, width: 0.2, height: 0.05))
      expectTrue(
        VideoLayerFrame(
          component: .clock(.init()), transform: try transform(),
          canvasWidth: 1_920, canvasHeight: 1_080, measuredSize: .zero) == nil)
      try expectTrue(frame(nil, transform()) == nil)
      try expectTrue(frame(.vfxSource(.init()), transform(leftInset: 1)) == nil)
    }

    @Test("LUB-1048: Moving lets the origin leave the canvas")
    func movingLeavesCanvas() throws {
      let start = try require(frame(.vfxSource(.init()), transform(x: 960, scaleX: 0.5)))
      expectEqual(start.moved(dx: 0.25, dy: 0.1).rect.origin, CGPoint(x: 0.75, y: 0.1))
      expectEqual(start.moved(dx: 2, dy: -1).rect.origin, CGPoint(x: 2.5, y: -1))
      let outside = try require(frame(.vfxSource(.init()), transform(x: -480, y: 1_620)))
      expectEqual(outside.rect.origin, CGPoint(x: -0.25, y: 1.5))
    }

    @Test("LUB-1048: Corner resizing keeps the opposite corner and the mirroring")
    func cornerResizing() throws {
      let start = try require(
        frame(.vfxSource(.init()), transform(x: 480, y: 270, scaleX: 0.5, scaleY: 0.5)))
      let free = start.resized(
        corner: .bottomRight, to: CGPoint(x: 1, y: 0.5), keepsAspectRatio: false)
      expectEqual(free.rect, CGRect(x: 0.25, y: 0.25, width: 0.75, height: 0.25))
      let uniform = start.resized(
        corner: .bottomRight, to: CGPoint(x: 1, y: 0.5), keepsAspectRatio: true)
      expectEqual(uniform.rect, CGRect(x: 0.25, y: 0.25, width: 0.75, height: 0.75))
      let fromTopLeft = start.resized(
        corner: .topLeft, to: CGPoint(x: -0.5, y: 0.5), keepsAspectRatio: false)
      expectEqual(fromTopLeft.rect.minX, -0.5)
      expectEqual(fromTopLeft.rect.maxX, 0.75)
      expectEqual(fromTopLeft.rect.minY, 0.5)

      let mirrored = try require(
        frame(.vfxSource(.init()), transform(x: 1_440, scaleX: -0.5)))
      let wider = mirrored.resized(
        corner: .topLeft, to: CGPoint(x: 0, y: 0), keepsAspectRatio: false)
      expectTrue(wider.width < 0)
      expectEqual(wider.rect, CGRect(x: 0, y: 0, width: 0.75, height: 1))
    }

    @Test("A Clock moves and scales from its measured size")
    func clockFrame() throws {
      let start = try require(
        VideoLayerFrame(
          component: .clock(.init()), transform: transform(),
          canvasWidth: 1_920, canvasHeight: 1_080,
          measuredSize: CGSize(width: 192, height: 108)))
      let resized = start.moved(dx: 0.25, dy: 0.5)
        .resized(corner: .bottomRight, to: CGPoint(x: 0.65, y: 0.6), keepsAspectRatio: false)
      let saved = resized.applied(to: .init(), canvasWidth: 1_920, canvasHeight: 1_080)
      expectEqual(saved.translationX?.num, 480)
      expectEqual(saved.translationY?.num, 540)
      expectEqual(saved.scaleX?.double, 4)
      expectEqual(saved.scaleY?.double, 1)
    }

    @Test("LUB-1072: A Web Widget moves and scales from its viewport size")
    func webWidgetFrame() throws {
      let widget = Ldtx_Workspace_V4_WebWidgetComponent.with {
        $0.viewportWidth = 480
        $0.viewportHeight = 270
      }
      let landscape = try require(frame(.webWidget(widget), transform(x: 960, y: 540)))
      expectEqual(landscape.rect, CGRect(x: 0.5, y: 0.5, width: 0.25, height: 0.25))
      // On Portrait the same viewport covers a larger share of the narrower canvas.
      let portrait = try require(
        frame(.webWidget(widget), transform(), width: 1_080, height: 1_920))
      expectEqual(portrait.width, 480.0 / 1_080)
      expectEqual(portrait.height, 270.0 / 1_920)

      let resized = landscape.moved(dx: -0.25, dy: -0.25)
        .resized(corner: .bottomRight, to: CGPoint(x: 0.75, y: 0.75), keepsAspectRatio: true)
      let saved = resized.applied(to: .init(), canvasWidth: 1_920, canvasHeight: 1_080)
      expectEqual(saved.translationX?.num, 480)
      expectEqual(saved.translationY?.num, 270)
      expectEqual(saved.scaleX?.double, 2)
      expectEqual(saved.scaleY?.double, 2)

      // A viewport that saving would reject has no frame to drag.
      try expectTrue(frame(.webWidget(.init()), transform()) == nil)
    }

    @Test("LUB-1087: Auto layers allow odd positions and scale with live resolution")
    func automaticScreenPlacement() throws {
      let fixture = VideoLayersTestFixture(ids: [2])
      fixture.state.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.videoComponents[0].videoComponent = .screenCaptureVideo(
          .with { $0.internalID = 2 })
      }
      let actions = ToolbarDispatcher()
      let editor = VideoLayersEditorState(
        document: fixture.state, appletData: fixture.data, target: .landscape,
        screenResolution: { actions.screenCaptureStatus($0)?.resolution })
      editor.synchronizeRows()
      editor.selectedLayerID = 2
      expectTrue(editor.selectedFrame == nil)
      actions.screenStatuses[2] = .init(
        state: .capturing, resolution: CGSize(width: 960, height: 540))
      let row = try require(editor.rows[2])
      expectTrue(row.supportsCrop && row.supportsPlacement)
      row.edit("3", at: 0)
      row.edit("2", at: 2)
      row.edit("50", at: 7)
      let saved = try require(editor.preferences.videoLayerTransforms[2])
      expectEqual(saved.translationX?.num, 3)
      expectEqual(saved.scaleX?.double, 2)
      let start = try require(editor.selectedFrame)
      expectEqual(start.width, 0.5)
      expectEqual(start.height, 0.5)
      actions.screenStatuses[2] = .init(
        state: .capturing, resolution: CGSize(width: 1920, height: 1080))
      let grown = try require(editor.selectedFrame)
      expectEqual(grown.width, 1)
      expectEqual(grown.height, 1)
      expectEqual(editor.preferences.videoLayerTransforms[2], saved)
      actions.screenStatuses[2] = .init(state: .unselected)
      expectTrue(editor.selectedFrame == nil)
    }

    @Test("LUB-1048: A dragged frame saves rounded values as one Undo step")
    func committingDraggedFrame() throws {
      let fixture = VideoLayersTestFixture()
      let undoManager = UndoManager()
      undoManager.groupsByEvent = false
      fixture.editor.selectedLayerID = 2
      let start = try require(fixture.editor.selectedFrame)
      undoManager.beginUndoGrouping()
      fixture.editor.commitSelectedFrame(
        start.moved(dx: 0.25, dy: 0.5)
          .resized(
            corner: .bottomRight, to: CGPoint(x: 0.6251, y: 0.75), keepsAspectRatio: false),
        undoManager: undoManager)
      undoManager.endUndoGrouping()
      let saved = try require(fixture.editor.preferences.videoLayerTransforms[2])
      expectEqual(saved.translationX?.num, 480)
      expectEqual(saved.translationX?.den, 1_920)
      expectEqual(saved.translationY?.num, 540)
      expectEqual(saved.scaleX?.double, 0.375)
      expectEqual(saved.scaleY?.double, 0.25)
      expectEqual(
        fixture.editor.rows[2]?.strings, ["480", "540", "0.375", "0.25", "0", "0", "0", "0"])
      undoManager.undo()
      expectTrue(fixture.editor.preferences.videoLayerTransforms[2] == nil)

      fixture.editor.selectedLayerID = nil
      fixture.editor.commitSelectedFrame(start.moved(dx: 0.5, dy: 0))
      expectTrue(fixture.editor.preferences.videoLayerTransforms[2] == nil)
    }
  }
}
