<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# Release LDTX

Prepare the release through GitHub Actions and verify the draft before handing off publication.

## Human-only operations

The following operations must always be performed by a human and are prohibited for agents:

- merging a pull request outside the patch version and Homebrew Cask exceptions below, and
- publishing a GitHub Release.

Agents may prepare and create commits, push commits, create or update draft pull requests, run the release
workflow, and create or update draft GitHub Releases. After verifying the draft release, hand
publication to a human. Continue with Homebrew after confirming publication.

Agents must obtain explicit human permission before pushing a release tag.

## Release architecture

[`.github/workflows/release.yml`](../../.github/workflows/release.yml) starts automatically when a `v`-prefixed tag is
pushed. It uses three jobs:

1. `validate-release` verifies the signed annotated tag and reachability from `main`.
2. `create-release-assets` runs on macOS with the `release-macos` environment. It imports the Developer ID
   Application certificate with `kaito-tokyo/setup-apple-codesigning`, installs the Developer ID provisioning profile,
   archives the `LDTXApp` scheme in the Distribution configuration, and exports it with the `developer-id` method.
   It then verifies the signature, notarizes and staples the app, creates the DMG and dSYM archive from that archive,
   notarizes and staples the DMG, records attestations, and uploads the release artifacts.
3. `draft-release` runs on Linux and downloads the release assets. It verifies that the app's Marketing version
   matches the tag and that the build number matches the workflow run number. It then creates a draft GitHub
   Release with generated release notes. It fails if a release already exists for the tag.

GitHub Actions owns release signing and notarization. Xcode Cloud is not part of the release flow, because its cloud-managed
Developer ID export can fail without a supported recovery. The App Store Connect API key is used only for notarization.

Only the app target receives a provisioning profile. [`ci_scripts/release-signing.xcconfig`](../../ci_scripts/release-signing.xcconfig)
selects the profile by bundle identifier, so embedded frameworks, the helper tool, and the Quick Look extensions are signed
with the same identity and no profile.

## Prerequisites

- The Marketing version update PR for the release has been merged into `main`.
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
- Update `MARKETING_VERSION` in [`project.yml`](../../project.yml) before the release tag is created.
- Keep `LDTXWorkspaceVersion` at `4` and `LDTXWorkspaceBundleVersion` at `4.1`.
- `LDTX.xcodeproj` is generated and ignored; `project.yml` is the release version source of truth.
- The release tag must match the archived apps' Marketing version with a leading `v`.

Examples include `v0.1.0`, `v0.1.0-beta.2`, and `v0.1.0-rc.3`.

## Agent operator checklist

### 1. Open the Marketing version update PR

Start from the latest `origin/main`, create a branch such as `releases/v0.1.0`, and update `MARKETING_VERSION` in
[`project.yml`](../../project.yml). Agents may merge the patch-only version PR when it
meets the [repository rules](../../AGENTS.md). Follow GitHub's required reviews and checks.

### 2. Confirm main CI is passing

Fetch `origin/main` and record the exact commit to release. Confirm that it is reachable from
`origin/main` and that its Marketing version matches the planned tag. Check the GitHub checks for
that exact commit, including [Check CI](../../.github/workflows/check.yml),
[Push (main) CI](../../.github/workflows/push-main.yml), and CodeQL. Push (main) CI invokes Swift CI
and Actions CI and builds and deploys the documentation. Wait for all checks on the release
commit to succeed. Resolve failures before tagging.

### 3. Create and push the release tag

Check for an existing local or remote tag. If a matching local tag is already prepared, reuse
it after verifying its signature and target. Otherwise create a signed annotated tag on the
exact commit verified above.

```sh
git tag -s -m "v0.1.0" v0.1.0 <release-commit-sha>
git verify-tag v0.1.0
git rev-parse 'v0.1.0^{commit}'
git ls-remote --refs origin refs/tags/v0.1.0
```

