#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_FILE="$ROOT_DIR/UITests/DaylineUITests/DaylineUITests.swift"

expected="$(/usr/bin/sed -nE 's/^[[:space:]]*func[[:space:]]+(test[A-Za-z0-9_]+)\(\).*/DaylineUITests\/DaylineUITests\/\1/p' "$TEST_FILE" | LC_ALL=C sort -u)"
if [[ -z "$expected" ]]; then
  echo "ui_test_shard_test: failed to discover any XCUITest methods" >&2
  exit 1
fi

combined=""
for shard in 1 2 3; do
  part="$("$ROOT_DIR/script/ui_test.sh" --list-shard "${shard}/3")"
  if [[ -z "$part" ]]; then
    echo "ui_test_shard_test: shard ${shard}/3 produced no tests" >&2
    exit 1
  fi
  combined+="$part"$'\n'
done

combined_sorted="$(printf '%s' "$combined" | sed '/^$/d' | LC_ALL=C sort)"
combined_unique="$(printf '%s\n' "$combined_sorted" | LC_ALL=C sort -u)"

if [[ "$combined_sorted" != "$combined_unique" ]]; then
  echo "ui_test_shard_test: duplicate tests found across shards" >&2
  exit 1
fi

if [[ "$combined_unique" != "$expected" ]]; then
  echo "ui_test_shard_test: sharded tests do not match full test set" >&2
  diff -u <(printf '%s\n' "$expected") <(printf '%s\n' "$combined_unique") >&2 || true
  exit 1
fi

if "$ROOT_DIR/script/ui_test.sh" --list-shard "4/3" >/dev/null 2>&1; then
  echo "ui_test_shard_test: invalid shard 4/3 unexpectedly succeeded" >&2
  exit 1
fi

echo "ui_test_shard_test: passed ($(printf '%s\n' "$expected" | wc -l | tr -d ' ') tests across 3 shards)"
