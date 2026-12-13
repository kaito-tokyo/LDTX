// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LDTXWebWidget
import Synchronization
import Testing

@Suite struct AudioClockTests {
  private let rate = 48_000.0
  private let chunk = 1024
  private var chunkNanos: Double { Double(chunk) / rate * 1e9 }

  /// Feeds `count` contiguous chunks whose arrivals follow `arrival(i)`, and returns the placed
  /// times relative to the true render time of each chunk's first frame.
  private func run(
    count: Int, clock: inout WebWidgetAudioClock, firstFrame: Int64 = 0,
    arrival: (Int) -> Double
  ) -> [(error: Double, isDiscontinuous: Bool)] {
    (0..<count).map { i in
      let placed = clock.place(
        firstFrame: firstFrame + Int64(i * chunk), frameCount: chunk,
        arrival: UInt64(arrival(i).rounded()))
      let truth = 1e12 + Double(i) * chunkNanos
      return (Double(placed.hostTime) - truth, placed.isDiscontinuous)
    }
  }

  @Test func placesSteadyArrivalsOneChunkBeforeTheyArrive() {
    var clock = WebWidgetAudioClock(sampleRate: rate)
    let placed = run(count: 500, clock: &clock) { 1e12 + Double($0 + 1) * chunkNanos + 3e6 }
    #expect(placed[0].isDiscontinuous)
    #expect(placed.dropFirst().allSatisfy { !$0.isDiscontinuous })
    #expect(placed.allSatisfy { abs($0.error - 3e6) < 1000 })
  }

  @Test func absorbsArrivalJitter() {
    var clock = WebWidgetAudioClock(sampleRate: rate)
    var generator = SplitMix(seed: 7)
    let placed = run(count: 1000, clock: &clock) {
      // Up to 40 ms of extra delay, with a quick chunk now and then.
      let delay = $0 % 10 == 0 ? 0 : Double(generator.next() % 40_000_000)
      return 1e12 + Double($0 + 1) * chunkNanos + 2e6 + delay
    }
    #expect(placed.dropFirst().allSatisfy { !$0.isDiscontinuous })
    // After the first second, each chunk lands within the engine's 5 ms continuity window.
    let settled = placed.dropFirst(50)
    #expect(settled.allSatisfy { abs($0.error - 2e6) < 5e6 })
    let steps = zip(settled, settled.dropFirst()).map { abs($1.error - $0.error) }
    #expect(steps.allSatisfy { $0 < 1e6 })
  }

  @Test func followsClockDriftWithinTheRateLimit() {
    var clock = WebWidgetAudioClock(sampleRate: rate)
    let drift = 1 + 100e-6
    let placed = run(count: 2000, clock: &clock) { 1e12 + Double($0 + 1) * chunkNanos * drift }
    #expect(placed.dropFirst().allSatisfy { !$0.isDiscontinuous })
    // The render times themselves drift; compare with the drifting truth. Contiguous times
    // follow it only once it strays more than the tolerance.
    let last = placed.count - 1
    let expected = Double(last) * chunkNanos * (drift - 1)
    #expect(abs(placed[last].error - expected) < clock.tolerance + 100_000)
  }

  @Test func keepsContiguousChunksContiguousWhileTheLineWanders() {
    var clock = WebWidgetAudioClock(sampleRate: rate)
    var generator = SplitMix(seed: 11)
    var times: [UInt64] = []
    for i in 0..<1000 {
      // Up to 2 ms of delay, and the undelayed arrivals wander by 0.2 ms over five seconds.
      let wander = 200_000 * sin(Double(i) * chunkNanos / 5e9 * 2 * .pi)
      let delay = i % 10 == 0 ? 0 : Double(generator.next() % 2_000_000)
      let arrival = 1e12 + Double(i + 1) * chunkNanos + 2e6 + wander + delay
      let placed = clock.place(
        firstFrame: Int64(i * chunk), frameCount: chunk, arrival: UInt64(arrival.rounded()))
      #expect(i == 0 || !placed.isDiscontinuous)
      times.append(placed.hostTime)
    }
    // Each chunk follows the previous one by exactly its duration. While the line still finds
    // the least delayed arrivals, the times may move with it; after that, a time moves only now
    // and then, by a small part of a frame.
    let steps = zip(times, times.dropFirst()).map { Double($1) - Double($0) - chunkNanos }
    let settled = steps.dropFirst(Int(2 * rate) / chunk)
    #expect(settled.filter { abs($0) > 1 }.count <= 5)
    #expect(settled.allSatisfy { abs($0) <= chunkNanos * clock.maximumSlew + 1 })
  }

