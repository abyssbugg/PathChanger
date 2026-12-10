#!/bin/bash
# PathChanger Pre-Deployment Verification Script
# Purpose: Automated verification of all deployment requirements
# Usage: ./01_PRE_DEPLOYMENT_VERIFICATION.sh
#
# Repaired under production remediation F-22 (lane l-release):
#   * shebang is now bash — the script uses ${BASH_SOURCE[0]}, which zsh does
#     not populate (the previous #!/bin/zsh made PROJECT_ROOT resolve wrong).
#   * PathChanger/Info.plist references updated to Resources/Info.plist — the
#     former was deleted; Resources/Info.plist is the only shipped plist.
#   * set -euo pipefail; arithmetic and command substitutions hardened.
#   * Entitlements section now asserts the F-21 unsandboxed contract.
#
# NOTE: the authoritative release gate is the GitHub "Release Validation"
# workflow (.github/workflows/release-validation.yml), which performs signed
# bundle, notarization, stapling, Gatekeeper and Sparkle-signature checks this
# script cannot. Run this script for a quick local pre-flight only.

set -euo pipefail

# Color codes for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

echo "${BLUE}═══════════════════════════════════════════════════════${NC}"
echo "${BLUE}PathChanger Pre-Deployment Verification${NC}"
echo "${BLUE}═══════════════════════════════════════════════════════${NC}"
echo ""

FAILED_CHECKS=0
PASSED_CHECKS=0

# ============================================================================
# 1. ENVIRONMENT CHECKS
# ============================================================================
echo "${BLUE}1. Environment Verification${NC}"
echo "───────────────────────────────────────────────────────"

# Check Xcode installation
if ! xcode-select -p &>/dev/null; then
    echo "${RED}✗ FAIL${NC}: Xcode not installed or not selected"
    FAILED_CHECKS=$((FAILED_CHECKS + 1))
else
    XCODE_PATH=$(xcode-select -p)
    echo "${GREEN}✓ PASS${NC}: Xcode installed at ${XCODE_PATH}"
    PASSED_CHECKS=$((PASSED_CHECKS + 1))
fi

# Check Swift version (should be 5.7+)
if ! command -v swift &>/dev/null; then
    echo "${RED}✗ FAIL${NC}: Swift not found"
    FAILED_CHECKS=$((FAILED_CHECKS + 1))
else
    SWIFT_VERSION=$(swift --version | awk '{print $4}')
    echo "${GREEN}✓ PASS${NC}: Swift ${SWIFT_VERSION} installed"
    PASSED_CHECKS=$((PASSED_CHECKS + 1))
fi

# Check Git availability
if ! command -v git &>/dev/null; then
    echo "${RED}✗ FAIL${NC}: Git not found"
    FAILED_CHECKS=$((FAILED_CHECKS + 1))
else
    echo "${GREEN}✓ PASS${NC}: Git installed"
    PASSED_CHECKS=$((PASSED_CHECKS + 1))
fi

echo ""

# ============================================================================
# 2. CODEBASE HEALTH CHECKS
# ============================================================================
echo "${BLUE}2. Codebase Health Verification${NC}"
echo "───────────────────────────────────────────────────────"

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$PROJECT_ROOT"

# Check build success
if swift build &>/dev/null 2>&1; then
    echo "${GREEN}✓ PASS${NC}: Debug build successful"
    PASSED_CHECKS=$((PASSED_CHECKS + 1))
else
    echo "${RED}✗ FAIL${NC}: Debug build failed"
    FAILED_CHECKS=$((FAILED_CHECKS + 1))
fi

# Check release build
if swift build -c release &>/dev/null 2>&1; then
    echo "${GREEN}✓ PASS${NC}: Release build successful"
    PASSED_CHECKS=$((PASSED_CHECKS + 1))
else
    echo "${RED}✗ FAIL${NC}: Release build failed"
    FAILED_CHECKS=$((FAILED_CHECKS + 1))
fi

# Check for compilation warnings/errors
BUILD_OUTPUT=$(swift build 2>&1 | grep -i "warning\|error" || true)
if [ -z "$BUILD_OUTPUT" ]; then
    echo "${GREEN}✓ PASS${NC}: No compilation warnings or errors"
    PASSED_CHECKS=$((PASSED_CHECKS + 1))
else
    echo "${YELLOW}⚠ WARNING${NC}: Build produced output (review manually)"
fi

echo ""

# ============================================================================
# 3. FILE STRUCTURE VERIFICATION
# ============================================================================
echo "${BLUE}3. File Structure Verification${NC}"
echo "───────────────────────────────────────────────────────"

