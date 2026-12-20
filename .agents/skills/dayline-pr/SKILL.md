---
name: dayline-pr
description: "Review and ship the latest Dayline work to main via send-it plus independent lens reviews, ending on clean main without cutting a release. Use when Robin invokes $dayline-pr or asks to review and land current Dayline work."
---

# Dayline PR

Get current Dayline work reviewed, merged (when authorized), and synced into `main`. Never tag, package, create GitHub releases, submit to Apple, or update Homebrew — use `dayline-release` or `dayline-publish-latest` for that.

## Authority boundary

- Invocation authorizes creating a topic branch, reviewing/fixing intended work, committing, and opening a PR. Merge only when Robin explicitly asks or when invoked from `dayline-release` / `dayline-publish-latest` after all gates pass.
- Inspect every tracked, unstaged, untracked, and unpushed change relative to `origin/main`; preserve unrelated user work. Never force-push, print secrets, or discard changes.

## Workflow

1. Run `~/.agents/skills/send-it/SKILL.md` steps 1–9 verbatim (stop and report if unavailable). Dayline-specific deltas:
   - Always branch off `main` and use a PR unless Robin explicitly asks to push directly to `main`.
   - On round 1, also run independent read-only lens subagents on the raw diff (correctness/state, SwiftUI/macOS behavior, tests, security, release integrity) with no prior conclusions; their findings share the same triage ledger.
   - If multiple Xcode toolchains are installed locally, point `DEVELOPER_DIR` at the required Xcode toolchain for Swift commands. Beyond CI checks (`.github/workflows/ci.yml`), for user-visible changes build and exercise the real or mock app (`./script/build_mock_and_run.sh`) — compilation/unit tests alone do not prove SwiftUI interaction.
2. After merge, require clean local `main == origin/main` (stop if unrelated local changes block fast-forward).
3. Report PR URL, merge commit, CI/review state, and worktree state; state explicitly that no release was started.
