// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

extension Ldtx_Workspace_V4_YouTubeIngestMode {
  public var usesLandscapeRTMPS: Bool {
    switch self {
    case .unspecified, .landscapeRtmps, .dualRtmps: true
    case .portraitRtmps, .landscapeHls, .portraitHls,
      .landscapeDash, .portraitDash, .unrecognized:
      false
    }
  }

  public var usesPortraitRTMPS: Bool {
    switch self {
    case .portraitRtmps, .dualRtmps: true
    case .unspecified, .landscapeRtmps, .landscapeHls, .portraitHls,
      .landscapeDash, .portraitDash, .unrecognized:
      false
    }
  }
}

extension Ldtx_Workspace_V4_TwitchCanvas {
  /// Whether the Portrait output is sent. Every other value, including an unspecified or
  /// unrecognized Canvas, sends Landscape.
  public var usesPortrait: Bool { self == .portrait }

  /// Whether the Landscape output is sent; exactly one of the two Canvases is always sent.
  public var usesLandscape: Bool { !usesPortrait }
}

extension Ldtx_Workspace_V4_TwitchBroadcastMode {
  /// Whether the mode asks Twitch for an Enhanced Broadcasting configuration and sends its
  /// tracks. An unspecified or unrecognized mode is the standard single-track mode.
  public var usesEnhancedBroadcasting: Bool {
    switch self {
    case .enhancedBroadcasting, .dualFormat: true
    case .unspecified, .standard, .unrecognized: false
    }
  }

  /// Whether the Portrait Canvas is sent as Twitch Dual Format tracks.
  public var usesDualFormat: Bool { self == .dualFormat }
}
