#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

SHARD_SPEC=""
LIST_SHARD_SPEC=""
VERIFY_BREADCRUMBS_DIR=""
PASSTHROUGH_ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --shard)
      if [[ $# -lt 2 || -z "${2:-}" ]]; then
        echo "--shard requires a non-empty <index>/<total> value." >&2
        exit 2
      fi
      SHARD_SPEC="$2"
      shift 2
      ;;
    --shard=*)
      SHARD_SPEC="${1#--shard=}"
      if [[ -z "$SHARD_SPEC" ]]; then
        echo "--shard requires a non-empty <index>/<total> value." >&2
        exit 2
      fi
      shift
      ;;
    --list-shard)
      if [[ $# -lt 2 || -z "${2:-}" ]]; then
        echo "--list-shard requires a non-empty <index>/<total> value." >&2
        exit 2
      fi
      LIST_SHARD_SPEC="$2"
      shift 2
      ;;
    --list-shard=*)
      LIST_SHARD_SPEC="${1#--list-shard=}"
      if [[ -z "$LIST_SHARD_SPEC" ]]; then
        echo "--list-shard requires a non-empty <index>/<total> value." >&2
        exit 2
      fi
      shift
      ;;
    --verify-breadcrumbs)
      if [[ $# -lt 2 || -z "${2:-}" ]]; then
        echo "--verify-breadcrumbs requires a non-empty directory path." >&2
        exit 2
      fi
      VERIFY_BREADCRUMBS_DIR="$2"
      shift 2
      ;;
    --verify-breadcrumbs=*)
      VERIFY_BREADCRUMBS_DIR="${1#--verify-breadcrumbs=}"
      if [[ -z "$VERIFY_BREADCRUMBS_DIR" ]]; then
        echo "--verify-breadcrumbs requires a non-empty directory path." >&2
        exit 2
      fi
      shift
      ;;
    *)
      PASSTHROUGH_ARGS+=("$1")
      shift
      ;;
  esac
done
set -- ${PASSTHROUGH_ARGS[@]+"${PASSTHROUGH_ARGS[@]}"}

REQUIRED_BREADCRUMBS=(
  "App launched version"
  "Issue source selected github"
  "Issue source selected linear"
  "Issue source selected reminders"
  "Menu tab selected notes"
  "Calendar day selected tomorrow"
  "Linear issue priority changed"
  "Linear issue labels changed count"
  "Linear issue status changed"
  "Linear issue assignee changed"
  "Linear issue created"
  "GitHub issue created"
  "Apple Reminder priority changed"
  "Apple Reminder due date changed"
  "Apple Reminder completed"
  "Apple Reminder created"
  "Local note created total"
  "Local note updated total"
  "Local note deleted total"
  "Note formatting command requested: bold"
  "Note formatting command requested: italic"
  "Note formatting command requested: unordered list"
  "Note formatting command requested: link"
)

