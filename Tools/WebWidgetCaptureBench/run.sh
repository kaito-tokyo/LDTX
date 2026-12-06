#!/bin/sh
# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

# Builds and runs the Web Widget capture benchmark described in README.md.
# WKWebView JavaScript calls fail inside the agent sandbox, so run this outside it.
# Usage: Tools/WebWidgetCaptureBench/run.sh <out-dir> [case:n[:dirty] ...]
set -eu
here=$(cd "$(dirname "$0")" && pwd)
out=$1
shift
mkdir -p "$out"
swiftc -O -o "$out/bench" "$here/main.swift"
exec "$out/bench" "$here/../.." "$out" "$@"
