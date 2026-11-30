#!/usr/bin/env bash
# SwiftLint gate (P1-3). Ordinary rules are judged by SwiftLint against
# .swiftlint-baseline.json; size rules (file/type/function length, cyclomatic
# complexity, parameter count) are judged by scripts/lint_ratchet.py against
# .swiftlint-size-ratchet.json, because their baseline reasons embed the
# measured value. Fails closed on any error.
#
#   scripts/lint.sh                    check; base branch = $LINT_BASE_REF or origin/main
#   scripts/lint.sh --base-ref REF     check against REF
#   scripts/lint.sh --no-base          check without the base comparison (says so)
#   scripts/lint.sh --tighten          lower recorded values to what the code measures now
#
# Growth policy: put new code in new files. If a recorded file or function really
# must grow, raise its value in a SEPARATE commit that changes only
# .swiftlint-size-ratchet.json and whose message names the reason and the new number.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODE=check
BASE_REF="${LINT_BASE_REF:-origin/main}"
NO_BASE=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --tighten) MODE=tighten ;;
    --no-base) NO_BASE=1 ;;
    --base-ref)
      [ "$#" -ge 2 ] || { echo "lint: --base-ref needs a value" >&2; exit 2; }
      BASE_REF="$2"; shift ;;
    *) echo "lint: unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done

command -v swiftlint >/dev/null 2>&1 || { echo "lint: swiftlint is not installed" >&2; exit 2; }
command -v python3 >/dev/null 2>&1 || { echo "lint: python3 is not installed" >&2; exit 2; }

REPORT="$(mktemp -t pathchanger-swiftlint.XXXXXX)"
trap 'rm -f "$REPORT"' EXIT

cd "$ROOT"
# SwiftLint exits 0 (no errors) or 2 (errors found); anything else is a crash or
# a configuration error and fails the gate. Its verdict is not used: the JSON is.
set +e
swiftlint lint --baseline .swiftlint-baseline.json --reporter json --quiet > "$REPORT"
status=$?
set -e
case "$status" in
  0|2) ;;
  *) echo "lint: swiftlint exited $status" >&2; exit 2 ;;
esac

ARGS=("$MODE" --repo "$ROOT" --violations "$REPORT")
if [ "$MODE" = check ]; then
  if [ "$NO_BASE" = 1 ]; then ARGS+=(--no-base); else ARGS+=(--base-ref "$BASE_REF"); fi
fi
python3 -B "$ROOT/scripts/lint_ratchet.py" "${ARGS[@]}"
