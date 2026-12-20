#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_DIR="$ROOT_DIR/UITests/DaylineUITests"

expected="$(
  /usr/bin/python3 - "$TEST_DIR" <<'PY'
import pathlib, re, sys

test_dir = pathlib.Path(sys.argv[1])
class_re = re.compile(r'^\s*(?:final\s+)?class\s+([A-Za-z0-9_]+)\s*:\s*XCTestCase\b')
func_re = re.compile(r'^\s*func\s+(test[A-Za-z0-9_]+)\(\)')
targets = set()

for swift_file in sorted(test_dir.rglob("*.swift")):
    current_class = None
    for line in swift_file.read_text(encoding="utf-8").splitlines():
        m_class = class_re.match(line)
        if m_class:
            current_class = m_class.group(1)
            continue
        m_func = func_re.match(line)
        if m_func and current_class:
            targets.add(f"DaylineUITests/{current_class}/{m_func.group(1)}")

for target in sorted(targets):
    print(target)
PY
)"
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

# Invalid, empty, and explicitly blank option values must fail hard instead of falling through.
for bad_args in \
  "--list-shard 4/3" \
  "--list-shard=" \
  "--shard=" \
  "--verify-breadcrumbs="; do
  # shellcheck disable=SC2086
  if DAYLINE_UI_TEST_CI=1 "$ROOT_DIR/script/ui_test.sh" $bad_args >/dev/null 2>&1; then
    echo "ui_test_shard_test: invalid invocation '$bad_args' unexpectedly succeeded" >&2
    exit 1
  fi
done
if DAYLINE_UI_TEST_CI=1 "$ROOT_DIR/script/ui_test.sh" --shard "4/3" >/dev/null 2>&1; then
  echo "ui_test_shard_test: --shard 4/3 fell through instead of failing" >&2
  exit 1
fi
test_count="$(printf '%s\n' "$expected" | wc -l | tr -d ' ')"
empty_shard="$((test_count + 1))/$((test_count + 1))"
if "$ROOT_DIR/script/ui_test.sh" --list-shard "$empty_shard" >/dev/null 2>&1; then
  echo "ui_test_shard_test: empty shard $empty_shard unexpectedly succeeded" >&2
  exit 1
fi

# Breadcrumb verifier must pass across split shard logs and fail on missing breadcrumbs or errors.
tmp_logs="$(mktemp -d)"
trap 'rm -rf "$tmp_logs"' EXIT
mkdir -p "$tmp_logs/shard-1/app-logs" "$tmp_logs/shard-2/app-logs"
cat >"$tmp_logs/shard-1/app-logs/dayline.log" <<'EOF'
[run s1] App launched version 0.2.13
[run s1] Issue source selected github
[run s1] Issue source selected linear
[run s1] Issue source selected reminders
[run s1] Menu tab selected notes
[run s1] Calendar day selected tomorrow
[run s1] Linear issue priority changed
[run s1] Linear issue labels changed count 2
[run s1] Linear issue status changed
[run s1] Linear issue assignee changed
[run s1] Linear issue created
EOF
cat >"$tmp_logs/shard-2/app-logs/dayline.log" <<'EOF'
[run s2] GitHub issue created
[run s2] Apple Reminder priority changed
[run s2] Apple Reminder due date changed
[run s2] Apple Reminder completed
[run s2] Apple Reminder created
[run s2] Local note created total 5
[run s2] Local note updated total 5
[run s2] Local note deleted total 4
[run s2] Note formatting command requested: bold
[run s2] Note formatting command requested: italic
[run s2] Note formatting command requested: unordered list
[run s2] Note formatting command requested: link
EOF
"$ROOT_DIR/script/ui_test.sh" --verify-breadcrumbs "$tmp_logs"

echo "[run s2] error: synthetic test failure" >>"$tmp_logs/shard-2/app-logs/dayline.log"
if "$ROOT_DIR/script/ui_test.sh" --verify-breadcrumbs "$tmp_logs" >/dev/null 2>&1; then
  echo "ui_test_shard_test: breadcrumb verifier failed to reject error line" >&2
  exit 1
fi

echo "ui_test_shard_test: passed ($test_count tests across 3 shards + breadcrumb verifier)"