  @Test func movesContiguousTimesTowardTheLineAtTheSlewLimit() {
    var clock = WebWidgetAudioClock(sampleRate: rate)
    // After settling, the stream turns out to run 3 ms earlier than it first seemed.
    let placed = run(count: 1200, clock: &clock) {
      1e12 + Double($0 + 1) * chunkNanos + ($0 < 200 ? 3e6 : 0)
    }
    #expect(placed.dropFirst().allSatisfy { !$0.isDiscontinuous })
    // Times are whole nanoseconds, so each step may be off by one.
    let limit = chunkNanos * clock.maximumSlew + 1
    let steps = zip(placed[200...], placed[201...]).map { $1.error - $0.error }
    #expect(steps.allSatisfy { abs($0) <= limit })
    #expect(steps.contains { $0 < -limit + 2 })
    #expect(abs(placed[placed.count - 1].error) <= clock.tolerance + 1)
  }

  @Test func jumpsOnceToTheLineWhenTheFirstChunkWasLate() {
    var clock = WebWidgetAudioClock(sampleRate: rate)
    // The first chunk arrives 3.6 ms late, as when the page is still busy loading. Followed
    // a little at a time, the times would move 88 frames over the first second.
    let placed = run(count: 500, clock: &clock) {
      1e12 + Double($0 + 1) * chunkNanos + ($0 == 0 ? 3.6e6 : 0)
    }
    let jumps = placed.enumerated().dropFirst().filter(\.element.isDiscontinuous).map(\.offset)
    #expect(jumps.count == 1)
    let jump = try! #require(jumps.first)
    #expect(jump < 10)
    // Every other chunk follows the previous one by exactly its duration.
    let steps = zip(placed, placed.dropFirst()).map { $1.error - $0.error }
    #expect(steps.enumerated().filter { abs($0.element) > 1 }.map(\.offset) == [jump - 1])
    #expect(placed[jump...].allSatisfy { abs($0.error) < clock.tolerance })
  }

  @Test func startsAgainWhenFramesSkip() {
    var clock = WebWidgetAudioClock(sampleRate: rate)
    _ = run(count: 10, clock: &clock) { 1e12 + Double($0 + 1) * chunkNanos }
    let placed = clock.place(
      firstFrame: 20 * Int64(chunk), frameCount: chunk, arrival: UInt64(1e12 + 21 * chunkNanos))
    #expect(placed.isDiscontinuous)
  }

  @Test func startsAgainWhenAChunkArrivesTooEarly() {
    var clock = WebWidgetAudioClock(sampleRate: rate)
    _ = run(count: 100, clock: &clock) { 1e12 + Double($0 + 1) * chunkNanos }
    let placed = clock.place(
      firstFrame: 100 * Int64(chunk), frameCount: chunk,
      arrival: UInt64(1e12 + 101 * chunkNanos - 80e6))
    #expect(placed.isDiscontinuous)
  }

  @Test func startsAgainWhenAStreamFallsBehind() {
    var clock = WebWidgetAudioClock(sampleRate: rate)
    // A throttled context renders 3 % slower than real time after a good start.
    let placed = run(count: 400, clock: &clock) {
      let late = max(0, Double($0 - 100)) * chunkNanos * 0.03
      return 1e12 + Double($0 + 1) * chunkNanos + late
    }
    let restarts = placed.enumerated().dropFirst().filter(\.element.isDiscontinuous).map(\.offset)
    #expect(!restarts.isEmpty)
    #expect(restarts.allSatisfy { $0 > 100 })
  }

