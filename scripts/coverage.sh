#!/bin/bash
# Coverage Report Generator for PathChanger
# Usage: ./scripts/coverage.sh [--html] [--json] [--threshold N]
#
# F-22 fixes: set -euo pipefail (was bare `set -e`, which let `swift test`
# failures hide behind `| tee`), llvm-cov invocations no longer swallow
# failures with `|| true`, threshold is validated numeric, and coverage
# percentage extraction reads the first percentage column on the TOTAL line
# instead of a hardcoded field index.

set -euo pipefail
cd "$(dirname "$0")/.."

# Default settings
OUTPUT_DIR=".build/coverage"
THRESHOLD=0  # Default: no threshold enforcement

# Parse arguments
GENERATE_HTML=false
GENERATE_JSON=false

while [[ $# -gt 0 ]]; do
    case $1 in
        --html)
            GENERATE_HTML=true
            shift
            ;;
        --json)
            GENERATE_JSON=true
            shift
            ;;
        --threshold)
            if [[ $# -lt 2 ]]; then
                echo "Error: --threshold requires a numeric argument" >&2
                exit 1
            fi
            THRESHOLD="$2"
            if [[ ! "$THRESHOLD" =~ ^[0-9]+$ ]]; then
                echo "Error: --threshold must be a non-negative integer, got '$THRESHOLD'" >&2
                exit 1
            fi
            shift 2
            ;;
        *)
            echo "Unknown option: $1"
            echo "Usage: $0 [--html] [--json] [--threshold N]"
            exit 1
            ;;
    esac
done

echo "=================================================="
echo "PathChanger Test Coverage Report"
echo "=================================================="
echo ""

# Clean previous coverage data
rm -rf "$OUTPUT_DIR" 2>/dev/null || true
mkdir -p "$OUTPUT_DIR"

# Run tests with coverage enabled. pipefail makes a `swift test` failure
# propagate through `tee` — previously the pipeline's exit status was tee's,
# so a failing suite still produced a "coverage report".
echo "Running tests with code coverage..."
swift test --enable-code-coverage 2>&1 | tee "$OUTPUT_DIR/test-output.log"

# Find the profdata file
PROFDATA=$(find .build -name "default.profdata" -type f 2>/dev/null | head -1)
if [ -z "$PROFDATA" ]; then
    echo "Error: Could not find coverage data. Tests may have failed."
    exit 1
fi

# Find the test binary
TEST_BINARY=$(find .build -name "PathChangerPackageTests" -type f -perm +111 2>/dev/null | head -1)
if [ -z "$TEST_BINARY" ]; then
    # Try alternate path
    TEST_BINARY=".build/debug/PathChangerPackageTests.xctest/Contents/MacOS/PathChangerPackageTests"
fi

if [ ! -f "$TEST_BINARY" ]; then
    echo "Error: Could not find test binary."
    exit 1
fi

echo ""
echo "Generating coverage report..."
echo ""

# Generate text summary — failure is fatal, not `|| true`.
echo "=== Coverage Summary ===" > "$OUTPUT_DIR/summary.txt"
xcrun llvm-cov report "$TEST_BINARY" -instr-profile="$PROFDATA" \
    -ignore-filename-regex="Tests/|.build/" >> "$OUTPUT_DIR/summary.txt"

# Sanity: a summary with no TOTAL line means llvm-cov produced nothing usable.
if ! grep -q "^TOTAL" "$OUTPUT_DIR/summary.txt"; then
    echo "Error: llvm-cov report produced no TOTAL line; coverage data unusable."
    exit 1
fi

cat "$OUTPUT_DIR/summary.txt"

# Generate LCOV format — failure is fatal.
echo ""
echo "Generating LCOV format..."
xcrun llvm-cov export "$TEST_BINARY" \
    -instr-profile="$PROFDATA" \
    -format=lcov \
    -ignore-filename-regex="Tests/|.build/" \
    > "$OUTPUT_DIR/coverage.lcov"
if [ ! -s "$OUTPUT_DIR/coverage.lcov" ]; then
    echo "Error: llvm-cov export produced an empty LCOV file."
    exit 1
fi

# Generate JSON if requested
if [ "$GENERATE_JSON" = true ]; then
    echo "Generating JSON format..."
    xcrun llvm-cov export "$TEST_BINARY" \
        -instr-profile="$PROFDATA" \
        -format=text \
        -ignore-filename-regex="Tests/|.build/" \
        > "$OUTPUT_DIR/coverage.json"
fi

# Generate HTML if requested
if [ "$GENERATE_HTML" = true ]; then
    echo "Generating HTML report..."
    xcrun llvm-cov show "$TEST_BINARY" \
        -instr-profile="$PROFDATA" \
        -format=html \
        -output-dir="$OUTPUT_DIR/html" \
        -ignore-filename-regex="Tests/|.build/"
    echo "HTML report: $OUTPUT_DIR/html/index.html"
fi

# Extract coverage percentage: first percentage field on the TOTAL line
# (the regions cover column — same column the previous hardcoded $4 read,
# but robust to filename/column-count drift).
COVERAGE_LINE=$(grep "^TOTAL" "$OUTPUT_DIR/summary.txt" 2>/dev/null | head -1 || true)
COVERAGE_PCT=""
if [ -n "$COVERAGE_LINE" ]; then
    COVERAGE_PCT=$(echo "$COVERAGE_LINE" | awk '{for(i=1;i<=NF;i++) if($i ~ /^[0-9]+(\.[0-9]+)?%$/) {gsub(/%/,"",$i); print $i; exit}}')
fi
if [ -n "$COVERAGE_PCT" ]; then
    echo ""
    echo "=== Total Coverage: ${COVERAGE_PCT}% ==="

    # Check threshold
    if [ "$THRESHOLD" -gt 0 ]; then
        COVERAGE_INT=${COVERAGE_PCT%.*}
        if [ "$COVERAGE_INT" -lt "$THRESHOLD" ]; then
            echo ""
            echo "ERROR: Coverage ${COVERAGE_PCT}% is below threshold ${THRESHOLD}%"
            exit 1
        else
            echo "PASS: Coverage meets threshold of ${THRESHOLD}%"
        fi
    fi
else
    echo ""
    echo "WARNING: could not extract a TOTAL coverage percentage from summary.txt"
fi

echo ""
echo "Coverage reports generated in: $OUTPUT_DIR/"
echo "  - summary.txt: Text summary"
echo "  - coverage.lcov: LCOV format (for CI integration)"
if [ "$GENERATE_HTML" = true ]; then
    echo "  - html/: Interactive HTML report"
fi
if [ "$GENERATE_JSON" = true ]; then
    echo "  - coverage.json: JSON format"
fi
echo ""
echo "Done!"
