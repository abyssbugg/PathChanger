#!/bin/bash
# AUD2-1: copy the compiled localizations into the app bundle.
#
# The app reads every string through Bundle.main (NSLocalizedString), so the
# tables must sit in Contents/Resources/<lang>.lproj, where the Xcode wrapper
# puts them. SwiftPM compiles PathChanger/Resources/<lang>.lproj into the
# PathChanger_PathChanger.bundle resource bundle; this copies them from there.
#
# Fails closed: every table must exist and pass `plutil -lint` before anything
# is copied, so a bundle never ships with one language missing.
#
# Usage: scripts/bundle-localizations.sh <swiftpm-bin-path> <app-resources-dir>
set -euo pipefail

if [ "$#" -ne 2 ]; then
    echo "usage: $0 <swiftpm-bin-path> <app-resources-dir>" >&2
    exit 2
fi

BIN_PATH="$1"
RESOURCES_DIR="$2"
RESOURCE_BUNDLE="$BIN_PATH/PathChanger_PathChanger.bundle"
LANGUAGES=(en ja)

if [ ! -d "$RESOURCES_DIR" ]; then
    echo "ERROR: app resources directory not found: $RESOURCES_DIR" >&2
    exit 1
fi

SOURCES=()
for language in "${LANGUAGES[@]}"; do
    source_dir=""
    for candidate in "$RESOURCE_BUNDLE/$language.lproj" "$RESOURCE_BUNDLE/Contents/Resources/$language.lproj"; do
        if [ -f "$candidate/Localizable.strings" ]; then
            source_dir="$candidate"
            break
        fi
    done
    if [ -z "$source_dir" ]; then
        echo "ERROR: $language.lproj/Localizable.strings not found in $RESOURCE_BUNDLE" >&2
        exit 1
    fi
    if ! /usr/bin/plutil -lint -s "$source_dir/Localizable.strings" >&2; then
        echo "ERROR: $language.lproj/Localizable.strings failed plutil -lint" >&2
        exit 1
    fi
    SOURCES+=("$source_dir")
done

for index in "${!LANGUAGES[@]}"; do
    language="${LANGUAGES[$index]}"
    destination="$RESOURCES_DIR/$language.lproj"
    rm -rf "$destination"
    mkdir -p "$destination"
    cp -R "${SOURCES[$index]}/." "$destination/"
    if ! cmp -s "${SOURCES[$index]}/Localizable.strings" "$destination/Localizable.strings"; then
        echo "ERROR: $language.lproj/Localizable.strings did not copy intact" >&2
        exit 1
    fi
    echo "copied $language.lproj"
done
