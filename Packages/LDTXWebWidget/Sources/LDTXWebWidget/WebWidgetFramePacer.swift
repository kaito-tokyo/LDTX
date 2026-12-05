// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

/// Maps real elapsed time to page frames. Page time is `n × 1000 / frameRate` milliseconds, where
/// `n` counts frames since the page became ready. When frames are late or dropped, `n` catches up
/// with real time instead of falling behind: animations skip frames but are never delayed.
public struct WebWidgetFramePacer: Sendable, Equatable {
  /// What to do for a frame.
  public enum Work: Sendable, Equatable {
    /// Tick, capture, draw and publish.
    case render
    /// Only advance page time; nothing is captured or drawn.
    case advance
  }

  public private(set) var frameRate: Int
  /// Frames before `origin`, kept when the frame rate changes so page time never goes back.
  private var baseFrame: Int64 = 0
  /// Seconds since the page became ready at which `baseFrame` began.
  private var origin: Double = 0
  /// The last frame handed out.
  public private(set) var frame: Int64 = -1

  public init(frameRate: Int) {
    self.frameRate = Self.clamped(frameRate)
  }

  /// Page time in milliseconds of `frame`.
  public var pageTime: Double {
    origin * 1_000 + Double(max(frame, baseFrame) - baseFrame) * 1_000 / Double(frameRate)
  }

  /// The frame due at `elapsed` seconds since the page became ready: the latest frame whose time
  /// has come. Returns nil if that frame was already handed out.
  public mutating func nextFrame(at elapsed: Double) -> Int64? {
    let due = baseFrame + Int64(((elapsed - origin) * Double(frameRate)).rounded(.down))
    guard due > frame else { return nil }
    frame = due
    return due
  }

  /// Seconds since the page became ready at which the frame after the last one is due.
  public var nextDeadline: Double {
    origin + Double(frame + 1 - baseFrame) / Double(frameRate)
  }

  /// What a frame does: draw while the widget is shown on any canvas, otherwise only advance.
  public static func work(isVisible: Bool) -> Work {
    isVisible ? .render : .advance
  }

  /// Changes the frame rate from the next frame on. Page time continues from the last frame.
  public mutating func setFrameRate(_ rate: Int) {
    let rate = Self.clamped(rate)
    guard rate != frameRate else { return }
    let time = pageTime / 1_000
    origin = time
    baseFrame = max(frame, 0)
    frameRate = rate
  }

  private static func clamped(_ rate: Int) -> Int {
    min(max(rate, 1), 60)
  }
}
