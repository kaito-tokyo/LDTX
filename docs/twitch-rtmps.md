<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: CC0-1.0
-->

# Twitch RTMPS output

Twitch output sends one Canvas of the selected Program to Twitch over RTMPS. It
is an output of its own: it can run alone or together with recording and YouTube
output in the same Output Session. The Workspace chooses whether the Landscape
or the Portrait Canvas is sent; an unspecified Canvas sends Landscape.

Twitch accepts the client-side RTMPS subset implemented by `LDTXYouTubeRTMPS`
(see [YouTube RTMPS output](youtube-rtmps.md)), so Twitch output uses the same
publisher and destination types. Like each YouTube output, it owns its own
publisher, AAC encoder, queues, protocol state and reconnection state.

Twitch limits the bit rate it accepts. Twitch Inspector reports the default
Canvas encoding, 6 Mbps of CBR video plus AAC audio, as too high. Twitch video
is therefore limited to 5 Mbps (`WorkspaceV4TwitchVideoEncoding`). When the
Canvas's video bit rate is above that limit, the Canvas's output session runs an
additional H.264 encoder for Twitch. That encoder consumes the same frames and
presentation times as the Canvas's main encoder, with the same size, frame rate
and two-second keyframe interval, and publishes to a media hub of its own
together with the Canvas's audio mix. Recording and YouTube keep the Canvas's
full bit rate. When the Canvas's bit rate is at or below the limit, Twitch
shares the Canvas's main H.264 output and no additional encoder runs.

The Stream Keys tab in Settings has a YouTube and a Twitch list. Each Twitch
configuration contains a name, an RTMPS server URL and a stream key. The server
URL defaults to `rtmps://ingest.global-contribute.live-video.net/app`, Twitch's
globally routed ingest endpoint; users may enter another RTMPS server URL on
port 443 with one path component. LDTX does not fetch Twitch's ingest server
list. Save requires unique names and keys, and saves the complete collection to
the Keychain.

Twitch configurations are stored in their own generic-password item, service
`tokyo.kaito.ldtx.twitch-stream-keys`, under the same data-protection Keychain
policy as YouTube configurations. The credential rules in
[YouTube RTMPS output](youtube-rtmps.md) apply unchanged: credentials are never
written to Workspace files, preferences, Unified Logger messages, error
descriptions, or state restoration data. RTMPS events are logged in the
`TwitchRTMPS` category with fixed phases only.

The Output pane persists whether Twitch output is enabled and the selected
Canvas in the Workspace's output settings (`twitch_enabled` and
`twitch_settings`). The assigned configuration is local to the open Workspace,
kept in AppletData by the Workspace's external ID, and retained when output
stops. Starting Twitch output without an assigned, existing configuration fails
startup with an actionable error.

Startup succeeds only after every enabled streaming output is publishing. A
terminal failure of the Twitch publisher fails the Output Session, as a YouTube
failure does. Stopping disconnects Twitch before recording finalization.

## Enhanced Broadcasting and Dual Format

The Twitch mode is Standard (the single track described above), Enhanced
Broadcasting or Dual Format (`twitch_settings.mode`; unspecified and unknown
modes are Standard). In Enhanced Broadcasting Twitch chooses several H.264
renditions of the Landscape Canvas; Dual Format adds renditions of the Portrait
Canvas, which Twitch shows to viewers on vertical players. The Canvas selection
applies to Standard only.

At output start, Enhanced Broadcasting and Dual Format ask Twitch for the tracks
to send with `LDTXTwitchEnhancedBroadcasting`. The client posts to Twitch's
GetClientConfiguration endpoint (`https://ingest.twitch.tv/api/v3/GetClientConfiguration`,
schema `2025-01-25`) with the stream key, the Mac's CPU, memory and OS, and the
Canvases: Landscape first, then Portrait for Dual Format. The body follows the
field names and JSON types OBS Studio sends, because Twitch rejects a body whose
types differ. The Workspace may limit the number of video tracks and the total
video bit rate (`maximum_video_tracks`, `maximum_aggregate_bitrate_kbps`); unset
limits are sent as `null`, which lets Twitch decide.

The answer is validated before anything is sent. Every track must be a
VideoToolbox H.264 CBR track without B-frames, in High or Main profile, no larger
than its Canvas, of even size, at a frame rate that divides the Canvas rate, and
with the Workspace clock's key frame interval; the ingest endpoint must be RTMPS.
A track outside that refuses the configuration rather than being approximated,
because each track is encoded from its Canvas on the Workspace clock (see the
clock-aligned renditions in [design principles](design-principles.md)). The
stream is published under the configuration's authentication value with
`?clientConfigId=<config_id>`.

Twitch rates the Mac in the answer. An error ends startup with Twitch's message.
A warning, such as a GPU below Twitch's recommendation, asks the user whether to
continue on every start; cancelling ends startup without a failure. Sending the
tracks over Enhanced RTMP multitrack is not available yet, so an accepted
configuration currently ends startup with an error that asks for Standard.

The stream key is sent only to Twitch in the request body. Error descriptions
quote at most the start of a rejected response with the stream key removed, and
the Unified Logger records the configuration ID and track shapes only.

## Twitch API

Apart from GetClientConfiguration, which needs no account authorization, LDTX
does not use the Twitch API. Stream keys are entered manually; OAuth, stream key
retrieval, and stream title or category updates are out of scope.

Normative references:

- [Twitch broadcasting guidelines](https://help.twitch.tv/s/article/broadcasting-guidelines)
- Adobe RTMP Specification 1.0
