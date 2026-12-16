// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXMP4
import LDTXTwitchEnhancedBroadcasting

/// Recording a Canvas from a Twitch Enhanced Broadcasting track instead of its own encoding.
///
/// Every hardware encode counts against one media engine, so a Canvas that Twitch already
/// encodes at its own size and frame rate is recorded from that track's H.264 as is. The
/// recording then has the track's bit rate, which Twitch chose; recording is a backup, so
/// that is accepted.
enum WorkspaceV4RecordingTrackReuse {
  /// The track a Canvas's recording reuses: the first track of that Canvas whose size and
  /// frame rate equal the Canvas encoding's, or `nil` when there is none.
  static func track(
    in tracks: [TwitchEnhancedBroadcastingVideoTrack], isPortrait: Bool,
    canvas: SegmentedMP4WriterConfiguration
  ) -> TwitchEnhancedBroadcastingVideoTrack? {
    tracks.first { track in
      (track.canvasIndex == 1) == isPortrait && track.width == canvas.width
        && track.height == canvas.height && track.frameRate == canvas.frameRate
    }
  }

  /// The writer configuration for a Canvas recorded from `track`: the Canvas's, with the
  /// track's bit rate so the recording's playlists announce the bandwidth it has.
  static func writerConfiguration(
    _ canvas: SegmentedMP4WriterConfiguration,
    recordingFrom track: TwitchEnhancedBroadcastingVideoTrack?
  ) -> SegmentedMP4WriterConfiguration {
    guard let track else { return canvas }
    var configuration = canvas
    configuration.videoBitRate = track.bitRate
    return configuration
  }
}
