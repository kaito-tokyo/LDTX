// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import LDTXMP4
import LDTXTwitchEnhancedBroadcasting

/// Builds the plan the user starts or cancels before Twitch Enhanced Broadcasting goes out:
/// every Twitch track, then every recorded Canvas, which reuses a matching track's encode
/// where ``WorkspaceV4RecordingTrackReuse`` finds one.
enum WorkspaceV4OutputStartPlan {
  static func make(
    twitchPlan: TwitchEnhancedBroadcastingPlan, dualFormat: Bool,
    recordsLandscape: Bool, recordsPortrait: Bool,
    landscapeEncoding: SegmentedMP4WriterConfiguration,
    portraitEncoding: SegmentedMP4WriterConfiguration
  ) -> OutputStartPlan {
    var streams = twitchPlan.videoTracks.map { track in
      OutputStartPlan.Stream(
        destination: .twitch, isPortrait: track.canvasIndex == 1, width: track.width,
        height: track.height, frameRate: track.frameRate, bitRate: track.bitRate)
    }
    for (records, isPortrait, encoding) in [
      (recordsLandscape, false, landscapeEncoding), (recordsPortrait, true, portraitEncoding),
    ] where records {
      let track = WorkspaceV4RecordingTrackReuse.track(
        in: twitchPlan.videoTracks, isPortrait: isPortrait, canvas: encoding)
      let recorded = WorkspaceV4RecordingTrackReuse.writerConfiguration(
        encoding, recordingFrom: track)
      streams.append(
        OutputStartPlan.Stream(
          destination: .recording, isPortrait: isPortrait, width: recorded.width,
          height: recorded.height, frameRate: recorded.frameRate, bitRate: recorded.videoBitRate,
          sharesTwitchTrack: track != nil))
    }
    let warning: String?
    var warningLink: OutputStartPlan.Link?
    switch twitchPlan.status {
    case .success: warning = nil
    case .warning(let message):
      warning =
        message.isEmpty
        ? "Twitch reports that this Mac may not stream this configuration smoothly." : message
      if let link = twitchPlan.statusLink, message.contains(link.text) {
        warningLink = OutputStartPlan.Link(text: link.text, url: link.url)
      }
    }
    return OutputStartPlan(
      title: dualFormat ? "Start Twitch Dual Format?" : "Start Twitch Enhanced Broadcasting?",
      warning: warning, warningLink: warningLink, streams: streams,
      twitchAudioBitRate: twitchPlan.audioBitRate)
  }
}
