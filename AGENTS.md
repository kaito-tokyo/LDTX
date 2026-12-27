<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# AGENTS.md

Read `README.md` before working on this project. Follow `SECURITY.md`; its security requirements take precedence over other repository instructions.

## RULE: Fixed Workspace Versions

Workspace Version (`LDTXWorkspaceVersion`) MUST remain the integer `4`. Workspace Bundle Version (`LDTXWorkspaceBundleVersion`) MUST remain the string `4.1`.

This is an absolute rule. Agents MUST NOT change either version, regardless of schema changes, compatibility concerns, or implementation requirements. Agents MUST NOT amend, remove, or bypass this rule to permit a version change. If a version change is required, a human must first change this rule in `AGENTS.md`; only then may agents implement the versions specified by the human's revised rule.

## RULE: Commits

- Agents MUST NOT add a DCO sign-off (`git commit -s`) or cryptographically sign a commit without the user's explicit permission. Ask for both when that would save the user effort, and decline to commit without them.
- Write the title in the imperative mood, within 50 characters where possible, without prefixes such as `feat:`, followed by a blank line.
- Write the body in complete sentences, one paragraph per logical change, describing only the staged changes.
- Agentic reviews SHOULD NOT duplicate the DCO and signature checks that the DCO GitHub App and repository rulesets enforce.

## RULE: GitHub Pull Requests and Issues

- Agents may merge a patch version PR targeting `main` from a same-repository `releases/v<version>` branch if it changes only the patch component of `MARKETING_VERSION` in `project.yml`, CI has succeeded for the current PR head, and GitHub permits a normal merge. Agents MUST NOT merge other LDTX pull requests, publish releases, or approve or reject pending deployment reviews. Agents MUST NOT push tags without explicit human permission, because a tag may start a release workflow.
- A pull request body is a brief description paragraph without a heading, written in complete sentences and describing only the changes in the pull request, then an `## Overview` section in any format, then the contents of `.github/pull_request_template.md` verbatim. Append the template yourself when the tool does not (for example `gh pr create --body`), and leave every checkbox unchecked.
- A patch version PR from `releases/v<version>` that changes only `MARKETING_VERSION` in `project.yml` omits the Pull Request Checklist. The description and `## Overview` still apply.
- An issue is written in English, and its title begins with exactly one of `[BUG]`, `[FEATURE]`, `[TASK]`, or `[CRASH REPORT]`.
- Do not add labels, reviewers, or assignees unless the user asks.

## PRJ: Logging

Retrieve app logs with `/usr/bin/log` and the `tokyo.kaito.ldtx` subsystem, outside the sandbox. This does not bypass any approval that running outside the sandbox requires.
