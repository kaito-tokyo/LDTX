// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import AppKit
import CoreMedia
import CoreVideo
import Foundation
@testable import LDTXCapture
import LDTXCorelibs
import LDTXProgramRendering
@_spi(CaptureConversion) @testable import LDTXProgramRuntime
import LDTXWorkspaceAppletModel
@testable import LDTXWorkspaceAppletService
import Metal
import QuartzCore
import ScreenCaptureKit
import Synchronization
import Testing

@MainActor
@Suite(.tags(.hard), .serialized)
struct WorkspaceScreenCapturesIntegrationTestSuite {
  // The two halves encode a 16-bit number and its complement. A sample
  // taken from an unmarked, blank or partly drawn frame must not count.
  private final class Trace: Sendable {
    struct Sample: Sendable {
      let id: Int
      let time: Double
      var tick: Int64 = 0
      var frame: UInt64 = 0
      var copyMS: Double = 0
      var pts: Double?
      var displayTime: Double?
    }
    let source = Mutex([Int: Double]())
    let input = Mutex([Sample]())
    let copied = Mutex([Sample]())
    let output = Mutex([Sample]())

    func read(_ buffer: CVPixelBuffer) -> Int {
      guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return -1 }
      defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
      guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return -1 }
      let row = base.advanced(
        by: CVPixelBufferGetHeight(buffer) / 2 * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0))
      var value: UInt32 = 0
      for i in 0..<32 {
        let x = (2 * i + 1) * CVPixelBufferGetWidth(buffer) / 64
        if row.load(fromByteOffset: x, as: UInt8.self) > 128 { value |= 1 << i }
      }
      return value >> 16 == (~value & 65535) ? Int(value & 65535) : -1
    }

    @MainActor func report(fps: Int, start: Double, end: Double) {
      let samples = output.withLock { $0.filter { $0.time >= start && $0.time < end } }
      let inputs = input.withLock { $0 }
      let copies = copied.withLock { $0 }
      let shown = source.withLock { $0 }
      let times = shown.values.filter { $0 >= start && $0 < end }.sorted()
      let intervals = zip(times, times.dropFirst()).map { ($1 - $0) * 1000 }.sorted()
      if !intervals.isEmpty {
        print(
          "PRESENT fps=\(Double(times.count)/(end-start)) p50=\(intervals[intervals.count/2]) p95=\(intervals[intervals.count*95/100]) max=\(intervals.last ?? 0)"
        )
      }
      var repeated = 0
      var repeatTicks = [Int64]()
      var repeatsWithInputAdvance = 0
      var sourceIDsOmitted = 0
      var strides = [Int: Int]()
      var run = 1
      var longest = 1
      var reversed = 0
      var missedTicks = 0
      var missedFrames = 0
      var noInput = 0
      var noCopy = 0
      var copiedLate = 0
      var unmatched = 0
      var jumps = [Double]()
      var holds = [Double]()
      var lastChange = samples.first?.time ?? start
      var inputIndex = 0
      var copyIndex = 0
      for (a, b) in zip(samples, samples.dropFirst()) {
        missedTicks += max(0, Int(b.tick - a.tick) - 1)
        missedFrames += max(0, Int(b.frame) - Int(a.frame) - 1)
        if a.id >= 0 && b.id >= 0 {
          strides[(b.id - a.id) & 65535, default: 0] += 1
        }
        if b.id == a.id {
          repeatTicks.append(b.tick)
          repeated += 1
          run += 1
          longest = max(longest, run)
          while inputIndex < inputs.count && inputs[inputIndex].time <= a.time { inputIndex += 1 }
          while copyIndex < copies.count && copies[copyIndex].time <= a.time { copyIndex += 1 }
          if inputIndex == inputs.count || inputs[inputIndex].time > b.time {
            noInput += 1
          } else if copyIndex == copies.count || copies[copyIndex].time > b.time {
            if inputs[inputIndex].id != a.id { repeatsWithInputAdvance += 1 }
            noCopy += 1
          } else {
            if inputs[inputIndex].id != a.id { repeatsWithInputAdvance += 1 }
            copiedLate += 1
          }
        } else {
          sourceIDsOmitted += max(0, ((b.id - a.id) & 65535) - 1)
          holds.append((b.time - lastChange) * 1000)
          lastChange = b.time
          run = 1
          if b.id < a.id && a.id - b.id < 32768 { reversed += 1 }
          if let before = shown[a.id], let after = shown[b.id] {
            jumps.append((after - before) * 1000)
          } else {
            unmatched += 1
          }
        }
      }
      holds.append((end - lastChange) * 1000)
      let invalid = samples.filter { $0.id < 0 }.count
      let spacing = zip(repeatTicks, repeatTicks.dropFirst()).map { $1 - $0 }
      print(
        "REPEAT newerInput=\(repeatsWithInputAdvance) skippedIDs=\(sourceIDsOmitted) spacing=\(Array(spacing.prefix(24)))"
      )
      let histogram = strides.keys.sorted().prefix(16).map { "\($0)=\(strides[$0, default: 0])" }
      print("STRIDES " + histogram.joined(separator: " "))
      let windowInputs = inputs.filter { $0.time >= start && $0.time < end }
      let windowCopies = copies.filter { $0.time >= start && $0.time < end }
      func reportOffset(_ name: String, time: (Sample) -> Double?) {
        let offsets = windowInputs.compactMap { sample -> Double? in
          guard let presented = shown[sample.id], let value = time(sample) else { return nil }
          return (value - presented) * 1000
        }.sorted()
        if !offsets.isEmpty {
          print(
            "OFFSET \(name) n=\(offsets.count) p05=\(offsets[offsets.count/20]) p50=\(offsets[offsets.count/2]) p95=\(offsets[offsets.count*95/100])"
          )
        }
      }
      reportOffset("pts", time: \.pts)
      reportOffset("display", time: \.displayTime)
      reportOffset("arrival", time: \.time)
      let inputIDs = Set(inputs.map(\.id))
      let arrivals = Dictionary(
        inputs.map { ($0.id, $0.time) }, uniquingKeysWith: { first, _ in first })
      let ages = samples.compactMap { sample in
        arrivals[sample.id].map { (sample.time - $0) * 1000 }
      }.sorted()
      if !ages.isEmpty {
        print(
          "AGE medianMs=\(ages[ages.count/2]) p95Ms=\(ages[ages.count*95/100]) maxMs=\(ages.last ?? 0)"
        )
      }
      let copyIDs = Set(copies.map(\.id))
      let outputIDs = Set(samples.map(\.id))
      // Bound by displayed IDs to exclude in-flight frames at either edge.
      if let first = samples.first?.id, let last = samples.last?.id, first < last {
        let span = Set(first...last)
        let received = span.intersection(inputIDs)
        let accepted = received.intersection(copyIDs)
        let lost = accepted.subtracting(outputIDs)
        let short = zip(copies, copies.dropFirst()).filter {
          lost.contains($0.id) && $1.time - $0.time < 1 / Double(fps)
        }.count
        print(
          "LOSS span=\(span.count) absentInput=\(span.count-received.count) beforeCopy=\(received.count-accepted.count) afterCopy=\(lost.count) replacedWithinTick=\(short)"
        )
      }
      let unused = windowCopies.dropLast(2).filter { !outputIDs.contains($0.id) }.count
      let untracked = samples.filter { !inputIDs.contains($0.id) || !copyIDs.contains($0.id) }.count
      expectTrue(!samples.isEmpty && invalid == 0 && untracked == 0)
      expectTrue(windowInputs.allSatisfy { $0.id >= 0 })
      expectTrue(reversed == 0)
      print(
        "PATH input=\(windowInputs.count) copies=\(windowCopies.count) unused=\(unused) untracked=\(untracked)"
      )
      let over = jumps.filter { $0 > 2000.0 / Double(fps) }.count
      print(
        "TRACE frames=\(samples.count) invalid=\(invalid) repeats=\(repeated) maxRun=\(longest) backwards=\(reversed) ticksLost=\(missedTicks) framesLost=\(missedFrames) noInput=\(noInput) noCopy=\(noCopy) copyInWindow=\(copiedLate) unmatched=\(unmatched) jumpsOver2=\(over) jumpMax=\(jumps.max() ?? 0) holdMax=\(holds.max() ?? 0)"
      )
    }
  }

  @MainActor private final class Motion: NSObject {
    var trace: Trace?
    let surface = CAMetalLayer()
    let presented = Mutex(0)
    let queue = MTLCreateSystemDefaultDevice()?.makeCommandQueue()
    var ticks = 0
    var moving = false

    @objc func step(_ link: CADisplayLink) {
      ticks += 1
      guard moving, let drawable = surface.nextDrawable(), let command = queue?.makeCommandBuffer()
      else { return }
      let pass = MTLRenderPassDescriptor()
      pass.colorAttachments[0].texture = drawable.texture
      pass.colorAttachments[0].loadAction = .clear
      pass.colorAttachments[0].storeAction = .store
      let red = Double(abs(ticks % 120 - 60)) / 60
      pass.colorAttachments[0].clearColor = MTLClearColorMake(red, 0.3, 1 - red, 1)
      command.makeRenderCommandEncoder(descriptor: pass)?.endEncoding()
      let id = ticks & 65535
      if trace != nil, let stripe = queue?.device.makeBuffer(length: 640 * 4 * 8),
        let blit = command.makeBlitCommandEncoder()
      {
        let pixels = stripe.contents().assumingMemoryBound(to: UInt32.self)
        let bits = id | ((65535 - id) << 16)
        for i in 0..<32 {
          let pixel: UInt32 = bits & (1 << i) == 0 ? 0xff00_0000 : 0xffff_ffff
          pixels.advanced(by: i * 20).initialize(repeating: pixel, count: 20)
        }
        for i in 1..<8 { memcpy(pixels.advanced(by: i * 640), pixels, 640 * 4) }
        blit.copy(
          from: stripe, sourceOffset: 0, sourceBytesPerRow: 640 * 4,
          sourceBytesPerImage: 640 * 4 * 8, sourceSize: MTLSize(width: 640, height: 8, depth: 1),
          to: drawable.texture, destinationSlice: 0, destinationLevel: 0,
          destinationOrigin: MTLOrigin(x: 0, y: 176, z: 0))
        blit.endEncoding()
      }
      drawable.addPresentedHandler { [weak self, trace] drawable in
        if drawable.presentedTime > 0 { trace?.source.withLock { $0[id] = drawable.presentedTime } }
        if drawable.presentedTime > 0 { self?.presented.withLock { $0 += 1 } }
      }
      command.present(drawable)
      command.commit()
    }
  }

  private final class TracedWriter: ScreenVideoFrameWriting {
    let writer: ScreenVideoFrameWriter
    let trace: Trace
    init(settings: ScreenVideoSettings, trace: Trace) {
      writer = ScreenVideoFrameWriter(settings: settings)
      self.trace = trace
    }

    func copy(_ source: CVPixelBuffer, time: CMTime) throws -> CapturedVideoFrame {
      let start = CACurrentMediaTime()
      let frame = try writer.copy(source, time: time)
      let end = CACurrentMediaTime()
      let id = trace.read(frame.pixelBuffer)
      trace.copied.withLock {
        $0.append(.init(id: id, time: end, copyMS: (end - start) * 1000))
      }
      return frame
    }
  }

  // @unchecked Sendable: only the serial SCStream delivery queue calls writer.copy.
  private final class Probe: NSObject, SCStreamOutput, @unchecked Sendable {
    struct Counts {
      var complete = 0
      var idle = 0
      var other = 0
      var copyMS: [Double] = []
      var pts: [Double] = []
    }
    let counts = Mutex(Counts())
    let copyEnabled = Mutex(false)
    enum Policy: Sendable, Equatable {
      case runtime
      case every
      case timestamp(Int)
      case afterRender
      case coalesced
      case staged(Int)
    }
    let policy = Mutex(Policy.every)
    let permit = Mutex(true)
    let queue = DispatchQueue(label: "screen.cadence", qos: .userInitiated)
    // @unchecked Sendable: the sample is accessed only on the stream's serial queue.
    private struct Pending: @unchecked Sendable {
      let buffer: CVPixelBuffer
      let time: CMTime
      let id: Int
    }
    private let pending = Mutex<Pending?>(nil)

    func select(_ mode: Policy) {
      queue.sync {
        staged.withLock { $0.removeAll() }
        pending.withLock { $0 = nil }
        permit.withLock { $0 = true }
        policy.withLock { $0 = mode }
      }
    }
    private let staged = Mutex<[Pending]>([])

    func didDeliver() {
      if scheduler != nil { return }
      if case .staged = policy.withLock({ $0 }) {
        queue.async { [self] in
          guard case .staged = policy.withLock({ $0 }) else { return }
          let next = staged.withLock { $0.isEmpty ? nil : $0.removeFirst() }
          if let next { copy(next.buffer, time: next.time, id: next.id) }
        }
        return
      }
      guard policy.withLock({ $0 == .coalesced }) else {
        permit.withLock { $0 = true }
        return
      }
      queue.async { [self] in
        guard policy.withLock({ $0 == .coalesced }) else { return }
        let next = pending.withLock { held in
          defer { held = nil }
          return held
        }
        permit.withLock { $0 = next == nil }
        if let next { copy(next.buffer, time: next.time, id: next.id) }
      }
    }
    let lastBucket = Mutex<Int64?>(nil)
    let rawSlot = ScreenVideoSlot()
    private let writer: ScreenVideoFrameWriter
    let scheduler: ScreenVideoFrameScheduler?

    let trace: Trace?
    init(settings: ScreenVideoSettings, trace: Trace?, plan: ScreenVideoPlan?) {
      self.trace = trace
      writer = ScreenVideoFrameWriter(settings: settings)
      if let plan, let trace {
        scheduler = ScreenVideoFrameScheduler(
          plan: plan, writer: TracedWriter(settings: settings, trace: trace),
          availabilityChanged: { _ in },
          ended: { _ in Issue.record("Unexpected stream termination") })
      } else {
        scheduler = nil
      }
    }

    func stream(
      _ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType
    ) {
      let info =
        CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
        as? [[SCStreamFrameInfo: Any]]
      let status = (info?.first?[.status] as? Int).flatMap(SCFrameStatus.init(rawValue:))
      guard status == .complete || status == .started, sample.isValid,
        let buffer = sample.imageBuffer
      else {
        if status == .blank || status == .stopped || status == .suspended {
          pending.withLock { $0 = nil }
          staged.withLock { $0.removeAll() }
          scheduler?.receive(.blank)
          rawSlot.publish(nil)
        }
        counts.withLock {
          if status == .idle { $0.idle += 1 } else { $0.other += 1 }
        }
        return
      }
      let pts = sample.presentationTimeStamp.seconds
      counts.withLock {
        $0.complete += 1
        $0.pts.append(pts)
      }
      guard copyEnabled.withLock({ $0 }) else { return }
      let id = trace?.read(buffer) ?? -1
      if let trace {
        let timestamp = (info?.first?[.displayTime] as? UInt64).map {
          CMClockMakeHostTimeFromSystemUnits($0).seconds
        }
        trace.input.withLock {
          $0.append(.init(id: id, time: CACurrentMediaTime(), pts: pts, displayTime: timestamp))
        }
      }
      switch policy.withLock({ $0 }) {
      case .runtime:
        scheduler?.receive(.frame(buffer, sample.presentationTimeStamp))
        return
      case .every: break
      case .staged(let depth):
        staged.withLock {
          if $0.count >= depth { $0.removeFirst() }
          $0.append(Pending(buffer: buffer, time: sample.presentationTimeStamp, id: id))
        }
        return
      case .coalesced:
        let allowed = permit.withLock { available in
          defer { available = false }
          return available
        }
        if !allowed {
          pending.withLock {
            $0 = Pending(buffer: buffer, time: sample.presentationTimeStamp, id: id)
          }
          return
        }
      case .afterRender:
        guard
          permit.withLock({ available in
            defer { available = false }
            return available
          })
        else { return }
      case .timestamp(let rate):
        guard sample.presentationTimeStamp.isNumeric else { return }
        let bucket = CMTimeConvertScale(
          sample.presentationTimeStamp, timescale: Int32(rate), method: .roundTowardNegativeInfinity
        ).value
        guard
          lastBucket.withLock({ last in
            guard last != bucket else { return false }
            last = bucket
            return true
          })
        else { return }
      }
      copy(buffer, time: sample.presentationTimeStamp, id: id)
    }

    private func copy(_ buffer: CVPixelBuffer, time: CMTime, id: Int) {
      let start = CACurrentMediaTime()
      do {
        dispatchPrecondition(condition: .onQueue(queue))
        rawSlot.publish(try writer.copy(buffer, time: time))
      } catch {
        Issue.record(error)
      }
      trace?.copied.withLock { $0.append(.init(id: id, time: CACurrentMediaTime())) }
      let duration = (CACurrentMediaTime() - start) * 1000
      counts.withLock { $0.copyMS.append(duration) }
    }
  }

  @Test(
    "LUB-1087: Separate source, capture, copy and Program cadence",
    .enabled(if: ProcessInfo.processInfo.environment["LDTX_SCREEN_CADENCE"] != nil))
  func screenCadence() async throws {
    let seconds = max(
      3, Int(ProcessInfo.processInfo.environment["LDTX_SCREEN_CADENCE"] ?? "") ?? 10)
    _ = NSApplication.shared
    let window = NSWindow(
      contentRect: NSRect(x: 40, y: 40, width: 640, height: 360),
      styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView?.wantsLayer = true
    let layer = try require(window.contentView?.layer)
    layer.backgroundColor = NSColor.blue.cgColor
    let motion = Motion()
    let foreground = ProcessInfo.processInfo.environment["LDTX_SCREEN_FOREGROUND"] == "1"
    let comparison = ProcessInfo.processInfo.environment["LDTX_SCREEN_COMPARE"]
    let compare = comparison != nil
    let fps = comparison == "30" ? 30 : 60
    let traceMode = ProcessInfo.processInfo.environment["LDTX_SCREEN_TRACE"]
    let production = traceMode == "runtime"
    let direct = ProcessInfo.processInfo.environment["LDTX_SCREEN_DIRECT"] == "1"
    let sweep = traceMode == "sweep"
    let tracing =
      compare
      && (production || traceMode == "buffer" || traceMode == "1" || traceMode == "coalesced"
        || sweep)
    let sourceFPS = Int(ProcessInfo.processInfo.environment["LDTX_SCREEN_SOURCE_FPS"] ?? "") ?? 0
    if tracing {
      motion.surface.framebufferOnly = false
      motion.surface.drawableSize = CGSize(width: 640, height: 360)
    }
    if foreground {
      window.level = .floating
      window.center()
    }
    motion.surface.frame = layer.bounds
    motion.surface.device = try require(motion.queue).device
    motion.moving = true
    layer.addSublayer(motion.surface)
    window.orderFrontRegardless()
    defer { window.close() }
    let link = window.displayLink(target: motion, selector: #selector(Motion.step(_:)))
    if compare, let screen = window.screen {
      let maximum = screen.maximumFramesPerSecond
      print(
        "DISPLAY maximum=\(maximum) minInterval=\(screen.minimumRefreshInterval) maxInterval=\(screen.maximumRefreshInterval) granularity=\(screen.displayUpdateGranularity)"
      )
      let preferred = Float(sourceFPS > 0 ? min(sourceFPS, maximum) : maximum)
      link.preferredFrameRateRange = CAFrameRateRange(
        minimum: min(60, preferred), maximum: preferred, preferred: preferred)
    }
    link.add(to: .main, forMode: .common)
    defer { link.invalidate() }
    func baseline(_ probe: Probe?) async throws {
      try await Task.sleep(for: .seconds(1))
      let ticks = motion.ticks
      let shown = motion.presented.withLock { $0 }
      probe?.counts.withLock { $0 = .init() }
      let start = CACurrentMediaTime()
      try await Task.sleep(for: .seconds(seconds))
      let elapsed = CACurrentMediaTime() - start
      let delivered = probe?.counts.withLock { $0.complete } ?? 0
      let presented = motion.presented.withLock { $0 } - shown
      print(
        "BASELINE visible=\(window.occlusionState.contains(.visible)) capture=\(probe != nil) link=\(Double(motion.ticks-ticks)/elapsed) presented=\(Double(presented)/elapsed) complete=\(Double(delivered)/elapsed)"
      )
    }
    if !tracing { try await baseline(nil) }
    let content = try await SCShareableContent.currentProcess
    let source = try require(content.windows.first { $0.windowID == window.windowNumber })
    let only4K = production && ProcessInfo.processInfo.environment["LDTX_SCREEN_4K_ONLY"] == "1"
    let widths = only4K ? [3840] : (foreground ? [1920] : [1920, 3840])
    for width in widths {
      let limits: [Int32] =
        compare ? [Int32(fps), 0, 0, Int32(fps)] : (foreground ? [60, 0, 60] : [60, 0, 61, 60])
      var reverse = false
      for limit in tracing ? [Int32(0)] : limits {
        let height = width * 9 / 16
        let settings = try require(
          ScreenVideoSettings(width: width, height: height, frameRate: fps, showsCursor: false))
        let trace = tracing ? Trace() : nil
        motion.trace = trace
        let display = ScreenVideoDisplay.resolve(
          ids: [window.screen?.cgDirectDisplayID ?? 0], in: ScreenVideoDisplay.current)
        let plan = production ? ScreenVideoPlan(display: display, fps: fps) : nil
        let probe = Probe(settings: settings, trace: trace, plan: plan)
        defer { probe.scheduler?.retire() }
        let configuration = try settings.configuration(for: require(settings.fixedSize))
        configuration.minimumFrameInterval = limit == 0 ? .zero : CMTime(value: 1, timescale: limit)
        let stream = SCStream(
          filter: SCContentFilter(desktopIndependentWindow: source), configuration: configuration,
          delegate: nil)
        try stream.addStreamOutput(
          probe, type: .screen,
          sampleHandlerQueue: probe.queue)
        let frames = ScreenVideoFrameStore()
        if let scheduler = probe.scheduler {
          print("APPLIED \(scheduler.timing.quality) fps=\(fps) direct=\(direct)")
          frames.install(scheduler, for: 1)
        } else {
          frames.install(probe.rawSlot, for: 1)
        }
        var config = ProgramRuntimeConfiguration(
          composite: CompositeProgramDefinition(steps: [
            CompositeProgramStep(
              id: "v4-1", component: .inputCameraDevice(.init(destinationX: direct ? 0 : 1)))
          ]), audioChannels: [], canvasWidth: width, canvasHeight: height,
          outputWidth: width, outputHeight: height, frameRate: fps, timeSeconds: 0,
          videoPTSMasterCameraID: nil, cameraIDsByInputKey: [:],
          screenCaptureIDsByInputKey: ["v4-1": 1], cameraInputColorOverrides: [:],
          backgroundRemovalInputKeys: [])
        config.screenFrames = frames

        let runtime = ProgramRuntime(
          captureSessionCoordinator: WorkspaceCaptureSessionCoordinator())
        runtime.updateProgram(config)
        try await stream.startCapture()
        do {
          print("CONFIG width=\(width) limit=\(limit)")
          if !compare { try await baseline(probe) }
          probe.copyEnabled.withLock { $0 = true }
          runtime.startPreview()
          defer { runtime.stopPreview() }
          let changes = Mutex((last: UInt16?.none, count: 0, delivered: 0))
          let subscription =
            compare
            ? runtime.subscribeFrames { @Sendable frame in
              let now = CACurrentMediaTime()
              probe.didDeliver()
              if let trace {
                let id = trace.read(frame.pixelBuffer)
                trace.output.withLock {
                  $0.append(
                    .init(
                      id: id, time: now, tick: frame.clockTick?.index ?? 0, frame: frame.frameID))
                }
              }
              let buffer = frame.pixelBuffer
              guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
                return
              }
              defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
              guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return }
              let offset =
                CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
                * (trace == nil ? height / 4 : height / 8) + width / 2
              let color = base.load(fromByteOffset: offset, as: UInt16.self)
              changes.withLock {
                $0.delivered += 1
                if $0.last != color { $0.count += 1 }
                $0.last = color
              }
            } : nil
          defer { subscription?.cancel() }
          // Repeat in reverse order so each policy runs both early and late.
          var modes: [(Bool, Probe.Policy)] = [(false, .every), (true, .every)]
          if compare {
            modes = [(true, .every)]
            if limit == 0 {
              modes += [(true, .timestamp(fps)), (true, .afterRender)]
              if reverse { modes.reverse() }
            }
          }
          if limit == 0 { reverse.toggle() }
          if tracing { modes = [(true, .every), (true, .afterRender), (true, .coalesced)] }
          if traceMode == "coalesced" || sweep { modes = [(true, .coalesced)] }
          if traceMode == "buffer" {
            modes = [(true, .coalesced), (true, .staged(1)), (true, .staged(2))]
          }
          if production { modes = [(true, .runtime)] }
          for (moving, mode) in modes {
            probe.select(mode)
            motion.moving = moving
            motion.surface.isHidden = !moving
            if moving {
              layer.removeAnimation(forKey: "color")
            } else {
              let animation = CABasicAnimation(keyPath: "backgroundColor")
              animation.fromValue = NSColor.blue.cgColor
              animation.toValue = NSColor.orange.cgColor
              animation.duration = 2
              animation.autoreverses = true
              animation.repeatCount = .infinity
              layer.add(animation, forKey: "color")
            }
            try await Task.sleep(for: .seconds(1))
            let first = try require(frames.latestFrame(for: 1)).sequenceNumber
            let visible = window.occlusionState.contains(.visible)
            let startFrame = try require(runtime.latestFrame()).frameID
            let ticks = motion.ticks
            let shown = motion.presented.withLock { $0 }
            probe.counts.withLock { $0 = .init() }
            let initialChanges = changes.withLock { $0 }
            let cpuStart = clock()
            let start = CACurrentMediaTime()
            var segments: [(Int, Double, Double)] = []
            if sweep {
              let maximum = max(1, window.screen?.maximumFramesPerSecond ?? 60)
              for requested in [maximum, 60, 48, 90, maximum, 60] {
                let rate = Float(min(maximum, requested))
                let begin = CACurrentMediaTime()
                link.preferredFrameRateRange = CAFrameRateRange(
                  minimum: rate, maximum: rate, preferred: rate)
                try await Task.sleep(for: .seconds(seconds))
                segments.append((Int(rate), begin, CACurrentMediaTime()))
              }
            } else {
              try await Task.sleep(for: .seconds(seconds))
            }
            let elapsed = CACurrentMediaTime() - start
            let cpu = Double(clock() - cpuStart) / Double(CLOCKS_PER_SEC) / elapsed * 100
            let linkTicks = motion.ticks - ticks
            let presented = motion.presented.withLock { $0 } - shown
            let finalChanges = changes.withLock { $0 }
            let stats = probe.counts.withLock { $0 }
            let copies = try require(frames.latestFrame(for: 1)).sequenceNumber - first
            let rendered = try require(runtime.latestFrame()).frameID - startFrame
            let times =
              (production
              ? trace?.copied.withLock {
                $0.filter { $0.time >= start && $0.time < start + elapsed }.map(\.copyMS)
              } ?? [] : stats.copyMS).sorted()
            if compare {
              let rates = [
                Double(linkTicks), Double(presented),
                Double(stats.complete), Double(copies), Double(rendered),
                Double(finalChanges.delivered - initialChanges.delivered),
                Double(finalChanges.count - initialChanges.count), times.reduce(0, +),
              ].map { $0 / elapsed }
              let labels = [
                "link", "presented", "input", "copies", "render", "delivered", "changes",
                "copyMsPerSecond",
              ]
              let values = zip(labels, rates).map { "\($0)=\($1)" }.joined(separator: " ")
              print("COMPARE \(width) \(limit) \(mode) \(values) cpu=\(cpu)")
              if let trace {
                for (rate, begin, finish) in segments {
                  print("SEGMENT requested=\(rate)")
                  trace.report(fps: fps, start: begin, end: finish)
                }
                if sweep { print("SEGMENT total") }
                trace.report(fps: fps, start: start, end: start + elapsed)
                var stale = 0
                var missedSource = 0
                for pause in 0..<10 {
                  try await Task.sleep(for: .milliseconds(103 + pause * 7))
                  motion.moving = false
                  let finalTick = motion.ticks & 65535
                  try await Task.sleep(for: .milliseconds(250))
                  let last = trace.input.withLock { $0.last?.id }
                  if last != finalTick { missedSource += 1 }
                  if trace.output.withLock({ $0.last?.id }) != last { stale += 1 }
                  motion.moving = true
                }
                print("PAUSE stale=\(stale) missedSource=\(missedSource)")
                if mode == .coalesced || production { expectEqual(stale, 0) }
              }
              expectTrue(finalChanges.count > initialChanges.count)
              if mode != .every { expectTrue(Double(copies) <= elapsed * Double(fps) + 3) }
            }
            try require(!times.isEmpty)
            let gaps = zip(stats.pts, stats.pts.dropFirst()).filter { $1 - $0 > 0.025 }.count
            let intervals = zip(stats.pts, stats.pts.dropFirst()).map { ($1 - $0) * 1000 }.sorted()
            print(
              "CADENCE w=\(width) limit=\(limit) metal=\(moving) visible=\(visible)"
                + " link=\(Double(linkTicks)/elapsed) presented=\(Double(presented)/elapsed)"
                + " complete=\(Double(stats.complete)/elapsed) idle=\(Double(stats.idle)/elapsed) other=\(stats.other)"
                + " copied=\(Double(copies)/elapsed) render=\(Double(rendered)/elapsed) gaps=\(gaps)"
                + " copyP95=\(times[times.count*95/100]) median=\(intervals.isEmpty ? 0 : intervals[intervals.count/2])"
            )
          }
        } catch {
          try? await stream.stopCapture()
          throw error
        }
        try await stream.stopCapture()
      }
    }
    if !tracing { try await baseline(nil) }
  }

  @Test(
    "LUB-1087: Select a window, application and display with the system picker",
    .enabled(if: ProcessInfo.processInfo.environment["LDTX_SCREEN_PICKER"] != nil))
  func liveSystemPicker() async throws {
    _ = NSApplication.shared
    let choices: [(String, SCContentSharingPickerMode)] = [
      ("window", .singleWindow), ("application", .singleApplication),
      ("display", .singleDisplay),
    ]
    var choice = choices[0]
    let pool = WorkspaceScreenCaptures { completion in
      ScreenVideoPicker.shared.present(modes: choice.1) { result in
        if case .success(let selected as SelectedTarget) = result {
          print("PICKER style=\(selected.filter.style.rawValue)")
          let filter = selected.filter
          var count: Int?
          if #available(macOS 15.2, *), choice.1 == .singleApplication {
            count = filter.includedApplications.count
            print("PICKER included applications=\(filter.includedApplications.count)")
          }
          expectTrue(Self.matches(choice.1, style: filter.style, applicationCount: count))
        }
        completion(result)
      }
    }
    defer { pool.shutdown() }
    var model = definition()
    model.videoComponents[0].videoComponent = .screenCaptureVideo(
      .with {
        $0.internalID = 1
        $0.width = 640
        $0.height = 360
      })
    pool.synchronize(model)
    let id: Int64 = ProcessInfo.processInfo.environment["LDTX_SCREEN_AUTO"] == "1" ? 2 : 1
    let requested = ProcessInfo.processInfo.environment["LDTX_SCREEN_PICKER"] ?? ""
    let modes = choices.filter {
      requested == "1" || requested.split(separator: ",").contains(Substring($0.0))
    }
    try require(!modes.isEmpty)
    for item in modes {
      choice = item
      let kind = item.0
      print("PICKER selecting \(kind)")
      try require(pool.select(id))
      let deadline = ContinuousClock.now + .seconds(120)
      while pool.isSelecting(id), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(100))
      }
      try require(!pool.isSelecting(id))
      try await until {
        pool.resolution(for: id) != nil
          || pool.state(for: id) != .starting && pool.state(for: id) != .capturing
      }
      let frame = pool.frames.latestFrame(for: id)
      print("PICKER \(kind) received=\(frame != nil) state=\(pool.state(for: id))")
      let pixels = try require(frame).pixelBuffer
      expectEqual(pool.resolution(for: id), CVImageBufferGetEncodedSize(pixels))
      pool.stop(id)
      try await Task.sleep(for: .seconds(1))
    }
    expectTrue(await pool.shutdownAndWait().isEmpty)
  }

  // The picker restricts the selection. Its filter describes the resulting stream,
  // which can be display-bound even for a single application.
  private static func matches(
    _ mode: SCContentSharingPickerMode, style: SCShareableContentStyle, applicationCount: Int? = nil
  )
    -> Bool
  {
    switch mode {
    case .singleWindow: style == .window
    case .singleApplication:
      (style == .application || style == .display)
        && (applicationCount == nil || applicationCount == 1)
    case .singleDisplay: style == .display
    default: false
    }
  }

  @Test("LUB-1087: Application selection can produce a display-bound stream")
  func pickerStyles() {
    expectTrue(Self.matches(.singleWindow, style: .window))
    expectTrue(Self.matches(.singleApplication, style: .display, applicationCount: 1))
    expectTrue(!Self.matches(.singleApplication, style: .display, applicationCount: 0))
    expectTrue(!Self.matches(.singleApplication, style: .display, applicationCount: 2))
    expectTrue(Self.matches(.singleApplication, style: .application))
    expectTrue(Self.matches(.singleDisplay, style: .display))
    expectTrue(!Self.matches(.singleApplication, style: .window))
    expectTrue(!Self.matches(.singleDisplay, style: .window))
  }

  @Test("LUB-1087: Denying permission leaves no frames and permits a fresh choice")
  func permissionDenied() async throws {
    let picker = Picker()
    let pool = WorkspaceScreenCaptures(present: picker.present)
    pool.synchronize(definition())
    var errors: [NSError] = []
    expectTrue(pool.select(1) { errors.append($0 as NSError) })
    let finish = try require(picker.pending)
    picker.pending = nil
    let error = NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userDeclined.rawValue)
    finish(.failure(error))
    expectEqual(errors, [error])
    expectEqual(pool.selectionErrors[1], error.localizedDescription)
    expectEqual(pool.state(for: 1), .unselected)
    expectTrue(pool.frames.latestFrame(for: 1) == nil)
    expectTrue(pool.select(1))
    picker.finish(Target())
    try await until { pool.state(for: 1) == .capturing }
    expectTrue(pool.selectionErrors[1] == nil)
    expectTrue(await pool.shutdownAndWait().isEmpty)
  }

  @Test(
    "LUB-1087: Measure live screen capture and composition",
    .enabled(if: ProcessInfo.processInfo.environment["LDTX_SCREEN_BENCH"] != nil))
  func liveScreenBenchmark() async throws {
    let seconds = max(3, Int(ProcessInfo.processInfo.environment["LDTX_SCREEN_BENCH"] ?? "") ?? 10)
    _ = NSApplication.shared
    let window = NSWindow(
      contentRect: NSRect(x: 40, y: 40, width: 640, height: 360),
      styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView?.wantsLayer = true
    let layer = try require(window.contentView?.layer)
    layer.backgroundColor = NSColor.blue.cgColor
    let animation = CABasicAnimation(keyPath: "backgroundColor")
    animation.fromValue = NSColor.blue.cgColor
    animation.toValue = NSColor.orange.cgColor
    animation.duration = 2
    animation.autoreverses = true
    animation.repeatCount = .infinity
    layer.add(animation, forKey: "color")
    window.orderFrontRegardless()
    defer { window.close() }
    try await Task.sleep(for: .milliseconds(250))
    let content = try await SCShareableContent.currentProcess
    let source = try require(content.windows.first { $0.windowID == window.windowNumber })
    let target = SelectedTarget(filter: SCContentFilter(desktopIndependentWindow: source))
    let pool = WorkspaceScreenCaptures { completion in
      completion(.success(target))
      return true
    }
    defer { pool.shutdown() }
    for width in [1920, 3840] {
      let height = width * 9 / 16
      var model = definition()
      model.videoComponents[0].videoComponent = .screenCaptureVideo(
        .with {
          $0.internalID = 1
          $0.width = UInt32(width)
          $0.height = UInt32(height)
        })
      pool.synchronize(model)
      if width == 1920 { expectTrue(pool.select(1)) }
      try await until {
        if case .failed = pool.state(for: 1) { return true }
        return pool.frames.latestFrame(for: 1) != nil
      }
      try await until { pool.timing(for: 1) != nil }
      let timing = try require(pool.timing(for: 1))
      print("SCREEN start \(width) \(pool.state(for: 1)) \(timing.quality)")
      let first = try require(pool.frames.latestFrame(for: 1))
      expectEqual(CVPixelBufferGetWidth(first.pixelBuffer), width)
      var config = ProgramRuntimeConfiguration(
        composite: CompositeProgramDefinition(steps: [
          CompositeProgramStep(id: "v4-1", component: .inputCameraDevice(.init()))
        ]), audioChannels: [], canvasWidth: width, canvasHeight: height,
        outputWidth: width, outputHeight: height, frameRate: 60, timeSeconds: 0,
        videoPTSMasterCameraID: nil, cameraIDsByInputKey: [:],
        screenCaptureIDsByInputKey: ["v4-1": 1], cameraInputColorOverrides: [:],
        backgroundRemovalInputKeys: [])
      config.screenFrames = pool.frames
      for direct in [false, true] {
        config.composite.steps[0].component = .inputCameraDevice(
          .init(destinationX: direct ? 0 : 1))
        let renderer = ActiveProgramRenderer(
          captureSessionCoordinator: WorkspaceCaptureSessionCoordinator())
        renderer.beginSession(1)
        defer { renderer.endSession(1) }
        let destinations = ProgramDestinationState(composite: config.composite).snapshot()
        let start = CACurrentMediaTime()
        let initial = try require(pool.frames.latestFrame(for: 1)).sequenceNumber
        var times: [Double] = []
        var tick = 0
        var nextSample = 0
        while CACurrentMediaTime() - start < Double(seconds) {
          if tick >= nextSample {
            var info = task_vm_info()
            var size = mach_msg_type_number_t(
              MemoryLayout<task_vm_info>.size / MemoryLayout<integer_t>.size)
            let capacity = Int(size)
            let status = withUnsafeMutablePointer(to: &info) { pointer in
              pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &size)
              }
            }
            if status == KERN_SUCCESS {
              print(
                "SCREEN memory \(width) \(direct) t=\(tick/60) MiB=\(info.phys_footprint/1_048_576)"
              )
            }
            nextSample += 600
          }
          let before = CACurrentMediaTime()
          let clockTick = WorkspaceProgramClockTick(
            timelineID: direct ? 2 : 1, index: Int64(tick), presentationTime: nil,
            uptimeSeconds: before, frameRate: 60, isKeyFrameTick: tick.isMultiple(of: 120))
          try autoreleasepool {
            let inputs = ProgramTickInputs(
              configuration: config, preferences: .init(), destinations: destinations,
              tick: clockTick)
            let frame = try renderer.render(
              configuration: config, sessionID: 1, frameID: UInt64(tick + 1), clockTick: clockTick,
              inputs: inputs)
            pool.frames.didRender(clockTick, snapshot: inputs.screens)
            if tick == 0 { expectEqual(CVPixelBufferGetWidth(frame.pixelBuffer), width) }
          }
          times.append((CACurrentMediaTime() - before) * 1000)
          tick = max(tick + 1, Int((CACurrentMediaTime() - start) * 60))
          let delay = start + Double(tick) / 60 - CACurrentMediaTime()
          if delay > 0 { try await Task.sleep(for: .seconds(delay)) } else { await Task.yield() }
        }
        let elapsed = CACurrentMediaTime() - start
        let count = try require(pool.frames.latestFrame(for: 1)).sequenceNumber - initial
        times.sort()
        print(
          "SCREEN width=\(width) direct=\(direct) input=\(Double(count)/elapsed) render=\(Double(times.count)/elapsed) p95ms=\(times[times.count*95/100])"
        )
        expectTrue(count > 1)
      }
    }
    let other = WorkspaceScreenCaptures { completion in
      completion(.success(target))
      return true
    }
    defer { other.shutdown() }
    var duplicate = definition()
    duplicate.videoComponents[0].videoComponent = .screenCaptureVideo(
      .with {
        $0.internalID = 1
        $0.width = 640
        $0.height = 360
      })
    other.synchronize(duplicate)
    expectTrue(other.select(1))
    expectTrue(other.select(2))
    try await until {
      other.frames.latestFrame(for: 1) != nil && other.frames.latestFrame(for: 2) != nil
    }
    let previous = try require(other.frames.latestFrame(for: 2)).sequenceNumber
    expectTrue(await pool.shutdownAndWait().isEmpty)
    other.stop(1)
    try await until { (other.frames.latestFrame(for: 2)?.sequenceNumber ?? 0) > previous }
    window.close()
    try await until { other.frames.latestFrame(for: 2) == nil }
    try await Task.sleep(for: .seconds(2))
    expectTrue(other.frames.latestFrame(for: 2) == nil)
    print("SCREEN closed \(other.state(for: 2))")
    expectTrue(other.state(for: 2) != .capturing)
    expectTrue(await other.shutdownAndWait().isEmpty)
  }
  @Test(
    "LUB-1087: Follow the backing pixels of a live resizable window",
    .enabled(if: ProcessInfo.processInfo.environment["LDTX_SCREEN_NATIVE"] == "1"))
  func nativeWindowCapture() async throws {
    _ = NSApplication.shared
    let window = NSWindow(
      contentRect: NSRect(x: 80, y: 80, width: 400, height: 260),
      styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.ignoresMouseEvents = true
    window.title = "LDTX Native Capture Test"
    window.backgroundColor = .systemBlue
    window.orderFrontRegardless()
    defer { window.close() }
    try await Task.sleep(for: .milliseconds(250))
    let own = try await SCShareableContent.currentProcess
    let src = try require(own.windows.first { $0.windowID == window.windowNumber })
    let target = SelectedTarget(filter: SCContentFilter(desktopIndependentWindow: src))
    let pool = WorkspaceScreenCaptures { completion in
      completion(.success(target))
      return true
    }
    defer { pool.shutdown() }
    var model = definition()
    model.videoComponents[0].videoComponent = .screenCaptureVideo(
      .with {
        $0.internalID = 1
        $0.width = 320
        $0.height = 180
      })
    pool.synchronize(model)
    expectTrue(pool.select(1))
    expectTrue(pool.select(2))
    func check() async throws {
      let size = window.frame.size
      let scale = window.backingScaleFactor
      let pixels = CGSize(
        width: ceil(size.width * scale / 2) * 2, height: ceil(size.height * scale / 2) * 2)
      try await until {
        pool.resolution(for: 2) == pixels
          && pool.resolution(for: 1) == CGSize(width: 320, height: 180)
      }
      let frame = try require(pool.frames.latestFrame(for: 2))
      expectEqual(CVImageBufferGetEncodedSize(frame.pixelBuffer), pixels)
      print("NATIVE \(size) @\(scale) -> \(pixels), Custom 320 × 180")
    }
    try await check()
    let session = try require(pool.frames.latestFrame(for: 2)).captureSessionID
    for size in [CGSize(width: 610, height: 400), CGSize(width: 321, height: 189)] {
      window.setFrame(CGRect(origin: window.frame.origin, size: size), display: true)
      try await check()
    }
    for i in 0..<24 {
      let width = i.isMultiple(of: 2) ? 680 - i : 420 + i
      window.setFrame(CGRect(x: 80, y: 80, width: width, height: 300 + i), display: true)
      try await Task.sleep(for: .milliseconds(10))
    }
    try await check()
    expectEqual(pool.frames.latestFrame(for: 2)?.captureSessionID, session)
    // Saving a different size policy keeps the target and the other capture.
    let automatic = model
    model.videoComponents[1].videoComponent = .screenCaptureVideo(
      .with {
        $0.internalID = 2
        $0.hidesCursor = true
        $0.width = 640
        $0.height = 360
      })
    pool.synchronize(model)
    try await until { pool.resolution(for: 2) == CGSize(width: 640, height: 360) }
    pool.synchronize(automatic)
    try await check()
    pool.stop(2)
    expectTrue(pool.resolution(for: 2) == nil)
    // A reused filter still has the initial dimensions of the window.
    expectTrue(pool.select(2))
    try await check()
    expectTrue(await pool.shutdownAndWait().isEmpty)
  }

  @MainActor private final class Picker {
    var pending: ScreenVideoPicker.Completion?
    func present(_ callback: @escaping ScreenVideoPicker.Completion) -> Bool {
      guard pending == nil else { return false }
      pending = callback
      return true
    }
    func finish(_ target: Target?) {
      let callback = pending
      pending = nil
      callback?(.success(target))
    }
  }

  private final class Target: ScreenVideoTarget {
    var displayIDs: [UInt32] = [42]
    var failStart = false
    var streams: [Stream] = []
    var delayStart = false
    func makeStream(
      settings: ScreenVideoSettings, receive: @escaping @Sendable (ScreenVideoEvent) -> Void
    )
      throws -> any ScreenVideoStream
    {
      let stream = Stream(settings: settings, receive: receive)
      stream.delayStart = delayStart
      stream.failStart = failStart
      streams.append(stream)
      return stream
    }
  }

  private final class Stream: ScreenVideoStream {
    let settings: ScreenVideoSettings
    let receive: @Sendable (ScreenVideoEvent) -> Void
    var delayStart = false
    var continuation: CheckedContinuation<Void, Never>?
    var stops = 0
    var failStart = false
    var stopError: NSError?
    var delayStop = false
    var stopContinuation: CheckedContinuation<Void, Never>?
    var finishSystemStop: (@MainActor () async -> Void)?
    func finishAfterSystemStop() async { await finishSystemStop?() }

    init(settings: ScreenVideoSettings, receive: @escaping @Sendable (ScreenVideoEvent) -> Void) {
      self.settings = settings
      self.receive = receive
    }
    func start() async throws {
      if delayStart { await withCheckedContinuation { continuation = $0 } }
      if failStart { throw CocoaError(.fileReadUnknown) }
    }
    func stop() async throws {
      stops += 1
      if delayStop { await withCheckedContinuation { stopContinuation = $0 } }
      if let stopError { throw stopError }
    }
  }

  private func definition() -> Ldtx_Workspace_V4_WorkspaceDefinitionV4 {
    .with {
      $0.videoComponents = [
        .with {
          $0.videoComponent = .screenCaptureVideo(
            .with {
              $0.internalID = 1
              $0.width = 4
              $0.height = 4
            })
        },
        .with {
          $0.videoComponent = .screenCaptureVideo(
            .with {
              $0.internalID = 2
              $0.hidesCursor = true
            })
        },
      ]
    }
  }

  private func until(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while !condition() && ContinuousClock.now < deadline { await Task.yield() }
    try require(condition())
  }

  @Test(
    "LUB-1087: Only saved screen components capture, with independent lifecycle and video-only settings"
  )
  func lifecycle() async throws {
    let picker = Picker()
    let pool = WorkspaceScreenCaptures(present: picker.present)
    let target = Target()
    var saved = definition()
    expectTrue(!pool.select(1))
    pool.synchronize(saved)
    expectTrue(pool.select(1))
    expectTrue(!pool.select(2))
    picker.finish(target)
    try await until { pool.state(for: 1) == .capturing }
    expectEqual(pool.timing(for: 1)?.quality, .bestEffort)
    let first = try require(target.streams.first)
    expectEqual(first.settings.frameRate, 60)
    expectTrue(first.settings.showsCursor)
    let config = try first.settings.configuration(for: require(first.settings.fixedSize))
    expectEqual(config.minimumFrameInterval, .zero)
    expectTrue(!config.capturesAudio && !config.captureMicrophone)
    expectEqual(config.pixelFormat, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
    expectTrue(pool.select(1))
    picker.finish(nil)
    expectEqual(pool.state(for: 1), .capturing)
    pool.synchronize(saved)
    expectEqual(target.streams.count, 1)
    expectTrue(pool.select(2))
    picker.finish(target)
    try await until { pool.state(for: 2) == .capturing }
    let second = try require(target.streams.last)
    expectTrue(!second.settings.showsCursor)
    expectTrue(second.settings.fixedSize == nil)
    expectTrue(pool.resolution(for: 2) == nil)
    let native = try second.settings.configuration(
      for: require(ScreenVideoSize(width: 8, height: 4)))
    expectTrue(!native.scalesToFit && config.scalesToFit)
    expectEqual(native.width, 8)
    expectEqual(native.height, 4)
    saved.videoComponents.removeLast()
    saved.canvasConfiguration = .with { $0.frameRate = 30 }
    pool.synchronize(saved)
    try await until { pool.state(for: 1) == .capturing && second.stops == 1 }
    expectEqual(first.stops, 0)
    expectTrue(pool.timing(for: 2) == nil)
    expectEqual(pool.savedSettings(for: 1)?.frameRate, 30)
    expectEqual(target.streams.count, 2)
    expectTrue(!pool.select(2))
    expectTrue(await pool.shutdownAndWait().isEmpty)
    expectTrue(target.streams.allSatisfy { $0.stops == 1 })
    expectTrue(!pool.select(1))
  }

  @Test("LUB-1087: Auto derives even native extents from screen geometry and backing scale")
  func directSize() throws {
    let points = CGSize(width: 351, height: 211)
    expectEqual(
      ScreenVideoSize(points: points, scale: 1), ScreenVideoSize(width: 352, height: 212))
    expectEqual(
      ScreenVideoSize(points: points, scale: 2), ScreenVideoSize(width: 702, height: 422))
    expectTrue(ScreenVideoSize(points: .zero, scale: 2) == nil)
    expectTrue(ScreenVideoSize(points: points, scale: .infinity) == nil)
    expectTrue(ScreenVideoSize(points: points, scale: 0) == nil)
    expectTrue(ScreenVideoSize(points: points, scale: .nan) == nil)
    // Screen coordinates and backing scale change independently from the old surface.
    var info: [SCStreamFrameInfo: Any] = [
      .scaleFactor: CGFloat(2),
      .screenRect: CGRect(x: -100, y: 7, width: 600, height: 410).dictionaryRepresentation,
      // An application filter can have windows covering only part of the captured display.
      .boundingRect: CGRect(x: 20, y: 20, width: 170, height: 210).dictionaryRepresentation,
      .contentRect: CGRect(x: 0, y: 0, width: 450, height: 307.5).dictionaryRepresentation,
      .contentScale: CGFloat(0.75),
    ]
    let expected = ScreenVideoSize(width: 1200, height: 820)
    expectEqual(ScreenVideoSize(frame: info), expected)
    info[.screenRect] = nil
    expectEqual(ScreenVideoSize(frame: info), expected)
    info[.contentScale] = CGFloat.zero
    expectTrue(ScreenVideoSize(frame: info) == nil)
    info[.screenRect] = CGRect(origin: .zero, size: points).dictionaryRepresentation
    info[.scaleFactor] = CGFloat(1)
    expectEqual(ScreenVideoSize(frame: info), ScreenVideoSize(width: 352, height: 212))
  }

  @Test(
    "LUB-1087: Auto discards transitional surfaces and coalesces back-to-back resizes",
    .timeLimit(.minutes(1)))
  func directResizeQueue() async throws {
    let initial = try require(ScreenVideoSize(width: 4, height: 4))
    let changes = ScreenVideoResizes(initial: initial)
    var updates = changes.changes.makeAsyncIterator()
    let first = try input()
    let second = try input(width: 8, height: 8)
    func frame(_ points: CGFloat, _ scale: CGFloat, _ zoom: CGFloat) -> [SCStreamFrameInfo: Any] {
      [
        .screenRect: CGRect(x: 0, y: 0, width: points, height: points).dictionaryRepresentation,
        .scaleFactor: scale, .contentScale: zoom,
      ]
    }
    expectTrue(changes.accepts(first, info: frame(4, 1, 1)))
    expectTrue(!changes.accepts(first, info: frame(6, 1, 4 / 6)))
    expectTrue(!changes.accepts(first, info: frame(4, 2, 0.5)))
    let grown = await updates.next()
    expectEqual(grown, ScreenVideoSize(width: 8, height: 8))
    expectTrue(changes.accepts(second, info: frame(4, 2, 1)))
    expectTrue(!changes.accepts(second, info: frame(4, 1, 1)))
    // A reversal while a configuration update is in flight must not be lost.
    expectTrue(changes.accepts(second, info: frame(4, 2, 1)))
    let restored = await updates.next()
    expectEqual(restored, grown)
    expectTrue(!changes.accepts(second, info: frame(4, 2, 0.5)))
    expectTrue(changes.accepts(second, info: frame(7, 1, 1)))
  }

  @Test(
    "LUB-1087: Recheck system termination after draining the last Auto resize",
    arguments: [false, true])
  func stopDuringResize(systemEnded: Bool) async throws {
    let initial = try require(ScreenVideoSize(width: 4, height: 4))
    let output = ScreenVideoOutput(receive: { _ in }, resizes: ScreenVideoResizes(initial: initial))
    var finishResize: CheckedContinuation<Void, Never>?
    let updates = Task { @MainActor in
      await withCheckedContinuation { finishResize = $0 }
    }
    defer { finishResize?.resume() }
    try await until { finishResize != nil }
    var stops = 0
    let stopping = Task { @MainActor in
      try await output.stop(after: updates) { stops += 1 }
    }
    try await until { updates.isCancelled }
    expectEqual(stops, 0)
    if systemEnded {
      output.didStop(
        with: NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userStopped.rawValue))
    }
    finishResize?.resume()
    finishResize = nil
    try await stopping.value
    expectEqual(stops, systemEnded ? 0 : 1)
  }

  @Test("LUB-1087: Publish the first valid image even if a window stays idle after startup")
  func firstStillFrame() throws {
    func sample(_ status: SCFrameStatus, _ index: Int64, width: Int = 4) throws -> CMSampleBuffer {
      let image = try input(width: width)
      let description = try CMVideoFormatDescription(imageBuffer: image)
      let timing = CMSampleTimingInfo(
        duration: CMTime(value: 1, timescale: 60),
        presentationTimeStamp: CMTime(value: index, timescale: 60), decodeTimeStamp: .invalid)
      let result = try CMSampleBuffer(
        imageBuffer: image, formatDescription: description, sampleTiming: timing)
      let info = try require(
        CMSampleBufferGetSampleAttachmentsArray(result, createIfNecessary: true)
          as? [NSMutableDictionary])
      info[0][SCStreamFrameInfo.status.rawValue] = status.rawValue
      return result
    }
    let events = Mutex([CMTime]())
    let size = try require(ScreenVideoSize(width: 4, height: 4))
    let output = ScreenVideoOutput(
      receive: { event in
        if case .frame(_, let time) = event { events.withLock { $0.append(time) } }
      }, resizes: ScreenVideoResizes(initial: size))
    let first = try sample(.started, 1)
    output.receiveSample(first, of: .screen)
    output.receiveSample(try sample(.idle, 2), of: .screen)
    expectEqual(events.withLock { $0 }, [first.presentationTimeStamp])
    output.receiveSample(try sample(.started, 3, width: 8), of: .screen)
    output.receiveSample(try sample(.started, 4), of: .audio)
    output.setActive(false)
    output.receiveSample(try sample(.started, 5), of: .screen)
    output.setActive(true)
    let changed = try sample(.complete, 6)
    output.receiveSample(changed, of: .screen)
    expectEqual(
      events.withLock { $0 }, [first.presentationTimeStamp, changed.presentationTimeStamp])
  }

  @Test("LUB-1087: Closing every shared window clears the image until a new active frame")
  func inactiveStream() async throws {
    let pool = WorkspaceScreenCaptures()
    defer { pool.shutdown() }
    let target = Target()
    pool.synchronize(definition())
    pool.start(target, for: 2)
    try await until { pool.state(for: 2) == .capturing }
    let deliver = try require(target.streams.first).receive
    let frames = Mutex(0)
    let output = ScreenVideoOutput(
      receive: { event in
        if case .frame = event { frames.withLock { $0 += 1 } }
        deliver(event)
      }, resizes: nil)
    output.receiveFrame(try input(), at: .zero, info: [:])
    try await until { pool.frames.latestFrame(for: 2) != nil }
    output.setActive(false)
    expectTrue(pool.frames.latestFrame(for: 2) == nil)
    output.receiveFrame(try input(width: 6), at: .zero, info: [:])
    expectEqual(frames.withLock { $0 }, 1)
    try await until { pool.state(for: 2) == .unavailable && pool.resolution(for: 2) == nil }
    output.setActive(true)
    expectTrue(pool.frames.latestFrame(for: 2) == nil)
    output.receiveFrame(try input(width: 8), at: .zero, info: [:])
    try await until { pool.resolution(for: 2) == CGSize(width: 8, height: 4) }
    expectEqual(pool.state(for: 2), .capturing)
    expectEqual(target.streams.count, 1)

    output.setActive(false)
    var stops = 0
    try await output.stop(after: nil) { stops += 1 }
    expectEqual(stops, 1)
    output.didStop(
      with: NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userStopped.rawValue))
    output.setActive(true)
    output.receiveFrame(try input(), at: .zero, info: [:])
    expectEqual(frames.withLock { $0 }, 2)
  }

  @Test("LUB-1087: Live Auto sizes follow the published frame across resize, blank and stop")
  func liveDirectResolution() async throws {
    let picker = Picker()
    let pool = WorkspaceScreenCaptures(present: picker.present)
    defer { pool.shutdown() }
    let target = Target()
    let saved = definition()
    pool.synchronize(saved)
    expectTrue(pool.select(2))
    picker.finish(target)
    try await until { pool.state(for: 2) == .capturing }
    let stream = try require(target.streams.first)
    for width in [4, 10, 8, 4] {
      let frame = try input(width: width, height: 6)
      stream.receive(.frame(frame, .zero))
      let size = CGSize(width: width, height: 6)
      try await until { pool.resolution(for: 2) == size }
      let output = try require(pool.frames.latestFrame(for: 2))
      expectEqual(CVPixelBufferGetWidth(output.pixelBuffer), width)
      expectTrue(output.pixelBuffer !== frame)
      pool.synchronize(saved)
    }
    expectEqual(target.streams.count, 1)
    stream.receive(.blank)
    try await until { pool.state(for: 2) == .unavailable && pool.resolution(for: 2) == nil }
    stream.receive(.frame(try input(width: 8), .zero))
    try await until { pool.resolution(for: 2) == CGSize(width: 8, height: 4) }
    expectTrue(pool.select(2))
    picker.finish(nil)
    expectEqual(pool.resolution(for: 2), CGSize(width: 8, height: 4))
    stream.receive(.failed("Resize failed"))
    try await until { stream.stops == 1 }
    expectEqual(pool.state(for: 2), .failed("Resize failed"))
    expectTrue(pool.resolution(for: 2) == nil && pool.frames.latestFrame(for: 2) == nil)
    expectTrue(pool.select(2))
    picker.finish(target)
    try await until { pool.state(for: 2) == .capturing }
    let replacement = try require(target.streams.last)
    stream.receive(.frame(try input(width: 8), .zero))
    replacement.receive(.frame(try input(), .zero))
    try await until { pool.resolution(for: 2) == CGSize(width: 4, height: 4) }
    pool.stop(2)
    expectTrue(pool.resolution(for: 2) == nil)
    expectTrue(await pool.shutdownAndWait().isEmpty)
  }

  @Test("LUB-1087: A frame delivered before startup completes stays hidden until installation")
  func earlyDirectFrame() async throws {
    let picker = Picker()
    let pool = WorkspaceScreenCaptures(present: picker.present)
    let target = Target()
    target.delayStart = true
    pool.synchronize(definition())
    expectTrue(pool.select(2))
    picker.finish(target)
    try await until { target.streams.first?.continuation != nil }
    let stream = try require(target.streams.first)
    defer { pool.shutdown() }
    do {
      defer { stream.continuation?.resume() }
      // Once the input is released the copy queue has finished its publication.
      weak var source: CVPixelBuffer?
      do {
        let buffer = try input(width: 8)
        source = buffer
        stream.receive(.frame(buffer, .zero))
      }
      try await until { source == nil }
      await Task.yield()
      expectEqual(pool.state(for: 2), .starting)
      expectTrue(pool.resolution(for: 2) == nil && pool.frames.latestFrame(for: 2) == nil)
    }
    try await until { pool.state(for: 2) == .capturing }
    expectEqual(pool.resolution(for: 2), CGSize(width: 8, height: 4))
    expectTrue(pool.frames.latestFrame(for: 2) != nil)
    expectTrue(await pool.shutdownAndWait().isEmpty)
  }

  @Test("LUB-1087: Custom rejects an unexpected size even when the buffer is valid NV12")
  func fixedSizeMismatch() async throws {
    let picker = Picker()
    let pool = WorkspaceScreenCaptures(present: picker.present)
    let target = Target()
    pool.synchronize(definition())
    expectTrue(pool.select(1))
    picker.finish(target)
    try await until { pool.state(for: 1) == .capturing }
    let stream = try require(target.streams.first)
    stream.receive(.frame(try input(width: 8), .zero))
    try await until { stream.stops == 1 }
    if case .failed = pool.state(for: 1) {} else { Issue.record("Accepted the wrong fixed size") }
    expectTrue(pool.frames.latestFrame(for: 1) == nil)
    expectTrue(await pool.shutdownAndWait().isEmpty)
  }

  @Test(
    "LUB-1087: Closing during start stops only a live stream and ignores stale selection",
    arguments: [false, true])
  func closeDuringStart(systemEnded: Bool) async throws {
    let picker = Picker()
    let pool = WorkspaceScreenCaptures(present: picker.present)
    let target = Target()
    pool.synchronize(definition())
    target.delayStart = true
    pool.select(1)
    picker.finish(target)
    try await until { target.streams.first?.continuation != nil }
    let stream = try require(target.streams.first)
    pool.select(2)
    pool.shutdown()
    picker.finish(target)
    if systemEnded { stream.receive(.ended(nil)) }
    stream.continuation?.resume()
    expectTrue(await pool.shutdownAndWait().isEmpty)
    expectEqual(target.streams.count, 1)
    expectEqual(stream.stops, systemEnded ? 0 : 1)
    expectEqual(pool.state(for: 1), .unselected)
  }

  @Test(
    "LUB-1087: Close and replacement stop a pending stream only if it starts",
    arguments: [false, true], [false, true])
  func changeDuringStart(replace: Bool, failStart: Bool) async throws {
    let pool = WorkspaceScreenCaptures()
    let target = Target()
    let replacement = Target()
    pool.synchronize(definition())
    target.delayStart = true
    target.failStart = failStart
    pool.start(target, for: 2)
    try await until { target.streams.first?.continuation != nil }
    let stream = try require(target.streams.first)
    if failStart { stream.stopError = NSError(domain: "StopBeforeStart", code: 1) }
    pool.onStopFailure = { _ in Issue.record("Unexpected stop failure") }
    if replace {
      pool.start(replacement, for: 2)
    } else {
      pool.shutdown()
    }
    stream.continuation?.resume()
    if replace {
      try await until { pool.state(for: 2) != .starting }
      expectEqual(pool.state(for: 2), .capturing)
      expectEqual(replacement.streams.count, 1)
    }
    expectTrue(await pool.shutdownAndWait().isEmpty)
    expectEqual(stream.stops, failStart ? 0 : 1)
    if replace { expectEqual(replacement.streams.first?.stops, 1) }
  }

  @Test("LUB-1087: A local stream failure still requires one explicit stop")
  func localFailureNeedsStop() async throws {
    let pool = WorkspaceScreenCaptures()
    let target = Target()
    pool.synchronize(definition())
    pool.start(target, for: 1)
    try await until { pool.state(for: 1) == .capturing }
    let stream = try require(target.streams.first)
    stream.receive(.failed("Configuration failed"))
    try await until { pool.state(for: 1) == .failed("Configuration failed") }
    expectTrue(await pool.shutdownAndWait().isEmpty)
    expectEqual(stream.stops, 1)
  }

  @Test("LUB-1087: A stop failure belongs to the active input or to the Workspace after removal")
  func stopFailureDuringRemoval() async throws {
    let pool = WorkspaceScreenCaptures()
    var failures: [NSError] = []
    pool.onStopFailure = { failures.append($0) }
    let target = Target()
    pool.synchronize(definition())
    let error = NSError(domain: "ScreenStopTest", code: 17)
    for removed in [false, true] {
      pool.start(target, for: 1)
      try await until { pool.state(for: 1) == .capturing }
      let stream = try require(target.streams.last)
      stream.stopError = error
      stream.delayStop = true
      pool.stop(1)
      try await until { stream.stopContinuation != nil }
      if removed {
        pool.synchronize(.init())
        pool.synchronize(definition())
      }
      stream.stopContinuation?.resume()
      if removed {
        try await until { !failures.isEmpty }
        expectEqual(pool.state(for: 1), .unselected)
      } else {
        try await until { pool.state(for: 1) == .failed(error.localizedDescription) }
        expectTrue(failures.isEmpty)
      }
    }
    expectTrue(await pool.shutdownAndWait().isEmpty)
    expectEqual(failures, [error])
  }

  @Test(
    "LUB-1051: Close drains every screen before reporting a stop failure",
    arguments: [false, true])
  func closeWithScreenStopError(stopAlreadyPending: Bool) async throws {
    let picker = Picker()
    let pool = WorkspaceScreenCaptures(present: picker.present)
    pool.onStopFailure = { _ in Issue.record("Close should report its own failures") }
    let target = Target()
    pool.synchronize(definition())
    for id: Int64 in [1, 2] {
      expectTrue(pool.select(id))
      picker.finish(target)
      try await until { pool.state(for: id) == .capturing }
    }
    let failing = target.streams[0]
    let delayed = target.streams[1]
    let error = NSError(
      domain: "ScreenStopTest", code: 17,
      userInfo: [NSLocalizedDescriptionKey: "Could not stop the shared window."])
    failing.stopError = error
    delayed.delayStop = true
    if stopAlreadyPending {
      failing.delayStop = true
      pool.stop(1)
      try await until { failing.stopContinuation != nil }
    }
    pool.shutdown()
    failing.stopContinuation?.resume()
    var finished = false
    let close = Task { @MainActor in
      defer { finished = true }
      return await pool.shutdownAndWait()
    }
    try await until { failing.stops == 1 && delayed.stopContinuation != nil }
    expectTrue(!finished)
    delayed.stopContinuation?.resume()
    expectEqual(await close.value, [error])
    expectTrue(finished)
    expectEqual(delayed.stops, 1)
    expectTrue(!pool.select(1))
    expectTrue(await pool.shutdownAndWait().isEmpty)
    expectEqual(failing.stops, 1)
    expectEqual(delayed.stops, 1)
  }

  // Keep the real idle fallback outside tests that advance Program ticks by hand.
  private func makeProgramTicks() -> (Int64) -> WorkspaceProgramClockTick {
    let epoch = Double(DispatchTime.now().uptimeNanoseconds) / 1e9 + 60
    return { index in
      .init(
        timelineID: 1, index: index, presentationTime: nil,
        uptimeSeconds: epoch + Double(index) / 60, frameRate: 60, isKeyFrameTick: index == 0)
    }
  }

  @Test("LUB-1087: A saved rate or display change replaces the policy on the same stream")
  func liveQuality() async throws {
    @MainActor final class Displays {
      var list = [ScreenVideoDisplay(id: 42, minimumInterval: 0.02, maximumInterval: 0.02)]
    }
    let screens = Displays()
    let picker = Picker()
    let pool = WorkspaceScreenCaptures(displays: { screens.list }, present: picker.present)
    defer { pool.shutdown() }
    var saved = definition()
    pool.synchronize(saved)
    let target = Target()
    expectTrue(pool.select(1))
    expectTrue(pool.timing(for: 1) == nil)
    picker.finish(target)
    try await until { pool.state(for: 1) == .capturing }
    expectEqual(pool.timing(for: 1), .init(quality: .buffered, refreshRate: 50...50))
    let stream = try require(target.streams.first)
    stream.receive(.frame(try input(), .zero))
    try await until { pool.frames.latestFrame(for: 1) != nil }
    // Moving from 50 Hz to 59.94 Hz changes the trigger even though both are Buffered.
    screens.list = [.init(id: 42, minimumInterval: 0.016683333, maximumInterval: 0.016683333)]
    pool.refreshTimings()
    expectEqual(pool.timing(for: 1)?.quality, .buffered)
    let tick = makeProgramTicks()
    expectEqual(pool.frames.frame(for: 1, tick: tick(0))?.sourcePresentationTime, .zero)
    pool.frames.didRender(tick(0), snapshot: pool.frames.snapshot(for: [1], at: tick(0)))
    let next = CMTime(value: 1001, timescale: 60000)
    stream.receive(.frame(try input(), next))
    expectEqual(pool.frames.frame(for: 1, tick: tick(1))?.sourcePresentationTime, .zero)
    try await until { pool.frames.latestFrame(for: 1)?.sourcePresentationTime == next }
    pool.frames.didRender(tick(1), snapshot: pool.frames.snapshot(for: [1], at: tick(1)))

    let original = try require(pool.frames.latestFrame(for: 1))
    saved.canvasConfiguration = .with { $0.frameRate = 30 }
    pool.synchronize(saved)
    expectEqual(pool.timing(for: 1)?.quality, .scheduled)
    expectTrue(pool.select(1))
    expectEqual(pool.timing(for: 1)?.quality, .scheduled)
    picker.finish(nil)
    screens.list = [.init(id: 42, minimumInterval: 0.016667583, maximumInterval: 0.016667583)]
    NotificationCenter.default.post(
      name: NSApplication.didChangeScreenParametersNotification, object: nil)
    try await until { pool.timing(for: 1)?.quality == .optimal }
    expectEqual(pool.frames.latestFrame(for: 1)?.sequenceNumber, original.sequenceNumber)
    expectTrue(pool.select(2))
    picker.finish(target)
    try await until { pool.state(for: 2) == .capturing }
    expectEqual(pool.timing(for: 2), pool.timing(for: 1))
    screens.list.append(.init(id: 5, minimumInterval: 1 / 120, maximumInterval: 1 / 24))
    target.displayIDs = [5]
    pool.refreshTimings()
    expectEqual(pool.timing(for: 1), .init(quality: .bestEffort, refreshRate: 24...120))
    expectEqual(pool.timing(for: 2), pool.timing(for: 1))
    target.displayIDs = []
    pool.refreshTimings()
    expectEqual(pool.timing(for: 1), .init(quality: .bestEffort, refreshRate: nil))
    expectEqual(target.streams.count, 2)
    expectEqual(stream.stops, 0)
    stream.receive(.blank)
    try await until { pool.state(for: 1) == .unavailable }
    expectEqual(pool.timing(for: 1)?.quality, .bestEffort)
    expectTrue(await pool.shutdownAndWait().isEmpty)
    expectTrue(pool.timing(for: 1) == nil && pool.timing(for: 2) == nil)
  }

  @Test("LUB-1087: A shared tick pins the same screen image on both Canvases")
  func sharedTick() throws {
    let slot = ScreenVideoSlot()
    let store = ScreenVideoFrameStore()
    store.install(slot, for: 1)
    let source = try input()
    func publish(_ sequence: UInt64) {
      slot.publish(
        .init(
          pixelBuffer: source, sourcePresentationTime: .zero,
          captureSessionID: UUID(), sequenceNumber: sequence))
    }
    func tick(_ index: Int64, timeline: UInt64 = 1) -> WorkspaceProgramClockTick {
      .init(
        timelineID: timeline, index: index, presentationTime: nil,
        uptimeSeconds: Double(timeline) + Double(index) / 60, frameRate: 60, isKeyFrameTick: false)
    }
    publish(1)
    expectEqual(store.frame(for: 1, tick: tick(0))?.sequenceNumber, 1)
    publish(2)
    expectEqual(store.frame(for: 1, tick: tick(0))?.sequenceNumber, 1)
    expectEqual(store.frame(for: 1, tick: tick(1))?.sequenceNumber, 2)
    publish(3)
    expectEqual(store.frame(for: 1, tick: tick(0, timeline: 2))?.sequenceNumber, 3)
    slot.publish(nil)
    expectTrue(store.frame(for: 1, tick: tick(0, timeline: 2)) == nil)
    store.install(nil, for: 1)
    publish(4)
    expectTrue(slot.latest == nil)
  }

  @Test("LUB-1087: A delayed Canvas keeps the same screen images through the output backlog")
  func delayedCanvas() async throws {
    let capture = WorkspaceCaptureSessionCoordinator()
    let clock = WorkspaceProgramClock(
      captureSessionCoordinator: capture,
      configuration: .init(frameRate: 60, videoPTSMasterCameraID: nil), runsTimer: false)
    let landscape = ProgramRuntime(captureSessionCoordinator: capture, clock: clock)
    let portrait = ProgramRuntime(captureSessionCoordinator: capture, clock: clock)
    let store = ScreenVideoFrameStore()
    let slot = ScreenVideoSlot()
    store.install(slot, for: 1)
    var configuration = ProgramRuntimeConfiguration(
      composite: .init(steps: [.init(id: "Screen", component: .inputCameraDevice(.init()))]),
      audioChannels: [], canvasWidth: 8, canvasHeight: 8, outputWidth: 8, outputHeight: 8,
      frameRate: 60, timeSeconds: 0, videoPTSMasterCameraID: nil, cameraIDsByInputKey: [:],
      screenCaptureIDsByInputKey: ["Screen": 1], cameraInputColorOverrides: [:],
      backgroundRemovalInputKeys: [])
    configuration.screenFrames = store
    landscape.updateProgram(configuration)
    portrait.updateProgram(configuration)
    let wide = Mutex([ProgramFrame]())
    let tall = Mutex([ProgramFrame]())
    let policy = ProgramFrameDeliveryPolicy.everyFrame { Issue.record("Delivery failed: \($0)") }
    let a = landscape.subscribeFrames(policy: policy) { @Sendable frame in
      wide.withLock { $0.append(frame) }
    }
    let b = portrait.subscribeFrames(policy: policy) { @Sendable frame in
      tall.withLock { $0.append(frame) }
    }
    defer {
      a.cancel()
      b.cancel()
    }

    let limit = ProgramFrameDeliveryPolicy.maximumOutputLagFrames(frameRate: 60)
    let images = try (0..<limit).map { _ in try input(width: 8, height: 8) }
    let sessionID = UUID()
    // Hold the Portrait render queue until Landscape has rendered the entire sequence.
    let resume = DispatchSemaphore(value: 0)
    portrait.drainRendering { resume.wait() }
    do {
      defer { resume.signal() }
      for (index, image) in images.enumerated() {
        slot.publish(
          .init(
            pixelBuffer: image, sourcePresentationTime: CMTime(value: Int64(index), timescale: 60),
            captureSessionID: sessionID, sequenceNumber: UInt64(index)))
        clock.tickNow()
      }
      await withCheckedContinuation { done in landscape.drainRendering { done.resume() } }
      expectTrue(tall.withLock { $0.isEmpty })
    }
    await withCheckedContinuation { done in portrait.drainRendering { done.resume() } }
    try await until { wide.withLock { $0.count } == limit && tall.withLock { $0.count } == limit }
    let first = wide.withLock { $0 }
    let second = tall.withLock { $0 }
    for index in images.indices {
      expectEqual(first[index].clockTick?.index, Int64(index))
      expectEqual(first[index].clockTick, second[index].clockTick)
      expectTrue(first[index].pixelBuffer === images[index])
      expectTrue(second[index].pixelBuffer === images[index])
    }
  }

  private func programsWithCover(on target: WorkspaceCanvasTarget, at url: URL) throws
    -> WorkspaceV4Bundle
  {
    let cover = try require(
      NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 16,
        bitsPerPixel: 32))
    memset(try require(cover.bitmapData), 255, 64)
    try require(cover.representation(using: .png, properties: [:])).write(to: url)
    var model = definition()
    model.programs = [.with { $0.internalID = 100 }, .with { $0.internalID = 101 }]
    model.videoComponents.append(
      .with {
        $0.videoComponent = .image(
          .with {
            $0.internalID = 3
            $0.imageInternalID = 9
          })
      })
    var bundle = WorkspaceV4Bundle(definition: model, preferences: .init())
    bundle.images[9] = url
    bundle.preferences[keyPath: target.preferences][100] = .with {
      $0.videoLayerInternalIds = [1, 3]
    }
    bundle.preferences[keyPath: target.preferences][101] = .with { $0.videoLayerInternalIds = [1] }
    return bundle
  }

  @Test("LUB-1087: A covering image moving between Canvases stays decoded")
  func coveringImageMovesBetweenCanvases() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      .appendingPathExtension("png")
    defer { try? FileManager.default.removeItem(at: url) }
    var bundle = try programsWithCover(on: .landscape, at: url)
    bundle.preferences.portraitProgramPreferences[101] = .with {
      $0.videoLayerInternalIds = [1, 3]
    }
    var local = WorkspaceLocalState(selectedProgramInternalID: 100)
    let workspace = WorkspaceWindowRuntime(
      persistence: WorkspaceV4PersistenceCoordinator(
        workspaceSnapshot: { bundle }, replaceWorkspace: { bundle = $0 }),
      captureSessionCoordinator: WorkspaceCaptureSessionCoordinator(), localState: { local })
    defer { workspace.shutdown() }
    workspace.updateRuntimes()
    workspace.images.waitUntilDecoded()
    guard
      case .nv12Textures(let original, _, _, _, _, _) = try require(
        workspace.images.source(for: url))
    else {
      Issue.record("Missing decoded covering image")
      return
    }
    for id: Int64 in [101, 100] {
      local.selectedProgramInternalID = id
      workspace.updateRuntimes()
      guard
        case .nv12Textures(let moved, _, _, _, _, _) = try require(
          workspace.images.source(for: url))
      else {
        Issue.record("Lost covering image")
        return
      }
      expectTrue(moved === original)
    }
  }

  @Test(
    "LUB-1087: Both Canvases switch the image covering a screen on the same tick",
    arguments: [false, true], [false, true])
  func programAssetsAtSwitch(portrait: Bool, transfer: Bool) async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      .appendingPathExtension("png")
    defer { try? FileManager.default.removeItem(at: url) }
    let target: WorkspaceCanvasTarget = portrait ? .portrait : .landscape
    let opposite: WorkspaceCanvasTarget = portrait ? .landscape : .portrait
    var bundle = try programsWithCover(on: target, at: url)
    bundle.preferences[keyPath: opposite.preferences][100] = .with {
      $0.videoLayerInternalIds = [1]
    }
    bundle.preferences[keyPath: opposite.preferences][101] = .with {
      $0.videoLayerInternalIds = transfer ? [1, 3] : [1]
    }
    var local = WorkspaceLocalState(selectedProgramInternalID: 100)
    let capture = WorkspaceCaptureSessionCoordinator()
    var duringProjection: (() -> Void)?
    let workspace = WorkspaceWindowRuntime(
      persistence: WorkspaceV4PersistenceCoordinator(
        workspaceSnapshot: { bundle }, replaceWorkspace: { bundle = $0 }),
      captureSessionCoordinator: capture,
      physicalDeviceIDs: {
        duringProjection?()
        return [:]
      }, localState: { local })
    defer { workspace.shutdown() }
    let clock = WorkspaceProgramClock(
      captureSessionCoordinator: capture,
      configuration: .init(frameRate: 60, videoPTSMasterCameraID: nil), runsTimer: false)
    let runtime = ProgramRuntime(captureSessionCoordinator: capture, clock: clock)
    let other = ProgramRuntime(captureSessionCoordinator: capture, clock: clock)
    workspace.installRuntimes(
      landscape: portrait ? other : runtime, portrait: portrait ? runtime : other)
    workspace.images.waitUntilDecoded()
    try require(workspace.images.source(for: url) != nil)
    let slot = ScreenVideoSlot()
    workspace.screenCaptures.frames.install(slot, for: 1)
    slot.publish(
      .init(
        pixelBuffer: try input(), sourcePresentationTime: .zero,
        captureSessionID: UUID(), sequenceNumber: 1))

    let frames = Mutex([ProgramFrame]())
    let otherFrames = Mutex([ProgramFrame]())
    let subscription = runtime.subscribeFrames(
      policy: .everyFrame { Issue.record("Delivery failed: \($0)") }
    ) { @Sendable frame in frames.withLock { $0.append(frame) } }
    defer { subscription.cancel() }
    let otherSubscription = other.subscribeFrames(
      policy: .everyFrame { Issue.record("Delivery failed: \($0)") }
    ) { @Sendable frame in otherFrames.withLock { $0.append(frame) } }
    defer { otherSubscription.cancel() }
    var count = 0
    func tick() {
      clock.tickNow()
      count += 1
    }
    let resume = DispatchSemaphore(value: 0)
    runtime.drainRendering { resume.wait() }
    do {
      defer { resume.signal() }
      tick()
      local.selectedProgramInternalID = 101
      // The clock can tick while resolving the second Canvas's device assignments.
      duringProjection = tick
      workspace.updateRuntimes()
      duringProjection = nil
      expectTrue(count > 1)
      expectEqual(workspace.images.source(for: url) != nil, transfer)
      tick()
    }
    try await until {
      frames.withLock { $0.count } == count && otherFrames.withLock { $0.count } == count
    }
    let rendered = frames.withLock { $0 }
    let paired = otherFrames.withLock { $0 }
    expectEqual(rendered.compactMap { $0.clockTick?.index }, (0..<count).map(Int64.init))
    expectEqual(rendered.map(\.clockTick), paired.map(\.clockTick))
    let covered = try luma(rendered[0], 1, 1)
    expectTrue(covered > 200)
    for index in 0..<count {
      let switched = index == count - 1
      try expectEqual(luma(rendered[index], 1, 1), switched ? 63 : covered)
      try expectEqual(luma(paired[index], 1, 1), switched && transfer ? covered : 63)
    }
  }

  @Test("LUB-1087: Queued frames keep their Program, screen placement and visibility")
  func queuedProgramSwitch() async throws {
    let capture = WorkspaceCaptureSessionCoordinator()
    let clock = WorkspaceProgramClock(
      captureSessionCoordinator: capture,
      configuration: .init(frameRate: 60, videoPTSMasterCameraID: nil), runsTimer: false)
    let runtime = ProgramRuntime(captureSessionCoordinator: capture, clock: clock)
    let store = ScreenVideoFrameStore()
    let slot = ScreenVideoSlot()
    store.install(slot, for: 1)
    let image = try input(width: 8, height: 8)
    slot.publish(
      .init(
        pixelBuffer: image, sourcePresentationTime: .zero,
        captureSessionID: UUID(), sequenceNumber: 1))
    var program = ProgramRuntimeConfiguration(
      composite: .init(steps: [
        .init(id: "White", component: .fillSolidColor(.init(red: 1, green: 1, blue: 1)))
      ]),
      audioChannels: [], canvasWidth: 8, canvasHeight: 8, outputWidth: 8, outputHeight: 8,
      frameRate: 60, timeSeconds: 0, videoPTSMasterCameraID: nil, cameraIDsByInputKey: [:],
      cameraInputColorOverrides: [:], backgroundRemovalInputKeys: [], videoLayerProgramName: "A")
    program.screenFrames = store
    runtime.updateProgram(program)
    let frames = Mutex([ProgramFrame]())
    let subscription = runtime.subscribeFrames(
      policy: .everyFrame { Issue.record("Delivery failed: \($0)") }
    ) { @Sendable frame in frames.withLock { $0.append(frame) } }
    defer { subscription.cancel() }
    let resume = DispatchSemaphore(value: 0)
    runtime.drainRendering { resume.wait() }
    do {
      defer { resume.signal() }
      clock.tickNow()
      program.videoLayerProgramName = "B"
      program.composite.steps = [.init(id: "Screen", component: .inputCameraDevice(.init()))]
      program.screenCaptureIDsByInputKey = ["Screen": 1]
      runtime.updateProgram(program)
      clock.tickNow()
      runtime.updateDestinations(
        from: .init(steps: [
          .init(id: "Screen", component: .inputCameraDevice(.init(destinationX: 2)))
        ]))
      clock.tickNow()
      let hidden = ProgramPreferences(videoLayersByProgramName: [
        "B": [.init(componentName: "Screen", isHidden: true)]
      ])
      runtime.updateProgramPreferences(hidden)
      clock.tickNow()
      runtime.updateProgram(program, preferences: .init())
      clock.tickNow()
      // A later Hide cannot reach back into the visible frames already queued.
      runtime.updateProgramPreferences(hidden)
    }
    try await until { frames.withLock { $0.count } == 5 }
    let rendered = frames.withLock { $0 }
    expectEqual(rendered.compactMap { $0.clockTick?.index }, [0, 1, 2, 3, 4])
    expectTrue(try luma(rendered[0], 0, 0) > 200)
    expectTrue(rendered[1].pixelBuffer === image)
    expectEqual(try luma(rendered[2], 0, 0), 16)
    expectEqual(try luma(rendered[2], 2, 0), 63)
    expectEqual(try luma(rendered[3], 2, 0), 16)
    expectTrue(rendered[4].pixelBuffer === image)
  }

  @Test(
    "LUB-1058: A new output starts after queued preview and earlier output ticks",
    arguments: [false, true], [1, 2])
  func outputStartsAfterQueuedScreen(existingOutput: Bool, priorTicks: Int) async throws {
    let capture = WorkspaceCaptureSessionCoordinator()
    let clock = WorkspaceProgramClock(
      captureSessionCoordinator: capture,
      configuration: .init(frameRate: 60, videoPTSMasterCameraID: nil), runsTimer: false)
    let runtime = ProgramRuntime(captureSessionCoordinator: capture, clock: clock)
    let store = ScreenVideoFrameStore()
    let slot = ScreenVideoSlot()
    store.install(slot, for: 1)
    let image = try input(width: 8, height: 8)
    slot.publish(
      .init(
        pixelBuffer: image, sourcePresentationTime: .zero,
        captureSessionID: UUID(), sequenceNumber: 1))
    var program = ProgramRuntimeConfiguration(
      composite: .init(steps: [.init(id: "Screen", component: .inputCameraDevice(.init()))]),
      audioChannels: [], canvasWidth: 8, canvasHeight: 8, outputWidth: 8, outputHeight: 8,
      frameRate: 60, timeSeconds: 0, videoPTSMasterCameraID: nil, cameraIDsByInputKey: [:],
      screenCaptureIDsByInputKey: ["Screen": 1], cameraInputColorOverrides: [:],
      backgroundRemovalInputKeys: [], videoLayerProgramName: "Game")
    program.screenFrames = store
    runtime.updateProgram(program)
    runtime.startPreview()
    defer { runtime.stopPreview() }
    let first = Mutex([ProgramFrame]())
    let second = Mutex([ProgramFrame]())
    let failures = Mutex([ProgramFrameDeliveryFailure]())
    let policy = ProgramFrameDeliveryPolicy.everyFrame { failure in
      failures.withLock { $0.append(failure) }
    }
    var earlier: ProgramFrameSubscription?
    if existingOutput {
      earlier = runtime.subscribeFrames(replayLatestFrame: false, policy: policy) {
        @Sendable frame in first.withLock { $0.append(frame) }
      }
    }
    defer { earlier?.cancel() }
    let resume = DispatchSemaphore(value: 0)
    runtime.drainRendering { resume.wait() }
    let output: ProgramFrameSubscription
    var before: [WorkspaceProgramClockTick] = []
    let after: [WorkspaceProgramClockTick]
    do {
      defer { resume.signal() }
      // The initial key frame may already be waiting separately from the latest preview.
      for _ in 0..<priorTicks { before.append(try require(clock.tickNow())) }
      program.videoLayerProgramName = "White"
      program.screenCaptureIDsByInputKey = [:]
      program.composite.steps = [
        .init(id: "White", component: .fillSolidColor(.init(red: 1, green: 1, blue: 1)))
      ]
      runtime.updateProgram(program)
      output = runtime.subscribeFrames(replayLatestFrame: false, policy: policy) {
        @Sendable frame in second.withLock { $0.append(frame) }
      }
      let next = try require(clock.tickNow())
      clock.resetEpoch()
      after = [next, try require(clock.tickNow())]
    }
    defer { output.cancel() }
    try await until {
      !failures.withLock { $0.isEmpty }
        || (second.withLock { $0.last?.clockTick } == after.last
          && (!existingOutput || first.withLock { $0.last?.clockTick } == after.last))
    }
    expectEqual(failures.withLock { $0 }, [])
    let recorded = second.withLock { $0 }
    expectEqual(recorded.compactMap(\.clockTick), after)
    for frame in recorded { expectTrue(try luma(frame, 0, 0) > 200) }
    if existingOutput {
      let continuous = first.withLock { $0 }
      expectEqual(continuous.compactMap(\.clockTick), before + after)
      expectTrue(continuous.prefix(priorTicks).allSatisfy { $0.pixelBuffer === image })
    }
  }

  @Test("LUB-1087: Installing a screen between Canvases only makes it visible on the next tick")
  func installBetweenCanvases() throws {
    let tick = makeProgramTicks()
    let store = ScreenVideoFrameStore()
    func readySlot(_ sequence: UInt64) throws -> ScreenVideoSlot {
      let slot = ScreenVideoSlot()
      slot.publish(
        .init(
          pixelBuffer: try input(), sourcePresentationTime: .zero,
          captureSessionID: UUID(), sequenceNumber: sequence))
      return slot
    }
    let first = store.snapshot(for: [1], at: tick(0))
    store.install(try readySlot(1), for: 1)
    store.install(try readySlot(2), for: 2)
    let second = store.snapshot(for: [1, 2], at: tick(0))
    for snapshot in [first, second] {
      expectTrue(store.frame(for: 1, tick: tick(0), snapshot: snapshot) == nil)
    }
    expectTrue(store.frame(for: 1, tick: tick(0)) == nil)
    expectEqual(store.frame(for: 2, tick: tick(0), snapshot: second)?.sequenceNumber, 2)
    expectEqual(store.frame(for: 1, tick: tick(1))?.sequenceNumber, 1)
    store.install(nil, for: 1)
    store.install(try readySlot(3), for: 1)
    expectTrue(store.frame(for: 1, tick: tick(1)) == nil)
    expectEqual(store.frame(for: 1, tick: tick(2))?.sequenceNumber, 3)
  }

  @Test("LUB-1087: Pending ticks cannot restore blank, missing or retired screen images")
  func invalidatePendingScreens() throws {
    let tick = makeProgramTicks()
    let store = ScreenVideoFrameStore()
    let slot = ScreenVideoSlot()
    store.install(slot, for: 1)
    let frame = CapturedVideoFrame(
      pixelBuffer: try input(), sourcePresentationTime: .zero,
      captureSessionID: UUID(), sequenceNumber: 1)
    let missing = store.snapshot(for: [1], at: tick(0))
    slot.publish(frame)
    expectTrue(store.frame(for: 1, tick: tick(0), snapshot: missing) == nil)
    let beforeBlank = store.snapshot(for: [1], at: tick(1))
    let selected = store.frame(for: 1, tick: tick(1), snapshot: beforeBlank)
    expectTrue(selected?.pixelBuffer === frame.pixelBuffer)
    slot.publish(nil)
    slot.publish(frame)
    expectTrue(store.frame(for: 1, tick: tick(1), snapshot: beforeBlank) == nil)
    expectTrue(store.frame(for: 1, tick: tick(1)) == nil)
    let beforeReplacement = store.snapshot(for: [1], at: tick(2))
    let replacement = ScreenVideoSlot()
    replacement.publish(frame)
    store.install(replacement, for: 1)
    expectTrue(store.frame(for: 1, tick: tick(2), snapshot: beforeReplacement) == nil)
    expectTrue(store.frame(for: 1, tick: tick(2)) == nil)
    expectTrue(store.frame(for: 1, tick: tick(3)) != nil)
  }

  @Test("LUB-1087: At 50 Hz, Buffered releases one waiting update per shared Program publication")
  func sharedBufferedStream() async throws {
    let store = ScreenVideoFrameStore()
    let display = ScreenVideoDisplay(id: 42, minimumInterval: 0.02, maximumInterval: 0.02)
    let settings = try require(
      ScreenVideoSettings(width: 4, height: 4, frameRate: 60, showsCursor: false))
    let scheduler = ScreenVideoFrameScheduler(
      plan: .init(display: display, fps: 60), writer: ScreenVideoFrameWriter(settings: settings),
      availabilityChanged: { _ in }, ended: { _ in Issue.record("Unexpected stream end") })
    store.install(scheduler, for: 1)
    defer { scheduler.retire() }
    let tick = makeProgramTicks()
    expectTrue(store.frame(for: 1, tick: tick(0)) == nil)
    store.didRender(tick(0), snapshot: store.snapshot(for: [1], at: tick(0)))
    let image = try input()
    let first = CMTime(value: 1, timescale: 50)
    let second = CMTime(value: 2, timescale: 50)
    scheduler.receive(.frame(image, first))
    scheduler.receive(.frame(image, second))
    await scheduler.drain()
    expectTrue(store.frame(for: 1, tick: tick(1)) == nil)
    store.didRender(tick(1), snapshot: store.snapshot(for: [1], at: tick(1)))
    try await until { store.latestFrame(for: 1)?.sourcePresentationTime == first }
    expectTrue(store.frame(for: 1, tick: tick(1)) == nil)
    store.didRender(tick(1), snapshot: store.snapshot(for: [1], at: tick(1)))
    await scheduler.drain()
    expectEqual(store.frame(for: 1, tick: tick(2))?.sourcePresentationTime, first)
    store.didRender(tick(2), snapshot: store.snapshot(for: [1], at: tick(2)))
    try await until { store.latestFrame(for: 1)?.sourcePresentationTime == second }
    expectEqual(store.frame(for: 1, tick: tick(2))?.sourcePresentationTime, first)
    expectEqual(store.frame(for: 1, tick: tick(3))?.sourcePresentationTime, second)

    // A Canvas that did not sample this screen finishes first. A push
    // while the other Canvas is rendering is still eligible at 50 Hz.
    let landscape = store.snapshot(for: [1], at: tick(3))
    let portrait = store.snapshot(for: [], at: tick(3))
    store.didRender(tick(3), snapshot: portrait)
    let third = CMTime(value: 3, timescale: 50)
    scheduler.receive(.frame(image, third))
    store.didRender(tick(3), snapshot: landscape)
    try await until { store.latestFrame(for: 1)?.sourcePresentationTime == third }
    expectEqual(store.frame(for: 1, tick: tick(4))?.sourcePresentationTime, third)
  }

  private final class CopyGate: Sendable {
    let entered = Mutex([CMTime]())
    let resume = DispatchSemaphore(value: 0)
  }

  private struct PausedWriter: ScreenVideoFrameWriting {
    let gate: CopyGate
    let writer: ScreenVideoFrameWriter

    func copy(_ source: CVPixelBuffer, time: CMTime) throws -> CapturedVideoFrame {
      let count = gate.entered.withLock {
        $0.append(time)
        return $0.count
      }
      if count == 1 {
        // Only this writer's queue waits. The test releases it on the intended
        // event and also in defer if an earlier requirement throws.
        gate.resume.wait()
      }
      return try writer.copy(source, time: time)
    }
  }

  enum CopyCompletion: CaseIterable, Sendable {
    case beforeSample, duringRender, afterRender
  }

  @Test(
    "LUB-1087: At 59.94 Hz, pinning the frame releases a copy and protects late completions",
    arguments: CopyCompletion.allCases)
  func bufferedCopyDeadline(completion: CopyCompletion) async throws {
    let gate = CopyGate()
    let store = ScreenVideoFrameStore()
    let period = 1001.0 / 60000
    let display = ScreenVideoDisplay(id: 42, minimumInterval: period, maximumInterval: period)
    let settings = try require(
      ScreenVideoSettings(width: 4, height: 4, frameRate: 60, showsCursor: false))
    let scheduler = ScreenVideoFrameScheduler(
      plan: .init(display: display, fps: 60),
      writer: PausedWriter(gate: gate, writer: ScreenVideoFrameWriter(settings: settings)),
      availabilityChanged: { _ in }, ended: { _ in Issue.record("Unexpected stream end") })
    defer {
      gate.resume.signal()
      scheduler.retire()
    }
    store.install(scheduler, for: 1)
    let tick = makeProgramTicks()
    let image = try input()
    let times = (1...4).map { CMTime(value: Int64($0) * 1001, timescale: 60000) }
    // Seed the slot, then start the first copy under Program pacing.
    scheduler.slot.publish(
      .init(
        pixelBuffer: image, sourcePresentationTime: .zero, captureSessionID: UUID(),
        sequenceNumber: 0))
    _ = store.frame(for: 1, tick: tick(0))
    store.didRender(tick(0), snapshot: store.snapshot(for: [1], at: tick(0)))
    scheduler.receive(.frame(image, times[0]))
    expectEqual(store.frame(for: 1, tick: tick(1))?.sourcePresentationTime, .zero)
    // The copy must start while the current render is still using the pinned picture.
    try await until { gate.entered.withLock { $0.count == 1 } }
    store.didRender(tick(1), snapshot: store.snapshot(for: [1], at: tick(1)))
    scheduler.receive(.frame(image, times[1]))
    func completeFirstCopy() async throws {
      gate.resume.signal()
      try await until { store.latestFrame(for: 1)?.sourcePresentationTime == times[0] }
    }
    if completion == .beforeSample { try await completeFirstCopy() }
    let late = completion != .beforeSample
    expectEqual(store.frame(for: 1, tick: tick(2))?.sourcePresentationTime, late ? .zero : times[0])
    if completion == .duringRender { try await completeFirstCopy() }
    store.didRender(tick(2), snapshot: store.snapshot(for: [1], at: tick(2)))
    if completion == .afterRender { try await completeFirstCopy() }
    if !late {
      try await until { store.latestFrame(for: 1)?.sourcePresentationTime == times[1] }
    }

    // If the first copy missed tick 2, updates 2 and 3 are both waiting.
    // Free the oldest pending slot before update 4 arrives during the render.
    scheduler.receive(.frame(image, times[2]))
    let pinned = late ? times[0] : times[1]
    let next = late ? 1 : 2
    expectEqual(store.frame(for: 1, tick: tick(3))?.sourcePresentationTime, pinned)
    try await until { store.latestFrame(for: 1)?.sourcePresentationTime == times[next] }
    scheduler.receive(.frame(image, times[3]))
    // A second Canvas sharing the tick still sees the original picture.
    expectEqual(store.frame(for: 1, tick: tick(3))?.sourcePresentationTime, pinned)
    store.didRender(tick(3), snapshot: store.snapshot(for: [1], at: tick(3)))
    for index in next...3 {
      let current = tick(4 + Int64(index - next))
      try await until { store.latestFrame(for: 1)?.sourcePresentationTime == times[index] }
      expectEqual(store.frame(for: 1, tick: current)?.sourcePresentationTime, times[index])
      store.didRender(current, snapshot: store.snapshot(for: [1], at: current))
    }
    expectEqual(gate.entered.withLock { $0 }, times)
  }

  @Test(
    "LUB-1087: Bound the pending FIFO, drain a final still, and suppress stale completions",
    arguments: [ScreenCaptureQuality.buffered, .bestEffort, .optimal, .scheduled])
  func pendingFrames(quality: ScreenCaptureQuality) async throws {
    let interval: Double =
      switch quality {
      case .optimal: 1 / 60
      case .scheduled: 1 / 144
      case .bestEffort: 1 / 30
      case .buffered: 1 / 50
      }
    let display = ScreenVideoDisplay(id: 42, minimumInterval: interval, maximumInterval: interval)
    let gate = CopyGate()
    let settings = try require(
      ScreenVideoSettings(width: 4, height: 4, frameRate: 60, showsCursor: false))
    let scheduler = ScreenVideoFrameScheduler(
      plan: .init(display: display, fps: 60),
      writer: PausedWriter(gate: gate, writer: ScreenVideoFrameWriter(settings: settings)),
      availabilityChanged: { _ in }, ended: { _ in Issue.record("Unexpected copy failure") })
    defer {
      gate.resume.signal()
      scheduler.retire()
    }
    expectEqual(scheduler.timing.quality, quality)
    let image = try input()
    let times = (0...3).map { CMTime(value: Int64($0), timescale: 60) }
    scheduler.receive(.frame(image, times[0]))
    try await until { gate.entered.withLock { !$0.isEmpty } }
    for time in times.dropFirst() { scheduler.receive(.frame(image, time)) }
    gate.resume.signal()
    try await until { scheduler.slot.latest?.sourcePresentationTime == times.last }
    let expected = quality == .buffered ? [times[0], times[2], times[3]] : [times[0], times[3]]
    expectEqual(gate.entered.withLock { $0 }, expected)
    scheduler.retire()
    expectTrue(scheduler.slot.latest == nil)
  }

  @Test(
    "LUB-1087: Mode changes, blanking and stop invalidate an in-flight copy",
    arguments: ["change", "blank", "stop"])
  func inFlightCopy(event: String) async throws {
    let gate = CopyGate()
    let settings = try require(
      ScreenVideoSettings(width: 4, height: 4, frameRate: 60, showsCursor: false))
    let scheduler = ScreenVideoFrameScheduler(
      plan: .init(display: nil, fps: 60),
      writer: PausedWriter(gate: gate, writer: ScreenVideoFrameWriter(settings: settings)),
      availabilityChanged: { _ in }, ended: { _ in Issue.record("Unexpected copy failure") })
    defer {
      gate.resume.signal()
      scheduler.retire()
    }
    scheduler.receive(.frame(try input(), .zero))
    try await until { gate.entered.withLock { !$0.isEmpty } }
    switch event {
    case "change":
      scheduler.apply(
        .init(display: .init(id: 42, minimumInterval: 0.02, maximumInterval: 0.02), fps: 60))
      expectEqual(scheduler.timing.quality, .buffered)
    case "blank": scheduler.receive(.blank)
    default: scheduler.retire()
    }
    gate.resume.signal()
    await scheduler.drain()
    if event == "change" {
      // A pending final still must be reissued under the new policy.
      try await until { scheduler.slot.latest != nil }
      expectEqual(scheduler.slot.latest?.sequenceNumber, 2)
    } else {
      expectTrue(scheduler.slot.latest == nil)
    }
  }

  private func input(width: Int = 4, height: Int = 4, alignment: Int? = nil) throws -> CVPixelBuffer
  {
    var output: CVPixelBuffer?
    var attributes: [CFString: Any] = [
      kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true,
    ]
    if let alignment { attributes[kCVPixelBufferBytesPerRowAlignmentKey] = alignment }
    CVPixelBufferCreate(
      nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
      attributes as CFDictionary, &output)
    let buffer = try require(output)
    CVBufferSetAttachment(
      buffer, kCVImageBufferCGColorSpaceKey,
      try require(CGColorSpace(name: CGColorSpace.itur_709)), .shouldPropagate)
    for key in [
      kCVImageBufferColorPrimariesKey, kCVImageBufferTransferFunctionKey,
      kCVImageBufferYCbCrMatrixKey,
    ] {
      CVBufferSetAttachment(buffer, key, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
    }
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    for plane in 0...1 {
      let base = try require(CVPixelBufferGetBaseAddressOfPlane(buffer, plane))
      memset(
        base, plane == 0 ? 63 : 128,
        CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * (height >> plane))
    }
    return buffer
  }

  private func luma(_ frame: ProgramFrame, _ x: Int, _ y: Int) throws -> UInt8 {
    let buffer = frame.pixelBuffer
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    let base = try require(CVPixelBufferGetBaseAddressOfPlane(buffer, 0))
    return base.load(
      fromByteOffset: y * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) + x,
      as: UInt8.self)
  }

  @Test(
    "LUB-1087: Saved screen positions preserve odd pixels without rounding fractional positions",
    arguments: [false, true])
  func savedScreenPosition(fractional: Bool) throws {
    try checkScreenPosition(
      horizontal: (fractional ? 251 : 252, 4 * 1920),
      vertical: (fractional ? 27 : 28, 4 * 1080),
      x: fractional ? 62 : 63, y: fractional ? 6 : 7)
  }

  @Test("LUB-1087: A fractional origin just below a pixel keeps the original screen size")
  func fractionalScreenExtent() throws {
    // Adding 640 or 360 to these origins rounds only the far edge up in Float.
    try checkScreenPosition(horizontal: (40, 76801), vertical: (80, 86401), x: 0, y: 0)
  }

  private func checkScreenPosition(
    horizontal: (Int32, UInt32), vertical: (Int32, UInt32), x: Int, y: Int
  ) throws {
    var model = definition()
    model.programs = [.with { $0.internalID = 100 }]
    var preferences = Ldtx_Workspace_V4_WorkspacePreferencesV4()
    preferences.landscapeProgramPreferences[100] = .with {
      $0.videoLayerInternalIds = [1]
      $0.videoLayerTransforms[1] = .with {
        $0.translationX = .with { $0.set(num: horizontal.0, den: horizontal.1) }
        $0.translationY = .with { $0.set(num: vertical.0, den: vertical.1) }
      }
    }
    let canvas = try WorkspaceProgramCanvasSnapshot(
      definition: model, preferences: preferences, programInternalID: 100, target: .landscape)
    var config = try WorkspaceV4RenderGraph.runtimeConfiguration(
      definition: model, canvas: canvas, timeSeconds: 0)
    let store = ScreenVideoFrameStore()
    let slot = ScreenVideoSlot()
    store.install(slot, for: 1)
    config.screenFrames = store
    slot.publish(
      .init(
        pixelBuffer: try input(width: 640, height: 360), sourcePresentationTime: .zero,
        captureSessionID: UUID(), sequenceNumber: 1))
    let renderer = ActiveProgramRenderer(
      captureSessionCoordinator: WorkspaceCaptureSessionCoordinator())
    renderer.beginSession(1)
    defer { renderer.endSession(1) }
    let frame = try renderer.render(configuration: config, sessionID: 1, frameID: 1)
    if x > 0 { try expectEqual(luma(frame, x - 1, y), 16) }
    if y > 0 { try expectEqual(luma(frame, x, y - 1), 16) }
    try expectEqual(luma(frame, x, y), 63)
    try expectEqual(luma(frame, x + 639, y + 359), 63)
    try expectEqual(luma(frame, x + 640, y), 16)
    try expectEqual(luma(frame, x, y + 360), 16)
  }

  @Test(
    "LUB-1087: Custom draws the shared NV12 input at native size and respects each Canvas transform"
  )
  func flexibleComposition() throws {
    var model = definition()
    model.programs = [.with { $0.internalID = 100 }]
    var preferences = Ldtx_Workspace_V4_WorkspacePreferencesV4()
    preferences.landscapeProgramPreferences[100] = .with {
      $0.videoLayerInternalIds = [1]
      $0.videoLayerTransforms[1] = .with {
        $0.translationX = .with { $0.set(num: 2, den: 1920) }
        $0.translationY = .with { $0.set(num: 2, den: 1080) }
      }
    }
    preferences.portraitProgramPreferences[100] = .with {
      $0.videoLayerInternalIds = [1]
      $0.videoLayerTransforms[1] = .with {
        $0.leftInset = .with { $0.set(num: 1, den: 2) }
        $0.scaleX = .with {
          $0.num = 3
          $0.den = 1
        }
        $0.scaleY = .with {
          $0.num = 2
          $0.den = 1
        }
      }
    }
    let bundle = WorkspaceV4Bundle(definition: model, preferences: preferences)
    let coordinator = WorkspaceCaptureSessionCoordinator()
    let workspace = WorkspaceWindowRuntime(
      persistence: WorkspaceV4PersistenceCoordinator(
        workspaceSnapshot: { bundle },
        replaceWorkspace: { _ in }), captureSessionCoordinator: coordinator)
    defer { workspace.shutdown() }
    let wide = try workspace.runtimeProjection(programInternalID: 100, target: .landscape)
    let tall = try workspace.runtimeProjection(programInternalID: 100, target: .portrait)
    let frames = try require(wide.configuration.screenFrames)
    expectTrue(frames === tall.configuration.screenFrames)
    let renderer = ActiveProgramRenderer(captureSessionCoordinator: coordinator)
    renderer.beginSession(1)
    defer { renderer.endSession(1) }
    func render(_ projection: WorkspaceV4RuntimeProjection) throws -> ProgramFrame {
      renderer.updateProgramPreferences(projection.preferences)
      return try renderer.render(configuration: projection.configuration, sessionID: 1, frameID: 1)
    }
    let empty = try render(wide)
    try expectEqual(luma(empty, 2, 2), 16)
    expectTrue(!empty.isPreparingRenderResources)
    let slot = ScreenVideoSlot()
    frames.install(slot, for: 1)
    let source = try input()
    CVPixelBufferLockBaseAddress(source, [])
    let address = try require(CVPixelBufferGetBaseAddressOfPlane(source, 0))
    let uv = try require(CVPixelBufferGetBaseAddressOfPlane(source, 1))
    for row in 0..<2 {
      let line = uv.advanced(by: row * CVPixelBufferGetBytesPerRowOfPlane(source, 1))
      line.storeBytes(of: UInt8(16), as: UInt8.self)
      line.storeBytes(of: UInt8(240), toByteOffset: 2, as: UInt8.self)
    }
    for row in 0..<4 {
      memset(address.advanced(by: row * CVPixelBufferGetBytesPerRowOfPlane(source, 0) + 2), 180, 2)
    }
    CVPixelBufferUnlockBaseAddress(source, [])
    slot.publish(
      CapturedVideoFrame(
        pixelBuffer: source, sourcePresentationTime: .zero,
        captureSessionID: UUID(), sequenceNumber: 1))
    func checkChroma(_ frame: ProgramFrame) throws {
      let buffer = frame.pixelBuffer
      CVPixelBufferLockBaseAddress(buffer, .readOnly)
      defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
      let base = try require(CVPixelBufferGetBaseAddressOfPlane(buffer, 1))
      let row = base.advanced(by: CVPixelBufferGetBytesPerRowOfPlane(buffer, 1))
      expectEqual(row.load(fromByteOffset: 2, as: UInt8.self), 16)
      expectEqual(row.load(fromByteOffset: 4, as: UInt8.self), 240)
    }
    let landscape = try render(wide)
    try checkChroma(landscape)
    try expectEqual(luma(landscape, 1, 2), 16)
    try expectEqual(luma(landscape, 2, 2), 63)
    try expectEqual(luma(landscape, 5, 5), 180)
    try expectEqual(luma(landscape, 6, 5), 16)
    let portrait = try render(tall)
    try expectEqual(luma(portrait, 2, 2), 180)
    try expectEqual(luma(portrait, 5, 7), 180)
    try expectEqual(luma(portrait, 6, 7), 16)
    try expectEqual(luma(portrait, 5, 8), 16)
    var clipped = wide
    guard case .inputCameraDevice(var layer) = clipped.configuration.composite.steps[0].component
    else {
      Issue.record("Expected a Custom input")
      return
    }
    layer.destinationX = 3
    clipped.configuration.composite.steps[0].component = .inputCameraDevice(layer)
    let odd = try render(clipped)
    try expectEqual(luma(odd, 2, 2), 16)
    try expectEqual(luma(odd, 3, 2), 63)
    try expectEqual(luma(odd, 6, 2), 180)
    try expectEqual(luma(odd, 7, 2), 16)
    try checkChroma(render(wide))
    layer.destinationX = -2
    clipped.configuration.composite.steps[0].component = .inputCameraDevice(layer)
    let visible = try render(clipped)
    try expectEqual(luma(visible, 0, 2), 180)
    try expectEqual(luma(visible, 2, 2), 16)
    var hidden = wide
    hidden.preferences.videoLayersByProgramName["v4-100"]?[0].isHidden = true
    try expectEqual(luma(render(hidden), 2, 2), 16)
    try expectEqual(luma(render(wide), 2, 2), 63)
    frames.install(nil, for: 1)
    try expectEqual(luma(render(tall), 2, 2), 16)
  }

  @Test("LUB-1087: An exact full-Canvas screen shares its owned copy and keeps the Program clock")
  func fullCanvasScreenOutput() throws {
    let store = ScreenVideoFrameStore()
    let slot = ScreenVideoSlot()
    store.install(slot, for: 1)
    let settings = try require(
      ScreenVideoSettings(fixedSize: nil, frameRate: 60, showsCursor: false))
    let writer = ScreenVideoFrameWriter(settings: settings)
    let source = try input(width: 8, height: 8)
    CVBufferSetAttachment(
      source, kCVImageBufferChromaLocationTopFieldKey, kCVImageBufferChromaLocation_Left,
      .shouldPropagate)
    let copy = try writer.copy(source, time: .zero)
    slot.publish(copy)
    let renderer = ActiveProgramRenderer(
      captureSessionCoordinator: WorkspaceCaptureSessionCoordinator())
    renderer.beginSession(1)
    defer { renderer.endSession(1) }

    func render(
      _ index: Int64, placement: InputDeviceComponent = .init(), overlay: Bool = false
    ) throws -> ProgramFrame {
      var steps = [CompositeProgramStep(id: "Screen", component: .inputCameraDevice(placement))]
      if overlay {
        steps.insert(
          .init(id: "White", component: .fillSolidColor(.init(red: 1, green: 1, blue: 1))), at: 0)
      }
      var config = ProgramRuntimeConfiguration(
        composite: .init(steps: steps), audioChannels: [],
        canvasWidth: 8, canvasHeight: 8, outputWidth: 8, outputHeight: 8,
        frameRate: 60, timeSeconds: 0, videoPTSMasterCameraID: nil,
        cameraIDsByInputKey: [:], screenCaptureIDsByInputKey: ["Screen": 1],
        cameraInputColorOverrides: [:], backgroundRemovalInputKeys: [])
      config.screenFrames = store
      let tick = WorkspaceProgramClockTick(
        timelineID: 1, index: index, presentationTime: CMTime(value: index, timescale: 60),
        uptimeSeconds: Double(index) / 60, frameRate: 60, isKeyFrameTick: false)
      return try renderer.render(
        configuration: config, sessionID: 1, frameID: UInt64(index), clockTick: tick)
    }

    let first = try render(1)
    let still = try render(2)
    expectTrue(first.pixelBuffer !== source)
    expectTrue(first.pixelBuffer === copy.pixelBuffer)
    expectTrue(still.pixelBuffer === first.pixelBuffer)
    expectEqual(still.frameID, 2)
    expectEqual(still.clockTick?.index, 2)
    expectEqual(still.presentationTime, CMTime(value: 2, timescale: 60))
    let location = try require(
      CVBufferCopyAttachment(still.pixelBuffer, kCVImageBufferChromaLocationTopFieldKey, nil))
    expectTrue(CFEqual(location, kCVImageBufferChromaLocation_Left))

    let covered = try render(3, overlay: true)
    expectTrue(covered.pixelBuffer !== first.pixelBuffer)
    try expectEqual(luma(covered, 0, 0), 235)
    let shifted = try render(4, placement: .init(destinationX: 2))
    try expectEqual(luma(shifted, 0, 0), 16)
    let cropped = try render(5, placement: .init(sourceCropRight: 25))
    try expectEqual(luma(cropped, 7, 0), 16)
    let scaled = try render(6, placement: .init(destinationScale: 2))
    expectTrue(scaled.pixelBuffer !== first.pixelBuffer)

    let larger = try writer.copy(input(width: 10, height: 8), time: .zero)
    slot.publish(larger)
    let clipped = try render(7)
    expectTrue(clipped.pixelBuffer !== larger.pixelBuffer)
    expectEqual(CVPixelBufferGetWidth(clipped.pixelBuffer), 8)
    let restored = try writer.copy(source, time: .zero)
    slot.publish(restored)
    let exact = try render(8)
    expectTrue(exact.pixelBuffer === restored.pixelBuffer)
    expectTrue(exact.pixelBuffer !== first.pixelBuffer)
    store.install(nil, for: 1)
    let blank = try render(9)
    try expectEqual(luma(blank, 0, 0), 16)
    let stillBlank = try render(10)
    expectTrue(stillBlank.pixelBuffer === blank.pixelBuffer)
    expectEqual(stillBlank.frameID, 10)
    expectEqual(stillBlank.clockTick?.index, 10)
    expectEqual(stillBlank.presentationTime, CMTime(value: 10, timescale: 60))
    let visible = try render(11, overlay: true)
    try expectEqual(luma(visible, 0, 0), 235)
    let blankAgain = try render(12)
    expectTrue(blankAgain.pixelBuffer !== blank.pixelBuffer)
    try expectEqual(luma(blankAgain, 0, 0), 16)
    try expectEqual(luma(stillBlank, 0, 0), 16)
    try expectEqual(luma(visible, 0, 0), 235)
    try expectEqual(luma(first, 0, 0), 63)
  }

  @Test("LUB-1087: Empty Canvas pixels follow output dimensions and session lifetime")
  func emptyCanvasOutput() throws {
    let renderer = ActiveProgramRenderer(
      captureSessionCoordinator: WorkspaceCaptureSessionCoordinator())
    var configuration = ProgramRuntimeConfiguration(
      composite: .init(steps: []), audioChannels: [],
      canvasWidth: 8, canvasHeight: 8, outputWidth: 8, outputHeight: 8,
      frameRate: 60, timeSeconds: 0, videoPTSMasterCameraID: nil,
      cameraIDsByInputKey: [:], cameraInputColorOverrides: [:], backgroundRemovalInputKeys: [])
    renderer.beginSession(1)
    let first = try renderer.render(configuration: configuration, sessionID: 1, frameID: 1)
    let again = try renderer.render(configuration: configuration, sessionID: 1, frameID: 2)
    expectTrue(again.pixelBuffer === first.pixelBuffer)
    expectEqual(
      CVPixelBufferGetPixelFormatType(again.pixelBuffer),
      kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
    let matrix = try require(
      CVBufferCopyAttachment(again.pixelBuffer, kCVImageBufferYCbCrMatrixKey, nil))
    expectTrue(CFEqual(matrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2))
    configuration.outputHeight = 12
    let tall = try renderer.render(configuration: configuration, sessionID: 1, frameID: 3)
    expectEqual(CVPixelBufferGetHeight(tall.pixelBuffer), 12)
    try expectEqual(luma(tall, 7, 11), 16)
    try expectEqual(luma(first, 7, 7), 16)
    renderer.endSession(1)
    renderer.beginSession(2)
    defer { renderer.endSession(2) }
    let next = try renderer.render(configuration: configuration, sessionID: 2, frameID: 4)
    expectTrue(next.pixelBuffer !== tall.pixelBuffer)
    try expectEqual(luma(next, 7, 11), 16)
  }

  @Test(
    "LUB-1087: Auto tracks its live size at the saved position and clears after stop")
  func directComposition() throws {
    var model = definition()
    model.programs = [.with { $0.internalID = 100 }]
    let bundle = WorkspaceV4Bundle(
      definition: model,
      preferences: .with {
        $0.landscapeProgramPreferences[100] = .with {
          $0.videoLayerInternalIds = [2]
          $0.videoLayerTransforms[2] = .with {
            $0.translationX = .with { $0.set(num: 12, den: 1920) }
            $0.translationY = .with { $0.set(num: 6, den: 1080) }
          }
        }
      })
    let coordinator = WorkspaceCaptureSessionCoordinator()
    let workspace = WorkspaceWindowRuntime(
      persistence: WorkspaceV4PersistenceCoordinator(
        workspaceSnapshot: { bundle },
        replaceWorkspace: { _ in }), captureSessionCoordinator: coordinator)
    defer { workspace.shutdown() }
    let projection = try workspace.runtimeProjection(programInternalID: 100, target: .landscape)
    let frames = try require(projection.configuration.screenFrames)
    let slot = ScreenVideoSlot()
    frames.install(slot, for: 2)
    slot.publish(
      CapturedVideoFrame(
        pixelBuffer: try input(), sourcePresentationTime: .zero,
        captureSessionID: UUID(), sequenceNumber: 1))
    let renderer = ActiveProgramRenderer(captureSessionCoordinator: coordinator)
    renderer.beginSession(1)
    defer { renderer.endSession(1) }
    let frame = try renderer.render(
      configuration: projection.configuration, sessionID: 1, frameID: 1)
    try expectEqual(luma(frame, 11, 6), 16)
    try expectEqual(luma(frame, 12, 6), 63)
    try expectEqual(luma(frame, 15, 9), 63)
    try expectEqual(luma(frame, 16, 9), 16)
    slot.publish(
      CapturedVideoFrame(
        pixelBuffer: try input(width: 10, height: 8), sourcePresentationTime: .zero,
        captureSessionID: UUID(), sequenceNumber: 2))
    let resized = try renderer.render(
      configuration: projection.configuration, sessionID: 1, frameID: 2)
    try expectEqual(luma(resized, 12, 6), 63)
    try expectEqual(luma(resized, 21, 13), 63)
    try expectEqual(luma(resized, 22, 13), 16)
    workspace.screenCaptures.stop(2)
    let empty = try renderer.render(
      configuration: projection.configuration, sessionID: 1, frameID: 3)
    try expectEqual(luma(empty, 12, 6), 16)
  }

  @Test("LUB-1087: A delayed stop after a failed start cannot cancel a new selection")
  func retryAfterFailedStart() async throws {
    let picker = Picker()
    let pool = WorkspaceScreenCaptures(present: picker.present)
    pool.synchronize(definition())
    let target = Target()
    target.failStart = true
    expectTrue(pool.select(2))
    picker.finish(target)
    try await until {
      if case .failed = pool.state(for: 2) { return true }
      return false
    }
    let failed = try require(target.streams.first)
    expectTrue(pool.select(2))
    failed.receive(.ended(nil))
    await Task.yield()
    expectTrue(pool.isSelecting(2))
    target.failStart = false
    picker.finish(target)
    try await until { pool.state(for: 2) == .capturing }
    expectTrue(await pool.shutdownAndWait().isEmpty)
    expectEqual(target.streams.last?.stops, 1)
  }

  @Test("LUB-1087: Changing content keeps the live frame until replacement or explicit stop")
  func changeWhileCapturing() async throws {
    let picker = Picker()
    let pool = WorkspaceScreenCaptures(present: picker.present)
    let target = Target()
    pool.synchronize(definition())
    expectTrue(pool.select(1))
    picker.finish(target)
    try await until { pool.state(for: 1) == .capturing }
    let stream = try require(target.streams.first)
    stream.receive(.frame(try input(), .zero))
    try await until { pool.frames.latestFrame(for: 1) != nil }
    var errors: [NSError] = []
    func change() -> Bool { pool.select(1) { errors.append($0 as NSError) } }
    expectTrue(change())
    picker.finish(nil)
    expectTrue(errors.isEmpty)
    expectTrue(change())
    let cancel = try require(picker.pending)
    picker.pending = nil
    cancel(.failure(CocoaError(.userCancelled)))
    expectTrue(errors.isEmpty)
    expectTrue(pool.selectionErrors[1] == nil)
    expectTrue(change())
    expectTrue(pool.isSelecting(1))
    expectEqual(pool.state(for: 1), .capturing)
    expectTrue(pool.frames.latestFrame(for: 1) != nil)
    let callback = try require(picker.pending)
    picker.pending = nil
    let error = NSError(domain: "ScreenSelectionTest", code: 1)
    callback(.failure(error))
    callback(.failure(error))
    expectEqual(errors, [error])
    expectEqual(pool.selectionErrors[1], error.localizedDescription)
    expectEqual(pool.state(for: 1), .capturing)
    expectTrue(pool.frames.latestFrame(for: 1) != nil)
    expectTrue(change())
    let obsolete = try require(picker.pending)
    pool.stop(1)
    obsolete(.failure(error))
    expectEqual(errors, [error])
    picker.finish(target)
    expectTrue(pool.frames.latestFrame(for: 1) == nil)
    expectTrue(pool.selectionErrors[1] == nil)
    expectEqual(pool.state(for: 1), .unselected)
    expectTrue(await pool.shutdownAndWait().isEmpty)
    expectEqual(stream.stops, 1)
    expectEqual(target.streams.count, 1)
  }

  @Test(
    "LUB-1087: A failed stream keeps the pending replacement or its picker error",
    arguments: [false, true], [false, true])
  func streamFailureDuringChange(local: Bool, pickerFailedFirst: Bool) async throws {
    let picker = Picker()
    let pool = WorkspaceScreenCaptures(present: picker.present)
    defer { pool.shutdown() }
    let target = Target()
    pool.synchronize(definition())
    pool.start(target, for: 1)
    try await until { pool.state(for: 1) == .capturing }
    let stream = try require(target.streams.first)
    let error = NSError(domain: "ReplacementPicker", code: 1)
    var errors: [NSError] = []
    expectTrue(pool.select(1) { errors.append($0 as NSError) })
    if pickerFailedFirst {
      let reply = try require(picker.pending)
      picker.pending = nil
      reply(.failure(error))
    }
    stream.receive(local ? .failed("Capture failed") : .ended("Capture failed"))
    try await until { pool.timing(for: 1) == nil }
    if pickerFailedFirst {
      expectEqual(pool.state(for: 1), .failed("Capture failed"))
      expectEqual(pool.selectionErrors[1], error.localizedDescription)
      expectEqual(errors, [error])
    } else {
      try require(pool.isSelecting(1))
      expectEqual(pool.state(for: 1), .selecting)
      picker.finish(target)
      try await until { pool.state(for: 1) == .capturing }
      expectEqual(target.streams.count, 2)
      expectTrue(errors.isEmpty)
    }
    expectTrue(await pool.shutdownAndWait().isEmpty)
    expectEqual(stream.stops, local ? 1 : 0)
  }

  @Test(
    "LUB-1087: A system failure does not discard a picker reply before actor delivery")
  func replacementAfterStreamError() async throws {
    let picker = Picker()
    let pool = WorkspaceScreenCaptures(present: picker.present)
    defer { pool.shutdown() }
    let target = Target()
    pool.synchronize(definition())
    pool.start(target, for: 1)
    try await until { pool.state(for: 1) == .capturing }
    let stream = try require(target.streams.first)
    expectTrue(pool.select(1))
    stream.receive(.ended("Capture failed"))
    picker.finish(target)
    try await until { pool.state(for: 1) != .starting }
    expectEqual(pool.state(for: 1), .capturing)
    expectEqual(target.streams.count, 2)
    expectTrue(await pool.shutdownAndWait().isEmpty)
    expectEqual(stream.stops, 0)
  }

  @Test(
    "LUB-1087: System stop discards a pending picker reply even before actor delivery",
    arguments: [false, true], [false, true])
  func systemStop(replyFirst: Bool, pickerFails: Bool) async throws {
    let picker = Picker()
    let pool = WorkspaceScreenCaptures(present: picker.present)
    let target = Target()
    pool.synchronize(definition())
    pool.select(1)
    picker.finish(target)
    try await until { pool.state(for: 1) == .capturing }
    let stream = try require(target.streams.first)
    let buffer = try input()
    stream.receive(.frame(buffer, .zero))
    try await until { pool.frames.latestFrame(for: 1) != nil }
    expectTrue(pool.frames.latestFrame(for: 1) != nil)
    var errors: [NSError] = []
    expectTrue(pool.select(1) { errors.append($0 as NSError) })
    stream.receive(.ended(nil))
    stream.receive(.frame(buffer, .zero))
    expectTrue(pool.frames.latestFrame(for: 1) == nil)
    if !replyFirst { try await until { pool.state(for: 1) == .unselected } }
    if pickerFails {
      let reply = try require(picker.pending)
      picker.pending = nil
      reply(.failure(NSError(domain: "StalePicker", code: 1)))
    } else {
      picker.finish(target)
    }
    try await until { pool.state(for: 1) != .starting && !pool.isSelecting(1) }
    expectTrue(errors.isEmpty)
    expectEqual(pool.state(for: 1), .unselected)
    expectEqual(target.streams.count, 1)
    expectTrue(await pool.shutdownAndWait().isEmpty)
    expectEqual(stream.stops, 0)
  }

  @Test(
    "LUB-1087: A macOS stop still cancels a picker when a local failure retires the stream",
    arguments: [false, true], [false, true])
  func systemStopAfterLocalFailure(duringDrain: Bool, replyFirst: Bool) async throws {
    let picker = Picker()
    let pool = WorkspaceScreenCaptures(present: picker.present)
    defer { pool.shutdown() }
    let target = Target()
    pool.synchronize(definition())
    pool.start(target, for: 1)
    try await until { pool.state(for: 1) == .capturing }
    let stream = try require(target.streams.first)
    expectTrue(pool.select(1))
    stream.delayStop = duringDrain
    stream.receive(.failed("Resize failed"))
    if duringDrain {
      try await until { stream.stopContinuation != nil }
      expectTrue(pool.isSelecting(1))
    }
    stream.receive(.ended(nil))
    if replyFirst { picker.finish(target) }
    stream.stopContinuation?.resume()
    stream.stopContinuation = nil
    if !replyFirst {
      try await until { pool.timing(for: 1) == nil }
      picker.finish(target)
    }
    try await until { pool.state(for: 1) != .starting }
    expectEqual(pool.state(for: 1), .unselected)
    expectTrue(!pool.isSelecting(1))
    expectTrue(await pool.shutdownAndWait().isEmpty)
    expectEqual(target.streams.count, 1)
    expectEqual(stream.stops, duringDrain ? 1 : 0)
  }

  enum SettingsStop: CaseIterable { case beforeReload, betweenReloads, afterReload }

  @Test(
    "LUB-1087: Settings cannot restart sharing after a macOS stop",
    arguments: [false, true], SettingsStop.allCases)
  func systemStopDuringSettings(pickerOpen: Bool, stop: SettingsStop) async throws {
    let picker = Picker()
    let pool = WorkspaceScreenCaptures(present: picker.present)
    defer { pool.shutdown() }
    let target = Target()
    var saved = definition()
    pool.synchronize(saved)
    pool.start(target, for: 1)
    try await until { pool.state(for: 1) == .capturing }
    let stream = try require(target.streams.first)
    if pickerOpen { expectTrue(pool.select(1)) }
    if stop == .beforeReload { stream.receive(.ended(nil)) }
    saved.videoComponents[0].videoComponent = .screenCaptureVideo(
      .with {
        $0.internalID = 1
        $0.hidesCursor = true
        $0.width = 4
        $0.height = 4
      })
    pool.synchronize(saved)
    if stop == .betweenReloads { stream.receive(.ended(nil)) }
    // A second reload can supersede the first while it drains the old stream.
    saved.videoComponents[0].videoComponent = .screenCaptureVideo(
      .with {
        $0.internalID = 1
        $0.hidesCursor = true
      })
    pool.synchronize(saved)
    if stop == .afterReload { stream.receive(.ended(nil)) }
    if pickerOpen { picker.finish(target) }
    try await until { pool.state(for: 1) != .starting }
    expectEqual(pool.state(for: 1), .unselected)
    expectTrue(!pool.isSelecting(1))
    expectEqual(target.streams.count, 1)
    expectEqual(stream.stops, 0)
    // A fresh, explicit selection can still start with the updated settings.
    expectTrue(pool.select(1))
    picker.finish(target)
    try await until { pool.state(for: 1) == .capturing }
    expectEqual(target.streams.count, 2)
    let newStream = try require(target.streams.last)
    expectTrue(newStream.settings.fixedSize == nil && !newStream.settings.showsCursor)
    expectTrue(await pool.shutdownAndWait().isEmpty)
    expectEqual(newStream.stops, 1)
  }

  @Test(
    "LUB-1087: Close and replacement wait for local cleanup after a system stop",
    arguments: [false, true], [false, true])
  func finishEndedStream(replace: Bool, starting: Bool) async throws {
    let pool = WorkspaceScreenCaptures()
    defer { pool.shutdown() }
    let target = Target()
    target.delayStart = starting
    pool.synchronize(definition())
    pool.start(target, for: 2)
    try await until {
      starting ? target.streams.first?.continuation != nil : pool.state(for: 2) == .capturing
    }
    let stream = try require(target.streams.first)
    var release: CheckedContinuation<Void, Never>?
    defer { release?.resume() }
    var cleanups = 0
    stream.finishSystemStop = {
      cleanups += 1
      await withCheckedContinuation { release = $0 }
    }
    stream.receive(.ended(nil))
    let next = Target()
    var closed = false
    if replace { pool.start(next, for: 2) }
    let close = Task { @MainActor in
      if !replace {
        expectTrue(await pool.shutdownAndWait().isEmpty)
        closed = true
      }
    }
    stream.continuation?.resume()
    stream.continuation = nil
    try await until { release != nil || closed || !next.streams.isEmpty }
    expectTrue(!closed && next.streams.isEmpty)
    expectEqual(cleanups, 1)
    release?.resume()
    release = nil
    await close.value
    if replace {
      try await until { pool.state(for: 2) == .capturing }
      expectEqual(next.streams.count, 1)
      expectTrue(await pool.shutdownAndWait().isEmpty)
    }
    expectEqual(stream.stops, 0)
    expectEqual(cleanups, 1)
  }

  @Test(
    "LUB-1087: Close and replacement skip a system-ended stream before cleanup runs",
    arguments: [false, true], [false, true])
  func systemStopDuringChange(replace: Bool, eventFirst: Bool) async throws {
    let pool = WorkspaceScreenCaptures()
    let target = Target()
    pool.synchronize(definition())
    pool.start(target, for: 1)
    try await until { pool.state(for: 1) == .capturing }
    let stream = try require(target.streams.first)
    stream.stopError = NSError(domain: "UnexpectedSecondStop", code: 1)
    pool.onStopFailure = { _ in Issue.record("Unexpected stop failure") }
    // Do not yield to the MainActor between the delegate callback and the change.
    if eventFirst { stream.receive(.ended(nil)) }
    if replace {
      pool.start(target, for: 1)
    } else {
      pool.shutdown()
    }
    if !eventFirst { stream.receive(.ended("Stream ended")) }
    if replace {
      try await until { pool.state(for: 1) != .starting }
      expectEqual(pool.state(for: 1), .capturing)
      expectEqual(target.streams.count, 2)
    }
    expectTrue(await pool.shutdownAndWait().isEmpty)
    expectEqual(stream.stops, 0)
    if replace { expectEqual(target.streams.last?.stops, 1) }
  }

  @Test("LUB-1087: A pending selection cannot migrate to another Workspace or a restored component")
  func staleSelection() async throws {
    let picker = Picker()
    let a = WorkspaceScreenCaptures(present: picker.present)
    let b = WorkspaceScreenCaptures(present: picker.present)
    let target = Target()
    a.synchronize(definition())
    b.synchronize(definition())
    expectTrue(a.select(1))
    expectTrue(!b.select(1))
    a.synchronize(.init())
    a.synchronize(definition())
    picker.finish(target)
    expectEqual(a.state(for: 1), .unselected)
    expectTrue(b.select(1))
    picker.finish(target)
    try await until { b.state(for: 1) == .capturing }
    expectTrue(await a.shutdownAndWait().isEmpty)
    expectEqual(target.streams.count, 1)
    expectEqual(target.streams.first?.stops, 0)
    expectTrue(await b.shutdownAndWait().isEmpty)
  }

  @Test("LUB-1087: Screen copy preserves both planes across stride and size changes")
  func screenCopyPlanes() throws {
    let copier = try ScreenVideoCopier()
    let settings = try require(
      ScreenVideoSettings(fixedSize: nil, frameRate: 60, showsCursor: false))
    for (width, height, alignment, prefersCPU) in [
      (66, 34, 512, true), (1920, 1080, 64, true), (1080, 1920, 64, true),
      (1922, 1080, 512, true), (2560, 1440, 64, true),
      (1440, 2560, 64, true), (2562, 1440, 512, false), (66, 34, 64, true),
    ] {
      let size = try require(ScreenVideoSize(width: width, height: height))
      expectEqual(ScreenVideoCopier.prefersCPUCopy(for: size, hasUnifiedMemory: true), prefersCPU)
      expectTrue(!ScreenVideoCopier.prefersCPUCopy(for: size, hasUnifiedMemory: false))
      let source = try input(width: width, height: height, alignment: alignment)
      CVBufferSetAttachment(
        source, kCVImageBufferChromaLocationTopFieldKey, kCVImageBufferChromaLocation_Left,
        .shouldPropagate)
      do {
        try require(CVPixelBufferLockBaseAddress(source, []) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(source, []) }
        for plane in 0...1 {
          let start = try require(CVPixelBufferGetBaseAddressOfPlane(source, plane))
          let stride = CVPixelBufferGetBytesPerRowOfPlane(source, plane)
          for row in 0..<(height >> plane) {
            let p = start.advanced(by: row * stride)
            memset(p, Int32((row + plane * 83) % 256), width)
            p.storeBytes(
              of: UInt8(truncatingIfNeeded: ~row), toByteOffset: width - 1, as: UInt8.self)
          }
        }
      }
      let output = try copier.copy(source, settings: settings)
      expectTrue(output !== source)
      let location = try require(
        CVBufferCopyAttachment(output, kCVImageBufferChromaLocationTopFieldKey, nil))
      expectTrue(CFEqual(location, kCVImageBufferChromaLocation_Left))
      try require(CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess)
      defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
      try require(CVPixelBufferLockBaseAddress(output, .readOnly) == kCVReturnSuccess)
      defer { CVPixelBufferUnlockBaseAddress(output, .readOnly) }
      for plane in 0...1 {
        let a = try require(CVPixelBufferGetBaseAddressOfPlane(source, plane))
        let b = try require(CVPixelBufferGetBaseAddressOfPlane(output, plane))
        let strideA = CVPixelBufferGetBytesPerRowOfPlane(source, plane)
        let strideB = CVPixelBufferGetBytesPerRowOfPlane(output, plane)
        expectTrue(
          (0..<(height >> plane)).allSatisfy { row in
            memcmp(a.advanced(by: row * strideA), b.advanced(by: row * strideB), width) == 0
          })
      }
    }
  }

  @Test("LUB-1087: Screen copies isolate stale frames and stream failures")
  func ownedFrames() async throws {
    let picker = Picker()
    let pool = WorkspaceScreenCaptures(present: picker.present)
    pool.synchronize(definition())
    let target = Target()
    pool.select(1)
    picker.finish(target)
    try await until { pool.state(for: 1) == .capturing }
    let first = try require(target.streams.first)
    let source = try input()
    let pts = CMTime(value: 11, timescale: 60)
    first.receive(.frame(source, pts))
    try await until { pool.frames.latestFrame(for: 1) != nil }
    let frame = try require(pool.frames.latestFrame(for: 1))
    expectTrue(frame.pixelBuffer !== source)
    expectEqual(frame.sourcePresentationTime, pts)
    try CapturedInputNormalizer(device: require(MTLCreateSystemDefaultDevice())).validate(
      frame.pixelBuffer)
    CVPixelBufferLockBaseAddress(frame.pixelBuffer, .readOnly)
    for plane in 0...1 {
      let base = try require(CVPixelBufferGetBaseAddressOfPlane(frame.pixelBuffer, plane))
      expectEqual(base.load(as: UInt8.self), plane == 0 ? 63 : 128)
    }
    CVPixelBufferUnlockBaseAddress(frame.pixelBuffer, .readOnly)
    first.receive(.blank)
    expectTrue(pool.frames.latestFrame(for: 1) == nil)
    try await until { pool.state(for: 1) == .unavailable }
    first.receive(.frame(source, pts))
    try await until { pool.state(for: 1) == .capturing }
    pool.select(1)
    picker.finish(target)
    expectTrue(pool.frames.latestFrame(for: 1) == nil)
    try await until { pool.state(for: 1) == .capturing }
    first.receive(.frame(source, pts))
    first.receive(.ended("obsolete"))
    expectTrue(pool.frames.latestFrame(for: 1) == nil)
    let current = try require(target.streams.last)
    current.receive(.frame(source, pts))
    try await until { pool.frames.latestFrame(for: 1) != nil }
    CVBufferSetAttachment(
      source, kCVImageBufferTransferFunctionKey,
      kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
    current.receive(.frame(source, pts))
    try await until {
      if case .failed = pool.state(for: 1) { return true }
      return false
    }
    expectTrue(pool.frames.latestFrame(for: 1) == nil)
    expectTrue(await pool.shutdownAndWait().isEmpty)
  }
}
