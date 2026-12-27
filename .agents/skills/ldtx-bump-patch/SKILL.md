---
name: ldtx-bump-patch
description: Prepare a stable LDTX patch release and distribute it through the kaito-tokyo Homebrew tap. Use for patch bumps destined for Homebrew and for resuming the tap update after the GitHub Release is published.
---

<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# Publish an LDTX patch through Homebrew

## Prepare the patch release

1. Read the repository rules and [prepare-release](../prepare-release/SKILL.md). Check current LDTX `origin/main`, stable tags and releases, and open release PRs. For a new release, increment only the patch component of the stable `MARKETING_VERSION` in `project.yml`. Resolve any discrepancy between `main` and the stable release history before choosing a new version. When resuming, keep the agreed version and continue from the first incomplete step.
2. Follow `prepare-release` for the version PR, main CI, signed tag on the merged commit, `Release CD`, and draft asset verification. Preserve `LDTXWorkspaceVersion` at `4` and `LDTXWorkspaceBundleVersion` at `4.1`. Follow the applicable approval rules for signing, sign-off, pushes, and PRs. Obtain explicit permission before pushing the release tag.
3. Hand the LDTX PR merge and GitHub Release publication to a human. Resume the Cask update once the exact `v<version>` release is public and its `LDTX-v<version>.dmg` is downloadable. Check the exact release rather than relying on the latest-release redirect.

## Update the Homebrew Cask

1. Inspect the current default branch of [kaito-tokyo/homebrew-kaito-tokyo](https://github.com/kaito-tokyo/homebrew-kaito-tokyo) and any open Cask PRs. The tap is `kaito-tokyo/kaito-tokyo` and the file is `Casks/ldtx.rb`. Reuse a matching PR from the tap's scheduled `brew bump` workflow if it already exists. If the requested version is already on the default branch, proceed to verification. If the tap already serves a newer version, report it and avoid a downgrade.
2. Download the public DMG using the Cask URL resolved for the target version and compute its SHA-256 with `shasum -a 256`. Verify the version and checksum in the existing PR or update only `version` and `sha256` on a branch from the current tap default branch. Keep the version-interpolated URL and the rest of the stanza intact. Run `brew audit --cask --download <path-to-ldtx.rb>` on a supported Mac and report any checks that could not run.
3. Show the Cask diff and proposed PR text for approval before pushing and opening the PR. Check tap CI and hand the merge to a human. Leave workflows that merge or publish changes to the human operator as well.
4. After the merge, confirm the default branch serves the target version and the SHA-256 matches the public DMG. When Homebrew is available, refresh the tap and verify that `brew info --cask kaito-tokyo/kaito-tokyo/ldtx` resolves the expected version and `brew fetch --cask kaito-tokyo/kaito-tokyo/ldtx` succeeds. Report the tag, GitHub Release, tap PR, and verification result. If a human action is pending, report the exact step and link.
