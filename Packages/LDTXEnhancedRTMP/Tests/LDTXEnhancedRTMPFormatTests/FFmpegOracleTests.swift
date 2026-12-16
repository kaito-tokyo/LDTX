// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXEnhancedRTMPFormat
import Testing

/// FFmpeg as an independent reader of what this module writes. These tests run only where
/// `ffmpeg` and `ffprobe` are installed, so CI skips them; run them locally when the
/// specification copy changes or a PR adds a wire feature, and note the run in the PR.
@Suite(.enabled(if: FFmpeg.isAvailable, "ffmpeg and ffprobe are not installed"))
struct FFmpegOracleTests {
  /// FFmpeg writes a legacy FLV; this module reads it, writes the same media back as track 0
  /// (legacy) and track 1 (Enhanced RTMP multitrack), and FFmpeg reads the result.
  @Test("FMT-ORACLE: FFmpeg reads legacy and multitrack packets as written")
  func ffmpegReadsLegacyAndMultitrackPackets() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("ldtx-ertmp-oracle-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = directory.appendingPathComponent("source.flv")
    try FFmpeg.run(
      "ffmpeg", "-hide_banner", "-loglevel", "error", "-y",
      "-f", "lavfi", "-i", "testsrc=size=128x72:rate=30",
      "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000",
      "-t", "1", "-c:v", "libx264", "-bf", "2", "-g", "15",
      "-c:a", "aac", "-b:a", "128k", "-ac", "2", source.path)

    var configuration: AVCDecoderConfiguration?
    var audioSpecificConfig: Data?
    var frames: [(timestamp: UInt32, isKeyFrame: Bool, offset: Int32, data: Data)] = []
    var audioFrames: [(timestamp: UInt32, data: Data)] = []
    for packet in try FLVFile.packets(in: Data(contentsOf: source)) where packet.typeID != 18 {
      switch try FLVPacketDecoder.decode(packet) {
      case .avcSequenceStart(nil, let value): configuration = value
      case .avcFrame(nil, let isKeyFrame, let offset, let data):
        frames.append((packet.timestamp, isKeyFrame, offset, data))
      case .aacSequenceStart(_, let value): audioSpecificConfig = value
      case .aacFrame(_, let data): audioFrames.append((packet.timestamp, data))
      case .avcSequenceEnd(nil): break
      default: Issue.record("Unexpected packet in FFmpeg's FLV")
      }
    }
    let config = try #require(configuration)
    let asc = try #require(audioSpecificConfig)
    #expect(frames.contains { $0.offset > 0 }, "B-frames should give composition offsets")

    var written: [FLVPacket] = [
      FLVPacketEncoder.metadata([
        ("width", .number(128)), ("height", .number(72)),
        (
          "videoTrackIdInfoMap",
          FLVTrackMetadata.trackIdInfoMap([
            (
              trackID: 1,
              properties: [
                ("videocodecid", .number(FourCC.avc1.metadataNumber)),
                ("width", .number(128)), ("height", .number(72)),
              ]
            )
          ])
        ),
      ]),
      try FLVPacketEncoder.avcSequenceHeader(config),
      try FLVPacketEncoder.multitrackAVCSequenceStart(config, trackID: 1),
      try FLVPacketEncoder.aacSequenceHeader(audioSpecificConfig: asc),
      try FLVPacketEncoder.multitrackAACSequenceStart(audioSpecificConfig: asc, trackID: 1),
    ]
    var media: [FLVPacket] = []
    for frame in frames {
      for trackID: UInt8 in [0, 1] {
        media.append(
          try FLVPacketEncoder.video(
            AVCFrame(
              avccData: frame.data, decodeTimeMilliseconds: Int64(frame.timestamp),
              presentationTimeMilliseconds: Int64(frame.timestamp) + Int64(frame.offset),
              isKeyFrame: frame.isKeyFrame), trackID: trackID))
      }
    }
    for frame in audioFrames {
      for trackID: UInt8 in [0, 1] {
        media.append(
          try FLVPacketEncoder.audio(
            rawAAC: frame.data, presentationTimeMilliseconds: Int64(frame.timestamp),
            trackID: trackID))
      }
    }
    written += media.enumerated().sorted {
      ($0.element.timestamp, $0.offset) < ($1.element.timestamp, $1.offset)
    }.map(\.element)
    let output = directory.appendingPathComponent("ldtx.flv")
    try FLVFile.data(written).write(to: output)

    let probe = try FFmpeg.probe(output)
    let videoStreams = probe.streams.filter { $0.codecType == "video" }
    #expect(videoStreams.count == 2)
    #expect(videoStreams.allSatisfy { $0.codecName == "h264" && $0.width == 128 })
    #expect(probe.streams.contains { $0.codecType == "audio" && $0.codecName == "aac" })
    for stream in videoStreams {
      let packets = probe.packets.filter { $0.streamIndex == stream.index }
      #expect(packets.count == frames.count)
      #expect(packets.map(\.dts) == frames.map { Int($0.timestamp) })
      #expect(packets.map(\.pts) == frames.map { Int($0.timestamp) + Int($0.offset) })
      #expect(packets.map(\.isKeyFrame) == frames.map(\.isKeyFrame))
      #expect(packets.map(\.size) == frames.map(\.data.count))
    }
    let audioStreams = probe.streams.filter { $0.codecType == "audio" }
    #expect(audioStreams.count == 2)
    for stream in audioStreams {
      let packets = probe.packets.filter { $0.streamIndex == stream.index }
      #expect(packets.map(\.size) == audioFrames.map(\.data.count))
      #expect(packets.map(\.dts) == audioFrames.map { Int($0.timestamp) })
    }
    #expect(probe.errors.isEmpty, "\(probe.errors)")
  }
}

