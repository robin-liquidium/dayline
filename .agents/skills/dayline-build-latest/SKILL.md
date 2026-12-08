---
name: dayline-build-latest
description: Build, validate, package, and install the latest Dayline source into /Applications/Dayline.app locally. Commits intended changes by default; never pushes, tags, creates GitHub releases, or submits to Apple.
---

# Dayline Build Latest

Produce a Developer ID-signed local build from the repo root and replace `/Applications/Dayline.app` with that exact build.

## Authority boundary

- Authorizes inspecting, staging, and committing intended Dayline changes and replacing `/Applications/Dayline.app` (skip commit only if clean or Robin says not to).
- Never push, create/move tags, open/merge PRs, create GitHub releases, trigger GitHub Actions, or call `notarytool` / `--notarize`.
- Preserve unrelated dirty/untracked files; stop if intended and unrelated edits overlap in one file.

## Workflow

1. Inspect `git status --short --branch` and diff; identify intended files.
2. Validate with `DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer`: run `swift test` and `git diff --check`; for UI changes exercise `./script/build_mock_and_run.sh` (keep screenshots temporary).
3. Stage only intended paths and create one descriptive commit (do not push).
4. Pick local metadata version (no tag): exact `vMAJOR.MINOR.PATCH` tag on `HEAD`, else increment patch of highest stable `vMAJOR.MINOR.PATCH` tag (ignore test tags like `test-v*` or `*-test.*`).
5. Package and install (never add `--notarize`):
   ```bash
   DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer MARKETING_VERSION="$VERSION" ./script/package_release.sh --install
   ```
6. Verify `/Applications/Dayline.app`: read `CFBundleShortVersionString`/`CFBundleVersion`, verify `codesign --verify --deep --strict --verbose=2` (Developer ID + hardened runtime), confirm SHA-256 matches packaged binary, and confirm it is running (`spctl` `Unnotarized Developer ID` is expected locally).
7. Report commit, version/build, signature, matching hashes, tests, and any preserved dirty changes.
