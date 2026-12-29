<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: CC0-1.0
-->

# Twitch Dual Format probe

Run these commands at the repository root on an Apple silicon Mac with the
project's Xcode toolchain. Generate `LDTX.xcodeproj` and resolve the packages
as described in the repository README. The script builds optimized Release
frameworks with testability and `LDTX_TWITCH_KEY_QUERY_AUDIT`. For repeated
use, set `LDTX_SPIKE_DERIVED_DATA` to a private, dedicated Derived Data directory.
Pass `--build-only` to build without running.

## Local checks

```sh
bash Tools/TwitchDualSpike/run.sh
bash Tools/TwitchDualSpike/run.sh --simulcast
bash Tools/TwitchDualSpike/run.sh --simulcast-reconnect
```

These runs need no credentials. The probe feeds moving NV12 frames and silent
48 kHz stereo PCM to the real VideoToolbox encoders and media hubs. It uses
the Workspace clock's rendition selector, Twitch plan validator, subscription
and publisher paths. Rendering and capture in a Workspace remain separate
integration checks. An in-memory RTMP peer decodes the resulting chunks.
The five renditions and VOD track in the local fixture are examples only.

The simulcast checks attach YouTube Landscape to the selected Twitch hub.
The peers compare H.264 slices and timestamps, validate the metadata rate,
and check separate audio packaging and the absence of Twitch track IDs and
BPM on YouTube. The reconnect check drops the YouTube connection after a
second of media, then requires new headers and resumption at the next IDR
while Twitch stays connected. The short reconnect delay is local to this test.

## Twitch bandwidth test

First verify that the channel is idle. Use a local, owner-only `~/.twitchkey`
containing the complete Twitch stream key including `?bandwidthtest=true`
without a trailing newline. Do not pass a key in a command line or a log.

```sh
bash Tools/TwitchDualSpike/run.sh --bandwidth-test --three-minutes
bash Tools/TwitchDualSpike/run.sh --bandwidth-test --tokyo --three-minutes
```

Run only one command at a time. Omitting `--three-minutes` keeps the test
running until interrupted. The online path uses Twitch's current configuration
and requires three Landscape tracks and two Portrait tracks. VOD audio follows
the response. The optional Tokyo comparison uses the [Twitch ingest list](https://ingest.twitch.tv/ingests)
to pin the secure destination in the probe. No online mode sends to YouTube.
The probe rejects an unexpected key, non-TLS destination, unexpected query or
unsupported plan. Keep the normal application build free of the audit flag.

Read the local, credential-free audit entries with

```sh
/usr/bin/log show --last 5m --style compact --predicate 'subsystem == "tokyo.kaito.ldtx" AND (category IN {"TwitchKeyQueryAudit","TwitchWireAudit"} OR eventMessage BEGINSWITH "VTCompressionSession created")'
```

For each connection, check query agreement, the number of encoder creations,
the planned track IDs at each IDR time, `BPM=true`, complete groups, increasing
video and audio counts and zero errors. The audit checks for the three BPM
SEIs immediately before the first IDR slice on every track.

In [Twitch Inspector](https://inspector.twitch.tv/), check the session's
Source Media Tracks and bitrate graph during the test. Also inspect **All
Broadcasts → Chart → Last Hour**. This view can show five simultaneous measured
points even when the session detail graph is blank. The two lowest rates may
overlap. Compare the measurements with the session's RTMP header and plan.
Record empty detail fields separately. A successful publish, the aggregate
rate and a five-track header alone do not demonstrate per-track reception.