# Check essential files — Resources/Info.plist is the only shipped plist
# (PathChanger/Info.plist was deleted; see validate-xcode-wrapper.py).
REQUIRED_FILES=(
    "Package.swift"
    "Resources/Info.plist"
    "PathChanger/PathChangerApp.swift"
    "Resources/PathChanger.entitlements"
    "Tests/PathChangerTests/PerformanceTests.swift"
)

for file in "${REQUIRED_FILES[@]}"; do
    if [ -f "$PROJECT_ROOT/$file" ]; then
        echo "${GREEN}✓ PASS${NC}: $file exists"
        PASSED_CHECKS=$((PASSED_CHECKS + 1))
    else
        echo "${RED}✗ FAIL${NC}: $file missing"
        FAILED_CHECKS=$((FAILED_CHECKS + 1))
    fi
done

echo ""

# ============================================================================
# 4. ENTITLEMENTS VERIFICATION
# ============================================================================
echo "${BLUE}4. Entitlements Verification${NC}"
echo "───────────────────────────────────────────────────────"

ENTITLEMENTS_FILE="$PROJECT_ROOT/Resources/PathChanger.entitlements"

if ! /usr/bin/plutil -lint "$ENTITLEMENTS_FILE" &>/dev/null; then
    echo "${RED}✗ FAIL${NC}: Entitlements file does not parse"
    FAILED_CHECKS=$((FAILED_CHECKS + 1))
else
    echo "${GREEN}✓ PASS${NC}: Entitlements file parses"
    PASSED_CHECKS=$((PASSED_CHECKS + 1))
fi

# Check for problematic entitlements
if grep -q "<key>get-task-allow</key>" "$ENTITLEMENTS_FILE" 2>/dev/null; then
    echo "${RED}✗ FAIL${NC}: Found get-task-allow entitlement (must be removed for distribution)"
    FAILED_CHECKS=$((FAILED_CHECKS + 1))
else
    echo "${GREEN}✓ PASS${NC}: get-task-allow entitlement not found (correct)"
    PASSED_CHECKS=$((PASSED_CHECKS + 1))
fi

# F-21: the app is deliberately unsandboxed — no app-sandbox master key, no
# inert sandbox category keys, no apple-events automation entitlement.
if grep -q '<key>com\.apple\.security\.app-sandbox' "$ENTITLEMENTS_FILE" 2>/dev/null; then
    echo "${RED}✗ FAIL${NC}: app-sandbox entitlement present (app is deliberately unsandboxed, F-21)"
    FAILED_CHECKS=$((FAILED_CHECKS + 1))
else
    echo "${GREEN}✓ PASS${NC}: no app-sandbox entitlement (unsandboxed contract holds)"
    PASSED_CHECKS=$((PASSED_CHECKS + 1))
fi

if grep -qE '<key>com\.apple\.security\.(network|device|files|personal-information|automation|temporary-exception)\.' "$ENTITLEMENTS_FILE" 2>/dev/null; then
    echo "${RED}✗ FAIL${NC}: inert App Sandbox category keys present without app-sandbox (F-21)"
    FAILED_CHECKS=$((FAILED_CHECKS + 1))
else
    echo "${GREEN}✓ PASS${NC}: no inert sandbox category keys"
    PASSED_CHECKS=$((PASSED_CHECKS + 1))
fi

echo ""

# ============================================================================
# 5. GIT REPOSITORY VERIFICATION
# ============================================================================
echo "${BLUE}5. Git Repository Verification${NC}"
echo "───────────────────────────────────────────────────────"

# Check if in Git repository
if git rev-parse --git-dir > /dev/null 2>&1; then
    echo "${GREEN}✓ PASS${NC}: Inside Git repository"
    PASSED_CHECKS=$((PASSED_CHECKS + 1))

    # Check for uncommitted changes
    if [ -z "$(git status --porcelain)" ]; then
        echo "${GREEN}✓ PASS${NC}: All changes committed"
        PASSED_CHECKS=$((PASSED_CHECKS + 1))
    else
        echo "${YELLOW}⚠ WARNING${NC}: Uncommitted changes detected:"
        git status --porcelain | head -10
    fi

    # Get last commit info
    LAST_COMMIT=$(git log -1 --oneline)
    echo "${GREEN}✓ PASS${NC}: Last commit: $LAST_COMMIT"
    PASSED_CHECKS=$((PASSED_CHECKS + 1))
else
    echo "${RED}✗ FAIL${NC}: Not in Git repository"
    FAILED_CHECKS=$((FAILED_CHECKS + 1))
fi

echo ""

# ============================================================================
# 6. SECURITY CHECKS
# ============================================================================
echo "${BLUE}6. Security Verification${NC}"
echo "───────────────────────────────────────────────────────"

# Check for debug symbols in release build
if swift build -c release 2>&1 | grep -q "DWARF"; then
    echo "${YELLOW}⚠ WARNING${NC}: Debug symbols in release build (expected)"
