<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# Regression probes

These scripts run standalone probes that cannot run inside a test runner. Run
them outside an agent sandbox, following `AGENTS.md`.

## Public-log privacy regression

After building the `LDTXModuleTests` and `LDTXOutputTests` suites, run:

```sh
Tools/Regression/public-log-privacy.sh
```

An optional argument selects the absolute Debug products directory. The probe calls production duplicate-step
normalization and a mock-only DASH transport failure with distinctive private
names, an error domain, a path and OCR-like text. It checks ordinary unified-log
collection for both expected events, the public count/error code, and absence of
the fixtures. It does not contact the network or use capture devices or recordings.

Xcode's test runner can collect private values, so its logs are not a substitute
for this ordinary-process check. This focused probe does not establish privacy
for every app flow, shipped builds, or log retention. Recording creation, playback,
Quick Look and Workspace close still need separate runtime coverage when safe.

## Workspace save and close regression

SwiftUI's document save bridge needs the main event loop, so closing a Workspace
or quitting while a save is pending could deadlock. Run:

```sh
Tools/Regression/workspace-save-close.sh
```

The script compiles `WorkspaceSaveClose.swift` together with the production
`WorkspaceDocumentCloseCoordinator` and `WorkspaceApplication` into a standalone
probe, because a blocked SwiftUI bridge must not strand the test runner. Each run
saves a plain-text document and checks that the main event loop stays
responsive and that the document and the file on disk hold the latest text. A
run that blocks the main event loop for 7 seconds fails with exit status 99.

With no argument, the script checks a single and a repeated close, a failed
save, a cancelled Save As, a retried save, Quit with one or several documents
and its cancel and failure paths, and closing through the File menu and its key
equivalent. The menu checks register a temporary app bundle with a unique
bundle ID and `LSHandlerRank` `None` in the temporary directory, because menu
target resolution needs an active, registered app. One argument selects a
subset:

- `--menu` runs only the menu and key-equivalent close checks.
- `--quit` runs only the Quit checks.
- `--baseline` runs the probe without the protection and expects every path to
  reproduce the original deadlock, which confirms that the probe still detects
  it.