  @Test func ignoresLateChunksThatCatchUp() {
    var clock = WebWidgetAudioClock(sampleRate: rate)
    let placed = run(count: 400, clock: &clock) {
      // A 200 ms stall every two seconds, then the backlog arrives at once.
      let stalled = ($0 % 94) < 9 ? Double(9 - $0 % 94) * chunkNanos : 0
      return 1e12 + Double($0 + 1) * chunkNanos + stalled
    }
    // The chunks backed up behind the first stall arrive together, each a chunk earlier than
    // the times placed so far, so each jumps to the line. Later stalls move nothing.
    let jumps = placed.enumerated().dropFirst().filter(\.element.isDiscontinuous).map(\.offset)
    #expect(jumps.allSatisfy { $0 < 10 })
    #expect(placed.dropFirst(10).allSatisfy { abs($0.error) < clock.tolerance + 1e6 })
  }
}

@Suite struct AudioMessageTests {
  private func samples(_ values: [Float]) -> String {
    values.withUnsafeBytes { Data($0).base64EncodedString() }
  }

  @Test func parsesChunks() {
    let message = WebWidgetAudioMessage([
      "stream": "a-0", "first": 2048.0, "rate": 48_000.0, "samples": samples([0, 0]),
    ])
    #expect(
      message
        == .chunk(stream: "a-0", firstFrame: 2048, sampleRate: 48_000, samples: samples([0, 0])))
  }

  @Test func parsesEndsAndFailures() {
    #expect(WebWidgetAudioMessage(["stream": "a-0", "ended": true]) == .ended(stream: "a-0"))
    #expect(
      WebWidgetAudioMessage(["stream": "a-0", "failed": "worklet"])
        == .failed(stream: "a-0", reason: "worklet"))
  }

  @Test(
    arguments: [
      ["first": 0.0, "rate": 48_000.0, "samples": "AAAAAAAAAAA="],
      ["stream": "", "first": 0.0, "rate": 48_000.0, "samples": "AAAAAAAAAAA="],
      [
        "stream": String(repeating: "x", count: 65), "first": 0.0, "rate": 48_000.0,
        "samples": "AAAAAAAAAAA=",
      ],
      ["stream": "a", "first": -1.0, "rate": 48_000.0, "samples": "AAAAAAAAAAA="],
      ["stream": "a", "first": 1.5, "rate": 48_000.0, "samples": "AAAAAAAAAAA="],
      ["stream": "a", "first": Double.infinity, "rate": 48_000.0, "samples": "AAAAAAAAAAA="],
      ["stream": "a", "first": 0.0, "rate": 4000.0, "samples": "AAAAAAAAAAA="],
      ["stream": "a", "first": 0.0, "rate": 384_000.0, "samples": "AAAAAAAAAAA="],
      ["stream": "a", "first": 0.0, "rate": 48_000.0, "samples": ""],
      ["stream": "a", "first": 0.0, "rate": 48_000.0, "samples": 7],
    ] as [[String: any Sendable]])
  func refusesMalformedChunks(_ body: [String: any Sendable]) {
    #expect(WebWidgetAudioMessage(body) == nil)
  }

  @Test func refusesOversizedChunksBeforeDecoding() {
    let encoded = samples([Float](repeating: 0, count: 4097 * 2))
    #expect(
      WebWidgetAudioMessage(["stream": "a", "first": 0.0, "rate": 48_000.0, "samples": encoded])
        == nil)
  }

  @Test func decodesWholeFramesAndCleansSamples() {
    let decoded = WebWidgetAudioMessage.decode(samples([0.5, -0.5, .nan, .infinity, 9, -9]))
    #expect(decoded == [0.5, -0.5, 0, 0, 4, -4])
    #expect(WebWidgetAudioMessage.decode(samples([0.5])) == nil)
    #expect(WebWidgetAudioMessage.decode("not base64") == nil)
  }
}

