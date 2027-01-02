// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import AVFoundation
import AppKit
import QuartzCore

/// A separate, muted window. No screen, camera or audio access is requested here.
@MainActor
final class Player {
  private let player = AVQueuePlayer()
  private var looper: AVPlayerLooper?
  private let layer = AVPlayerLayer()
  private let window: NSWindow
  private let report: FileHandle
  private let pressure: Pressure?
  private let seconds: Int

  init(movie: URL, size: CGSize, seconds: Int, report: FileHandle, load: Bool) throws {
    guard let screen = NSScreen.main else { throw Failure.noScreen }
    self.seconds = seconds
    self.report = report
    pressure = load ? try Pressure() : nil
    let scale = screen.backingScaleFactor
    let rect = NSRect(
      origin: screen.frame.origin,
      size: CGSize(width: size.width / scale, height: size.height / scale))
    window = NSWindow(
      contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false, screen: screen)
    window.title = "LDTX Benchmark \(ProcessInfo.processInfo.processIdentifier)"
    window.ignoresMouseEvents = true
    window.hasShadow = false
    player.isMuted = true
    player.automaticallyWaitsToMinimizeStalling = false
    looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: movie))
    layer.player = player
    window.contentView?.wantsLayer = true
    window.contentView?.layer = layer
    window.orderFrontRegardless()
    guard let view = window.contentView, window.convertToBacking(view.bounds).size == size else {
      throw Failure.unexpectedSize
    }
    print("\(window.title) • \(Int(size.width)) × \(Int(size.height)) backing pixels")
  }

  enum Failure: Error {
    case noScreen, unexpectedSize, playback, cancelled, timedOut
  }

  func run() async throws {
    let deadline = CACurrentMediaTime() + 20
    while !layer.isReadyForDisplay {
      guard player.status != .failed, looper?.status != .failed else { throw Failure.playback }
      guard CACurrentMediaTime() < deadline else { throw Failure.timedOut }
      try await Task.sleep(for: .milliseconds(50))
    }
    print("Select the benchmark window in LDTX. Start recording, then press Return here.")
    fflush(stdout)
    let ready = await Task.detached { readLine() != nil }.value
    guard ready else { throw Failure.cancelled }
    let start = CACurrentMediaTime()
    let load = pressure.map { work in Task { try await work.run(start: start, seconds: seconds) } }
    player.playImmediately(atRate: 1)
    try report.write(contentsOf: Data("elapsed,loop,mediaTime,rate\n".utf8))
    var next = 120
    var rows = ""
    while true {
      let elapsed = CACurrentMediaTime() - start
      guard let looper, looper.status != .failed, player.status != .failed else {
        throw Failure.playback
      }
      let position = player.currentTime().seconds
      rows += "\(elapsed),\(looper.loopCount),\(position),\(player.rate)\n"
      if elapsed >= Double(next) {
        print("+\(next)s • \(next == 120 ? "warm-up complete" : "measuring")")
        fflush(stdout)
        next += 60
      }
      if elapsed >= Double(seconds + 120) + 1 { break }
      if rows.utf8.count >= 8192 {
        try report.write(contentsOf: Data(rows.utf8))
        rows.removeAll(keepingCapacity: true)
      }
      try await Task.sleep(for: .milliseconds(50))
    }
    player.pause()
    try report.write(contentsOf: Data(rows.utf8))
    try report.close()
    if let load { try await load.value }
    print("Measurement complete. Stop recording in LDTX, then press Return to close.")
    fflush(stdout)
    _ = await Task.detached { readLine() != nil }.value
  }
}

@main
enum ScreenCaptureBench {
  @MainActor static func main() {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    Task { @MainActor in
      do {
        let args = CommandLine.arguments
        guard args.count == 7, let width = Int(args[2]), let height = Int(args[3]),
          (64...7680).contains(width), (64...4320).contains(height),
          let seconds = Int(args[4]), (360...14400).contains(seconds),
          ["idle", "mixed"].contains(args[5])
        else {
          print("Usage: Player MOVIE WIDTH HEIGHT MEASURE_SECONDS idle|mixed NEW_CSV")
          exit(2)
        }
        let file = URL(fileURLWithPath: args[6])
        try Data().write(to: file, options: .withoutOverwriting)
        let player = try Player(
          movie: URL(fileURLWithPath: args[1]), size: CGSize(width: width, height: height),
          seconds: seconds, report: FileHandle(forWritingTo: file), load: args[5] == "mixed")
        try await player.run()
        exit(0)
      } catch {
        FileHandle.standardError.write(Data("Benchmark failed: \(error)\n".utf8))
        exit(1)
      }
    }
    app.run()
  }
}
