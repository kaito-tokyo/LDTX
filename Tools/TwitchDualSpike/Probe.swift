// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreMedia
import Foundation
import LDTXCorelibs
import LDTXMP4
@testable import LDTXProgramRuntime
@testable import LDTXRTMPS
import LDTXTwitchEnhancedBroadcasting
@testable import LDTXWorkspaceAppletService
import Synchronization

enum SpikeError: Error { case usage, destination, plan, media }

@main
enum Probe {
  static let fps = 60
  static let canvases = [
    TwitchClientConfigurationCanvas(width: 1920, height: 1080, frameRate: fps),
    TwitchClientConfigurationCanvas(width: 1080, height: 1920, frameRate: fps),
  ]

  static func main() async {
    do {
      var arguments = Array(CommandLine.arguments.dropFirst())
      let timed = arguments.last == "--three-minutes"
      if timed { arguments.removeLast() }
      guard
        arguments.isEmpty || arguments == ["--simulcast"] || arguments == ["--simulcast-reconnect"]
          || arguments == ["--bandwidth-test"] || arguments == ["--bandwidth-test", "--tokyo"]
      else {
        throw SpikeError.usage
      }
      guard !timed || arguments.first == "--bandwidth-test" else { throw SpikeError.usage }
      try await run(
        bandwidthTest: arguments.contains("--bandwidth-test"), tokyo: arguments.contains("--tokyo"),
        simulcast: arguments.first?.hasPrefix("--simulcast") == true,
        reconnect: arguments.contains("--simulcast-reconnect"), timed: timed)
    } catch {
      // Errors from services can carry URLs. Emit no external message, argument or key.
      print("Probe failed:", (error as? SpikeError).map(String.init(describing:)) ?? "output")
      exit(1)
    }
  }