@Suite struct AudioStreamTableTests {
  private final class Recorder: Sendable {
    let events = Mutex<[WebWidgetAudioEvent]>([])
    var output: @Sendable (WebWidgetAudioEvent) -> Void {
      { event in self.events.withLock { $0.append(event) } }
    }
    var chunks: [WebWidgetAudioChunk] {
      events.withLock { $0 }.compactMap { if case .chunk(let c) = $0 { c } else { nil } }
    }
    var ended: [String] {
      events.withLock { $0 }.compactMap { if case .ended(let s) = $0 { s } else { nil } }
    }
  }

  private let silence = [Float](repeating: 0, count: 2048).withUnsafeBytes {
    Data($0).base64EncodedString()
  }
  private let chunkNanos: UInt64 = 21_333_333

  private func chunk(_ stream: String, _ index: Int64, rate: Double = 48_000)
    -> WebWidgetAudioMessage
  {
    .chunk(stream: stream, firstFrame: index * 1024, sampleRate: rate, samples: silence)
  }

  @Test func deliversChunksInOrder() {
    let recorder = Recorder()
    let table = WebWidgetAudioCapture.StreamTable(output: recorder.output)
    for i in 0..<5 {
      table.receive(chunk("a", Int64(i)), arrival: 1_000_000_000 + UInt64(i + 1) * chunkNanos)
    }
    #expect(recorder.chunks.map(\.firstFrame) == [0, 1024, 2048, 3072, 4096])
    #expect(recorder.chunks.map(\.isDiscontinuous) == [true, false, false, false, false])
    #expect(recorder.chunks.allSatisfy { $0.frameCount == 1024 && $0.sampleRate == 48_000 })
  }

  @Test func dropsChunksFasterThanRealTime() {
    let recorder = Recorder()
    let table = WebWidgetAudioCapture.StreamTable(output: recorder.output)
    // Three seconds of audio at once.
    for i in 0..<141 { table.receive(chunk("a", Int64(i)), arrival: 1_000_000_000) }
    let delivered = recorder.chunks.count
    #expect(delivered >= 50 && delivered <= 52)
  }

  @Test func limitsTheNumberOfStreams() {
    let recorder = Recorder()
    let table = WebWidgetAudioCapture.StreamTable(output: recorder.output)
    for i in 0..<10 { table.receive(chunk("s\(i)", 0), arrival: 1_000_000_000) }
    #expect(Set(recorder.chunks.map(\.stream)).count == WebWidgetAudioCapture.maximumStreams)
    table.receive(.ended(stream: "s0"), arrival: 1_000_000_000)
    table.receive(chunk("s9", 0), arrival: 1_000_000_000)
    #expect(recorder.ended == ["s0"])
    #expect(recorder.chunks.last?.stream == "s9")
  }

  @Test func endsStaleStreamsAndRestartsOnANewRate() {
    let recorder = Recorder()
    let table = WebWidgetAudioCapture.StreamTable(output: recorder.output)
    table.receive(chunk("a", 0), arrival: 1_000_000_000)
    table.receive(chunk("b", 0), arrival: 1_000_000_000)
    table.receive(chunk("b", 0, rate: 44_100), arrival: 1_100_000_000)
    #expect(recorder.ended == ["b"])
    table.receive(chunk("b", 1, rate: 44_100), arrival: 6_050_000_000)
    #expect(recorder.ended == ["b", "a"])
    table.endAll()
    #expect(recorder.ended == ["b", "a", "b"])
    #expect(recorder.chunks.last?.isDiscontinuous == false)
  }
}

/// A small deterministic generator for test jitter.
private struct SplitMix {
  var state: UInt64
  init(seed: UInt64) { state = seed }
  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE5_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }
}

