#!/usr/bin/env bash
set -euo pipefail

# Resolves Sparkle's standalone release CLI tools (generate_appcast, sign_update,
# generate_keys) on demand without linking Sparkle.framework into Dayline.app.

TOOL_NAME="${1:-}"
if [[ -z "$TOOL_NAME" ]]; then
  echo "usage: $0 <generate_appcast|sign_update|generate_keys>" >&2
  exit 2
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SPARKLE_VERSION="2.10.0"
SPARKLE_TARBALL_URL="https://github.com/sparkle-project/Sparkle/releases/download/${SPARKLE_VERSION}/Sparkle-${SPARKLE_VERSION}.tar.xz"
SPARKLE_TARBALL_SHA256="c2bf58aa8387266ac179357b1415d6f2635f044da8be41042af32425dae6da0c"
TOOLS_CACHE="$ROOT_DIR/.build/sparkle-tools"
LEGACY_CACHE="$ROOT_DIR/.build/artifacts/sparkle/Sparkle"

for dir in "$TOOLS_CACHE" "$LEGACY_CACHE"; do
  if [[ -x "$dir/bin/$TOOL_NAME" ]]; then
    printf '%s\n' "$dir/bin/$TOOL_NAME"
    exit 0
  fi
done

mkdir -p "$TOOLS_CACHE"
TMP_DIR="$(mktemp -d "$TOOLS_CACHE/download.XXXXXX")"
cleanup() { rm -rf "$TMP_DIR"; }
trap cleanup EXIT

ARCHIVE="$TMP_DIR/Sparkle-${SPARKLE_VERSION}.tar.xz"
/usr/bin/curl -fsSL "$SPARKLE_TARBALL_URL" -o "$ARCHIVE"
ACTUAL_SHA256="$(/usr/bin/shasum -a 256 "$ARCHIVE" | awk '{print $1}')"
if [[ "$ACTUAL_SHA256" != "$SPARKLE_TARBALL_SHA256" ]]; then
  echo "Sparkle tools SHA-256 mismatch: $ACTUAL_SHA256" >&2
  exit 2
fi

mkdir -p "$TMP_DIR/extracted"
/usr/bin/tar -xf "$ARCHIVE" -C "$TMP_DIR/extracted" bin
if [[ ! -x "$TMP_DIR/extracted/bin/$TOOL_NAME" ]]; then
  echo "Missing Sparkle tool in archive: $TOOL_NAME" >&2
  exit 2
fi

rm -rf "$TOOLS_CACHE/bin"
mv "$TMP_DIR/extracted/bin" "$TOOLS_CACHE/bin"
printf '%s\n' "$TOOLS_CACHE/bin/$TOOL_NAME"