fi

# Check shipped Info.plist structure (Resources/Info.plist — the only plist
# that ships; PathChanger/Info.plist was deleted).
INFO_PLIST="$PROJECT_ROOT/Resources/Info.plist"
if [ -f "$INFO_PLIST" ]; then
    if plutil -lint "$INFO_PLIST" &>/dev/null; then
        echo "${GREEN}✓ PASS${NC}: Info.plist is valid"
        PASSED_CHECKS=$((PASSED_CHECKS + 1))
    else
        echo "${RED}✗ FAIL${NC}: Info.plist is invalid"
        FAILED_CHECKS=$((FAILED_CHECKS + 1))
    fi
else
    echo "${RED}✗ FAIL${NC}: Resources/Info.plist missing"
    FAILED_CHECKS=$((FAILED_CHECKS + 1))
fi

echo ""

# ============================================================================
# 7. DEPENDENCY VERIFICATION
# ============================================================================
echo "${BLUE}7. Dependency Verification${NC}"
echo "───────────────────────────────────────────────────────"

# Check Package.swift syntax
if swift package describe &>/dev/null; then
    echo "${GREEN}✓ PASS${NC}: Package.swift syntax valid"
    PASSED_CHECKS=$((PASSED_CHECKS + 1))
else
    echo "${RED}✗ FAIL${NC}: Package.swift syntax error"
    FAILED_CHECKS=$((FAILED_CHECKS + 1))
fi

# List dependencies
echo "${BLUE}Dependencies:${NC}"
swift package describe 2>/dev/null | grep -A 100 "dependencies:" || echo "No external dependencies"

echo ""

# ============================================================================
# 8. CERTIFICATE READINESS
# ============================================================================
echo "${BLUE}8. Code Signing Certificate Readiness${NC}"
echo "───────────────────────────────────────────────────────"

# List available Developer ID certificates
DEVELOPER_CERTS=$(security find-identity -v -p codesigning 2>/dev/null | grep "Developer ID Application" || true)

if [ -z "$DEVELOPER_CERTS" ]; then
    echo "${YELLOW}⚠ WARNING${NC}: No Developer ID certificates found"
    echo "  Action: Import your Developer ID certificate via Keychain"
    echo "  Location: https://developer.apple.com/account/resources/certificates"
else
    echo "${GREEN}✓ PASS${NC}: Developer ID certificates found:"
    echo "$DEVELOPER_CERTS" | head -3
    PASSED_CHECKS=$((PASSED_CHECKS + 1))
fi

echo ""

# ============================================================================
# 9. PERFORMANCE BASELINE
# ============================================================================
echo "${BLUE}9. Performance Baseline Check${NC}"
echo "───────────────────────────────────────────────────────"

# Check if performance test file exists
if [ -f "$PROJECT_ROOT/Tests/PathChangerTests/PerformanceTests.swift" ]; then
    echo "${GREEN}✓ PASS${NC}: Performance test suite exists"
    PASSED_CHECKS=$((PASSED_CHECKS + 1))

    # Show test count (grep -c prints 0 and exits 1 on no match — || true keeps
    # the count at a single clean "0").
    TEST_COUNT=$(grep -c "func test" "$PROJECT_ROOT/Tests/PathChangerTests/PerformanceTests.swift" || true)
    echo "  Tests defined: ${TEST_COUNT:-0}"
else
    echo "${RED}✗ FAIL${NC}: Performance test suite missing"
    FAILED_CHECKS=$((FAILED_CHECKS + 1))
fi

echo ""

# ============================================================================
# SUMMARY
# ============================================================================
echo "${BLUE}═══════════════════════════════════════════════════════${NC}"
echo "${BLUE}Verification Summary${NC}"
echo "${BLUE}═══════════════════════════════════════════════════════${NC}"

TOTAL_CHECKS=$((PASSED_CHECKS + FAILED_CHECKS))
if [ "$TOTAL_CHECKS" -eq 0 ]; then
    echo "${RED}✗ No checks ran — script is broken${NC}"
    exit 1
fi
PASS_PERCENTAGE=$((PASSED_CHECKS * 100 / TOTAL_CHECKS))

echo "Checks Passed:  ${GREEN}${PASSED_CHECKS}${NC}/${TOTAL_CHECKS}"
echo "Checks Failed:  ${RED}${FAILED_CHECKS}${NC}/${TOTAL_CHECKS}"
echo "Success Rate:   ${PASS_PERCENTAGE}%"
echo ""

if [ "$FAILED_CHECKS" -eq 0 ]; then
    echo "${GREEN}✓ All critical checks passed - Ready for deployment!${NC}"
    exit 0
else
    echo "${RED}✗ Some checks failed - Please review above and fix issues${NC}"
    exit 1
fi
