<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: CC0-1.0
-->

# Twitch RTMPS output

Twitch output sends one Canvas of the selected Program to Twitch over RTMPS. It
is an output of its own: it can run alone or together with recording and YouTube
output in the same Output Session. The Workspace chooses whether the Landscape
or the Portrait Canvas is sent; an unspecified Canvas sends Landscape.

Twitch accepts the client-side RTMPS subset implemented by `LDTXRTMPS`
(see [YouTube RTMPS output](../../LDTXRTMPS/docs/rtmps.md)), so Twitch output uses the same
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
configuration contains a name, a server URL and a stream key. The server
URL defaults to `rtmps://ingest.global-contribute.live-video.net/app`, Twitch's
globally routed ingest endpoint; users may enter another `rtmps` server URL on
port 443, or an `rtmp` server URL on any port, with one path component. LDTX does not fetch Twitch's ingest server
list. Save requires unique names and keys, and saves the complete collection to
the Keychain.

For a bandwidth test, add a separate named key and select **Bandwidth Test**
in its editor. LDTX stores the test query as part of that key and labels the
entry without displaying the key. Choose the test entry in the Workspace
Output inspector when you want to use it.

Twitch configurations are stored in their own generic-password item, service
`tokyo.kaito.ldtx.twitch-stream-keys`, under the same data-protection Keychain
policy as YouTube configurations. The credential rules in
[YouTube RTMPS output](../../LDTXRTMPS/docs/rtmps.md) apply unchanged: credentials are never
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
clock-aligned renditions in [Workspace clock](../../LDTXProgramRuntime/docs/workspace-clock.md)). The
stream is published under the configuration's authentication value with
the registered key's query fields in their original order and encoding, followed
by `clientConfigId=<config_id>`, as in the [OBS multitrack output](https://github.com/obsproject/obs-studio/blob/master/frontend/utility/MultitrackVideoOutput.cpp).
The configuration request uses the complete registered key, including its query.

Twitch rates the Mac in the answer. An error ends startup with Twitch's message.
A warning, such as a GPU below Twitch's recommendation, asks the user whether to
continue on every start; cancelling ends startup without a failure.

### Sending the tracks

Each track is encoded by its own VideoToolbox encoder from its Canvas, scaled
inside VideoToolbox and thinned to its frame rate on the Workspace clock, so the
key frames of every track fall on the same clock ticks and carry the same
presentation time. The tracks run as additional encodings of the Canvas output
sessions, each with a media hub of its own; the hub of the first Landscape track
also supplies the audio, the Landscape mix encoded as AAC at the configuration's
bit rate. Recording a Canvas reuses
the first track of that Canvas with the Canvas encoding's size and frame rate,
writing its H.264 as is at the bit rate Twitch chose, and falls back to the
Canvas encoding when no track matches. A Canvas encoding that nothing reads is
not created, because the hardware encoder is limited by pixel rate and an
unread 1080p60 encoding costs as much as a track.
On an M2 Pro the H.264 encoder sustains about 400 Mpx/s; the five tracks of a
typical Dual Format configuration need about 320. An encoder that falls more
than a second behind stops the output with an error (see
[design principles](../../../docs/design-principles.md)), and every encoder logs its frames
in flight and encode latency to the Unified Logger every five seconds.

### Sending Landscape to YouTube as well

For each start, LDTX checks the current Twitch plan before opening either
connection. When YouTube requests Landscape, LDTX chooses the highest bit rate
among full-size Landscape renditions matching the 1920×1080 Canvas frame rate.
It requires a key frame interval of one to four seconds and the
[YouTube H.264 minimum](https://support.google.com/youtube/answer/2853702)
of 5 Mbps at 30 fps or 6 Mbps at 60 fps. If no track qualifies, the start
fails before opening the publishers. The start sheet counts the shared encoder
once, includes each upload and its audio, and shows the selected track's rate.

YouTube subscribes to that rendition's media hub. Its publisher receives the
original encoded samples and the Landscape audio mix, announces the rendition's
rate and frame rate, and handles its own AAC, AVC framing and reconnects.
Twitch adds track IDs, VOD audio and performance metrics only on its branch.
In Dual Format, YouTube Portrait similarly reuses the highest-rate full-size
1080×1920 Portrait track matching the Canvas at 30 or 60 fps, with a one to
four second key frame interval and a 5 Mbps floor. This allows a 5 Mbps
60 fps rendition below the published 1080p60 minimum. An incompatible track
stops startup. Starting YouTube alone uses
the saved Canvas rates again. No selection modifies the Workspace.

### Publishing to Twitch

`TwitchMultitrackRTMPSService` publishes the tracks over one RTMPS connection
with Enhanced RTMP v2. Track 0 is sent as classic AVC, which every RTMP server
reads; every other track is a Multitrack OneTrack packet with FourCC `avc1` and
its track ID, `CodedFramesX` when the composition time offset is zero. All
sequence starts are sent with track 0's, before media. Encoders deliver
independently, so media is interleaved by decode time: the earliest waiting item
is sent once no stream can still deliver an earlier one, or once the waiting
media spans half a second, so a stalled encoder cannot hold the others back.
Additional tracks start at their first key frame at or after track 0's.
The `connect` command declares FourCC `avc1` (CanEncode) in `fourCcList` and
`videoFourCcInfoMap` and the Multitrack capability in `capsEx`, and `onMetaData`
describes every additional track in `videoTrackIdInfoMap`, as the E-RTMP
specification requires. The package's
[session conformance matrix](../../../Packages/LDTXEnhancedRTMP/Sources/LDTXEnhancedRTMP/docs/conformance.md)
records which of these Twitch has been seen to accept.

### VOD audio track

Twitch can keep a separate AAC track for the VOD, so that the VOD leaves out
sources such as music while the live audio keeps them. Each audio source chooses
in its Inspector whether it joins the Twitch VOD Track, like the Landscape and
Portrait mixes. LDTX sets `preferences.vod_track_audio` in the request only when
some source joins the Landscape mix or the VOD mix but not both, because
otherwise the VOD track would repeat the live audio. Twitch then answers with
`audio_configurations.vod`; it plans none for some stream keys, and the
broadcast goes on without one. A VOD track must be stereo AAC with a nonzero
track ID, or startup ends with an error.

The Canvas output session of the live audio runs a second mixer over the same
sources with the VOD membership, the same gains and Mute, and that Program's
master volume. Its hub carries that mix beside the live mix to subscribers that
ask for it. `TwitchMultitrackRTMPSService` encodes it with a second AAC encoder
at the VOD bit rate and sends it as Multitrack OneTrack audio with FourCC `mp4a`
and Twitch's track ID, after its sequence start; `connect` declares `mp4a` and
`onMetaData` describes the track in `audioTrackIdInfoMap`. Publishing waits for
the first VOD sample, as it waits for every video track. The Output Inspector
shows whether the VOD gets a separate track.

Every key frame carries Twitch's Broadcast Performance Metrics: three
user-data-unregistered SEI NAL units placed immediately before the first IDR
slice, after any SEI that VideoToolbox supplied. The
timestamps message gives the time the encoded frame reached the Twitch output
and the time it was interleaved for sending, in RFC 3339 UTC. The session and
rendition messages give counters since the previous key frame of the same track,
zero at the first: frames received and sent by the Twitch output for track 0 and
for the track. LDTX does not stamp composition or encode request times, and does
not report lagged or dropped Canvas frames, which it does not count per stream.

Stopping sends `FCUnpublish` and `deleteStream` before closing the connection,
within two seconds. A disconnect reconnects with exponential backoff from one
second, doubling to at most a minute, each delay shortened by up to a fifth at
random, for up to 25 attempts; media resumes at track 0's next key frame. Twitch
closes a connection right after publishing when the tracks do not match the
configuration it issued. A disconnect within ten seconds of publishing therefore
ends the output with an error that asks to start again, which fetches a new
configuration, instead of reconnecting with the same tracks.

While the stream runs, the Twitch section of the Output inspector shows each
track's Canvas, size, frame rate and bit rate, the number of tracks and the total
bit rate, each with its configured maximum.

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