/// FLV file framing (legacy FLV specification, Annex E), used only to hand packets to FFmpeg.
enum FLVFile {
  static func data(_ packets: [FLVPacket]) -> Data {
    var data = Data("FLV".utf8) + Data([1, 0x05, 0, 0, 0, 9, 0, 0, 0, 0])
    for packet in packets {
      let size = packet.payload.count
      data.append(packet.typeID)
      data.append(contentsOf: [
        UInt8(size >> 16 & 0xFF), UInt8(size >> 8 & 0xFF), UInt8(size & 0xFF),
      ])
      let t = packet.timestamp
      data.append(contentsOf: [
        UInt8(t >> 16 & 0xFF), UInt8(t >> 8 & 0xFF), UInt8(t & 0xFF), UInt8(t >> 24),
      ])
      data.append(contentsOf: [0, 0, 0])
      data.append(packet.payload)
      let tagSize = UInt32(11 + size)
      data.append(contentsOf: [
        UInt8(tagSize >> 24), UInt8(tagSize >> 16 & 0xFF), UInt8(tagSize >> 8 & 0xFF),
        UInt8(tagSize & 0xFF),
      ])
    }
    return data
  }

  static func packets(in data: Data) throws -> [FLVPacket] {
    let bytes = [UInt8](data)
    guard bytes.count >= 13, bytes[0...2] == [0x46, 0x4C, 0x56] else {
      throw RTMPFormatError.unsupportedPacket
    }
    var offset = Int(bytes[5]) << 24 | Int(bytes[6]) << 16 | Int(bytes[7]) << 8 | Int(bytes[8])
    offset += 4
    var packets: [FLVPacket] = []
    while offset + 11 <= bytes.count {
      let type = bytes[offset]
      let size = Int(bytes[offset + 1]) << 16 | Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
      let timestamp =
        UInt32(bytes[offset + 7]) << 24 | UInt32(bytes[offset + 4]) << 16
        | UInt32(bytes[offset + 5]) << 8 | UInt32(bytes[offset + 6])
      let start = offset + 11
      guard start + size + 4 <= bytes.count else { throw RTMPFormatError.truncatedPacket }
      packets.append(
        FLVPacket(typeID: type, timestamp: timestamp, payload: Data(bytes[start..<(start + size)])))
      offset = start + size + 4
    }
    return packets
  }
}

enum FFmpeg {
  struct Probe: Decodable {
    struct Stream: Decodable {
      var index: Int
      var codecType: String
      var codecName: String?
      var width: Int?
      enum CodingKeys: String, CodingKey {
        case index, width
        case codecType = "codec_type"
        case codecName = "codec_name"
      }
    }

    struct Packet: Decodable {
      var streamIndex: Int
      var pts: Int
      var dts: Int
      var size: Int
      var flags: String
      var isKeyFrame: Bool { flags.hasPrefix("K") }
      enum CodingKeys: String, CodingKey {
        case pts, dts, flags
        case streamIndex = "stream_index"
        case size
      }

      init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        streamIndex = try container.decode(Int.self, forKey: .streamIndex)
        pts = try container.decode(Int.self, forKey: .pts)
        dts = try container.decode(Int.self, forKey: .dts)
        size = Int(try container.decode(String.self, forKey: .size)) ?? -1
        flags = try container.decode(String.self, forKey: .flags)
      }
    }

    var streams: [Stream]
    var packets: [Packet]
    var errors: String = ""

    enum CodingKeys: String, CodingKey { case streams, packets }
  }

  static let isAvailable = path("ffmpeg") != nil && path("ffprobe") != nil

  static func path(_ tool: String) -> String? {
    let directories =
      (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
      + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
    return directories.map { "\($0)/\(tool)" }.first {
      FileManager.default.isExecutableFile(atPath: $0)
    }
  }

  @discardableResult
  static func run(_ tool: String, _ arguments: String...) throws -> (out: Data, err: Data) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: try #require(path(tool)))
    process.arguments = arguments
    let out = Pipe()
    let err = Pipe()
    process.standardOutput = out
    process.standardError = err
    try process.run()
    let output = out.fileHandleForReading.readDataToEndOfFile()
    let error = err.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    #expect(
      process.terminationStatus == 0,
      "\(tool) failed: \(String(decoding: error, as: UTF8.self))")
    return (output, error)
  }

  static func probe(_ url: URL) throws -> Probe {
    let (out, err) = try run(
      "ffprobe", "-v", "error", "-show_streams", "-show_packets", "-of", "json", url.path)
    var probe = try JSONDecoder().decode(Probe.self, from: out)
    probe.errors = String(decoding: err, as: UTF8.self)
    return probe
  }
}
