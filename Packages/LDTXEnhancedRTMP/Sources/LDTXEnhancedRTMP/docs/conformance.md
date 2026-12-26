<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# LDTXEnhancedRTMP conformance

This matrix lists the specification statements that `RTMPPublisher` relies on as a
**publisher session**: the handshake, the commands, protocol control, and the order of the
media messages. What each packet contains belongs to the
[format module's matrix](../../LDTXEnhancedRTMPFormat/docs/conformance.md), and the
specifications are the ones listed there. Section numbers are those of the Adobe RTMP 1.0
specification.

`LDTXEnhancedRTMPNetwork` provides `NetworkRTMPTransport`, TLS over TCP with SNI, or plain
TCP, from Network.framework. It has no rows here: RTMPS is RTMP inside TLS and no
specification adds statements for it.

## Status values

The status values are the format matrix's: **Implemented**, **Partial**, **Gap** and
**Not used**. Rows marked **De facto** follow what encoders and ingest servers do, which no
specification describes.

Tests are in `Tests/LDTXEnhancedRTMPTests`, run against a scripted transport. Test names start
with the row ID. Behavior chosen by LDTX rather than by a specification is listed after the
matrix, under the same rule.

## Matrix

| ID | Source | Statement | Level | Status | Tests |
|---|---|---|---|---|---|
| SES-1 | RTMP 5.2.2–5.2.4 | The client sends C0 (version 3) and C1 (time, zero, 1528 random bytes), then C2, an echo of S1, after reading S0, S1 and S2. | MUST | Implemented: the handshake fails unless S0 is version 3. | `SES-1: Performs handshake and publish without exposing destination` |
| SES-2 | RTMP 5.4.1 | Set Chunk Size announces the chunk size of later chunks from the sender. | MUST | Implemented: 4096 bytes, sent before `connect`. The server's size is applied by the chunk decoder. | — |
| SES-3 | RTMP 5.4.3, 5.4.4 | After receiving the window size in bytes, the peer sends an Acknowledgement carrying the sequence number. | MUST | Implemented: the window starts at 2 500 000 bytes until the server sets one. | — |
| SES-4 | RTMP 6.2 (User Control, PingRequest and PingResponse) | A PingRequest is answered with a PingResponse carrying its timestamp. | MUST | Implemented | — |
| SES-5 | RTMP 7.2.1.1, 7.2.1.3, 7.2.2.6 | `connect` (transaction 1) names `app` and `tcUrl`; `createStream` returns the message stream ID; `publish` on that stream with type `live` is confirmed by `onStatus` `NetStream.Publish.Start`. | MUST | Implemented: `app` is the URL's single path component. Media is sent only after `NetStream.Publish.Start`. | `SES-1: Performs handshake and publish without exposing destination` |
| SES-6 | RTMP 7.2.1.1 | A server refuses a command with `_error`. | MUST | Implemented: `_error` for `connect` or `createStream`, or a `NetStream.Publish` status other than `Start`, ends the attempt with `protocolFailure` for that phase. | `SES-6: Command error fails connection immediately` |
| SES-7 | RTMP 7.2.2.3; de facto `releaseStream`, `FCPublish`, `FCUnpublish` | `deleteStream` ends a stream. Encoders also send `releaseStream` and `FCPublish` before `createStream`, and `FCUnpublish` before `deleteStream`. | MUST (`deleteStream`); de facto | Implemented: `FCUnpublish` and `deleteStream` are sent on finish only when the owner asks, within two seconds. | `SES-7: Unpublish before closing` |
| SES-8 | E-RTMP "Enhanced Video", "Enhanced Audio" (SequenceStart before CodedFrames); FLV `onMetaData` | `onMetaData` comes first, and each track's sequence start precedes its coded frames. | MUST | Implemented: metadata, then the AVC and AAC sequence starts of every track, before the first media, again after every reconnect. | `SES-8: Sends codec headers before media`, `SES-10, SES-11: Additional audio tracks follow track 0's sequence start` |
| SES-9 | RTMP 5.3.1.2 (timestamps); E-RTMP "Multitrack" (timestamps per message) | Timestamps are in milliseconds from an arbitrary epoch and increase per stream. | MUST | Implemented: the first track 0 key frame is time 0, and a sample before it is dropped. A timestamp that would be negative or overflow fails with `invalidTimestamp`. | `SES-9: Normalizes media timestamps at the first key frame` |
| SES-10 | E-RTMP "Multitrack Media Message Guidelines" | trackId 0 is RECOMMENDED for the default track; others SHOULD use distinct positive IDs; a track's sequence start precedes its frames. | SHOULD | Implemented: track 0 is sent as legacy AVC; each additional track starts at its own key frame after track 0 has started, and `onMetaData` describes it in `videoTrackIdInfoMap`. Track 0 audio is legacy AAC; each additional audio track's sequence start is sent with track 0's, its frames are dropped until then, and `audioTrackIdInfoMap` describes it. | `SES-10: Start additional tracks after track 0`, `SES-10: Metadata describes additional tracks in videoTrackIdInfoMap`, `SES-10, SES-11: Additional audio tracks follow track 0's sequence start` |
| SES-11 | E-RTMP "Enhancing NetConnection connect Command" | `connect` signals the FourCC codecs (`fourCcList` or `videoFourCcInfoMap`) and `capsEx`. | MUST (FourCC) | Implemented: with additional tracks, `connect` adds `fourCcList`, `videoFourCcInfoMap` {`avc1`: CanEncode} for video and `audioFourCcInfoMap` {`mp4a`: CanEncode} for audio, and `capsEx` Multitrack, beside the legacy fields (FMT-20, FMT-21). A legacy-only stream sends the same `connect` as before. | `SES-11: Connect declares avc1 and Multitrack only for additional tracks`, `SES-10, SES-11: Additional audio tracks follow track 0's sequence start` |
| SES-12 | E-RTMP "Reconnect Request" | A client that signals Reconnect in `capsEx` reconnects at the next media boundary on `NetConnection.Connect.ReconnectRequest`. | MAY | Not used: Reconnect is not signaled, so servers should not send it. If one arrives, it is ignored. | — |

## LDTX behavior

These rules come from LDTX's output design, not a specification.

| ID | Behavior | Tests |
|---|---|---|
| LDTX-1 | After a disconnect, the publisher reconnects in the background. Appends return at once and media is dropped, not buffered, until the connection is re-established and track 0 has a key frame; the `resumed` event reports how many samples were dropped. | `LDTX-1: Reconnects in the background and discards media until a key frame` |
| LDTX-2 | A media value the format module refuses ends the call with that error, without reconnecting. | `LDTX-2: Media encoding failure does not reconnect` |
| LDTX-3 | Connecting, the handshake and the commands share one deadline; the transport is closed when it passes. Sending one media message has its own deadline. | `LDTX-3: Connection establishment has a deadline` |
| LDTX-4 | `finish()` cancels a reconnect that is waiting. | `LDTX-4: Finish cancels a sleeping reconnect` |
| LDTX-5 | A disconnect within the owner's early-disconnect window after publishing stops with `closedAfterPublishing` instead of reconnecting, because the server refused what was published. | `LDTX-5: Stop instead of reconnecting right after publish` |
| LDTX-6 | `RTMPPublisherOptions.exponentialBackoffDelays` doubles from one second to at most a minute, each delay shortened by up to a fifth. | `LDTX-6: Back off exponentially with jitter` |
| LDTX-7 | A `NetStream.Publish.*` status other than `Start` while publishing stops the publisher with `protocolFailure` carrying that status code instead of reconnecting, and every later append throws it. Only a dropped connection reconnects, and a reconnect that cannot start is kept as the cause too. | `LDTX-7: Stop with the server's status when publishing is rejected` |
| LDTX-7 | Events, errors and descriptions never contain the stream name or the ingestion URL. | `SES-1: Performs handshake and publish without exposing destination` |
| LDTX-8 | The URL scheme alone selects the connection: `rtmps` uses TLS with default port 443, `rtmp` plain TCP with default port 1935. A failed TLS connection is never retried as plain TCP. | `LDTX-8: The URL scheme selects TLS and the default port` |

## Interoperability record

Live checks against ingest servers. Each records the date and what was sent, so a later
change can be compared with a result that is known to work.

| Date | Server | Sent | Result |
|---|---|---|---|
| 2026-12-17 | Twitch Enhanced Broadcasting with the VOD track (ingest from GetClientConfiguration) | The 2026-12-16 tracks plus AAC track 1 as E-RTMP multitrack `mp4a`; `fourCcList` with `avc1` and `mp4a`, `videoFourCcInfoMap`, `audioFourCcInfoMap` and `capsEx` Multitrack in `connect`; `videoTrackIdInfoMap` and `audioTrackIdInfoMap` in `onMetaData`. OBS (master, librtmp `038c91d8`) sends none of these properties. | Accepted: Twitch Inspector listed the five video tracks and the Live and Twitch VOD audio tracks, a 45-minute broadcast stayed stable, and the VOD left out the source excluded from the VOD mix |
| 2026-12-16 | Twitch Enhanced Broadcasting (ingest from GetClientConfiguration) | Five H.264 tracks: track 0 legacy, tracks 1–4 as E-RTMP multitrack `avc1`; AAC; no `capsEx`, FourCC signaling or `videoTrackIdInfoMap` (SES-11) | Accepted |
| Before this package; not dated | YouTube Live RTMPS (`a.rtmps.youtube.com/live2`) | One H.264 track and AAC, legacy RTMP | Accepted |
