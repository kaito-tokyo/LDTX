#!/bin/sh
# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

# Builds and runs the Web Widget text spike described in Packages/LDTXWebWidget/Sources/LDTXWebWidget/docs/web-widget-text.md.
# WKWebView JavaScript calls fail inside the agent sandbox, so run this outside it.
# Usage: Tools/WebWidgetTextSpike/run.sh <out-dir> [options]; see the usage line in main.swift.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
out=$1
shift
mkdir -p "$out"
swiftc -O -o "$out/spike" "$here/main.swift"
exec "$out/spike" "$here/pages" "$out" "$@"
