// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
@testable import LDTXProgramRuntime
import LDTXWebWidget
import Metal
import Testing

@MainActor
private final class FakePageSession: WebWidgetPageSession {
  var loads: [URL] = []
  var viewports: [CGSize] = []
  var renderTimes: [Double] = []
  var advanceTimes: [Double] = []
  var readyError: (any Error)?
  var frameError: (any Error)?
  var loopbackPolicy = WebWidgetLoopbackPolicy.deny

  func load(_ url: URL) { loads.append(url) }

  func waitUntilReady(timeout: Duration) async throws {
    if let readyError { throw readyError }
  }

  func renderFrame(at time: Double) async throws -> WebWidgetDisplayList {
    if let frameError { throw frameError }
    renderTimes.append(time)
    return WebWidgetDisplayList()
  }

  func advance(to time: Double) async throws {
    if let frameError { throw frameError }
    advanceTimes.append(time)
  }

  func setViewportSize(_ size: CGSize) { viewports.append(size) }
}

/// Virtual time for runtimes under test. Sleeping moves the clock forward by exactly the requested
/// duration, so pacing and backoff do not depend on how fast the main actor runs. Each sleep still
/// suspends briefly in real time, so a runtime never monopolizes the main actor.
@MainActor
private final class VirtualClock {
  var now: Duration = .zero
  var sleeps: [Duration] = []

  var runtimeClock: WebWidgetRuntimeClock {
    WebWidgetRuntimeClock(
      now: { self.now },
      sleep: { duration in
        self.sleeps.append(duration)
        self.now += duration
        try await Task.sleep(for: .milliseconds(1))
      })
  }
}

@MainActor
@Suite(.tags(.hard), .timeLimit(.minutes(1)))
struct WebWidgetRuntimeIntegrationTestSuite {
  private static func component(
    url: String = "https://example.com/a", width: Int = 32, height: Int = 32, frameRate: Int = 60
  ) -> WebWidgetComponent {
    WebWidgetComponent(
      url: url, viewportWidth: width, viewportHeight: height, frameRate: frameRate,
      destinationWidth: 0.5, destinationHeight: 0.5)
  }

  private func makePool(clock: VirtualClock = VirtualClock()) throws -> (
    WebWidgetSessionPool, SessionBox
  ) {
    let device = try require(MTLCreateSystemDefaultDevice())
    let box = SessionBox()
    let pool = WebWidgetSessionPool(board: WebWidgetPublicationBoard()) { name, component, board in
      let session = FakePageSession()
      box.sessions[name] = session
      return WebWidgetOverlayRuntime(
        name: name, component: component, board: board,
        worker: try WebWidgetRenderWorker(device: device), session: session,
        clock: clock.runtimeClock)
    }
    return (pool, box)
  }

  @MainActor final class SessionBox {
    fileprivate var sessions: [String: FakePageSession] = [:]
  }

  /// Waits for `condition` however long the main actor takes to get there. Runtimes here run on
  /// virtual time, so the condition is reached after the same steps under any load; the suite's
  /// time limit only catches a runtime that stops making progress.
  private func waitUntil(_ condition: () -> Bool) async throws {
    while !condition() {
      try await Task.sleep(for: .milliseconds(10))
    }
  }

  @Test("LUB-1072: A Web Widget that cannot start reports why and starts on reload")
  func widgetThatCannotStartReportsWhy() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    var failing = true
    let pool = WebWidgetSessionPool(board: WebWidgetPublicationBoard()) { name, component, board in
      if failing { throw MetalWebWidgetRendererError.textureCreationFailed }
      return WebWidgetOverlayRuntime(
        name: name, component: component, board: board,
        worker: try WebWidgetRenderWorker(device: device), session: FakePageSession(),
        clock: VirtualClock().runtimeClock)
    }
    defer { pool.retireAll() }

