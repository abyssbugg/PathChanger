#!/bin/zsh
#
# W1 convergence lock (fail-closed).
#
# Static assertions that the SwiftPM dependency contract has not drifted between the
# SwiftPM build path and the XcodeGen wrapper build path:
#
#   1-3. scripts/validate_lockfiles.py performs REAL JSON parsing (F-22): the Sparkle
#        pin must agree across Package.swift (exact:), project.yml (exactVersion:) and
#        both release workflows (SPARKLE_VERSION:); BOTH Package.resolved files —
#        root schema v2 and Xcode wrapper schema v3 — must parse as JSON, pin Sparkle
#        at that version with a 40-hex revision, and converge on identical
#        (identity, version, revision) pin sets. Regex lockfile matching was removed:
#        a version substring could satisfy it while revisions drifted.
#   4. scripts/validate-xcode-wrapper.py exits 0 (run with python3) — it now checks
#      generated-project target sources/settings parity, not just pbxproj existence.
#
# Invoked by .github/workflows/release-validation.yml ("Validate Release
# Configuration"), which chmods +x before running it. The python validator prints
# one PASS line per convergence check; every failure prints FAIL to stderr and
# exits non-zero.

set -euo pipefail

# Resolve the repository root from this script's own location.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

LOCKFILE_VALIDATOR="$PROJECT_ROOT/scripts/validate_lockfiles.py"
WRAPPER_VALIDATOR="$PROJECT_ROOT/scripts/validate-xcode-wrapper.py"

pass() { printf 'PASS: %s\n' "$1"; }
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }

[[ -f "$PROJECT_ROOT/Package.swift" ]] || fail "Package.swift not found"
[[ -f "$LOCKFILE_VALIDATOR" ]] || fail "scripts/validate_lockfiles.py not found"
[[ -f "$WRAPPER_VALIDATOR" ]] || fail "scripts/validate-xcode-wrapper.py not found"

# 1-3. Lockfile JSON convergence + cross-file pin parity (prints its own PASS lines).
if python3 "$LOCKFILE_VALIDATOR" "$PROJECT_ROOT"; then
    :
else
    fail "scripts/validate_lockfiles.py exited non-zero"
fi

# 4. Generated-project parity validator still passes.
if python3 "$WRAPPER_VALIDATOR"; then
    pass "scripts/validate-xcode-wrapper.py exited 0"
else
    fail "scripts/validate-xcode-wrapper.py exited non-zero"
fi

printf 'W1 convergence-lock validation passed: 4/4 checks\n'
