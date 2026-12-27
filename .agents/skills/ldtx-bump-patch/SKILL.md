---
name: ldtx-bump-patch
description: Prepare a stable LDTX patch release and update the Homebrew tap after a human publishes the GitHub Release. Use to start or resume the release.
---

<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# Release an LDTX patch through Homebrew

Read the [release guide](../../../project/docs/release.md). Carry the same target version
through the workflow. On resumption, inspect GitHub and the tap and continue at the first
incomplete step. Complete authorized steps as soon as their prerequisites are met and reuse
existing branches, tags, releases, and PRs for that version. Once the release preparation
is authorized, proceed through draft verification without an intermediate approval.
The human's Publish action is the approval to distribute that release.

## Open the version-only PR

1. Read the repository rules. Check current LDTX `origin/main`, stable tags and releases, and open version PRs. Resolve discrepancies before picking the next stable patch version. Reuse an existing PR for the target version.
2. Start from current `origin/main` on `releases/v<version>`, for example `releases/v0.3.4`. Change only the patch component of `MARKETING_VERSION` in `project.yml`. Verify that the PR diff contains only that one-line change.
3. Prepare the commit and PR text. Use `Bump the marketing version to <version>` as the title and follow the repo's version-bump PR exception to omit the Pull Request Checklist. At the start of the release, present the version diff and PR text and request any outstanding approvals together for commit signing and DCO sign-off, branch push, PR creation, and signing and pushing the named release tag on the resulting merge commit after CI succeeds. Explain that the tag push starts Release CD. Once authorized, commit, push the branch, and open the PR against `main`.

## Prepare the draft and update Homebrew

1. Verify the version PR's one-line diff and wait for CI on its current head. Merge it when GitHub permits a normal merge, then verify CI on the resulting release commit as described in the release guide. Prepare and verify the signed annotated tag and push it using the authorization obtained at the start of the release.
2. Monitor Release CD through completion. Require a GitHub Release for the exact tag in draft state, with both release assets attached and verified. Give the human the draft link, target commit, and verification results so they can review and publish it. If the draft or either asset is missing, resolve the failure or report the blocker before requesting publication.
3. After the human publishes the release, verify that the exact `v<version>` release is public and its `LDTX-v<version>.dmg` is downloadable. Follow the release guide's [Homebrew Cask steps](../../../project/docs/release.md#update-the-homebrew-cask) to verify the DMG, reuse or open the Cask PR in `kaito-tokyo/homebrew-kaito-tokyo`, and merge it after CI succeeds and GitHub permits a normal merge.
4. After the Cask PR is merged, verify the version and download through Homebrew and report the result.

Bundle required approvals for the current stage once the diff and proposed text are ready.
When waiting for PR checks or a merge, use `gh event listen` per the workspace rules and
read the PR state when connected and after relevant events. When awaiting publication,
resume when publication is observed or the human confirms it, then verify the exact release.
If monitoring cannot continue, report the exact pending action and link so the same release
can resume.
