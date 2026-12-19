// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import AppKit
import LDTXCorelibs
import QuartzCore
import SwiftUI

struct AudioChannelControl: View {
  @Binding var value: Double
  let peakProvider: () -> Float
  var showsValue = true
  var title = "Gain"

  var body: some View {
    HStack(spacing: 8) {
      WorkspaceEditSlider(value: $value, in: -80...20)
        .accessibilityLabel(title)
        .controlSize(.small)
        .padding(.horizontal, 10)
        .background {
          AudioPeakMeter(peakProvider: peakProvider)
        }
      if showsValue {
        Text(value, format: .number.precision(.fractionLength(1)))
          .monospacedDigit()
          .foregroundStyle(.secondary)
          .frame(width: 44, alignment: .trailing)
        Text("dB").foregroundStyle(.secondary)
      }
    }
  }
}

/// A level meter drawn with Core Animation layers.
///
/// Each update changes only layer geometry, so the meter never invalidates SwiftUI state or
/// the window's layout. Updates run on the view's display link while it is in a window.
struct AudioPeakMeter: NSViewRepresentable {
  let peakProvider: () -> Float

  func makeNSView(context: Context) -> AudioPeakMeterView {
    AudioPeakMeterView(peakProvider: peakProvider)
  }

  func updateNSView(_ view: AudioPeakMeterView, context: Context) {
    view.peakProvider = peakProvider
  }
}

final class AudioPeakMeterView: NSView {
  static let framesPerSecond: Float = 15
  static let cornerRadius: CGFloat = 5
  static let backgroundColor = CGColor(srgbRed: 0.10, green: 0.11, blue: 0.12, alpha: 1)
  /// Level ranges, in the meter's 0...1 scale, and their colors.
  static let segments: [(start: CGFloat, end: CGFloat, color: CGColor)] = [
    (0, 0.7, CGColor(srgbRed: 0.20, green: 0.78, blue: 0.42, alpha: 1)),
    (0.7, 0.85, CGColor(srgbRed: 0.95, green: 0.72, blue: 0.25, alpha: 1)),
    (0.85, 1, CGColor(srgbRed: 0.95, green: 0.28, blue: 0.24, alpha: 1)),
  ]

  var peakProvider: () -> Float
  private(set) var envelope = AudioPeakEnvelope()
  private var lastTimestamp: CFTimeInterval?
  private var displayLink: CADisplayLink?
  private let segmentLayers: [CALayer]

  init(peakProvider: @escaping () -> Float) {
    self.peakProvider = peakProvider
    segmentLayers = Self.segments.map { segment in
      let layer = CALayer()
      layer.backgroundColor = segment.color
      layer.anchorPoint = .zero
      // Level changes replace the geometry immediately instead of animating toward it.
      layer.actions = ["bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
      layer.isHidden = true
      return layer
    }
    super.init(frame: .zero)
    wantsLayer = true
    setAccessibilityElement(false)
    setAccessibilityIdentifier("audioPeakMeter")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

  override func makeBackingLayer() -> CALayer {
    let layer = CALayer()
    layer.backgroundColor = Self.backgroundColor
    layer.cornerRadius = Self.cornerRadius
    layer.cornerCurve = .continuous
    layer.masksToBounds = true
    for segment in segmentLayers { layer.addSublayer(segment) }
    return layer
  }

  override var isFlipped: Bool { true }

  /// The slider drawn over the meter receives all events.
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    displayLink?.invalidate()
    displayLink = nil
    lastTimestamp = nil
    guard window != nil else { return }
    let link = displayLink(target: self, selector: #selector(step(_:)))
    link.preferredFrameRateRange = CAFrameRateRange(
      minimum: Self.framesPerSecond, maximum: Self.framesPerSecond,
      preferred: Self.framesPerSecond)
    link.add(to: .main, forMode: .common)
    displayLink = link
  }

  override func layout() {
    super.layout()
    applyLevel()
  }

  @objc private func step(_ link: CADisplayLink) {
    advance(peak: peakProvider(), timestamp: link.timestamp)
  }

  /// Folds `peak` into the envelope and redraws. Elapsed time is measured from the previous step.
  func advance(peak: Float, timestamp: CFTimeInterval) {
    envelope.update(peak: peak, elapsed: max(0, timestamp - (lastTimestamp ?? timestamp)))
    lastTimestamp = timestamp
    applyLevel()
  }

  /// The layer frames for the current level, in the meter's coordinate space.
  func segmentFrames() -> [CGRect?] {
    let level = CGFloat(envelope.level)
    return Self.segments.map { segment in
      guard level > segment.start else { return nil }
      return CGRect(
        x: bounds.width * segment.start, y: 0,
        width: bounds.width * (min(level, segment.end) - segment.start), height: bounds.height)
    }
  }

  private func applyLevel() {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for (layer, frame) in zip(segmentLayers, segmentFrames()) {
      layer.isHidden = frame == nil
      if let frame { layer.frame = frame }
    }
    CATransaction.commit()
  }
}

struct AudioPeakEnvelope {
  private(set) var decibels: Float = -60
  var level: Float { min(1, max(0, (decibels + 60) / 60)) }

  mutating func update(peak: Float, elapsed: TimeInterval) {
    let measured: Float = peak.isFinite && peak > 0 ? 20 * log10(peak) : -60
    decibels = max(
      -60,
      min(
        0,
        max(measured, decibels - Float(max(0, elapsed)) * (20 / 1.7))))
  }
}
