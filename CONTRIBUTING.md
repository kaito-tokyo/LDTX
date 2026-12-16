<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# Contributing

## Development documentation

- [`project/docs/build.md`](project/docs/build.md): Build, test, code generation, and project regeneration commands.
- [`Tests/docs/testing.md`](Tests/docs/testing.md): Test scope and the pull-request test gate.
- [`Sources/LDTXProgramRuntime/docs/presentation-timestamps.md`](Sources/LDTXProgramRuntime/docs/presentation-timestamps.md): Presentation-timestamp regression policy.
- [`prepare-release` skill](.agents/skills/prepare-release/SKILL.md): Release prerequisites, tag flow, GitHub Actions workflow monitoring, and draft release verification.
- [`Sources/LDTXProgramRuntime/docs/class-model.md`](Sources/LDTXProgramRuntime/docs/class-model.md): Stable lifecycle and ownership concepts.
- [`Sources/LDTXTaskQueue/docs/task-queues.md`](Sources/LDTXTaskQueue/docs/task-queues.md): Task-queue ownership, lifecycle, and module boundaries.
- [`Packages/LDTXFontRasterizer/Sources/LDTXFontRasterizer/docs/font-assets.md`](Packages/LDTXFontRasterizer/Sources/LDTXFontRasterizer/docs/font-assets.md): Bundled font provenance, licensing, and build integration.
- [`docs/behaviors/`](docs/behaviors/): Behavior contracts and test guidance.

## Developer Certificate of Origin (DCO) and Commit Signing

Every commit MUST include a DCO sign-off and MUST be cryptographically signed.

The sign-off certifies the DCO in the contributor's own name. A coding agent
MUST NOT add a sign-off or a signature unless the contributor explicitly allows
it; without that permission, the agent leaves committing to the contributor.
