#!/bin/bash
# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

set -euo pipefail
cd "$(dirname "$0")/../.."
derived="${LDTX_SPIKE_DERIVED_DATA:-$(mktemp -d "${TMPDIR:-/tmp}/ldtx-probe.XXXXXXXX")}"
out="$derived/Build/Products/Release"
maps="$derived/Build/Intermediates.noindex/GeneratedModuleMaps"
xcodebuild -quiet -project LDTX.xcodeproj -scheme LDTXOutputTests -configuration Release \
  -derivedDataPath "$derived" -destination 'platform=macOS,arch=arm64' \
  -disableAutomaticPackageResolution ENABLE_TESTABILITY=YES \
  'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) LDTX_TWITCH_KEY_QUERY_AUDIT' build-for-testing
flags=()
for name in nanopb LDTXFontRasterizer LDTXWebWidgetWire LDTXAudioKitCore; do
  flags+=(-Xcc "-fmodule-map-file=$maps/$name.modulemap")
done
xcrun swiftc -O -swift-version 6 -parse-as-library -target arm64-apple-macos27.0 \
  -I "$out" -F "$out" -F "$out/PackageFrameworks" \
  -I Packages/LDTXCorelibs/Sources/LDTXNanopbGenerated/include \
  -I Packages/LDTXCorelibs/Sources/nanopb/include "${flags[@]}" \
  -Xlinker -rpath -Xlinker @executable_path \
  -Xlinker -rpath -Xlinker @executable_path/PackageFrameworks \
  -framework LDTXEnhancedRTMP -framework LDTXCorelibs \
  Tools/TwitchDualSpike/*.swift -o "$out/TwitchDualSpike"
if [[ "${1:-}" == "--build-only" ]]; then exit 0; fi
exec "$out/TwitchDualSpike" "$@"
