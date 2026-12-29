// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// One H.264 video track Twitch asked for.
public struct TwitchEnhancedBroadcastingVideoTrack: Equatable, Sendable {
  public enum Profile: String, Equatable, Sendable {
    case high
    case main
  }

  /// The multitrack track ID: the track's position in the response, 0 for the first.
  public var trackID: Int
  /// 0 for Landscape, 1 for Portrait.
  public var canvasIndex: Int
  public var width: Int
  public var height: Int
  public var frameRate: Int
  /// The constant bit rate in bits per second.
  public var bitRate: Int
  public var profile: Profile
  public var keyFrameIntervalSeconds: Int

  public init(
    trackID: Int, canvasIndex: Int, width: Int, height: Int, frameRate: Int, bitRate: Int,
    profile: Profile, keyFrameIntervalSeconds: Int
  ) {
    self.trackID = trackID
    self.canvasIndex = canvasIndex
    self.width = width
    self.height = height
    self.frameRate = frameRate
    self.bitRate = bitRate
    self.profile = profile
    self.keyFrameIntervalSeconds = keyFrameIntervalSeconds
  }
}

/// The separate AAC track Twitch keeps for the VOD instead of the live audio.
public struct TwitchEnhancedBroadcastingVODAudioTrack: Equatable, Sendable {
  /// The Enhanced RTMP audio track ID; never 0, which is the live audio.
  public var trackID: Int
  /// The AAC bit rate in bits per second.
  public var bitRate: Int

  public init(trackID: Int, bitRate: Int) {
    self.trackID = trackID
    self.bitRate = bitRate
  }
}

/// How Twitch rated the request. A warning lets the broadcast go on after the user agrees.
public enum TwitchEnhancedBroadcastingStatus: Equatable, Sendable {
  case success
  /// Twitch can serve the request, but not optimally. The message is plain text.
  case warning(String)
}

/// A link in Twitch's status message: its text, as it appears in the plain-text message, and
/// its HTTPS destination.
public struct TwitchEnhancedBroadcastingStatusLink: Equatable, Sendable {
  public var text: String
  public var url: URL

  public init(text: String, url: URL) {
    self.text = text
    self.url = url
  }
}

/// A validated Twitch Enhanced Broadcasting configuration LDTX can send.
public struct TwitchEnhancedBroadcastingPlan: Equatable, Sendable,
  CustomStringConvertible, CustomDebugStringConvertible
{
  public var configID: String
  public var status: TwitchEnhancedBroadcastingStatus
  /// The first HTTPS link in Twitch's status message, such as its system requirements.
  public var statusLink: TwitchEnhancedBroadcastingStatusLink?
  /// The RTMPS ingest URL with the stream key placeholder removed.
  public var ingestURL: URL
  /// The stream name to publish: the authentication value with the configuration ID and key query.
  public var streamName: String
  public var videoTracks: [TwitchEnhancedBroadcastingVideoTrack]
  /// The AAC bit rate in bits per second.
  public var audioBitRate: Int
  public var audioChannels: Int
  /// The VOD audio track, when it was requested and Twitch planned one.
  public var vodAudioTrack: TwitchEnhancedBroadcastingVODAudioTrack?

  public init(
    configID: String, status: TwitchEnhancedBroadcastingStatus, ingestURL: URL,
    streamName: String, videoTracks: [TwitchEnhancedBroadcastingVideoTrack], audioBitRate: Int,
    audioChannels: Int, statusLink: TwitchEnhancedBroadcastingStatusLink? = nil,
    vodAudioTrack: TwitchEnhancedBroadcastingVODAudioTrack? = nil
  ) {
    self.configID = configID
    self.status = status
    self.statusLink = statusLink
    self.ingestURL = ingestURL
    self.streamName = streamName
    self.videoTracks = videoTracks
    self.audioBitRate = audioBitRate
    self.audioChannels = audioChannels
    self.vodAudioTrack = vodAudioTrack
  }

  /// The total video bit rate in bits per second.
  public var aggregateVideoBitRate: Int { videoTracks.reduce(0) { $0 + $1.bitRate } }

  public var description: String {
    let tracks = videoTracks.map {
      "#\($0.trackID) canvas \($0.canvasIndex) \($0.width)x\($0.height)p\($0.frameRate) \($0.bitRate / 1000) kbps \($0.profile.rawValue)"
    }
    return
      "TwitchEnhancedBroadcastingPlan(config \(configID), \(tracks.joined(separator: ", ")), audio \(audioBitRate / 1000) kbps\(vodAudioTrack.map { ", VOD audio #\($0.trackID) \($0.bitRate / 1000) kbps" } ?? ""))"
  }

  public var debugDescription: String { description }
}

