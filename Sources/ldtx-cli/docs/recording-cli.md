<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# Recording CLI

Run the standalone CLI from the Xcode build directory:

```sh
.derivedData/Build/Products/Release/ldtx record --help
.derivedData/Build/Products/Release/ldtx workspace --help
```

The app-bundled `LDTXHelper` has the additional `app` and `mcp` surfaces. Its
MCP server is reserved for App Automation; file operations remain in the
standalone CLI.