    pool.synchronize(["v4-1": Self.component()])
    guard case .failedToStart = pool.status(named: "v4-1") else {
      Issue.record(
        "Expected a start failure, got \(String(describing: pool.status(named: "v4-1")))")
      return
    }
    expectTrue(pool.hasRuntimes)
    failing = false
    pool.reload(named: "v4-1")
    expectEqual(pool.status(named: "v4-1"), .loading)
    pool.synchronize([:])
    expectEqual(pool.status(named: "v4-1"), nil)
  }

  @Test("LUB-1072: A hidden Web Widget only advances page time")
  func hiddenWidgetOnlyAdvances() async throws {
    let (pool, box) = try makePool()
    defer { pool.retireAll() }
    pool.synchronize(["v4-1": Self.component()])
    let session = try require(box.sessions["v4-1"])
    try await waitUntil { session.advanceTimes.count >= 3 }
    expectTrue(session.renderTimes.isEmpty)
    expectEqual(session.loads, [URL(string: "https://example.com/a")!])
    // Page time follows the clock one frame at a time and never goes back.
    expectEqual(Array(session.advanceTimes.prefix(3)), [0, 1_000.0 / 60, 2_000.0 / 60])
    expectEqual(session.advanceTimes, session.advanceTimes.sorted())
  }

  @Test("LUB-1072: A Web Widget shown on two canvases publishes one frame to both")
  func sharedAcrossCanvases() async throws {
    let (pool, box) = try makePool()
    defer { pool.retireAll() }
    let landscape = ProgramOverlayTextureStore()
    let portrait = ProgramOverlayTextureStore()
    let landscapeGeneration = UUID()
    let portraitGeneration = UUID()
    landscape.place(
      "v4-1", generation: landscapeGeneration, destination: SIMD4(0, 0, 32, 32),
      source: SIMD4(0, 0, 1, 1))
    portrait.place(
      "v4-1", generation: portraitGeneration, destination: SIMD4(8, 8, 40, 40),
      source: SIMD4(0, 0, 1, 1))
    pool.board.attach("v4-1", store: landscape, generation: landscapeGeneration, scale: 1)
    pool.board.attach("v4-1", store: portrait, generation: portraitGeneration, scale: 1)

    pool.synchronize(["v4-1": Self.component()])
    expectEqual(pool.runtimeNames, ["v4-1"])
    let session = try require(box.sessions["v4-1"])
    try await waitUntil {
      landscape.snapshot()["v4-1"] != nil && portrait.snapshot()["v4-1"] != nil
    }
    expectTrue(!session.renderTimes.isEmpty)
    let landscapeTexture = try require(landscape.snapshot()["v4-1"])
    let portraitTexture = try require(portrait.snapshot()["v4-1"])
    expectEqual(landscapeTexture.destinationRect, SIMD4(0, 0, 32, 32))
    expectEqual(portraitTexture.destinationRect, SIMD4(8, 8, 40, 40))
    expectEqual(landscapeTexture.colorTexture.width, 32)

    // Detaching one canvas leaves the other drawing; detaching both only advances.
    pool.board.detach("v4-1", store: landscape)
    expectTrue(pool.board.demand("v4-1").isVisible)
    pool.board.detach("v4-1", store: portrait)
    expectTrue(!pool.board.demand("v4-1").isVisible)
  }

  @Test("LUB-1072: Web Widget runtimes follow the saved components")
  func runtimesFollowSavedComponents() async throws {
    let clock = VirtualClock()
    let (pool, box) = try makePool(clock: clock)
    defer { pool.retireAll() }
    pool.synchronize(["v4-1": Self.component(), "v4-2": Self.component()])
    expectEqual(pool.runtimeNames, ["v4-1", "v4-2"])
    let first = try require(box.sessions["v4-1"])
    try await waitUntil { first.loads.count == 1 }

    // A viewport change lays the page out again without reloading it.
    pool.synchronize([
      "v4-1": Self.component(width: 64, height: 48), "v4-2": Self.component(),
    ])
    expectEqual(first.viewports, [CGSize(width: 64, height: 48)])
    // A frame rate change only changes the pacing.
    pool.synchronize([
      "v4-1": Self.component(width: 64, height: 48, frameRate: 10), "v4-2": Self.component(),
    ])
    expectEqual(pool.runtime(named: "v4-1")?.component.frameRate, 10)
    let changed = clock.now
    try await waitUntil { clock.now >= changed + .seconds(1) }
    expectEqual(first.loads.count, 1)
    // A URL change reloads.
    pool.synchronize([
      "v4-1": Self.component(url: "https://example.com/b", width: 64, height: 48, frameRate: 10),
      "v4-2": Self.component(),
    ])
    try await waitUntil { first.loads.count == 2 }
    expectEqual(first.loads.last, URL(string: "https://example.com/b"))

    // A removed component's runtime is retired and can no longer publish.
    let removed = try require(pool.runtime(named: "v4-2"))
    pool.synchronize(["v4-1": Self.component(url: "https://example.com/b")])
    expectEqual(pool.runtimeNames, ["v4-1"])
    let device = try require(MTLCreateSystemDefaultDevice())
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .b5g6r5Unorm, width: 1, height: 1, mipmapped: false)
    let texture = try RetainedOverlayTexture(
      colorTexture: try require(device.makeTexture(descriptor: descriptor)))
    expectTrue(!pool.board.publish(texture, name: "v4-2", generation: removed.generation))
  }

  @Test("Turning Web Widget audio capture on or off starts a new runtime")
  func audioCaptureChangeStartsANewRuntime() throws {
    let (pool, _) = try makePool()
    defer { pool.retireAll() }
    pool.synchronize(["v4-1": Self.component()])
    let silent = try require(pool.runtime(named: "v4-1"))
    var capturing = Self.component()
    capturing.capturesAudio = true
    pool.synchronize(["v4-1": capturing])
    let audible = try require(pool.runtime(named: "v4-1"))
    expectTrue(audible !== silent)
    expectTrue(audible.component.capturesAudio)
    // The replaced runtime is retired and can no longer publish.
    let device = try require(MTLCreateSystemDefaultDevice())
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .b5g6r5Unorm, width: 1, height: 1, mipmapped: false)
    let texture = try RetainedOverlayTexture(
      colorTexture: try require(device.makeTexture(descriptor: descriptor)))
    expectTrue(!pool.board.publish(texture, name: "v4-1", generation: silent.generation))
    // Other changes keep the runtime.
    capturing.frameRate = 10
    pool.synchronize(["v4-1": capturing])
    expectTrue(pool.runtime(named: "v4-1") === audible)
  }

  @Test("LUB-1072: Web Widget loopback access applies without a reload")
  func loopbackAccessAppliesWithoutReload() async throws {
    let (pool, box) = try makePool()
    defer { pool.retireAll() }
    pool.synchronize(["v4-1": Self.component()])
    let session = try require(box.sessions["v4-1"])
    expectEqual(session.loopbackPolicy, .allowAll)
    try await waitUntil { session.loads.count == 1 }

    var listed = Self.component()
    listed.loopbackFetch = .ports([50021])
    pool.synchronize(["v4-1": listed])
    expectEqual(session.loopbackPolicy, .ports([50021]))
    var denied = Self.component()
    denied.loopbackFetch = .denied
    pool.synchronize(["v4-1": denied])
    expectEqual(session.loopbackPolicy, .deny)
    expectEqual(session.loads.count, 1)
  }

  @Test("LUB-1072: Web Widget load failures back off and timeouts reload the page")
  func failuresBackOffAndTimeoutsReload() async throws {
    let clock = VirtualClock()
    let (pool, box) = try makePool(clock: clock)
    defer { pool.retireAll() }
    expectEqual(WebWidgetOverlayRuntime.backoff(failures: 1), .seconds(1))
    expectEqual(WebWidgetOverlayRuntime.backoff(failures: 3), .seconds(4))
    expectEqual(WebWidgetOverlayRuntime.backoff(failures: 7), .seconds(60))
    expectEqual(WebWidgetOverlayRuntime.backoff(failures: 30), .seconds(60))

    pool.synchronize(["v4-1": Self.component()])
    let session = try require(box.sessions["v4-1"])
    session.readyError = WebWidgetError.notReady
    try await waitUntil { session.loads.count >= 3 }
    // Every sleep so far is a backoff: the page never became ready.
    expectEqual(Array(clock.sleeps.prefix(2)), [.seconds(1), .seconds(2)])

    // Once ready, ten timed-out frames in a row reload the page.
    session.readyError = nil
    session.frameError = WebWidgetError.timedOut
    let loads = session.loads.count
    try await waitUntil { session.loads.count > loads + 1 }
  }

  @Test("LUB-1072: Web Widget status follows the page, and Reload loads it again")
  func statusAndReload() async throws {
    let (pool, box) = try makePool()
    defer { pool.retireAll() }
    expectTrue(pool.status(named: "v4-1") == nil)
    pool.synchronize(["v4-1": Self.component()])
    let session = try require(box.sessions["v4-1"])
    session.readyError = WebWidgetError.notReady
    expectEqual(pool.status(named: "v4-1"), .loading)
    func failures() -> Int {
      guard case .retrying(let failures) = pool.status(named: "v4-1") else { return 0 }
      return failures
    }
    try await waitUntil { failures() >= 2 }

    session.readyError = nil
    try await waitUntil { pool.status(named: "v4-1") == .running }
    let loads = session.loads.count
    expectEqual(pool.runtime(named: "v4-1")?.loadFailures, 0)

    // Reload starts from the beginning without changing the component.
    session.readyError = WebWidgetError.notReady
    pool.reload(named: "v4-1")
    try await waitUntil { session.loads.count > loads && failures() >= 1 }
    expectEqual(session.loads.last, URL(string: "https://example.com/a"))
    expectEqual(pool.runtime(named: "v4-1")?.component, Self.component())
    pool.reload(named: "v4-unknown")
  }

  @Test("Reloading all Web Widgets loads every page again")
  func reloadAll() async throws {
    let (pool, box) = try makePool()
    defer { pool.retireAll() }
    expectTrue(!pool.hasRuntimes)
    pool.reloadAll()
    pool.synchronize([
      "v4-1": Self.component(), "v4-2": Self.component(url: "https://example.com/b"),
    ])
    expectTrue(pool.hasRuntimes)
    let first = try require(box.sessions["v4-1"])
    let second = try require(box.sessions["v4-2"])
    try await waitUntil { first.loads.count == 1 && second.loads.count == 1 }

    pool.reloadAll()
    try await waitUntil { first.loads.count == 2 && second.loads.count == 2 }
    expectEqual(first.loads.last, URL(string: "https://example.com/a"))
    expectEqual(second.loads.last, URL(string: "https://example.com/b"))
    expectEqual(pool.runtimeNames, ["v4-1", "v4-2"])
  }

  @Test("LUB-1072: Web Widget raster scale follows the most magnified canvas")
  func rasterScaleFollowsCanvases() {
    expectEqual(WebWidgetOverlayRuntime.rasterScale(demanded: 1, width: 1920, height: 1080), 1)
    expectEqual(WebWidgetOverlayRuntime.rasterScale(demanded: 1.5, width: 400, height: 300), 2)
    expectEqual(WebWidgetOverlayRuntime.rasterScale(demanded: 2, width: 1920, height: 1080), 2)
    expectEqual(WebWidgetOverlayRuntime.rasterScale(demanded: 2, width: 2048, height: 1080), 1)
  }
}
