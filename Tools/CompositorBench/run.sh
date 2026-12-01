#!/bin/sh
# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

# Builds and runs the compositor benchmark described in
# docs/compositor-rendering-plan.md.
# Usage: Tools/CompositorBench/run.sh [frames] [idle-microseconds-between-frames]
set -eu
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
out=${TMPDIR:-/tmp}/ldtx-compositor-bench
swiftc -O -o "$out" "$here/main.swift"
exec "$out" "$repo" "$here" "${1:-300}" "${2:-16000}"
