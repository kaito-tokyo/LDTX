// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs

public struct YouTubeDualRTMPSDestinations: Sendable, Equatable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  public let landscape: RTMPSDestination
  public let portrait: RTMPSDestination

  public init(
    landscape: RTMPSDestination,
    portrait: RTMPSDestination
  ) throws {
    guard landscape != portrait, landscape.streamName != portrait.streamName else {
      throw RTMPSError.invalidDestination
    }
    self.landscape = landscape
    self.portrait = portrait
  }

  public var description: String { "YouTubeDualRTMPSDestinations(<redacted>)" }
  public var debugDescription: String { description }
}

public actor YouTubeDualRTMPSPublisher {
  public typealias PublisherFactory = @Sendable (RTMPSCanvas) -> RTMPSPublisher
  public typealias EventHandler =
    @Sendable (
      RTMPSCanvas, RTMPSPublisherEvent
    ) -> Void

  private let landscape: RTMPSPublisher
  private let portrait: RTMPSPublisher
  private enum State { case idle, starting, started, stopping }
  private var state = State.idle
  private var activeCanvases: Set<RTMPSCanvas> = []
  private var generation: UInt64 = 0
  private var stopTask: Task<Void, Never>?

  public init(eventHandler: @escaping EventHandler = { _, _ in }) {
    landscape = RTMPSPublisher(
      options: .standard, eventHandler: { eventHandler(.landscape, $0) })
    portrait = RTMPSPublisher(
      options: .standard, eventHandler: { eventHandler(.portrait, $0) })
  }

  public init(factory: PublisherFactory) {
    landscape = factory(.landscape)
    portrait = factory(.portrait)
  }

  public func start(
    destinations: YouTubeDualRTMPSDestinations,
    landscapeVideoFormat: RTMPSVideoFormat,
    portraitVideoFormat: RTMPSVideoFormat,
    landscapeAudioFormat: RTMPSAudioFormat,
    portraitAudioFormat: RTMPSAudioFormat
  ) async throws {
    try await start(
      destinations: RTMPSDestinations(destinations),
      videoFormats: [.landscape: landscapeVideoFormat, .portrait: portraitVideoFormat],
      audioFormats: [.landscape: landscapeAudioFormat, .portrait: portraitAudioFormat])
  }

  public func start(
    destinations: RTMPSDestinations,
    videoFormats: [RTMPSCanvas: RTMPSVideoFormat],
    audioFormats: [RTMPSCanvas: RTMPSAudioFormat]
  ) async throws {
    guard state == .idle else { throw RTMPSError.protocolFailure("dual start") }
    let canvases = destinations.canvases
    guard canvases.allSatisfy({ videoFormats[$0] != nil && audioFormats[$0] != nil })
    else { throw RTMPSError.invalidDestination }
    generation &+= 1
    let startGeneration = generation
    state = .starting
    do {
      try await withThrowingTaskGroup(of: Void.self) { group in
        if let destination = destinations.landscape,
          let videoFormat = videoFormats[.landscape], let audioFormat = audioFormats[.landscape]
        {
          group.addTask {
            try await self.landscape.connect(
              to: destination, videoFormat: videoFormat, audioFormat: audioFormat)
          }
        }
        if let destination = destinations.portrait,
          let videoFormat = videoFormats[.portrait], let audioFormat = audioFormats[.portrait]
        {
          group.addTask {
            try await self.portrait.connect(
              to: destination, videoFormat: videoFormat, audioFormat: audioFormat)
          }
        }
        do {
          while try await group.next() != nil {}
        } catch {
          // The outer catch finishes both publishers unless a stop has taken over.
          group.cancelAll()
          throw error
        }
      }
      guard generation == startGeneration, state == .starting else {
        throw RTMPSError.notPublishing
      }
      activeCanvases = canvases
      state = .started
    } catch {
      if generation == startGeneration {
        await landscape.finish()
        if generation == startGeneration {
          await portrait.finish()
          if generation == startGeneration { state = .idle }
        }
      }
      throw error
    }
  }

  public func appendVideo(
    _ sample: RTMPSVideoSample,
    canvas: RTMPSCanvas
  ) async throws {
    guard state == .started, activeCanvases.contains(canvas) else {
      throw RTMPSError.notPublishing
    }
    let appendGeneration = generation
    do {
      switch canvas {
      case .landscape: try await landscape.appendVideo(sample)
      case .portrait: try await portrait.appendVideo(sample)
      }
    } catch let error as RTMPSError where error == .queueLimitExceeded {
      throw error
    } catch {
      if generation == appendGeneration { await stop() }
      throw error
    }
  }

  public func appendAudio(
    _ sample: RTMPSAudioSample,
    canvas: RTMPSCanvas
  ) async throws {
    guard state == .started, activeCanvases.contains(canvas) else {
      throw RTMPSError.notPublishing
    }
    let appendGeneration = generation
    do {
      switch canvas {
      case .landscape: try await landscape.appendAudio(sample)
      case .portrait: try await portrait.appendAudio(sample)
      }
    } catch let error as RTMPSError where error == .queueLimitExceeded {
      throw error
    } catch {
      if generation == appendGeneration { await stop() }
      throw error
    }
  }

  public func stop() async {
    if let stopTask {
      await stopTask.value
      return
    }
    guard state != .idle else { return }
    generation &+= 1
    let stopGeneration = generation
    state = .stopping
    let task = Task { await self.stopSession(generation: stopGeneration) }
    stopTask = task
    await task.value
  }

  private func stopSession(generation stopGeneration: UInt64) async {
    async let landscapeStop: Void = landscape.finish()
    async let portraitStop: Void = portrait.finish()
    _ = await (landscapeStop, portraitStop)
    guard generation == stopGeneration else { return }
    activeCanvases.removeAll()
    stopTask = nil
    state = .idle
  }
}

/// Reflection shows no stored values, matching the redacted description.
extension YouTubeDualRTMPSDestinations: CustomReflectable {
  public var customMirror: Mirror { Mirror(self, children: []) }
}
