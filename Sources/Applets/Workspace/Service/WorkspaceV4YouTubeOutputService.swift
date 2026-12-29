// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import LDTXMP4
import LDTXProgramRuntime
import LDTXRTMPS
import LDTXTwitchEnhancedBroadcasting
import LDTXWorkspaceAppletModel

public enum WorkspaceV4YouTubeOutputError: LocalizedError, Equatable {
  case missingLandscapeStreamKey
  case missingPortraitStreamKey
  case unsupportedIngestMode
  case incompatibleLandscapeTrack
  case incompatiblePortraitTrack

  public var errorDescription: String? {
    switch self {
    case .missingLandscapeStreamKey:
      "Select a Landscape Stream Key before starting YouTube output."
    case .missingPortraitStreamKey:
      "Select a Portrait Stream Key before starting YouTube output."
    case .unsupportedIngestMode:
      "The selected YouTube ingest mode is not available for Version 4 Workspaces yet."
    case .incompatibleLandscapeTrack:
      "Twitch did not offer a Landscape track compatible with YouTube. Check the Twitch limits or start a single service."
    case .incompatiblePortraitTrack:
      "Twitch did not offer a compatible full-size Portrait track. Check the Twitch limits or select Landscape only for YouTube."
    }
  }
}

/// A decision for one start only. The Workspace keeps its own Canvas rates for future starts.
struct WorkspaceV4YouTubeRoute: Equatable, Sendable {
  let landscape: Bool
  let portrait: Bool
  private(set) var sharedLandscape: TwitchEnhancedBroadcastingVideoTrack?
  private(set) var sharedPortrait: TwitchEnhancedBroadcastingVideoTrack?

  init(output: Ldtx_Workspace_V4_WorkspaceOutputSettingsV4) {
    let mode = output.youtubeSettings?.ingestMode ?? .unspecified
    landscape = output.youtubeEnabled == true && mode.usesLandscapeRTMPS
    portrait = output.youtubeEnabled == true && mode.usesPortraitRTMPS
  }

  var encodesLandscape: Bool { landscape && sharedLandscape == nil }
  var encodesPortrait: Bool { portrait && sharedPortrait == nil }

  /// Dual Format only. Allow the 5 Mbps Portrait rendition at 60 fps while
  /// keeping the stricter Landscape threshold and the saved Canvas rate.
  func sharingPortrait(
    _ plan: TwitchEnhancedBroadcastingPlan, canvas: SegmentedMP4WriterConfiguration
  ) throws -> Self {
    guard portrait else { return self }
    guard canvas.width == 1080, canvas.height == 1920, [30, 60].contains(canvas.frameRate),
      let top = plan.videoTracks.filter({
        $0.canvasIndex == 1 && $0.width == canvas.width && $0.height == canvas.height
          && $0.frameRate == canvas.frameRate
      }).max(by: { $0.bitRate < $1.bitRate }),
      (1...4).contains(top.keyFrameIntervalSeconds), top.bitRate >= 5_000_000
    else { throw WorkspaceV4YouTubeOutputError.incompatiblePortraitTrack }
    var route = self
    route.sharedPortrait = top
    return route
  }

  /// A validated Enhanced Broadcasting plan already guarantees AVC CBR and no B-frames.
  /// Match the full Canvas and use YouTube's H.264 minimum for the requested frame rate.
  /// https://support.google.com/youtube/answer/2853702
  func sharing(
    _ plan: TwitchEnhancedBroadcastingPlan, canvas: SegmentedMP4WriterConfiguration
  ) throws -> Self {
    guard landscape else { return self }
    guard canvas.width == 1920, canvas.height == 1080, [30, 60].contains(canvas.frameRate),
      let top = plan.videoTracks.filter({
        $0.canvasIndex == 0 && $0.width == canvas.width && $0.height == canvas.height
          && $0.frameRate == canvas.frameRate
      }).max(by: { $0.bitRate < $1.bitRate }),
      (1...4).contains(top.keyFrameIntervalSeconds),
      top.bitRate >= (canvas.frameRate == 60 ? 6_000_000 : 5_000_000)
    else { throw WorkspaceV4YouTubeOutputError.incompatibleLandscapeTrack }
    var route = self
    route.sharedLandscape = top
    return route
  }

  func metadata(
    for encodings: [RTMPSCanvas: RTMPSVideoEncodingMetadata]
  ) -> [RTMPSCanvas: RTMPSVideoEncodingMetadata] {
    var result = encodings
    for track in [sharedLandscape, sharedPortrait].compactMap({ $0 }) {
      result[track.canvasIndex == 1 ? .portrait : .landscape] = RTMPSVideoEncodingMetadata(
        frameRate: Double(track.frameRate), bitRate: track.bitRate)
    }
    return result
  }
}

public enum WorkspaceV4YouTubeRTMPSDestinationResolver {
  public static func resolve(
    output: Ldtx_Workspace_V4_WorkspaceOutputSettingsV4,
    configurations: [YouTubeRTMPSStreamKeyConfiguration],
    landscapeStreamID: String?,
    portraitStreamID: String?
  ) throws -> RTMPSDestinations {
    let landscape = configurations.first { $0.id == landscapeStreamID }
    let portrait = configurations.first { $0.id == portraitStreamID }
    switch output.youtubeSettings?.ingestMode ?? .unspecified {
    case .unspecified, .landscapeRtmps:
      guard let landscape else { throw WorkspaceV4YouTubeOutputError.missingLandscapeStreamKey }
      return try RTMPSDestinations(landscape: landscape.destination())
    case .portraitRtmps:
      guard let portrait else { throw WorkspaceV4YouTubeOutputError.missingPortraitStreamKey }
      return try RTMPSDestinations(portrait: portrait.destination())
    case .dualRtmps:
      guard let landscape else { throw WorkspaceV4YouTubeOutputError.missingLandscapeStreamKey }
      guard let portrait else { throw WorkspaceV4YouTubeOutputError.missingPortraitStreamKey }
      return try RTMPSDestinations(
        landscape: landscape.destination(), portrait: portrait.destination())
    default:
      throw WorkspaceV4YouTubeOutputError.unsupportedIngestMode
    }
  }
}
