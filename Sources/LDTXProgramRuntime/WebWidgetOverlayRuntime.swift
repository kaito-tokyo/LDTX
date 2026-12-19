// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import LDTXWebWidget
import Metal
import OSLog

private let webWidgetLogger = Logger(subsystem: "tokyo.kaito.ldtx", category: "web-widget")

/// A page session as the runtime drives it. `WebWidgetHost` is the production session; tests
/// substitute their own.
@MainActor
protocol WebWidgetPageSession: AnyObject {
  func load(_ url: URL)
  func waitUntilReady(timeout: Duration) async throws
  func renderFrame(at time: Double) async throws -> WebWidgetDisplayList
  func advance(to time: Double) async throws
  func setViewportSize(_ size: CGSize)
  var loopbackPolicy: WebWidgetLoopbackPolicy { get set }
}

extension WebWidgetLoopbackPolicy {
  /// The policy a page session enforces for a saved loopback access.
  init(_ access: WebWidgetLoopbackFetchAccess) {
    switch access {
    case .denied: self = .deny
    case .ports(let ports): self = .ports(ports)
    case .allPorts: self = .allowAll
    }
  }
}

extension WebWidgetHost: WebWidgetPageSession {}

/// The time a runtime paces frames and backs off by. Production follows `ContinuousClock`; tests
/// substitute a virtual clock, so what a runtime does never depends on how fast it is scheduled.
struct WebWidgetRuntimeClock {
  /// Time elapsed since an arbitrary origin.
  var now: @MainActor () -> Duration
  var sleep: @MainActor (Duration) async throws -> Void

  static func continuous() -> Self {
    let clock = ContinuousClock()
    let origin = clock.now
    return Self(now: { clock.now - origin }, sleep: { try await clock.sleep(for: $0) })
  }
}

/// Draws display lists on a dedicated serial queue, off the main actor, and publishes them.
// @unchecked Sendable: `renderer` is used only inside closures run on the serial `queue`; the
// other members are immutable `let`s.
final class WebWidgetRenderWorker: @unchecked Sendable {
  private let queue = DispatchQueue(
    label: "tokyo.kaito.ldtx.web-widget-render", qos: .userInitiated)
  private let renderer: MetalWebWidgetRenderer

  init(device: MTLDevice) throws {
    renderer = try MetalWebWidgetRenderer(device: device)
  }

  /// Draws `list` and returns its texture, or nil if the frame was dropped.
  func render(_ list: WebWidgetDisplayList, width: Int, height: Int, scale: Float) async
    -> RetainedOverlayTexture?
  {
    await withCheckedContinuation { continuation in
      queue.async { [renderer] in
        do {
          continuation.resume(
            returning: try renderer.render(list, width: width, height: height, scale: scale))
        } catch {
          webWidgetLogger.error(
            "Web widget render failed: \((error as NSError).domain, privacy: .public) code=\((error as NSError).code, privacy: .public)"
          )
          continuation.resume(returning: nil)
        }
      }
    }
  }
}

/// What a Web Widget runtime is doing with its page.
public enum WebWidgetRuntimeStatus: Equatable, Sendable {
  /// The page is loading and has not become ready yet.
  case loading
  /// The page is ready and producing frames.
  case running
  /// The page failed to load or stopped answering; it is reloaded after a backoff.
  /// `failures` counts consecutive failures.
  case retrying(failures: Int)
  /// The runtime could not be created, so the page never started. It is tried again on the next
  /// synchronization or reload.
  case failedToStart(message: String)
}

/// Runs one Web Widget page for the whole Workspace and publishes its frames to every canvas that
/// shows it.
///
/// While the widget is shown on any canvas, each frame ticks the page, captures it, draws it and
/// publishes the texture. While it is hidden everywhere, frames only advance page time, so the
/// page keeps running. Page time follows real time (`WebWidgetFramePacer`), and at most one frame
/// is in flight. A page that fails to load, or that times out on ten frames in a row, is reloaded
/// after an exponential backoff; the last texture stays on screen meanwhile.
@MainActor
@Observable
final class WebWidgetOverlayRuntime {
  static let readyTimeout: Duration = .seconds(10)
  static let consecutiveTimeoutsBeforeReload = 10
  static let maximumBackoff: Duration = .seconds(60)
  /// Above this many target pixels the canvas is drawn at one target pixel per CSS pixel.
  static let rasterPixelBudget = 8_388_608

  private struct ReloadRequired: Error {}

  @ObservationIgnored let name: String
  @ObservationIgnored let generation = UUID()
  @ObservationIgnored private(set) var component: WebWidgetComponent
  @ObservationIgnored private let board: WebWidgetPublicationBoard
  @ObservationIgnored private let worker: WebWidgetRenderWorker
  @ObservationIgnored private let session: any WebWidgetPageSession
  @ObservationIgnored private let clock: WebWidgetRuntimeClock
  /// Carries the page's audio into the Workspace audio engine, when the widget captures audio.
  @ObservationIgnored let audioFeed: WebWidgetAudioFeed?
  @ObservationIgnored private var task: Task<Void, Never>?
  /// Restarts the page when it changes.
  @ObservationIgnored private var loadGeneration = 0
  @ObservationIgnored private(set) var loadFailures = 0
  /// What the runtime is doing with its page. Observable, for the Inspector.
  private(set) var status = WebWidgetRuntimeStatus.loading