// Runs pages in a real host, nested in WebWidgetHostTests so that it never runs alongside the
// other host tests: a parallel WebKit page can push their frames past `frameTimeout`. CI runners
// have no audio device and render audio slower than real time, so these tests check what the
// capture carries, not how fast it arrives. WebKit tests must run outside the agent sandbox.
extension WebWidgetHostTests {
  @Suite(.timeLimit(.minutes(1))) @MainActor struct Audio {
    private final class Events: Sendable {
      let events = Mutex<[WebWidgetAudioEvent]>([])
      var output: @Sendable (WebWidgetAudioEvent) -> Void {
        { event in self.events.withLock { $0.append(event) } }
      }
      var chunks: [WebWidgetAudioChunk] {
        events.withLock { $0 }.compactMap { if case .chunk(let c) = $0 { c } else { nil } }
      }
      var ended: [String] {
        events.withLock { $0 }.compactMap { if case .ended(let s) = $0 { s } else { nil } }
      }
    }

    /// Loads `body`, then keeps ticking the page at 30 fps until `done` or 10 s pass.
    private func run(
      _ body: String, events: Events, until done: @escaping () -> Bool
    ) async throws -> WebWidgetHost {
      let host = try WebWidgetHost.forTesting(
        viewportSize: CGSize(width: 320, height: 180), audioOutput: events.output)
      host.loadHTMLString(
        "<!doctype html><body>\(body)", baseURL: URL(string: "https://widget.invalid/"))
      try await host.waitUntilReady()
      let clock = ContinuousClock()
      let start = clock.now
      var frame = 0.0
      while !done(), clock.now - start < .seconds(10) {
        frame += 1
        try await host.advance(to: frame * 1000 / 30)
        try await Task.sleep(for: .milliseconds(33))
      }
      return host
    }

    private func peak(_ chunks: [WebWidgetAudioChunk]) -> Float {
      chunks.flatMap(\.samples).map(abs).max() ?? 0
    }

    @Test func capturesWebAudioAsOneContiguousStream() async throws {
      let events = Events()
      let host = try await run(
        """
        <script>
        const ctx = new AudioContext();
        const osc = ctx.createOscillator();
        const gain = ctx.createGain();
        gain.gain.value = 0.5;
        osc.connect(gain).connect(ctx.destination);
        osc.start();
        </script>
        """, events: events, until: { events.chunks.count >= 20 })
      let chunks = events.chunks
      try #require(chunks.count >= 20)
      #expect(Set(chunks.map(\.stream)).count == 1)
      #expect(
        zip(chunks, chunks.dropFirst()).allSatisfy {
          $1.firstFrame == $0.firstFrame + Int64($0.frameCount)
        })
      #expect(chunks.allSatisfy { $0.frameCount == 1024 })
      // The page connected a 0.5 gain to its destination; the capture is that signal.
      let level = peak(chunks)
      #expect(level > 0.45 && level < 0.55)
      #expect(chunks[0].isDiscontinuous)
      _ = host
    }

    @Test func capturesMediaElements() async throws {
      let events = Events()
      let host = try await run(
        """
        <script>
        // One second of a 440 Hz tone at half scale, as a WAV blob.
        const rate = 48000, frames = rate;
        const bytes = new DataView(new ArrayBuffer(44 + frames * 2));
        const text = (at, s) => [...s].forEach((c, i) => bytes.setUint8(at + i, c.charCodeAt(0)));
        text(0, 'RIFF'); bytes.setUint32(4, 36 + frames * 2, true); text(8, 'WAVEfmt ');
        bytes.setUint32(16, 16, true); bytes.setUint16(20, 1, true); bytes.setUint16(22, 1, true);
        bytes.setUint32(24, rate, true); bytes.setUint32(28, rate * 2, true);
        bytes.setUint16(32, 2, true); bytes.setUint16(34, 16, true); text(36, 'data');
        bytes.setUint32(40, frames * 2, true);
        for (let i = 0; i < frames; i++) {
          bytes.setInt16(44 + i * 2, Math.round(16383 * Math.sin(2 * Math.PI * 440 * i / rate)), true);
        }
        const audio = new Audio(URL.createObjectURL(new Blob([bytes], { type: 'audio/wav' })));
        audio.loop = true;
        audio.play();
        </script>
        """, events: events, until: { self.peak(events.chunks) > 0.4 })
      #expect(peak(events.chunks) > 0.4)
      _ = host
    }