verify_breadcrumbs_in_logs() {
  local search_dir="$1"
  local run_id_prefix="${2:-}"
  local log_files=()
  while IFS= read -r log_file; do
    [[ -n "$log_file" ]] && log_files+=("$log_file")
  done < <(/usr/bin/find "$search_dir" -type f -name 'dayline*.log' | LC_ALL=C sort)

  if (( ${#log_files[@]} == 0 )); then
    echo "No Dayline app logs found under $search_dir." >&2
    return 1
  fi

  local breadcrumb needle
  for breadcrumb in "${REQUIRED_BREADCRUMBS[@]}"; do
    needle="$breadcrumb"
    if [[ -n "$run_id_prefix" ]]; then
      needle="[run $run_id_prefix] $breadcrumb"
    fi
    if ! /usr/bin/grep -Fq -- "$needle" "${log_files[@]}"; then
      echo "Missing required app breadcrumb: $breadcrumb" >&2
      return 1
    fi
  done

  if /usr/bin/grep -Eiq '(^|[[:space:]])(error|fault|failed|failure)(:|[[:space:]]|$)' "${log_files[@]}"; then
    echo "App logs under $search_dir contain an error, fault, failure, or failed breadcrumb." >&2
    return 1
  fi
}

if [[ -n "$VERIFY_BREADCRUMBS_DIR" ]]; then
  verify_breadcrumbs_in_logs "$VERIFY_BREADCRUMBS_DIR"
  exit 0
fi

resolve_shard_tests() {
  local spec="$1"
  if [[ ! "$spec" =~ ^([1-9][0-9]*)/([1-9][0-9]*)$ ]]; then
    echo "Invalid shard spec '$spec'. Expected <index>/<total> (e.g. 1/3)." >&2
    return 2
  fi
  local shard_index="${BASH_REMATCH[1]}"
  local shard_total="${BASH_REMATCH[2]}"
  if (( shard_index > shard_total )); then
    echo "Shard index $shard_index exceeds total $shard_total." >&2
    return 2
  fi
  local test_dir="$ROOT_DIR/UITests/DaylineUITests"
  local all_tests=()
  while IFS= read -r test_target; do
    [[ -n "$test_target" ]] && all_tests+=("$test_target")
  done < <(
    /usr/bin/python3 - "$test_dir" <<'PY'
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
  )

  if (( ${#all_tests[@]} == 0 )); then
    echo "No XCUITest methods found under $test_dir." >&2
    return 1
  fi

  local selected=()
  local idx=0
  for test_target in "${all_tests[@]}"; do
    if (( (idx % shard_total) == (shard_index - 1) )); then
      selected+=("$test_target")
    fi
    idx=$((idx + 1))
  done

  if (( ${#selected[@]} == 0 )); then
    echo "Shard $spec matched 0 of ${#all_tests[@]} tests." >&2
    return 2
  fi

  printf '%s\n' "${selected[@]}"
}

if [[ -n "$LIST_SHARD_SPEC" ]]; then
  resolve_shard_tests "$LIST_SHARD_SPEC"
  exit 0
fi

IS_SHARDED_RUN=false
SHARD_ONLY_TESTING_ARGS=()
if [[ -n "$SHARD_SPEC" ]]; then
  IS_SHARDED_RUN=true
  SHARD_TARGETS="$(resolve_shard_tests "$SHARD_SPEC")" || exit $?
  while IFS= read -r target; do
    [[ -n "$target" ]] && SHARD_ONLY_TESTING_ARGS+=("-only-testing:$target")
  done <<<"$SHARD_TARGETS"
fi

# Never hijack the local desktop by default: XCUITests run automatically on GitHub
# Actions macos-26 runners (0 bytes local disk, zero mouse/keyboard disruption).
# Pass --local only when explicitly running on a dedicated/local desktop, or
# pass --remote to trigger & watch the cloud macos-26 UI test run via `gh`.
if [[ "${1:-}" == "--local" || "${1:-}" == "--host" ]]; then
  shift
elif [[ "${1:-}" == "--remote" ]]; then
  shift
  branch="$(git -C "$ROOT_DIR" rev-parse --abbrev-ref HEAD)"
  only_testing=""
  for arg in "$@"; do
    if [[ "$arg" == -only-testing:* ]]; then
      only_testing="${arg#-only-testing:}"
    fi
  done
  if [[ -n "$only_testing" ]]; then
    gh workflow run ci.yml --ref "$branch" -f only_testing="$only_testing"
  else
    gh workflow run ci.yml --ref "$branch"
  fi
  echo "Dispatched remote macos-26 XCUITest run on branch '$branch'. Monitor with: gh run watch"
  exit 0
elif [[ "${DAYLINE_UI_TEST_CI:-0}" != "1" && "${DAYLINE_UI_TEST_LOCAL:-0}" != "1" ]]; then
  cat >&2 <<'MSG'
Refusing to hijack the local Mac desktop for XCUITests.
Use one of these non-blocking options instead:
  1. Fast headless AppKit + unit tests (0s mouse/focus impact, 0 disk): swift test
  2. Cloud macos-26 XCUITests (0 local disk, free on GitHub Actions):  ./script/ui_test.sh --remote
  3. Explicit local desktop run (blocks mouse/keyboard):               ./script/ui_test.sh --local
MSG
  exit 2
fi

RESULTS_DIR="$ROOT_DIR/dist/ui-test-results"
RUN_ID="${DAYLINE_UI_TEST_RUN_ID:-$(date +%Y%m%d-%H%M%S)-$(/usr/bin/uuidgen | /usr/bin/tr '[:upper:]' '[:lower:]')}"
if [[ ! "$RUN_ID" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]]; then
  echo "DAYLINE_UI_TEST_RUN_ID must be a 1-64 character alphanumeric, dot, underscore, or hyphen token." >&2
  exit 2
fi
RUN_DIR="$RESULTS_DIR/$RUN_ID"
RESULT_PATH="${DAYLINE_UI_TEST_RESULT_PATH:-$RUN_DIR/DaylineUITests.xcresult}"
DERIVED_DATA_PATH="$ROOT_DIR/dist/ui-test-derived-data/$RUN_ID"
RUNNER_PATH="$DERIVED_DATA_PATH/Build/Products/Debug/DaylineUITests-Runner.app"
RUN_STARTED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
IS_TARGETED_RUN=false
for argument in "$@"; do
  if [[ "$argument" == -only-testing* ]]; then
    IS_TARGETED_RUN=true
    break
  fi
done
if [[ "$IS_SHARDED_RUN" == true ]]; then
  set -- "$@" ${SHARD_ONLY_TESTING_ARGS[@]+"${SHARD_ONLY_TESTING_ARGS[@]}"}
fi

mkdir -p "$RUN_DIR/app-logs" "$(dirname "$RESULT_PATH")"

export DAYLINE_UI_TEST_RUN_ID="$RUN_ID"
export DAYLINE_UI_TEST_LOG_DIR="$RUN_DIR/app-logs"

finish_run() {
  local exit_code=$?
  {
    echo "run_id=$RUN_ID"
    echo "started_at=$RUN_STARTED_AT"
    echo "finished_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "exit_code=$exit_code"
    echo "result_bundle=$RESULT_PATH"
    echo "app_log_directory=$DAYLINE_UI_TEST_LOG_DIR"
  } >"$RUN_DIR/run-metadata.txt"
}
trap finish_run EXIT

exec > >(/usr/bin/tee "$RUN_DIR/runner.log") 2>&1

cd "$ROOT_DIR"

./script/build_mock_and_run.sh --build-only

xcodebuild build-for-testing \
  -project UITests/DaylineUITests.xcodeproj \
  -scheme DaylineUITests \
  -destination 'platform=macOS' \
  -derivedDataPath "$DERIVED_DATA_PATH"

# Xcode's copied XCTRunner inherits provenance metadata on newer macOS versions,
# which makes Gatekeeper reject the otherwise valid generated runner.
/usr/bin/xattr -cr "$RUNNER_PATH"

XCTESTRUN_COUNT="$(/usr/bin/find "$DERIVED_DATA_PATH/Build/Products" -type f -name '*.xctestrun' -print | /usr/bin/wc -l | /usr/bin/tr -d '[:space:]')"
if [[ "$XCTESTRUN_COUNT" != "1" ]]; then
  echo "Expected exactly one .xctestrun file, found $XCTESTRUN_COUNT." >&2
  exit 1
fi
XCTESTRUN_PATH="$(/usr/bin/find "$DERIVED_DATA_PATH/Build/Products" -type f -name '*.xctestrun' -print)"

/usr/bin/plutil -remove 'DaylineUITests.EnvironmentVariables.DAYLINE_UI_TEST_RUN_ID' "$XCTESTRUN_PATH" 2>/dev/null || true
/usr/bin/plutil -remove 'DaylineUITests.EnvironmentVariables.DAYLINE_UI_TEST_LOG_DIR' "$XCTESTRUN_PATH" 2>/dev/null || true
/usr/bin/plutil -insert 'DaylineUITests.EnvironmentVariables.DAYLINE_UI_TEST_RUN_ID' -string "$RUN_ID" "$XCTESTRUN_PATH"
/usr/bin/plutil -insert 'DaylineUITests.EnvironmentVariables.DAYLINE_UI_TEST_LOG_DIR' -string "$DAYLINE_UI_TEST_LOG_DIR" "$XCTESTRUN_PATH"

set +e
xcodebuild test-without-building \
  -xctestrun "$XCTESTRUN_PATH" \
  -destination 'platform=macOS' \
  -resultBundlePath "$RESULT_PATH" \
  "$@"
TEST_EXIT_CODE=$?
set -e

RESULT_EXPORT_EXIT_CODE=0
if [[ -d "$RESULT_PATH" ]]; then
  xcrun xcresulttool get test-results summary --path "$RESULT_PATH" >"$RUN_DIR/summary.json" || RESULT_EXPORT_EXIT_CODE=$?
  xcrun xcresulttool get test-results tests --path "$RESULT_PATH" >"$RUN_DIR/tests.json" || RESULT_EXPORT_EXIT_CODE=$?
  xcrun xcresulttool export attachments \
    --path "$RESULT_PATH" \
    --output-path "$RUN_DIR/checkpoints" || RESULT_EXPORT_EXIT_CODE=$?
fi

if [[ "$TEST_EXIT_CODE" -ne 0 ]]; then
  exit "$TEST_EXIT_CODE"
fi

if [[ "$RESULT_EXPORT_EXIT_CODE" -ne 0 ]]; then
  exit "$RESULT_EXPORT_EXIT_CODE"
fi

if [[ "$IS_TARGETED_RUN" == false ]]; then
  APP_LOG="$RUN_DIR/app-logs/dayline.log"
  if [[ ! -f "$APP_LOG" ]]; then
    echo "UI test run did not produce the run-scoped app log." >&2
    exit 1
  fi

  if [[ "$IS_SHARDED_RUN" == true ]]; then
    if /usr/bin/grep -Eiq '(^|[[:space:]])(error|fault|failed|failure)(:|[[:space:]]|$)' "$RUN_DIR"/app-logs/dayline*.log; then
      echo "Run-scoped app logs contain an error, fault, failure, or failed breadcrumb." >&2
      exit 1
    fi
  else
    verify_breadcrumbs_in_logs "$RUN_DIR/app-logs" "$RUN_ID"
  fi
fi

echo "UI test evidence: $RUN_DIR"
