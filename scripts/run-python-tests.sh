#!/bin/bash
# Runs every Python test in the repository (P1-1): the release scripts' own
# tests (scripts/test_*.py, "N passed, M failed" reports) and the location
# helper's unit tests (Tests/python/test_*.py, unittest). Files are found by
# glob, so a new test file cannot be left out. Each file must run at least one
# check and fail none; a unittest file must also skip none.
#   --list   print the test files that would run, one per line, and exit.
set -euo pipefail
cd "$(dirname "$0")/.."
shopt -s nullglob
report_tests=(scripts/test_*.py)
unit_tests=(Tests/python/test_*.py)

if [ "${1:-}" = "--list" ]; then
  printf '%s\n' "${report_tests[@]}" "${unit_tests[@]}"
  exit 0
fi
if [ "${#report_tests[@]}" -eq 0 ] || [ "${#unit_tests[@]}" -eq 0 ]; then
  echo "FAIL: no Python test files found" >&2
  exit 1
fi

status=0
fail() {
  printf '%s\n' "$2" >&2
  echo "FAIL: $1" >&2
  status=1
}
for test_file in "${report_tests[@]}"; do
  if output=$(python3 -B "$test_file" 2>&1); then rc=0; else rc=$?; fi
  summary=$(printf '%s\n' "$output" | tail -n 1)
  if [ "$rc" -eq 0 ] && printf '%s\n' "$summary" | grep -Eq '^[1-9][0-9]* passed, 0 failed$'; then
    echo "ok: $test_file: $summary"
  else
    fail "$test_file (exit $rc): $summary" "$output"
  fi
done
for test_file in "${unit_tests[@]}"; do
  if output=$(python3 -B -m unittest discover -s Tests/python -p "$(basename "$test_file")" 2>&1); then rc=0; else rc=$?; fi
  ran=$(printf '%s\n' "$output" | sed -n 's/^Ran \([0-9][0-9]*\) tests\{0,1\} in .*/\1/p' | tail -n 1)
  last=$(printf '%s\n' "$output" | tail -n 1)
  if [ "$rc" -eq 0 ] && [ "${ran:-0}" -ge 1 ] && [ "$last" = "OK" ]; then
    echo "ok: $test_file: $ran passed, 0 failed"
  else
    fail "$test_file (exit $rc): ran ${ran:-0}, $last" "$output"
  fi
done
exit "$status"
