// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXEnhancedRTMP
import LDTXEnhancedRTMPFormat
@testable import LDTXRTMPS

/// Minimal in-memory peer for the real production publisher. No DNS or sockets.
actor Loopback: RTMPTransport {
  private var responses: [Data] = []
  private var handshake = 2
  private var decoder = RTMPChunkDecoder()
  private var audit: TwitchOutboundAudit
  private var reports: [String] = []
  private var sentPublish = false
  private var closed = false
  private let youtube: Bool
  private let interruptOnce: Bool
  private(set) var connections = 0
  private(set) var firstVideoTimes: [UInt32] = []
  private var awaitsVideo = true
  private var hasAVCHeader = false
  private var hasAACHeader = false
  private(set) var videoRate: Double?
  private(set) var audioRate: Double?
  private(set) var pictures: [UInt32: Data] = [:]
  private var audioCount = 0
  private var cleanKeyFrames = 0

  init(ids: Set<UInt8>, youtube: Bool = false, interruptOnce: Bool = false) {
    audit = TwitchOutboundAudit(tracks: ids)
    self.youtube = youtube
    self.interruptOnce = interruptOnce
  }

  func connect(host: String, port: UInt16, usesTLS: Bool) throws {
    guard host == "loopback.invalid", usesTLS else { throw SpikeError.destination }
    connections += 1
    closed = false
    sentPublish = false
    handshake = 2
    decoder = RTMPChunkDecoder()
    awaitsVideo = true
    hasAVCHeader = false
    hasAACHeader = false
    videoRate = nil
    audioRate = nil
    audioCount = 0
    func response(_ fields: [AMF0Value]) throws -> Data {
      try RTMPChunkEncoder().encode(
        chunkStreamID: 3, messageTypeID: 20, messageStreamID: 0, timestamp: 0,
        payload: AMF0Encoder.encode(fields))
    }
    responses = [
      Data([3]) + Data(repeating: 0, count: 3072),
      try response([.string("_result"), .number(1), .null]),
      try response([.string("_result"), .number(2), .null]),
      try response([.string("_result"), .number(4), .null, .number(7)]),
      try response([.string("onStatus"), .number(0), .string("NetStream.Publish.Start")]),
    ]
  }

  func receive(minimum: Int, maximum: Int) async throws -> Data {
    if !responses.isEmpty { return responses.removeFirst() }
    let current = connections
    while !closed && current == connections { try await Task.sleep(for: .milliseconds(20)) }
    throw CancellationError()
  }

  func send(_ data: Data) throws {
    if handshake > 0 {
      handshake -= 1
      return
    }
    for message in try decoder.append(data) {
      if message.typeID == 20, let values = AMF0Decoder.decode(message.payload),
        values.first == .string("publish")
      {
        sentPublish = true
      }
      guard [8, 9, 18].contains(message.typeID) else { continue }
      let packet = FLVPacket(
        typeID: message.typeID, timestamp: message.timestamp, payload: message.payload)
      switch try FLVPacketDecoder.decode(packet) {
      case .metadata(let fields):
        for (name, value) in fields {
          if youtube && ["videoTrackIdInfoMap", "audioTrackIdInfoMap"].contains(name) {
            throw SpikeError.media
          }
          guard case .number(let rate) = value else { continue }
          if name == "videodatarate" { videoRate = rate }
          if name == "audiodatarate" { audioRate = rate }
        }
      case .avcSequenceStart(let id, _):
        if youtube && id != nil { throw SpikeError.media }
        hasAVCHeader = true
      case .aacSequenceStart(let id, _):
        if youtube && id != nil { throw SpikeError.media }
        hasAACHeader = true
      case .avcFrame(let id, let key, let offset, let avcc):
        if youtube && (id != nil || offset != 0) { throw SpikeError.media }
        guard (id ?? 0) == 0 else { break }
        if interruptOnce, connections == 1, message.timestamp >= 1000 {
          throw SimulatedDisconnect()
        }
        if awaitsVideo {
          guard key, sentPublish, hasAVCHeader, hasAACHeader, videoRate != nil,
            audioRate != nil
          else { throw SpikeError.media }
          awaitsVideo = false
          firstVideoTimes.append(message.timestamp)
        }
        if youtube && key {
          guard let result = TwitchOutboundAudit.inspect(avcc, length: 4), result.idr,
            !result.bpm
          else { throw SpikeError.media }
          cleanKeyFrames += 1
        }
        guard pictures[message.timestamp] == nil else { throw SpikeError.media }
        pictures[message.timestamp] = try Self.slices(avcc)
      case .aacFrame(let id, _):
        if youtube && id != nil { throw SpikeError.media }
        audioCount += 1
      default: break
      }
      guard !youtube else { continue }
      if let report = try audit.observe(message) {
        reports.append(report)
        print(report)
      }
    }
  }

  func close() { closed = true }

  private struct SimulatedDisconnect: Error {}

  /// Compare the actual coded pictures while allowing Twitch to add its own SEI.
  private static func slices(_ data: Data) throws -> Data {
    var offset = data.startIndex
    var result = Data()
    while offset < data.endIndex {
      guard data.endIndex - offset >= 4 else { throw SpikeError.media }
      let n = data[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
      guard n > 0, n <= data.endIndex - offset - 4 else { throw SpikeError.media }
      if [1, 5].contains(data[offset + 4] & 31) {
        result.append(data[offset..<(offset + 4 + n)])
      }
      offset += 4 + n
    }
    guard !result.isEmpty else { throw SpikeError.media }
    return result
  }

  func verifyYouTube() throws {
    guard youtube, sentPublish, cleanKeyFrames >= 2, audioCount > 0, audioRate == 128 else {
      throw SpikeError.media
    }
  }

  func verify() throws {
    print(audit.summary)
    guard sentPublish, reports.count >= 2, audit.errors == 0,
      audit.hasCompleteGroups, audit.hasAudioTracks([0, 1])
    else { throw SpikeError.media }
  }
}