public enum TwitchEnhancedBroadcastingPlanError: Error, Equatable, LocalizedError {
  /// Twitch refused the request; the message is plain text from Twitch.
  case refused(String)
  case missingConfigID
  case missingIngestEndpoint
  case invalidIngestEndpoint
  case noVideoTracks
  /// A track uses an encoder, rate control, B-frames or profile LDTX does not offer.
  case unsupportedTrack(trackID: Int)
  /// A track names a Canvas LDTX did not request.
  case unknownCanvas(trackID: Int)
  /// A track is larger than its Canvas, faster, at a rate that does not divide the Canvas rate,
  /// or not of even size.
  case unsupportedTrackSize(trackID: Int)
  /// A track's key frame interval differs from the Workspace clock's.
  case unsupportedKeyFrameInterval(trackID: Int)
  case unsupportedAudio

  public var errorDescription: String? {
    switch self {
    case .refused(let message):
      message.isEmpty
        ? "Enhanced Broadcasting is not available for this Mac."
        : "Enhanced Broadcasting is not available: \(message)"
    case .missingConfigID, .missingIngestEndpoint, .invalidIngestEndpoint, .noVideoTracks:
      "The Enhanced Broadcasting configuration is incomplete."
    case .unsupportedTrack(let trackID):
      "Enhanced Broadcasting video track \(trackID) uses an encoding LDTX does not offer."
    case .unknownCanvas(let trackID):
      "Enhanced Broadcasting video track \(trackID) names a Canvas LDTX did not offer."
    case .unsupportedTrackSize(let trackID):
      "Enhanced Broadcasting video track \(trackID) has a size or frame rate the Canvas cannot provide."
    case .unsupportedKeyFrameInterval(let trackID):
      "Enhanced Broadcasting video track \(trackID) has a key frame interval other than the Workspace's."
    case .unsupportedAudio:
      "The Enhanced Broadcasting audio uses an encoding LDTX does not offer."
    }
  }
}

extension TwitchEnhancedBroadcastingPlan {
  static let videoToolboxH264EncoderType = "com.apple.videotoolbox.videoencoder.ave.avc"
  static let defaultAudioKbps = 160

  /// Validates a GetClientConfiguration response against the Canvases LDTX requested.
  ///
  /// LDTX encodes every track from its Canvas with VideoToolbox at a fraction of the Canvas rate,
  /// with key frames on the Workspace clock, so tracks outside that are refused rather than
  /// approximated.
  public init(
    response: TwitchClientConfigurationResponse,
    canvases: [TwitchClientConfigurationCanvas],
    keyFrameIntervalSeconds: Int,
    streamKeyQuery: String? = nil
  ) throws(TwitchEnhancedBroadcastingPlanError) {
    let status = try Self.status(response.status)
    guard let configID = response.meta?.configID, !configID.isEmpty,
      !configID.contains("&"), !configID.contains("#")
    else {
      throw .missingConfigID
    }
    guard
      let endpoint = response.ingestEndpoints?.first(where: {
        $0.protocol?.uppercased() == "RTMPS"
      }),
      let template = endpoint.urlTemplate, let authentication = endpoint.authentication
    else { throw .missingIngestEndpoint }
    let ingestURL = try Self.ingestURL(template: template)
    guard !authentication.isEmpty,
      authentication == authentication.trimmingCharacters(in: .whitespacesAndNewlines),
      !authentication.contains("?"), !authentication.contains("/")
    else { throw .invalidIngestEndpoint }
    guard let encoders = response.encoderConfigurations, !encoders.isEmpty else {
      throw .noVideoTracks
    }
    let tracks = try encoders.enumerated().map {
      (index, encoder) throws(TwitchEnhancedBroadcastingPlanError) in
      try Self.track(
        encoder, trackID: index, canvases: canvases,
        keyFrameIntervalSeconds: keyFrameIntervalSeconds)
    }
    // Twitch names the AAC encoder after OBS's; an absent audio configuration keeps OBS's
    // 160 kbps stereo.
    let audioKbps = try Self.aacKbps(response.audioConfigurations?.live?.first)
    // Twitch plans a VOD track only when asked and only for some stream keys, so its absence is
    // not an error: the broadcast goes on with the live audio in the VOD.
    let vodAudioTrack = try response.audioConfigurations?.vod?.first.map {
      vod throws(TwitchEnhancedBroadcastingPlanError) in
      guard let trackID = vod.trackID, (1...255).contains(trackID) else {
        throw .unsupportedAudio
      }
      return TwitchEnhancedBroadcastingVODAudioTrack(
        trackID: trackID, bitRate: try Self.aacKbps(vod) * 1000)
    }
    // Match OBS's multitrack publish name. Keep the user's complete query byte-for-byte
    // and append the configuration ID issued for this start.
    let queryPrefix = streamKeyQuery.flatMap { $0.isEmpty ? nil : $0 + "&" } ?? ""
    self.init(
      configID: configID, status: status, ingestURL: ingestURL,
      streamName: "\(authentication)?\(queryPrefix)clientConfigId=\(configID)",
      videoTracks: tracks,
      audioBitRate: audioKbps * 1000, audioChannels: 2,
      statusLink: Self.statusLink(response.status?.htmlEnUS ?? ""), vodAudioTrack: vodAudioTrack)
  }

