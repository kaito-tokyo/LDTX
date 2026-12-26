<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# LDTXEnhancedRTMPFormat conformance

This matrix lists the specification statements that `LDTXEnhancedRTMPFormat` relies on as a
**publisher**: what it writes, and what its decoder reads back for testing. Session behavior
(handshake, commands, reconnect) belongs to the
[session module's matrix](../../LDTXEnhancedRTMP/docs/conformance.md).

## Specifications

| Key | Document | Version |
|---|---|---|
| E-RTMP | [enhanced-rtmp-v2.md](enhanced-rtmp-v2.md), vendored unmodified; source in [enhanced-rtmp-v2.md.upstream](enhanced-rtmp-v2.md.upstream) | v2-2026-11-22-r2 |
| RTMP | [Adobe RTMP 1.0](https://veovera.github.io/enhanced-rtmp/docs/legacy/rtmp-v1-0-spec.pdf), linked only | 1.0 |
| FLV | [Adobe FLV 10.1](https://veovera.github.io/enhanced-rtmp/docs/legacy/video-file-format-v10-1-spec.pdf), linked only (E-RTMP quotes its tag headers) | 10.1 |
| AMF0 | [Adobe AMF0](https://veovera.github.io/enhanced-rtmp/docs/legacy/amf0-file-format-spec.pdf), linked only | 1.0 |
| 14496-15 | ISO/IEC 14496-15:2019, AVC file format (E-RTMP cites 5.3.4.1), not vendored | 2019 |

To update E-RTMP, copy the new upstream commit over `enhanced-rtmp-v2.md` and rewrite the
`.upstream` sidecar in the same change. If the document's revision (`r#`) increased, diff the
two versions and revisit every row below; editorial changes keep the revision.

## Status values

- **Implemented**: written as specified, with the tests named.
- **Partial**: written, with a stated deviation.
- **Gap**: a MUST or SHOULD that is not met yet, with the plan.
- **Not used**: a feature LDTX does not write; the decoder rejects it.

Tests are in `Tests/LDTXEnhancedRTMPFormatTests`. Test names start with the row ID. Tests
named `LUB-1016` predate this matrix and are listed by function name.
`FFmpegOracleTests` has FFmpeg read what this module writes. It runs only where
`ffmpeg` and `ffprobe` are installed, so CI skips it. Run it locally after a spec update or
when a wire feature is added, and say so in the pull request.

## Matrix

| ID | Spec | Statement | Level | Status | Tests |
|---|---|---|---|---|---|
| FMT-1 | E-RTMP "RTMP Message Format", "FLV File Format Overview" | Audio is message type 8, video 9 and script data 18; an FLV TagType equals the RTMP message type ID. | definition | Implemented | `mediaAndScriptDataUseTheirMessageTypes` |
| FMT-2 | RTMP 5.3.1 | A chunk starts with a basic header (one byte for chunk stream IDs 2–63) and a type 0 message header with timestamp, UI24 length, type ID and little-endian stream ID. | MUST | Implemented | `chunkEncoderSplitsPayloadAndUsesContinuationHeader` |
| FMT-3 | RTMP 5.3.1.2–5.3.1.3 | Later chunks of a message use type 3 headers; a timestamp of 0xFFFFFF or more is written as 0xFFFFFF plus an extended timestamp, repeated in every chunk. | MUST | Implemented | `chunkEncoderWritesExtendedTimestampOnEveryChunk` |
| FMT-4 | RTMP 6.1; E-RTMP "RTMP Message Format" | Message length is UI24. | MUST | Implemented: longer messages are rejected | `chunkEncoderRejectsOversizedMessages` |
| FMT-5 | RTMP 5.3.1, 5.4.1 | The receiver reassembles type 0–3 chunks and follows Set Chunk Size. | MUST | Implemented: a compressed header without an earlier header is rejected | `inboundDecoderReassemblesFragmentedAndCompressedChunks`, `inboundDecoderRejectsCompressedHeadersWithoutState` |
| FMT-6 | AMF0 2.2–2.12 | Number (0), boolean (1), string (2), object (3), null (5), ECMA array (8) and strict array (10) markers; objects and ECMA arrays end with 0x00 0x00 0x09; a strict array is a UI32 count followed by that many values. | MUST | Implemented: undefined (6) reads as null; other markers, and a strict array count beyond the remaining bytes, are rejected | `amf0ValuesRoundTrip`, `amf0StrictArraysRoundTrip`, `amfCommandEncodingIsDeterministic` |
| FMT-7 | FLV AudioTagHeader (quoted in E-RTMP "Pre 2023 AudioTagHeader Format") | Legacy AAC is SoundFormat 10 with AACPacketType 0 (AudioSpecificConfig) or 1 (raw frame). FLV fixes SoundRate 3, SoundSize 1, SoundType 1 for AAC, so the header byte is 0xAF for 48 kHz too. | MUST | Implemented | `legacyAACPacketsRoundTrip`, `aacPacketsUseSequenceAndRawPacketTypes` |
| FMT-8 | FLV VideoTagHeader (quoted in E-RTMP "Pre 2023 VideoTagHeader Format") | Legacy AVC is FrameType 1 (key) or 2 (inter) with CodecID 7, then AVCPacketType and an SI24 CompositionTime in milliseconds, 0 unless AVCPacketType is 1. | MUST | Implemented | `videoFramesRoundTrip`, `videoUsesDTSAndSignedCompositionTime` |
| FMT-9 | 14496-15 5.3.4.1 | The AVCDecoderConfigurationRecord has version 1, profile, compatibility and level from the SPS, lengthSizeMinusOne, the SPS list and the PPS list. For profiles 100, 110, 122 and 144, the chroma format, the bit depths and the SPS extension list follow. | MUST | Implemented: it writes one SPS, one PPS, 4-byte lengths and no SPS extension. The decoder accepts a record without the fields after the PPS list. | `sequenceStartsCarryTheConfigurationRecord`, `highProfileRecordsCarryTheSampleFormat`, `unreadableHighProfileSPSIsRejected`, `decoderAcceptsRecordsWithoutTheSampleFormat`, `avcSequenceHeaderRequiresFourByteNALUnitLengths` |
| FMT-10 | E-RTMP "Enhanced Video" | IsExVideoHeader is UB[1], VideoFrameType UB[3] and VideoPacketType UB[4]. | MUST | Implemented | `videoFramesRoundTrip` |
| FMT-11 | E-RTMP "Enhanced Video" | Multitrack (6) is followed by AvMultitrackType UB[4] and the packet type UB[4], which MUST NOT be Multitrack. A FourCC follows unless the type is ManyTracksManyCodecs, then videoTrackId UI8. sizeOfVideoTrack (UI24) is present only for types other than OneTrack. | MUST | Implemented for OneTrack `avc1` only | `videoFramesRoundTrip`, `unknownSignalingFails` |
| FMT-12 | E-RTMP "Multitrack Media Message Guidelines" | Each multitrack video message MUST include its videoTrackId, which does not persist across messages. | MUST | Implemented | `trackZeroIsLegacyAndOtherTracksNameThemselves` |
| FMT-13 | E-RTMP "Enhanced Video" | SequenceStart for `avc1` carries an AVCDecoderConfigurationRecord. | MUST | Implemented | `sequenceStartsCarryTheConfigurationRecord` |
| FMT-14 | E-RTMP "Enhanced Video" | CodedFrames for `avc1` has an SI24 composition time offset, then full frames as NAL units; CodedFramesX implies an offset of 0. | MUST | Implemented: CodedFramesX is used whenever the offset is 0 | `videoFramesRoundTrip`, `packageAdditionalTracksAsMultitrack` |
| FMT-15 | E-RTMP "Multitrack Media Message Guidelines" | trackId 0 is RECOMMENDED for the default track. Other variants SHOULD use distinct positive IDs, which are identifiers only. | RECOMMENDED, SHOULD | Implemented: track 0 is sent as legacy packets, the default track without signaling, as OBS does. The other IDs are the ones the caller passes (Twitch's). | `trackZeroIsLegacyAndOtherTracksNameThemselves` |
| FMT-16 | E-RTMP "Enhanced Audio", "Enhanced Video" | A parser MUST handle unexpected or unknown signaling gracefully, and fail in a controlled way when critical signaling is not recognized. | MUST | Implemented in `FLVPacketDecoder` | `unknownSignalingFails` |
| FMT-17 | E-RTMP "Enhancing onMetaData" | Metadata is SCRIPTDATA naming `onMetaData` with a single ECMA array argument. Over RTMP it is sent through `@setDataFrame`. | MUST | Implemented | `metadataRoundTrips`, `metadataIsAnOnMetaDataScriptDataFrame` |
| FMT-18 | E-RTMP "Enhancing onMetaData" | `audiocodecid` and `videocodecid` are legacy codec IDs, or FourCC values when FourCC signals the codec. | definition | Implemented: the top-level fields describe track 0, which is legacy AVC (7) and AAC (10); `videoTrackIdInfoMap` entries use FourCC `avc1` | `fourCCMetadataNumbers`; `LDTXEnhancedRTMPTests`: `metadataDescribesTheMediaWithoutDestinationData`, `SES-10: Metadata describes additional tracks in videoTrackIdInfoMap` |
| FMT-19 | E-RTMP "Enhancing onMetaData", "Multitrack Media Message Guidelines" | Encoders SHOULD describe each non-default track in `videoTrackIdInfoMap` / `audioTrackIdInfoMap`, keyed by trackId from 1. | SHOULD | Implemented: the session writes one complete descriptor per additional track: codec, size, frame rate and data rate for video; codec, sample rate, channels and data rate for audio. | `trackIdInfoMapsAreKeyedByTrackID`; `LDTXEnhancedRTMPTests`: `SES-10: Metadata describes additional tracks in videoTrackIdInfoMap`, `SES-10, SES-11: Additional audio tracks follow track 0's sequence start` |
| FMT-20 | E-RTMP "Enhanced Video" (VideoFourCc), "Enhancing NetConnection connect Command" | Support for a FourCC codec MUST be signaled through the enhanced `connect` command (`fourCcList` or `videoFourCcInfoMap`). | MUST | Implemented: `EnhancedRTMPCapabilities` writes both `fourCcList` and the info maps, since the specification recommends the maps to clients but servers may read only the list. The session declares `avc1` or `mp4a` with CanEncode for each media type it sends as multitrack; a legacy-only stream declares nothing. | `connectDeclaresFourCCsAndCapsEx`; `LDTXEnhancedRTMPTests`: `SES-11` |
| FMT-21 | E-RTMP "Enhancing NetConnection connect Command" | `capsEx` declares extended capabilities such as Multitrack (0x02). | MAY | Implemented: the session declares Multitrack (0x02) with multitrack video. Reconnect, ModEx and TimestampNanoOffset are not declared because they are not handled. | `connectDeclaresFourCCsAndCapsEx`; `LDTXEnhancedRTMPTests`: `SES-11` |
| FMT-22 | E-RTMP "Enhanced Audio", "Multitrack Streaming" | Multitrack audio: ExHeader (9), AudioPacketType.Multitrack (5), AvMultitrackType, FourCC `mp4a`, audioTrackId; each message MUST include its audioTrackId. | MUST when used | Implemented for OneTrack `mp4a`: SequenceStart (0) carries the AudioSpecificConfig and CodedFrames (1) a raw AAC frame. Track 0 stays legacy AAC (FMT-7). ManyTracks, other FourCCs and nested Multitrack are rejected. | `multitrackAACPackets`, `unknownSignalingFails` |
| FMT-23 | E-RTMP "Enhanced Video" (ModEx, Metadata), "Metadata Frame", "Reconnect Request", "Action Message Format" | ModEx and TimestampOffsetNano, video metadata frames (colorInfo), Reconnect Request, AMF3. | MUST when used | Not used; the decoder rejects ModEx and metadata frames | `unknownSignalingFails` |
| FMT-ORACLE | — | FFmpeg reads what this module writes as written: two `h264` streams for legacy track 0 and multitrack track 1, with matching DTS, PTS, key frames and sizes, and two `aac` streams for legacy track 0 and multitrack track 1 with matching sizes and DTS, behind metadata that includes `videoTrackIdInfoMap`. | cross-check | Passes with FFmpeg 9.1 (2026-12-16; the metadata map and audio track 1 since 2026-12-17) | `ffmpegReadsLegacyAndMultitrackPackets` |
