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

## Xcode Cloud framework tests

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

## Test plans and schemes

After changing the LDTXApp test target list, regenerate the checked-in test
plans from the XcodeGen project and commit them:

```sh
xcodegen generate
python3 .agents/skills/ldtx-generate-xctestplan/scripts/generate-test-plans.py
```

The target names and shard plan settings are defined in
`.agents/skills/ldtx-generate-xctestplan/scripts/generate-test-plans.py`; UI suites declare their shard in the test
sources. Run the script with `--check` to verify the plans without modifying them.

Select the shared `LDTXApp` scheme for the Xcode Cloud test workflow, using
`Debug`. It runs the complete test suite.
The macOS-only `LDTXOutputTests` scheme runs output configuration, media delivery,
and recording/streaming service tests in one hostless bundle.
Easy, Medium, and Hard share the hostless `LDTXModuleTests` bundle. Their suites
carry `.easy`, `.medium`, and `.hard` Swift Testing tags for classification;
the standard test invocation runs all of them.
It does not launch `LDTXApp` or use XCUI automation. Keep archive workflows on
`LDTXApp` with `Distribution`.

Build the shared test bundle locally with:

```sh
xcodegen generate
xcodebuild \
  -project LDTX.xcodeproj \
  -scheme LDTXModuleTests \
  -destination platform=macOS \
  -derivedDataPath .derivedData \
  build-for-testing
```

Unit-test bundles run without a host application, except `LDTXAppHostedTests`, which use
the signed application host for tests that need its entitlements. UI component tests
construct their own windows and hosted SwiftUI views.

## Real OCR recognition

The real-recognition suites `WorkspaceClockOCRIntegrationTestSuite` and
`ManualOCRRecognitionIntegrationTestSuite` remain enabled for local testing and
Xcode Cloud. GitHub Actions skips only these two suites because its hosted arm64
runner cannot execute Vision OCR; deterministic OCR configuration and service
integration tests continue to run there. Keep the real-recognition suites tagged
`.hard` to describe their framework requirements.

Run the manual OCR recognition test locally:

```sh
xcodebuild -project LDTX.xcodeproj -scheme LDTXModuleTests \
  -destination platform=macOS -derivedDataPath .derivedData \
  -only-testing:LDTXModuleTests/ManualOCRRecognitionIntegrationTestSuite test
```

See [public-log privacy regression](public-log-privacy.md) for the unified-log privacy probe.