  init(
    name: String, component: WebWidgetComponent, board: WebWidgetPublicationBoard,
    worker: WebWidgetRenderWorker, session: any WebWidgetPageSession,
    clock: WebWidgetRuntimeClock = .continuous(), audioFeed: WebWidgetAudioFeed? = nil
  ) {
    self.name = name
    self.component = component
    self.board = board
    self.worker = worker
    self.session = session
    self.clock = clock
    self.audioFeed = audioFeed
    session.loopbackPolicy = WebWidgetLoopbackPolicy(component.loopbackFetch)
    board.register(name, generation: generation)
  }

  /// The delay before reload attempt `failures`: 1, 2, 4 … seconds, at most a minute.
  static func backoff(failures: Int) -> Duration {
    guard failures > 0 else { return .zero }
    let seconds = 1 << min(failures - 1, 6)
    return min(.seconds(seconds), maximumBackoff)
  }

  /// The raster scale for a canvas that draws at `demanded` target pixels per CSS pixel: 2 when
  /// any canvas magnifies the widget and the budget allows, otherwise 1.
  static func rasterScale(demanded: Float, width: Int, height: Int) -> Float {
    guard demanded > 1, width * height * 4 <= rasterPixelBudget else { return 1 }
    return 2
  }

  func start() {
    guard task == nil else { return }
    loadGeneration += 1
    let generation = loadGeneration
    task = Task { [weak self] in await self?.run(loadGeneration: generation) }
  }

  /// Applies a saved change: a new URL reloads the page, a new viewport only lays it out again,
  /// a new frame rate only changes the pacing, and a new loopback access applies to the next
  /// fetch without a reload.
  func update(_ component: WebWidgetComponent) {
    let previous = self.component
    self.component = component
    if component.viewportWidth != previous.viewportWidth
      || component.viewportHeight != previous.viewportHeight
    {
      session.setViewportSize(
        CGSize(width: component.viewportWidth, height: component.viewportHeight))
    }
    if component.url != previous.url {
      reload()
    }
    if component.loopbackFetch != previous.loopbackFetch {
      session.loopbackPolicy = WebWidgetLoopbackPolicy(component.loopbackFetch)
    }
  }

  /// Loads the page again from the start, as a URL change does, without waiting for a backoff.
  func reload() {
    task?.cancel()
    task = nil
    loadFailures = 0
    start()
  }

  /// Stops the page and its frames. Frames still being drawn are not published, and the page's
  /// audio inputs are removed.
  func retire() {
    task?.cancel()
    task = nil
    board.retire(name, generation: generation)
    audioFeed?.close()
  }

  private func run(loadGeneration: Int) async {
    while !Task.isCancelled, loadGeneration == self.loadGeneration {
      do {
        if loadFailures == 0 { status = .loading }
        guard let url = URL(string: component.url) else { throw WebWidgetError.notReady }
        session.load(url)
        try await session.waitUntilReady(timeout: Self.readyTimeout)
        loadFailures = 0
        status = .running
        try await runFrames()
      } catch is CancellationError {
        return
      } catch {
        guard !Task.isCancelled else { return }
        loadFailures += 1
        status = .retrying(failures: loadFailures)
        webWidgetLogger.error(
          "Web widget reload scheduled after failure \(self.loadFailures, privacy: .public): \((error as NSError).domain, privacy: .public) code=\((error as NSError).code, privacy: .public)"
        )
        do { try await clock.sleep(Self.backoff(failures: loadFailures)) } catch { return }
      }
    }
  }

  private func runFrames() async throws {
    let start = clock.now()
    var pacer = WebWidgetFramePacer(frameRate: component.frameRate)
    var timeouts = 0
    while true {
      try Task.checkCancellation()
      pacer.setFrameRate(component.frameRate)
      let elapsed = clock.now() - start
      let seconds =
        Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) * 1e-18
      guard pacer.nextFrame(at: seconds) != nil else {
        try await clock.sleep(.seconds(max(pacer.nextDeadline - seconds, 0.001)))
        continue
      }
      let demand = board.demand(name)
      do {
        switch WebWidgetFramePacer.work(isVisible: demand.isVisible) {
        case .render:
          let list = try await session.renderFrame(at: pacer.pageTime)
          timeouts = 0
          let width = component.viewportWidth
          let height = component.viewportHeight
          if let texture = await worker.render(
            list, width: width, height: height,
            scale: Self.rasterScale(demanded: demand.scale, width: width, height: height))
          {
            try Task.checkCancellation()
            board.publish(texture, name: name, generation: generation)
          }
        case .advance:
          try await session.advance(to: pacer.pageTime)
          timeouts = 0
        }
      } catch WebWidgetError.timedOut {
        timeouts += 1
        guard timeouts < Self.consecutiveTimeoutsBeforeReload else { throw ReloadRequired() }
      } catch WebWidgetError.captureTooLarge {
        webWidgetLogger.info("Web widget frame dropped: capture exceeds the limits")
      } catch WebWidgetError.malformedCapture {
        webWidgetLogger.info("Web widget frame dropped: malformed capture")
      }
    }
  }
}