  /// The bit rate of a stereo AAC track LDTX can encode, in kilobits per second.
  private static func aacKbps(_ audio: TwitchClientConfigurationResponse.AudioConfiguration?)
    throws(TwitchEnhancedBroadcastingPlanError) -> Int
  {
    let kbps = audio?.settings?.bitrate ?? defaultAudioKbps
    guard audio?.codec.map({ $0.lowercased().contains("aac") }) ?? true,
      audio?.channels.map({ $0 == 2 }) ?? true, (64...320).contains(kbps)
    else { throw .unsupportedAudio }
    return kbps
  }

  private static func status(_ status: TwitchClientConfigurationResponse.Status?)
    throws(TwitchEnhancedBroadcastingPlanError) -> TwitchEnhancedBroadcastingStatus
  {
    let message = plainText(status?.htmlEnUS ?? "")
    // As in OBS, only an error stops the broadcast; any other result the user may accept.
    switch status?.result?.lowercased() {
    case nil, "success": return .success
    case "error": throw .refused(message)
    default: return .warning(message)
    }
  }

  private static func ingestURL(template: String) throws(TwitchEnhancedBroadcastingPlanError)
    -> URL
  {
    let placeholder = "/{stream_key}"
    guard template.hasSuffix(placeholder),
      let url = URL(string: String(template.dropLast(placeholder.count))),
      url.scheme?.lowercased() == "rtmps", url.host != nil, url.user == nil,
      url.password == nil, url.query == nil, url.fragment == nil,
      url.path.split(separator: "/").count == 1
    else { throw .invalidIngestEndpoint }
    return url
  }

  private static func track(
    _ encoder: TwitchClientConfigurationResponse.EncoderConfiguration, trackID: Int,
    canvases: [TwitchClientConfigurationCanvas], keyFrameIntervalSeconds: Int
  ) throws(TwitchEnhancedBroadcastingPlanError) -> TwitchEnhancedBroadcastingVideoTrack {
    guard encoder.type == videoToolboxH264EncoderType, let settings = encoder.settings,
      settings.rateControl?.uppercased() == "CBR", (settings.bf ?? 0) == 0,
      let profileName = settings.profile?.lowercased(),
      let profile = TwitchEnhancedBroadcastingVideoTrack.Profile(rawValue: profileName),
      let kbps = settings.bitrate, kbps > 0
    else { throw .unsupportedTrack(trackID: trackID) }
    let canvasIndex = encoder.canvasIndex ?? 0
    guard canvases.indices.contains(canvasIndex) else {
      throw .unknownCanvas(trackID: trackID)
    }
    let canvas = canvases[canvasIndex]
    guard let width = encoder.width, let height = encoder.height,
      let numerator = encoder.framerate?.numerator,
      let denominator = encoder.framerate?.denominator,
      denominator > 0, numerator % denominator == 0
    else { throw .unsupportedTrackSize(trackID: trackID) }
    let frameRate = numerator / denominator
    guard width > 0, height > 0, width.isMultiple(of: 2), height.isMultiple(of: 2),
      width <= canvas.width, height <= canvas.height,
      frameRate > 0, canvas.frameRate.isMultiple(of: frameRate)
    else { throw .unsupportedTrackSize(trackID: trackID) }
    guard settings.keyintSec == keyFrameIntervalSeconds else {
      throw .unsupportedKeyFrameInterval(trackID: trackID)
    }
    return TwitchEnhancedBroadcastingVideoTrack(
      trackID: trackID, canvasIndex: canvasIndex, width: width, height: height,
      frameRate: frameRate, bitRate: kbps * 1000, profile: profile,
      keyFrameIntervalSeconds: keyFrameIntervalSeconds)
  }

  /// Twitch's status message is HTML; tags are dropped and common entities decoded.
  /// The first `<a href>` with an HTTPS destination and non-empty text.
  static func statusLink(_ html: String) -> TwitchEnhancedBroadcastingStatusLink? {
    guard
      let expression = try? NSRegularExpression(
        pattern: "<a\\s[^>]*href\\s*=\\s*[\"']([^\"']+)[\"'][^>]*>(.*?)</a>",
        options: [.caseInsensitive, .dotMatchesLineSeparators])
    else { return nil }
    let range = NSRange(html.startIndex..., in: html)
    for match in expression.matches(in: html, range: range) {
      guard let hrefRange = Range(match.range(at: 1), in: html),
        let textRange = Range(match.range(at: 2), in: html),
        let url = URL(string: plainText(String(html[hrefRange]))),
        url.scheme?.lowercased() == "https", url.host != nil
      else { continue }
      let text = plainText(String(html[textRange]))
      if !text.isEmpty { return TwitchEnhancedBroadcastingStatusLink(text: text, url: url) }
    }
    return nil
  }

  static func plainText(_ html: String) -> String {
    // Block tags separate words; inline tags such as <b> and <a> do not.
    var text = html.replacingOccurrences(
      of: "</?(p|br|div|li|ul|ol|h[1-6])\\b[^>]*>", with: " ",
      options: [.regularExpression, .caseInsensitive])
    text = text.replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
    for (entity, character) in [
      ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"),
      ("&nbsp;", " "),
    ] {
      text = text.replacingOccurrences(of: entity, with: character)
    }
    return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }
}
