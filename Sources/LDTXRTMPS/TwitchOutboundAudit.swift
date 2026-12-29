// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

#if LDTX_TWITCH_KEY_QUERY_AUDIT
  import Foundation
  import LDTXCorelibs
  internal import LDTXEnhancedRTMP
  internal import LDTXEnhancedRTMPFormat
  internal import LDTXEnhancedRTMPNetwork
  import OSLog

  extension RTMPSPublisher {
    public init(
      auditingTwitch destination: RTMPSDestination, trackIDs: Set<UInt8>,
      eventHandler: @escaping EventHandler
    ) {
      self.init(
        transport: TwitchAuditTransport(
          expectedQuery: TwitchStreamKeyConfiguration.query(in: destination.streamName),
          trackIDs: trackIDs),
        options: RTMPSPublisherOptions.standard.publisherOptions, eventHandler: eventHandler)
    }
  }

  /// Release-only probe. Validate AMF before writing and count complete messages only after
  /// Network.framework accepts the write. Nothing about the stream name leaves this transport.
  private actor TwitchAuditTransport: RTMPTransport {
    private let network = NetworkRTMPTransport()
    private let expectedQuery: String?
    private let trackIDs: Set<UInt8>
    private var handshakeWrites = 0
    private var decoder = RTMPChunkDecoder()
    private var audit: TwitchOutboundAudit
    private var generation = 0
    private let logger = Logger(subsystem: "tokyo.kaito.ldtx", category: "TwitchWireAudit")

    init(expectedQuery: String?, trackIDs: Set<UInt8>) {
      self.expectedQuery = expectedQuery
      self.trackIDs = trackIDs
      audit = TwitchOutboundAudit(tracks: trackIDs)
    }

    func connect(host: String, port: UInt16, usesTLS: Bool) async throws {
      guard usesTLS, let expectedQuery, Self.isTestQuery(expectedQuery) else {
        throw RTMPSError.invalidDestination
      }
      generation += 1
      handshakeWrites = 0
      decoder = RTMPChunkDecoder()
      audit = TwitchOutboundAudit(tracks: trackIDs)
      try await network.connect(host: host, port: port, usesTLS: usesTLS)
    }

    private static func isTestQuery(_ query: String) -> Bool {
      let prefix = "bandwidthtest=true&clientConfigId="
      return query.hasPrefix(prefix) && query.count > prefix.count
        && !query.dropFirst(prefix.count).contains(where: { "&?#".contains($0) })
    }

    func receive(minimum: Int, maximum: Int) async throws -> Data {
      try await network.receive(minimum: minimum, maximum: maximum)
    }

    func close() async {
      generation += 1
      logger.notice("closed \(self.audit.summary, privacy: .public)")
      await network.close()
    }

    func send(_ data: Data) async throws {
      // C0+C1 and C2 precede the chunk stream on each new connection.
      if handshakeWrites < 2 {
        handshakeWrites += 1
        try await network.send(data)
        return
      }
      let messages = try decoder.append(data)
      var publishing = false
      for message in messages where message.typeID == 20 {
        guard let values = AMF0Decoder.decode(message.payload),
          case .string(let command) = values.first
        else { throw RTMPSError.invalidDestination }
        guard ["publish", "FCPublish", "releaseStream", "FCUnpublish"].contains(command) else {
          continue
        }
        guard values.count >= 4, case .string(let name) = values[3],
          let query = TwitchStreamKeyConfiguration.query(in: name), let expectedQuery,
          Self.isTestQuery(query), query.utf8.elementsEqual(expectedQuery.utf8)
        else {
          logger.error("RTMP query verification failed. Refusing write.")
          throw RTMPSError.invalidDestination
        }
        publishing = publishing || command == "publish"
      }
      let current = generation
      try await network.send(data)
      guard current == generation else { return }
      if publishing {
        logger.notice("RTMP publish query present=true matches verified plan=true")
      }
      for message in messages where message.typeID == 8 || message.typeID == 9 {
        do {
          if let report = try audit.observe(message) {
            logger.notice("\(report, privacy: .public)")
          }
        } catch {
          audit.errors += 1
          if audit.errors == 1 { logger.error("Invalid outbound media packet") }
        }
      }
    }
  }

  struct TwitchOutboundAudit {
    let tracks: Set<UInt8>
    private var lengths: [UInt8: Int] = [:]
    private var video: [UInt8: Int] = [:]
    private var lastVideoTime: [UInt8: UInt32] = [:]
    private var audio: [UInt8: Int] = [:]
    private var time: UInt32?
    private var group: Set<UInt8> = []
    private var groups = 0
    private var bpm = true
    var errors = 0

    init(tracks: Set<UInt8>) { self.tracks = tracks }

    var hasCompleteGroups: Bool {
      groups > 0 && group.isEmpty && Set(video.keys) == tracks && Set(lengths.keys) == tracks
    }

    func hasAudioTracks(_ ids: Set<UInt8>) -> Bool { Set(audio.keys) == ids }

    var summary: String {
      func counts(_ frames: [UInt8: Int]) -> String {
        frames.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
      }
      return
        "groups=\(groups) incomplete=\(!group.isEmpty) errors=\(errors) video[\(counts(video))] audio[\(counts(audio))]"
    }

    mutating func observe(_ message: RTMPMessage) throws -> String? {
      let packet = FLVPacket(
        typeID: message.typeID, timestamp: message.timestamp, payload: message.payload)
      switch try FLVPacketDecoder.decode(packet) {
      case .aacFrame(let id, _):
        audio[id ?? 0, default: 0] += 1
      case .avcSequenceStart(let id, let format):
        lengths[id ?? 0] = format.nalUnitHeaderLength
      case .avcFrame(let id, let key, let offset, let avcc):
        let track = id ?? 0
        guard tracks.contains(track), let length = lengths[track], offset == 0,
          let info = Self.inspect(avcc, length: length), info.idr == key,
          key || video[track] != nil
        else { throw InvalidMedia() }
        if let previous = lastVideoTime[track] {
          // A 32-bit RTMP timestamp can wrap during a long session.
          let delta = message.timestamp &- previous
          guard delta > 0 && delta < 0x8000_0000 else { throw InvalidMedia() }
        }
        lastVideoTime[track] = message.timestamp
        video[track, default: 0] += 1
        guard key else { return nil }
        if time != message.timestamp {
          if !group.isEmpty { errors += 1 }
          group.removeAll(keepingCapacity: true)
          time = message.timestamp
          bpm = true
        }
        guard group.insert(track).inserted else { throw InvalidMedia() }
        bpm = bpm && info.bpm
        if !info.bpm { errors += 1 }
        guard group == tracks else { return nil }
        groups += 1
        group.removeAll(keepingCapacity: true)
        return "IDR pts_ms=\(message.timestamp) tracks=\(tracks.sorted()) BPM=\(bpm) \(summary)"
      default:
        break
      }
      return nil
    }

    private struct InvalidMedia: Error {}

    // Twitch's timestamp, session metrics and rendition metrics UUIDs, in order.
    private static let ids = [
      "0AECFFE7-5272-4E2F-A62F-D19CD61A93B5", "CA60E71C-6A8B-4388-A377-151DF7BF8AC2",
      "F1FBC1D5-101E-4FB5-A61E-B8CE3C07B8C0",
    ].map { withUnsafeBytes(of: UUID(uuidString: $0)!.uuid) { Data($0) } }

    /// LDTX emits a single, short unregistered user-data payload per BPM SEI. None of the
    /// three UUIDs requires emulation prevention. Check adjacency to the first IDR slice.
    static func inspect(_ data: Data, length: Int) -> (idr: Bool, bpm: Bool)? {
      guard (1...4).contains(length), !data.isEmpty else { return nil }
      var cursor = data.startIndex
      var matched = 0
      var idr = false
      var bpm = false
      while cursor < data.endIndex {
        guard data.endIndex - cursor >= length else { return nil }
        var size = 0
        for byte in data[cursor..<(cursor + length)] { size = size << 8 | Int(byte) }
        cursor += length
        guard size > 0, size <= data.endIndex - cursor else { return nil }
        let type = data[cursor] & 31
        if type == 5 && !idr {
          idr = true
          bpm = matched == ids.count
        }
        if type == 6, size >= 20, data[cursor + 1] == 5, data[cursor + 2] >= 16,
          data[cursor + 2] < 255,
          let index = ids.firstIndex(of: data[(cursor + 3)..<(cursor + 19)])
        {
          matched = index == matched ? matched + 1 : (index == 0 ? 1 : 0)
        } else {
          matched = 0
        }
        cursor += size
      }
      return (idr, bpm)
    }
  }
#endif
