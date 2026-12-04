---
name: prepare-release
description: Prepare an LDTX release, including Marketing version updates, release tags, workflow monitoring, and draft release verification. Use when preparing a release or troubleshooting the release flow; publishing remains a human operation.
---

<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# Prepare an LDTX release

Use this skill to prepare an LDTX release through GitHub Actions, verify the draft release, and hand off publishing to a human.

## Human-only operations

The following operations must always be performed by a human and are prohibited for agents:

- merging a pull request, and
- publishing a GitHub Release.

Agents may prepare and create commits, push commits, create or update draft pull requests, run the release
workflow, and create or update draft GitHub Releases. An agent must stop after verifying the draft release and hand
the final merge or Publish action to a human.

Agents must obtain explicit human permission before pushing a release tag.

## Release architecture

[`.github/workflows/release.yml`](../../../.github/workflows/release.yml) starts automatically when a `v`-prefixed tag is
pushed. It uses three jobs:

1. `validate-release` verifies the signed annotated tag and reachability from `main`.
2. `create-release-assets` runs on macOS with the `release-macos` environment. It imports the Developer ID
   Application certificate with `kaito-tokyo/setup-apple-codesigning`, installs the Developer ID provisioning profile,
   archives the `LDTXApp` scheme in the Distribution configuration, and exports it with the `developer-id` method.
   It then verifies the signature, notarizes and staples the app, creates the DMG and dSYM archive from that archive,
   notarizes and staples the DMG, records attestations, and uploads the release artifacts.
3. `draft-release` runs on Linux, downloads the release assets, and creates a new draft GitHub Release with
   automatically generated release notes. It fails if a release already exists for the tag.

GitHub Actions owns release signing and notarization. Xcode Cloud is not part of the release flow, because its cloud-managed
Developer ID export can fail without a supported recovery. The App Store Connect API key is used only for notarization.

Only the app target receives a provisioning profile. [`ci_scripts/release-signing.xcconfig`](../../../ci_scripts/release-signing.xcconfig)
selects the profile by bundle identifier, so embedded frameworks, the helper tool, and the Quick Look extensions are signed
with the same identity and no profile.

## Prerequisites

- The user has merged the Marketing version update PR for the release into `main`.
- The GitHub Actions environment `release-macos` contains these secrets:
  - `APP_STORE_CONNECT_ISSUER`
  - `APP_STORE_CONNECT_KEY_BASE64`
  - `APP_STORE_CONNECT_KEY_ID`
  - `MACOS_SIGNING_CERT`
  - `MACOS_SIGNING_CERT_PASSWORD`
  - `MACOS_PROVISIONING_PROFILE`
- The same environment contains the `MACOS_SIGNING_APPLICATION_IDENTITY` variable.
- `APP_STORE_CONNECT_KEY_BASE64` is the App Store Connect private key encoded as base64.
- `MACOS_SIGNING_CERT` is a base64-encoded `.p12` containing a Developer ID Application certificate and its private
  key, which is not an Xcode Cloud managed certificate. `MACOS_SIGNING_APPLICATION_IDENTITY` is that certificate's
  40-digit uppercase SHA-1.
- `MACOS_PROVISIONING_PROFILE` is a base64-encoded Developer ID provisioning profile for `tokyo.kaito.ldtx.LDTX` that
  includes that certificate and the app's iCloud capability.
- The `release-macos` environment is used to access secrets and variables with `deployment: false`, without
  creating deployments. Environment manual approval is not part of the release flow; required reviewers and
  custom deployment protection rules are not used.
- `gh` is authenticated for the repository when driving the release from CLI.

## Version and tag rules

- Prepare release work on a dedicated branch named `releases/<tag>`.
- Update `MARKETING_VERSION` in [`project.yml`](../../../project.yml) before the release tag is created.
- `LDTX.xcodeproj` is generated and ignored; `project.yml` is the release version source of truth.
- The release tag must match the archived apps' Marketing version with a leading `v`.

Examples include `v0.1.0`, `v0.1.0-beta.2`, and `v0.1.0-rc.3`.

## Agent operator checklist

### 1. Open the Marketing version update PR

Start from the latest `origin/main`, create a branch such as `releases/v0.1.0`, and update `MARKETING_VERSION` in
[`project.yml`](../../../project.yml). A human must review and merge the PR.

### 2. Confirm main CI is passing

Confirm the latest `Check CI`, `Swift CI`, and `Xcode CI` runs for `main` completed successfully. If `main` is red,
stop and fix CI before continuing.

### 3. Create and push the release tag

Create the tag on the exact commit to release, then push it after obtaining explicit human permission:

```sh
git tag -s v0.1.0 -m "v0.1.0"
git push origin v0.1.0
```

The tag must be a cryptographically signed annotated tag. Pushing it starts the GitHub release workflow.

### 4. Monitor the release workflow

The tag push starts `Release CD` automatically. Monitor that run:

```sh
gh run list --workflow release.yml --branch v0.1.0 --limit 1
```

The workflow fails when the tag signature is invalid, when the tagged commit is not reachable from `main`, when the
signing identity or provisioning profile does not match, when the archive or export fails, when app or DMG
notarization fails, or when a release already exists for the tag.

### 5. Verify the draft release

When the workflow succeeds, the draft release should contain:

- `LDTX-<tag>.dmg`.
- `LDTX-<tag>.dSYMs.tar.xz`, containing the `*.dSYM` bundles at the archive root.

The workflow records GitHub artifact attestations separately from Release assets. The workflow packages dSYMs from the release xcarchive it built as a separate release asset. Existing releases, including drafts, are rejected; the workflow does not replace or remove their assets.

### 6. Hand off publishing to a human

A human adds or approves the release notes and publishes the draft. Agents must not publish the release.

## Failure hints

- `The imported keychain does not contain the configured Developer ID Application identity.`
  - Confirm `MACOS_SIGNING_APPLICATION_IDENTITY` is the SHA-1 of the certificate in `MACOS_SIGNING_CERT`.
- `The provisioning profile ...`
  - Regenerate the Developer ID profile for `tokyo.kaito.ldtx.LDTX` with that certificate and update
    `MACOS_PROVISIONING_PROFILE`.
- An archive or export failure
  - Download the `xcodebuild-logs` artifact from the failed run.
- `Release ... already exists.`
  - Inspect the existing release. A human must remove an unwanted draft before rerunning the draft job.

## Symbolicating a release crash

For agent-assisted crash symbolication, use the repository's
[`symbolicate-ldtx-crash` skill](../symbolicate-ldtx-crash/SKILL.md).
It describes downloading release dSYMs, matching crash UUIDs, and resolving frames with Xcode tools.

## Suggested agent handoff format

Report the Marketing version PR or commit, tag name, confirmed CI runs, `release.yml` result, draft release URL,
remaining release-note work, and an explicit reminder that a human must publish the release.