  static func fetch() async throws -> TwitchEnhancedBroadcastingPlan {
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".twitchkey")
    let key = try String(contentsOf: url, encoding: .utf8)
    guard key.wholeMatch(of: /live_[0-9]+_[A-Za-z0-9]+\?bandwidthtest=true/) != nil else {
      throw SpikeError.destination
    }
    let plan = try await WorkspaceV4TwitchEnhancedBroadcasting(clientVersion: "0.3.6").plan(
      settings: nil, streamKey: key, canvases: canvases, keyFrameIntervalSeconds: 2,
      vodTrackAudio: true)
    let query = TwitchStreamKeyConfiguration.query(in: plan.streamName)
    guard query == "bandwidthtest=true&clientConfigId=\(plan.configID)",
      plan.ingestURL.scheme == "rtmps", let host = plan.ingestURL.host?.lowercased(),
      host.hasSuffix(".live-video.net") || host.hasSuffix(".twitch.tv")
    else { throw SpikeError.destination }
    return plan
  }

  /// An offline fixture only. Online every rendition and its settings come from Twitch.
  static func fixture() throws -> TwitchEnhancedBroadcastingPlan {
    func track(_ canvas: Int, _ w: Int, _ h: Int, _ fps: Int, _ kbps: Int) -> [String: Any] {
      [
        "type": "com.apple.videotoolbox.videoencoder.ave.avc", "width": w, "height": h,
        "canvas_index": canvas, "framerate": ["numerator": fps, "denominator": 1],
        "settings": [
          "bitrate": kbps, "keyint_sec": 2, "profile": fps == 30 ? "main" : "high",
          "rate_control": "CBR", "bf": 0,
        ] as [String: Any],
      ]
    }
    func audio(_ id: Int) -> [String: Any] {
      ["codec": "ffmpeg_aac", "track_id": id, "channels": 2, "settings": ["bitrate": 160]]
    }
    let object: [String: Any] = [
      "meta": ["config_id": "local"], "status": ["result": "success"],
      "ingest_endpoints": [
        [
          "protocol": "RTMPS", "url_template": "rtmps://loopback.invalid/app/{stream_key}",
          "authentication": "offline",
        ]
      ],
      "encoder_configurations": [
        track(0, 1920, 1080, 60, 7500), track(0, 1280, 720, 60, 3500),
        track(0, 640, 360, 30, 500), track(1, 1080, 1920, 60, 5000),
        track(1, 360, 640, 30, 500),
      ],
      "audio_configurations": ["live": [audio(0)], "vod": [audio(1)]],
    ]
    let response = try JSONDecoder().decode(
      TwitchClientConfigurationResponse.self, from: JSONSerialization.data(withJSONObject: object))
    return try TwitchEnhancedBroadcastingPlan(
      response: response, canvases: canvases, keyFrameIntervalSeconds: 2,
      streamKeyQuery: "bandwidthtest=true")
  }

  @MainActor
  static func run(
    bandwidthTest: Bool, tokyo: Bool, simulcast: Bool, reconnect: Bool, timed: Bool
  ) async throws {
    var plan = try await bandwidthTest ? fetch() : fixture()
    if tokyo {
      // Twitch's official secure Tokyo endpoint. Never accept a caller-provided address.
      // https://ingest.twitch.tv/ingests
      guard bandwidthTest,
        let url = URL(string: "rtmps://apn10.contribute.live-video.net/app"),
        plan.ingestURL.host != url.host
      else { throw SpikeError.destination }
      plan.ingestURL = url
    }
    guard plan.videoTracks.filter({ $0.canvasIndex == 0 }).count == 3,
      plan.videoTracks.filter({ $0.canvasIndex == 1 }).count == 2
    else { throw SpikeError.plan }
    print(bandwidthTest ? "Twitch bandwidth test" : "In-memory RTMP loopback")
    if bandwidthTest { print(tokyo ? "Tokyo" : "Configured endpoint") }
    for track in plan.videoTracks {
      print("track", track.trackID, track.width, track.height, track.frameRate, track.bitRate)
    }
    let failure = Mutex(false)
    let failed: TwitchMultitrackRTMPSService.FailureHandler = { _ in failure.withLock { $0 = true }
    }
    let service: TwitchMultitrackRTMPSService
    let peer: Loopback?
    if bandwidthTest {
      peer = nil
      service = try TwitchMultitrackRTMPSService(plan: plan, failureHandler: failed)
    } else {
      let loopback = Loopback(ids: Set(plan.videoTracks.map { UInt8($0.trackID) }))
      peer = loopback
      service = try TwitchMultitrackRTMPSService(
        plan: plan,
        destination: RTMPSDestination(ingestionURL: plan.ingestURL, streamName: plan.streamName),
        publisher: RTMPSPublisher(transport: loopback, options: .init(reconnectDelays: [])),
        failureHandler: failed)
    }
    let output = WorkspaceV4RecordingSession.TwitchMultitrackOutput(plan: plan, service: service)
    let inputs = try canvases.map(SyntheticInput.init)
    let encoders = try output.tracks.map { track in
      let source = canvases[track.isPortrait ? 1 : 0]
      let hub = track.encoding.mediaHub
      guard let r = track.encoding.rendition else { throw SpikeError.plan }
      return try H264VideoEncoder(
        configuration: .init(
          width: r.width, height: r.height, frameRate: r.frameRate, bitRate: r.videoBitRate,
          keyFrameIntervalSeconds: r.keyFrameIntervalSeconds, profile: r.profile,
          sourceWidth: source.width, sourceHeight: source.height)
      ) { result in
        switch result {
        case .success(let sample): hub.publishMainVideo(sample)
        case .failure(let error): failed(error)
        }
      }
    }
    var selectors = plan.videoTracks.map {
      ProgramOutputClockAlignedFrameSelector(frameRateDivisor: fps / $0.frameRate)
    }
    var subscriptions = output.subscribe()
    let comparison: SimulcastCheck?
    if simulcast {
      guard !bandwidthTest else { throw SpikeError.destination }
      let check = try SimulcastCheck(
        plan: plan, output: output, reconnect: reconnect, failureHandler: failed)
      subscriptions += check.subscriptions
      comparison = check
    } else {
      comparison = nil
    }
    let cancelled = Mutex(false)
    let stop = DispatchSource.makeSignalSource(signal: SIGINT)
    signal(SIGINT, SIG_IGN)
    stop.setEventHandler { cancelled.withLock { $0 = true } }
    stop.resume()
    defer { stop.cancel() }
    let start = ContinuousClock.now
    var index = 0
    while !cancelled.withLock({ $0 }) && !failure.withLock({ $0 }) {
      if !bandwidthTest, index >= fps * 7 { break }
      if timed, index >= fps * 180 { break }
      try await Task.sleep(
        until: start + .nanoseconds(index * 1_000_000_000 / fps), clock: .continuous)
      try autoreleasepool {
        let pts = CMTime(value: Int64(index), timescale: Int32(fps))
        let tick = WorkspaceProgramClockTick(
          timelineID: 1, index: Int64(index), presentationTime: pts, uptimeSeconds: pts.seconds,
          frameRate: fps, isKeyFrameTick: index.isMultiple(of: fps * 2))
        let frames = try inputs.map { try $0.render(tick: index) }
        let pcm = try SyntheticInput.silence(tick: index, fps: fps)
        for (i, track) in output.tracks.enumerated() {
          let decision = selectors[i].select(tick)
          if decision.encodes {
            let source = plan.videoTracks[i]
            encoders[i].encode(
              pixelBuffer: frames[source.canvasIndex], presentationTime: pts,
              duration: CMTime(value: 1, timescale: Int32(source.frameRate)),
              forceKeyFrame: decision.forcesKeyFrame)
          }
          track.encoding.mediaHub.publishMainAudioMix(pcm)
          if track.trackID == output.audioTrackID && output.sendsVODAudio {
            track.encoding.mediaHub.publishVODAudioMix(pcm)
          }
        }
      }
      index += 1
    }
    for encoder in encoders {
      try await withCheckedThrowingContinuation { c in encoder.finish { c.resume(with: $0) } }
    }
    for (hub, subscription) in subscriptions {
      try await hub.unsubscribeAndDrain(subscription).get()
    }
    try await service.finish().get()
    try await comparison?.youtube.finish().get()
    guard !failure.withLock({ $0 }) else { throw SpikeError.media }
    try await peer?.verify()
    if let peer, let comparison { try await comparison.verify(twitch: peer) }
    print("Finished", encoders.count, "encoders")
  }
}