Permission to push the named release tag may be obtained with the initial version PR
approval when it explicitly covers the resulting merge commit after CI succeeds. Explain
at that point that the push starts Release CD. After verifying the target commit, Marketing
version, CI, signature, and remote tag status, push under that approval. Request approval
if it is missing or the tag or target falls outside its scope.

```sh
git push origin refs/tags/v0.1.0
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

### 5. Require and verify a draft release

Every GitHub Release must start as a draft. Release CD creates it with `gh release create --draft`.
Use `--draft` for any authorized manual creation as well. Before handing off publication,
look up the exact tag and verify that the GitHub Release is a draft (`isDraft: true` in
`gh release view`). Require both uploaded assets:

- `LDTX-<tag>.dmg`.
- `LDTX-<tag>.dSYMs.tar.xz`, containing the `*.dSYM` bundles at the archive root.

If draft creation or asset verification fails, diagnose the failure before handing off.
If the release already exists in published state, report it and preserve it.

The workflow records GitHub artifact attestations separately from Release assets. The workflow packages dSYMs from the release xcarchive it built as a separate release asset. Existing releases, including drafts, are rejected; the workflow does not replace or remove their assets.

### 6. Approve distribution by publishing

A human reviews the release notes, target commit, and assets, then publishes the draft.
Publishing is the approval to distribute that version. Agents must not publish the release.
With [immutable releases](https://docs.github.com/en/code-security/concepts/supply-chain-security/immutable-releases)
enabled, publication locks the release assets and associated tag. Finish attaching and
verifying all assets while the release is a draft.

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
[`symbolicate-ldtx-crash` skill](../../.agents/skills/symbolicate-ldtx-crash/SKILL.md).
It describes downloading release dSYMs, matching crash UUIDs, and resolving frames with Xcode tools.

## Suggested agent handoff format

Report the Marketing version PR or commit, tag name, confirmed CI runs, `release.yml` result, draft release URL,
remaining release-note work, and an explicit reminder that a human must publish the release.

## Update the Homebrew Cask

Start this phase after a human publishes the exact `v<version>` GitHub Release and its
`LDTX-v<version>.dmg` can be downloaded. Check the release by tag.

1. Inspect the current default branch of [kaito-tokyo/homebrew-kaito-tokyo](https://github.com/kaito-tokyo/homebrew-kaito-tokyo) and any open Cask PRs. The tap is `kaito-tokyo/kaito-tokyo` and the file is `Casks/ldtx.rb`. Reuse a matching PR from the tap's scheduled `brew bump` workflow if it already exists. If the requested version is already on the default branch, proceed to verification. If the tap already serves a newer version, report it and avoid a downgrade.
2. Download the public DMG using the Cask URL resolved for the target version and compute its SHA-256 with `shasum -a 256`. Verify the version and checksum in the existing PR or update only `version` and `sha256` on a branch from the current tap default branch. Keep the version-interpolated URL and the rest of the stanza intact. Run `brew audit --cask --download <path-to-ldtx.rb>` on a supported Mac and report any checks that could not run.
3. Omit the Pull Request Checklist on an LDTX Cask update PR. Show the Cask diff and proposed PR text for approval before pushing and opening the PR. Verify the current PR head changes only `version` and `sha256` in `Casks/ldtx.rb` for the published release and wait for tap CI to succeed. Agents may merge this PR in `kaito-tokyo/homebrew-kaito-tokyo` once GitHub permits a normal merge.
4. After the merge, confirm the default branch serves the target version and the SHA-256 matches the public DMG. When Homebrew is available, refresh the tap and verify that `brew info --cask kaito-tokyo/kaito-tokyo/ldtx` resolves the expected version and `brew fetch --cask kaito-tokyo/kaito-tokyo/ldtx` succeeds. Report the tag, GitHub Release, tap PR, and verification result. If a human action is pending, report the exact step and link.
