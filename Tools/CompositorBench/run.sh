#!/bin/sh
# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

# Builds and runs the compositor benchmark behind the design in
# Sources/LDTXVideoRendering/docs/canvas-compositor.md.
# Usage: Tools/CompositorBench/run.sh [frames] [idle-microseconds-between-frames]
set -eu
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
out=${TMPDIR:-/tmp}/ldtx-compositor-bench
# Variant A compiles the integer kernels as they were before their removal.
baseline_commit=a41c9b7ebf60fb31ff59b1a71812054313043c2c
baseline=$out-baseline
mkdir -p "$baseline/Resources/LDTX/Metal"
for shader in VideoCompositorShaders InputDeviceShaders; do
  git -C "$repo" show "$baseline_commit:Resources/LDTX/Metal/$shader.metal" \
    >"$baseline/Resources/LDTX/Metal/$shader.metal"
done
swiftc -O -o "$out" "$here/main.swift"
exec "$out" "$baseline" "$here" "${1:-300}" "${2:-16000}"
