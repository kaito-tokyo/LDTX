<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# Testing Policy

See [presentation timestamp testing](../../Sources/LDTXProgramRuntime/docs/presentation-timestamps.md)
for the PTS test requirements.

## Test gate

The pull-request gate generates the Xcode project and runs the complete test
suite in the `LDTXApp` scheme. Corelibs tests run separately on Linux. The hostless
`LDTXAppUIComponentTests` target is included in the app test scheme and
covers SwiftUI bindings and directly constructed AppKit components, Documents,
Windows, and Sheets under a serialized MainActor parent suite. Its shared
Document Controller resolves both Workspace and Recording document types.
Its behavior definitions live in [`behaviors/`](../../docs/behaviors/README.md), alongside
the contracts for the other test targets.
Shared setup and probes live in the test target's `Support` directory.
Tests that would launch the application solely to inspect menus or operating
system dialogs are not included; directly constructed windows and views belong
in `LDTXAppUIComponentTests`.
Tests that need the signed application host's entitlements, such as the
data-protection keychain tests, remain in the isolated `LDTXAppHostedTests` scheme. Easy, Medium, and Hard tags classify suites but do not
filter the standard test run.
The macOS-only, hostless `LDTXOutputTests` target and scheme
collect output configuration, media delivery, recording/streaming session, and
output media conversion tests across those framework tiers. The app test scheme
includes this target; app-hosted tests stay in `LDTXAppHostedTests`. The same
workflow separately runs the SwiftPM `LDTXUtilsTests` and CMake AudioEngine
tests. Full-app archive validation is owned by the release workflow and is
intentionally separate from the GitHub test gate. This repository does not use
GitHub's merge queue.

For XcodeGen-managed tests, [the classification inventory](xcodegen-test-classification.md)
is the authoritative classification policy. Easy covers pure logic, Medium covers macOS APIs such as CoreGraphics,
CoreAudio, and AudioToolbox, and Hard covers Vision, VideoToolbox, CoreML, Metal,
and AVFoundation. CI availability does not determine the tier;
suite names describe Unit or Integration scope. SystemTests and `LDTXAppHostedTests` are
isolated target boundaries for a specific SUT, not aliases for serialized
Swift Testing suites. SwiftPM- and CMake-managed tests remain under their own
module policies.

## Clean-cache SwiftPM baseline

The following local baseline separates test-bundle construction from test
execution. It is a decision input for a future package split, not a CI timeout
or performance requirement.

| Recorded | Environment | Test-bundle build | Easy execution |
| --- | --- | ---: | ---: |
| 2026-09-09 | macOS 26.6.2, Xcode 26.6 | 119.89 s | 5.19 s |

The build measurement started from `swift package clean` and timed `swift test
list`, which builds every SwiftPM test bundle without running its tests. The
execution measurement timed the Easy Suite filter in `.github/workflows/swift.yml`;
it ran 567 tests. Repeat this measurement on a clean CI cache before changing
the package structure: at this baseline the build dominates the selected-test
latency, but one local result alone does not establish a split boundary.

### Xcode Cloud framework tests

A separate PR Test workflow named `On pull request - HardTests` can be configured in
Xcode Cloud for pull requests targeting `main`. Select the `LDTXApp` scheme,
Debug configuration and macOS 27. Leave signing to
Xcode Cloud and keep the existing release Archive workflows unchanged.
`ci_scripts/ci_post_clone.sh` generates the project before the test action.
HardTests is a hostless unit-test bundle exercising the Hard-tier frameworks listed in
[the classification inventory](xcodegen-test-classification.md). It neither uses XCUI nor launches an application host. Only `LDTXAppHostedTests`
may use `TEST_HOST`.
The local command for the same test run is:

```sh
xcodebuild -project LDTX.xcodeproj -scheme LDTXApp \
  -configuration Debug -destination 'platform=macOS,arch=arm64' test
```

GitHub Actions uses ad-hoc signing and clears provisioning profiles and custom
entitlements for its test builds. Production app entitlements remain unchanged.
No Apple Development certificate or provisioning-profile secrets are consumed
by the GHA test workflow. Existing secrets are retained for human-managed cleanup.

Output suites share the serialized `OutputTestSuite` parent to coordinate
media-session startup and callbacks while preserving individual Unit and
Integration suite names. This remains a hostless unit-test target.

OutputTests also includes DASH upload and local-file pipelines, recording-track
creation, MP4 encoding, and output timing helpers. The AVAssetWriter lifecycle
parent and its audio/video child suites remain grouped under `OutputTestSuite`.
Recording playback/verification and marker editing keep their existing targets;
Corelibs bundle-format tests keep their cross-platform target.
