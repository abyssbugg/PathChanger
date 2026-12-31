#!/bin/bash
#
# PathChanger Installation Script (LOCAL convenience only)
#
# F-03: this script is NOT used by any release workflow — production artifacts
# come from .github/workflows/release.yml / release-validation.yml. It remains
# as a local helper that builds a locally signed (or ad-hoc) bundle and installs
# it to /Applications.
#
# Safety contract:
#   * The new bundle is built and verified BEFORE anything under /Applications
#     is touched — a failed build leaves the installed app untouched.
#   * The existing /Applications/PathChanger.app is moved aside to a backup
#     first; the new bundle is moved into place; on any post-swap failure the
#     backup is restored. The old app is never deleted up front.
#

set -euo pipefail

echo "=================================="
echo "PathChanger Installer (local/dev)"
echo "=================================="

# Get script directory
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

TARGET="/Applications/PathChanger.app"
BACKUP="/Applications/.PathChanger.app.install-backup"
STAGED="build/PathChanger.app"

echo ""
if [ -n "${1:-}" ] && [ "${1:-}" != "-" ]; then
    echo "[1/5] Building bundle (signing: $1)..."
else
    echo "[1/5] Building bundle (ad-hoc, local use only)..."
fi
./build-app-bundle.sh "$@"

if [ ! -d "$STAGED" ]; then
    echo "ERROR: Build failed — $STAGED missing. Installed app left untouched."
    exit 1
fi

echo ""
echo "[2/5] Verifying staged bundle..."
codesign --verify --deep --strict "$STAGED"
# Sanity: expected layout exists.
for p in "Contents/MacOS/PathChanger" "Contents/Info.plist"; do
    [ -e "$STAGED/$p" ] || { echo "ERROR: staged bundle missing $p"; exit 1; }
done
echo "      Staged bundle verified."

# Step 3: Move existing install aside (never rm -rf first — F-03).
echo ""
echo "[3/5] Moving existing install aside..."
if [ -d "$TARGET" ]; then
    rm -rf "$BACKUP"
    mv "$TARGET" "$BACKUP"
    echo "      Backed up: $TARGET -> $BACKUP"
else
    echo "      No existing install at $TARGET"
fi

# Step 4: Move staged bundle into place; roll back on failure.
echo ""
echo "[4/5] Installing to /Applications..."
if ! mv "$STAGED" "$TARGET"; then
    echo "ERROR: install move failed — restoring backup."
    [ -d "$BACKUP" ] && mv "$BACKUP" "$TARGET" || true
    exit 1
fi

# Post-swap verification: if the installed copy is broken, restore.
if ! codesign --verify --deep --strict "$TARGET" 2>/dev/null; then
    echo "ERROR: installed bundle failed verification — restoring backup."
    rm -rf "$TARGET"
    [ -d "$BACKUP" ] && mv "$BACKUP" "$TARGET" || true
    exit 1
fi
if [ -d "$BACKUP" ]; then
    rm -rf "$BACKUP"
    echo "      Previous version removed after successful verification."
fi
echo "      Installed!"

# Step 5: Report bundle locations.
echo ""
echo "[5/5] Checking for stray copies..."
FOUND=$(find /Applications "$SCRIPT_DIR" -name "PathChanger.app" -type d 2>/dev/null | wc -l | tr -d ' ')
if [ "$FOUND" -eq "1" ]; then
    echo "      One PathChanger.app installed."
else
    echo "      Note: found $FOUND PathChanger.app copies (Spotlight may show more; manual cleanup may be needed)."
fi

echo ""
echo "=================================="
echo "SUCCESS! PathChanger installed."
echo "=================================="
echo ""
echo "Open from Spotlight: Cmd+Space -> 'PathChanger'"
echo ""
if [ -n "${1:-}" ] && [ "${1:-}" != "-" ]; then
    echo "To update with the same identity: ./install.sh \"$1\""
else
    echo "To update: ./install.sh"
fi
echo ""