    /// A script that plays `seconds` of a silent WAV blob in a looping element named `audio`,
    /// and counts its pause events in `pauses`.
    private func silentLoop(seconds: Int) -> String {
      """
      const rate = 48000, frames = rate * \(seconds);
      const bytes = new DataView(new ArrayBuffer(44 + frames * 2));
      const text = (at, s) => [...s].forEach((c, i) => bytes.setUint8(at + i, c.charCodeAt(0)));
      text(0, 'RIFF'); bytes.setUint32(4, 36 + frames * 2, true); text(8, 'WAVEfmt ');
      bytes.setUint32(16, 16, true); bytes.setUint16(20, 1, true); bytes.setUint16(22, 1, true);
      bytes.setUint32(24, rate, true); bytes.setUint32(28, rate * 2, true);
      bytes.setUint16(32, 2, true); bytes.setUint16(34, 16, true); text(36, 'data');
      bytes.setUint32(40, frames * 2, true);
      const audio = new Audio(URL.createObjectURL(new Blob([bytes], { type: 'audio/wav' })));
      audio.loop = true;
      let pauses = 0;
      audio.addEventListener('pause', () => pauses++);
      """
    }

    private func pausesAndPlaying(_ host: WebWidgetHost) async throws -> (Int, Bool) {
      let result = try await host.webView.callAsyncJavaScript(
        "return [pauses, !audio.paused]", arguments: [:], in: nil, contentWorld: .page)
      let values = try #require(result as? [Any])
      return (try #require(values[0] as? Int), try #require(values[1] as? Bool))
    }

    @Test func restartsMediaElementsThatStopAdvancing() async throws {
      let events = Events()
      let host = try await run(
        """
        <script>
        \(silentLoop(seconds: 1))
        // Once playing, the element reports a position that never moves, as WebKit's stall does.
        audio.addEventListener('playing', () => {
          Object.defineProperty(audio, 'currentTime', { get: () => 0.25, configurable: true });
        }, { once: true });
        audio.play();
        </script>
        """, events: events, until: { events.chunks.count >= 150 })
      let (pauses, playing) = try await pausesAndPlaying(host)
      #expect(pauses >= 1)
      #expect(playing)
    }

    @Test func leavesAdvancingMediaElementsAlone() async throws {
      let events = Events()
      let host = try await run(
        """
        <script>
        \(silentLoop(seconds: 10))
        audio.play();
        </script>
        """, events: events, until: { events.chunks.count >= 150 })
      let (pauses, playing) = try await pausesAndPlaying(host)
      #expect(pauses == 0)
      #expect(playing)
    }

    @Test func endsStreamsWhenTheContextCloses() async throws {
      let events = Events()
      let host = try await run(
        """
        <script>
        const ctx = new AudioContext();
        setTimeout(() => ctx.close(), 300);
        </script>
        """, events: events, until: { !events.ended.isEmpty })
      #expect(events.ended.count == 1)
      #expect(events.chunks.allSatisfy { $0.stream == events.ended.first })
      _ = host
    }

    @Test func leavesAudioAloneWithoutAnOutput() async throws {
      let host = try WebWidgetHost.forTesting(viewportSize: CGSize(width: 320, height: 180))
      host.loadHTMLString("<!doctype html><body>", baseURL: URL(string: "https://widget.invalid/"))
      try await host.waitUntilReady()
      let wrapped = try await host.webView.callAsyncJavaScript(
        "return AudioContext.__ldtxAudio === true", arguments: [:], in: nil, contentWorld: .page)
      #expect(wrapped as? Bool == false)
      #expect(host.webView.window == nil)
    }
  }
}
