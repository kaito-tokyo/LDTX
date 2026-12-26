<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: CC0-1.0
-->

# YouTube RTMPS output

YouTube Dual stream is one live event fed by two independent encoder outputs. The
Landscape publisher sends 1920x1080 media to the Default stream key. The
Portrait publisher sends 1080x1920 media to the Vertical stream key selected in
YouTube Studio. LDTX retains Landscape and Portrait for its Canvases and uses
Default and Vertical for the corresponding YouTube destinations. YouTube owns
the association between those keys; LDTX does not create, infer, or persist that
association.

`LDTXRTMPS` implements only the client-side subset needed to publish
H.264 and AAC to YouTube:

- RTMP 1.0 over authenticated TLS with SNI, using an `rtmps` URL on port 443, or over plain
  TCP, using an `rtmp` URL on any port (1935 by default).
- The simple handshake and the `connect`, `createStream`, and `publish` commands.
- RTMP chunk framing, acknowledgements, window-size control, and ping responses.
- FLV AVC and AAC sequence headers and media packets.
- An `onMetaData` message announcing the encoder, dimensions, frame rate, and
  video and audio data rates. The Workspace supplies each Canvas's configured
  frame rate and video bit rate, because encoded samples carry neither.

The protocol is implemented by the `Packages/LDTXEnhancedRTMP` Swift package, tested
with `swift test`:

- `LDTXEnhancedRTMPFormat` writes AMF0, RTMP chunks and the FLV packet bodies. Its
  [conformance matrix](../../../Packages/LDTXEnhancedRTMP/Sources/LDTXEnhancedRTMPFormat/docs/conformance.md)
  traces them to the vendored E-RTMP v2 specification and the legacy RTMP, FLV and AMF0
  specifications.
- `LDTXEnhancedRTMP` holds the session, `RTMPPublisher`: handshake, commands, protocol
  control, timestamps, multitrack ordering and reconnects. Its
  [conformance matrix](../../../Packages/LDTXEnhancedRTMP/Sources/LDTXEnhancedRTMP/docs/conformance.md)
  also records live interoperability checks.
- `LDTXEnhancedRTMPNetwork` provides the TLS and plain TCP transport over Network.framework.

The first two depend only on Foundation. `LDTXRTMPS` wraps the session as
`RTMPSPublisher`, mapping LDTX's media values, states, events and errors, and logs
the session's diagnostics.

It does not support receiving, playback, server operation,
proxying, non-AVC video, or non-AAC audio. Other services are supported only
where they accept this subset; [Twitch RTMPS output](../../LDTXTwitchEnhancedBroadcasting/docs/twitch-rtmps.md) uses the
same publisher. The module consumes a typed destination but does not depend on
OAuth or the YouTube Live API.

The Stream Keys tab in Settings manages named configurations. Each
configuration contains a Stream URL, an optional Backup Server URL, and a
shared Stream Key. Users enter these fields in a sheet for one configuration.
Save validates both URLs, requires unique names and keys, and saves the complete
collection to the macOS Keychain; Cancel leaves the saved collection unchanged.
Keys are masked in the editor.

Plain RTMP is for ingest servers that take only that, such as a YouTube-compatible server on
an internal network: the server decides, so LDTX does not restrict the host. The stream and
its key are then unencrypted, which the editor states while such a URL is entered. An
`rtmps` destination never falls back to plain RTMP, and an imported YouTube LiveStream
always uses its RTMPS address.

Import from YouTube lists the LiveStreams of the account authorized in the
Account tab, using the YouTube Live API's `liveStreams.list` with `mine=true`.
The list keeps only titles, stream status and whether a complete RTMPS
destination exists; the stream URL and key are fetched for the chosen LiveStream
alone. Only `rtmp` LiveStreams with an RTMPS ingestion address can be imported.
The LiveStream title becomes the name, made unique among saved configurations,
and the LiveStream ID is kept as the configuration's source. Importing a
LiveStream again refreshes that configuration's connection fields in place,
keeping its ID, name and Workspace assignments. When YouTube's RTMPS backup
address carries a query, such as `?backup=1`, the backup URL validation rejects
it and the imported configuration has no backup server URL.

The Output pane persists only the ingest mode (`DASH` or `YouTube RTMPS`) in the
Workspace. For YouTube RTMPS, Default and Vertical select different saved
configurations. These assignments remain local to the open Workspace and are
retained when output stops. The selected primary URL and key are used directly
at startup, without re-fetching or replacing the configuration from YouTube.
Manually configured output does not require OAuth. Importing from YouTube does.

Configuration credentials must not be written to Workspace files, preferences,
Unified Logger messages, error descriptions, or state restoration data. The
Keychain is the only persistent credential store. YouTube owns the association
between stream keys and events; LDTX does not change that association. A
configuration's optional YouTube LiveStream ID is cleared when its connection
fields are edited; local configuration IDs are never sent as YouTube LiveStream
IDs.

The collection is one generic-password item in the data-protection keychain, in
the application's default access group, readable only after the first unlock on
the same Mac. Every save applies that accessibility to new and existing items.
Versions before this policy stored the collection in the legacy file-based
keychain, where the accessibility attribute has no effect. That item is not
migrated: when the data-protection item is missing, the legacy item is deleted,
so users enter their stream keys again once. The data-protection keychain
requires the `keychain-access-groups` entitlement, so builds signed without
entitlements, such as ad-hoc CI builds, report a Keychain failure instead of
saving stream keys. The YouTube authorization stores follow the same policy; see
`Sources/Apps/LDTXApp/docs/appkit-ui.md`.

The Backup Server URL is stored and validated together with the primary URL and
key. Publishing currently uses the primary URL only; automatic failover or
simultaneous publishing to the backup server is not implemented.

The existing DASH Landscape output remains available. RTMPS owns one
publisher per Canvas; queues, protocol state, and reconnection state are not
shared. Start succeeds only after both publishers enter publishing state. A
terminal failure in either publisher stops both publishers and fails the Output
Session. Both platforms follow one reconnect rule,
`RTMPSPublisherOptions.standard`, first set for Twitch: a disconnect
within ten seconds of publishing is the server refusing the stream and stops
the output, and a later disconnect reconnects up to 25 times with exponential
backoff, then resumes at a keyframe after resending both codec sequence
headers.

Connecting and reconnecting run apart from the media, which is discarded, not
queued, until the connection publishes and track 0 has a key frame; the
`resumed` event logs how many samples a reconnect discarded. Timestamps keep
their origin across a reconnect, so they jump forward by the outage. Queuing
the media would replay the outage late and leave the stream behind real time.
While publishing, every queue between the Program and the ingest fails the
output once its oldest media has waited `ProgramOutputLatency.budget`, two
seconds. This follows OBS Studio, which also drops media while disconnected and
resumes at a key frame.

Normative references:

- [YouTube Dual stream](https://support.google.com/youtube/answer/2474026)
- [YouTube RTMPS ingestion](https://developers.google.com/youtube/v3/live/guides/rtmps-ingestion)
- [YouTube LiveStream resource](https://developers.google.com/youtube/v3/live/docs/liveStreams)
- Adobe RTMP Specification 1.0
- Adobe Flash Video File Format Specification 10.1
