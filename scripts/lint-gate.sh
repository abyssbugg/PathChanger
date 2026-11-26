#!/bin/bash
# SwiftLint integrity gate for PathChanger
#
# This script enforces that NEW violations are caught while allowing existing
# violations tracked in the baseline to pass.
#
# Baseline file: .swiftlint-baseline.json
# Location: Repository root (checked in)
#
# Exit codes:
#   0 = all violations match baseline (gate passes, no new violations)
#   1 = new violations detected (gate fails)
#   2 = baseline file not found (misconfiguration)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(dirname "${SCRIPT_DIR}")"
BASELINE="${REPO_ROOT}/.swiftlint-baseline.json"

if [[ ! -f "${BASELINE}" ]]; then
  echo "[ERROR] Baseline file not found: ${BASELINE}"
  echo "Run: swiftlint lint --write-baseline .swiftlint-baseline.json"
  exit 2
fi

cd "${REPO_ROOT}"

# Run SwiftLint with the baseline, treating violations as strict errors
# --baseline causes SwiftLint to only report NEW violations not in the baseline
# --strict makes all violations (even warnings) exit non-zero if any are found
if swiftlint lint --baseline "${BASELINE}" --strict; then
  exit 0
else
  exit 1
fi