/// Owns one Web Widget runtime per Web Widget component of the Workspace. Runtimes are built from
/// the saved Definition only, and are retired when their component leaves it or the Workspace
/// closes. Canvases never create or stop runtimes; they attach to `board`.
@MainActor
@Observable
public final class WebWidgetSessionPool {
  public nonisolated let board: WebWidgetPublicationBoard
  private var runtimes: [String: WebWidgetOverlayRuntime] = [:]
  /// Saved components whose runtime could not be created, with the reason.
  private var startFailures: [String: (component: WebWidgetComponent, message: String)] = [:]
  @ObservationIgnored private let makeRuntime:
    @MainActor (String, WebWidgetComponent, WebWidgetPublicationBoard) throws
      -> WebWidgetOverlayRuntime

  /// Makes a pool whose widgets that capture audio feed `audioEngine`. Without an engine, no
  /// page audio is captured.
  public convenience init(audioEngine: WorkspaceAudioEngine? = nil) {
    let device = MTLCreateSystemDefaultDevice()
    self.init(board: WebWidgetPublicationBoard()) { name, component, board in
      guard let device else { throw MetalWebWidgetRendererError.textureCreationFailed }
      var feed: WebWidgetAudioFeed?
      var audioOutput: (@Sendable (WebWidgetAudioEvent) -> Void)?
      if component.capturesAudio, let audioEngine {
        let created = WebWidgetAudioFeed(engine: audioEngine, widget: name)
        feed = created
        audioOutput = { event in created.receive(event) }
      }
      let session = try WebWidgetHost(
        viewportSize: CGSize(width: component.viewportWidth, height: component.viewportHeight),
        audioOutput: audioOutput)
      return WebWidgetOverlayRuntime(
        name: name, component: component, board: board,
        worker: try WebWidgetRenderWorker(device: device), session: session, audioFeed: feed)
    }
  }

  init(
    board: WebWidgetPublicationBoard,
    makeRuntime:
      @escaping @MainActor (String, WebWidgetComponent, WebWidgetPublicationBoard)
      throws -> WebWidgetOverlayRuntime
  ) {
    self.board = board
    self.makeRuntime = makeRuntime
  }

  var runtimeNames: Set<String> { Set(runtimes.keys) }

  func runtime(named name: String) -> WebWidgetOverlayRuntime? { runtimes[name] }

  /// The status of the runtime for step `name`, or nil if no saved component has that name.
  /// Reading it in a view tracks both the runtime set and the runtime's status.
  public func status(named name: String) -> WebWidgetRuntimeStatus? {
    if let failure = startFailures[name] { return .failedToStart(message: failure.message) }
    return runtimes[name]?.status
  }

  /// Loads the page of the runtime for step `name` again, or tries again to start a runtime that
  /// could not be created. The Workspace is not changed.
  public func reload(named name: String) {
    if let failure = startFailures[name] {
      start(name, failure.component)
    } else {
      runtimes[name]?.reload()
    }
  }

  /// Whether any saved Web Widget has a runtime or failed to start one. Reading it in a view
  /// tracks the runtime set.
  public var hasRuntimes: Bool { !runtimes.isEmpty || !startFailures.isEmpty }

  /// Loads the page of every runtime again, and tries again to start those that failed. The
  /// Workspace is not changed.
  public func reloadAll() {
    for runtime in runtimes.values { runtime.reload() }
    for (name, failure) in startFailures { start(name, failure.component) }
  }

  /// Matches the runtimes to the saved Web Widget components, keyed by step name. Turning audio
  /// capture on or off starts the widget's page again, since its host captures from the start.
  public func synchronize(_ components: [String: WebWidgetComponent]) {
    for (name, runtime) in runtimes
    where components[name]?.capturesAudio != runtime.component.capturesAudio {
      runtime.retire()
      runtimes.removeValue(forKey: name)
    }
    for name in startFailures.keys where components[name] == nil {
      startFailures.removeValue(forKey: name)
    }
    for (name, component) in components {
      if let runtime = runtimes[name] {
        runtime.update(component)
        continue
      }
      start(name, component)
    }
  }

  private func start(_ name: String, _ component: WebWidgetComponent) {
    do {
      let runtime = try makeRuntime(name, component, board)
      startFailures.removeValue(forKey: name)
      runtimes[name] = runtime
      runtime.start()
    } catch {
      webWidgetLogger.error(
        "Web widget runtime creation failed: \((error as NSError).domain, privacy: .public) code=\((error as NSError).code, privacy: .public)"
      )
      startFailures[name] = (component, error.localizedDescription)
    }
  }

  /// Retires every runtime, as when the Workspace closes.
  public func retireAll() {
    synchronize([:])
  }
}
