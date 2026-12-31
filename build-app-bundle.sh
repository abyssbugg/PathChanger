#!/bin/bash
# Script to build PathChanger.app bundle from Swift Package
#
# Supported paths (F-03 reconciliation):
#   * release-validation.yml and release.yml invoke this script with
#     REQUIRE_PRODUCTION_SIGNING=1 and a Developer ID identity — that is the
#     supported production path.
#   * Local ad-hoc development builds (default "-") remain possible but are
#     NOT publishable artifacts.
#   * build.sh and install.sh are local convenience wrappers; neither is
#     invoked by any release workflow.
#
# Failure contract (fail-closed):
#   * set -euo pipefail — no step may fail silently.
#   * REQUIRE_PRODUCTION_SIGNING=1 rejects empty, ad-hoc ("-"), and any
#     non-"Developer ID Application" signing identity and makes every signing,
#     verification and Sparkle-framework-presence check fatal. Without it the
#     script still exits non-zero on hard errors but tolerates a missing
#     Sparkle.framework for ad-hoc dev builds.

set -euo pipefail

# Colors for output
GREEN='\033[0;32m'
BLUE='\033[0;34m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m' # No Color

# Configuration
APP_NAME="PathChanger"
APP_BUNDLE_NAME="$APP_NAME.app"
ENTITLEMENTS_FILE="Resources/PathChanger.entitlements"
BUILD_CONFIGURATION="${BUILD_CONFIGURATION:-release}"
APP_BUNDLE_BUILD_ROOT="${APP_BUNDLE_BUILD_ROOT:-build}"
REQUIRE_PRODUCTION_SIGNING="${REQUIRE_PRODUCTION_SIGNING-0}"
case "$REQUIRE_PRODUCTION_SIGNING" in
    0|1) ;;
    *)
        echo -e "${RED}ERROR: REQUIRE_PRODUCTION_SIGNING must be 0 or 1 (got '$REQUIRE_PRODUCTION_SIGNING')${NC}" >&2
        exit 1
        ;;
esac
case "$APP_BUNDLE_BUILD_ROOT" in
    ""|"/")
        echo "ERROR: APP_BUNDLE_BUILD_ROOT must be a non-root output directory" >&2
        exit 1
        ;;
esac
if [ -L "$APP_BUNDLE_BUILD_ROOT" ]; then
    echo "ERROR: APP_BUNDLE_BUILD_ROOT must not be a symbolic link" >&2
    exit 1
fi
APP_DIR="$APP_BUNDLE_BUILD_ROOT/$APP_BUNDLE_NAME"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
FRAMEWORKS_DIR="$CONTENTS_DIR/Frameworks"

# Check for signing identity argument
SIGNING_IDENTITY="${1:--}"  # Default to ad-hoc if not specified

# F-03 / PR #42: production signing requirements are enforced, not advisory.
# Under REQUIRE_PRODUCTION_SIGNING=1, reject empty, ad-hoc ("-"), Apple Development,
# Mac Developer, missing/untrusted, or any non-"Developer ID Application:" certificate
# before building.
validate_production_signing_identity() {
    local identity="$1"
    if [ -z "$identity" ] || [ "$identity" = "-" ]; then
        echo -e "${RED}ERROR: REQUIRE_PRODUCTION_SIGNING=1 requires a Developer ID Application signing identity${NC}" >&2
        echo -e "${RED}       (got '${identity:-<empty>}'). Refusing to build an ad-hoc/unsigned bundle for production.${NC}" >&2
        return 1
    fi
    case "$identity" in
        *$'\n'*|*$'\r'*)
            echo -e "${RED}ERROR: REQUIRE_PRODUCTION_SIGNING=1 signing identity must not contain newlines.${NC}" >&2
            return 1
            ;;
    esac

    local is_sha=0
    if [[ "$identity" =~ ^[0-9A-Fa-f]{40}$ ]]; then
        is_sha=1
    else
        case "$identity" in
            "Developer ID Application:"*)
                local suffix="${identity#Developer ID Application:}"
                suffix="${suffix#"${suffix%%[![:space:]]*}"}"
                if [ -z "$suffix" ]; then
                    echo -e "${RED}ERROR: REQUIRE_PRODUCTION_SIGNING=1 requires a full Developer ID Application identity (got '$identity').${NC}" >&2
                    return 1
                fi
                ;;
            *)
                echo -e "${RED}ERROR: REQUIRE_PRODUCTION_SIGNING=1 requires a Developer ID Application signing identity${NC}" >&2
                echo -e "${RED}       (got '$identity'). Local Apple Development or other certificates cannot be used for production builds.${NC}" >&2
                return 1
                ;;
        esac
    fi

    local find_out=""
    if [ -n "${SIGNING_KEYCHAIN_PATH:-}" ]; then
        find_out="$(security find-identity -v -p codesigning "$SIGNING_KEYCHAIN_PATH" 2>/dev/null || true)"
    else
        find_out="$(security find-identity -v -p codesigning 2>/dev/null || true)"
    fi

    if [ "$is_sha" -eq 1 ]; then
        local upper_sha
        upper_sha="$(printf '%s' "$identity" | tr '[:lower:]' '[:upper:]')"
        local matched_line
        matched_line="$(printf '%s\n' "$find_out" | awk -v sha="$upper_sha" '!found && $1 ~ /^[0-9]+\)$/ && toupper($2) == sha { print; found = 1 }')"
        if [ -z "$matched_line" ]; then
            echo -e "${RED}ERROR: REQUIRE_PRODUCTION_SIGNING=1 could not resolve SHA-1 identity '$identity' in keychain.${NC}" >&2
            return 1
        fi
        local cn
        cn="$(printf '%s\n' "$matched_line" | sed -n 's/^[^"]*"\(.*\)"[[:space:]]*$/\1/p')"
        case "$cn" in
            "Developer ID Application:"*)
                local cn_suffix="${cn#Developer ID Application:}"
                cn_suffix="${cn_suffix#"${cn_suffix%%[![:space:]]*}"}"
                if [ -n "$cn_suffix" ]; then
                    return 0
                fi
                ;;
        esac
        echo -e "${RED}ERROR: REQUIRE_PRODUCTION_SIGNING=1 requires a Developer ID Application certificate${NC}" >&2
        echo -e "${RED}       (resolved identity: $matched_line).${NC}" >&2
        return 1
    fi

    # Name-form "Developer ID Application: ..." — verify a valid matching certificate
    # is present in the target keychain before starting swift build.
    local match_count
    match_count="$(printf '%s\n' "$find_out" | awk -v target="$identity" '
        $1 ~ /^[0-9]+\)$/ {
            line = $0
            if (match(line, /".*"[[:space:]]*$/)) {
                cn = substr(line, RSTART + 1, RLENGTH - 1)
                sub(/"[[:space:]]*$/, "", cn)
                if (cn == target || index(cn, target) == 1) {
                    count++
                }
            }
        }
        END { print count + 0 }
    ')"
    if [ "$match_count" -eq 1 ]; then
        return 0
    fi
    if [ "$match_count" -gt 1 ]; then
        echo -e "${RED}ERROR: REQUIRE_PRODUCTION_SIGNING=1 identity '$identity' is ambiguous ($match_count matching certificates); pass a unique full name or 40-hex SHA-1.${NC}" >&2
        return 1
    fi
    echo -e "${RED}ERROR: REQUIRE_PRODUCTION_SIGNING=1 could not find a valid keychain identity matching '$identity'.${NC}" >&2
    return 1
}

# Returns:
#   0 = confirmed anonymous self-signed Code Signing certificate (cryptographically verified)
#   1 = confirmed NOT a local anonymous self-signed Code Signing certificate
#   2 = keychain inspection command failed (caller must abort rather than guessing)
is_local_self_signed_identity() {
    local identity="$1"
    [ -n "$identity" ] && [ "$identity" != "-" ] || return 1
    case "$identity" in
        *$'\n'*|*$'\r'*)
            return 1
            ;;
    esac
    local ident_lower
    ident_lower="$(printf '%s' "$identity" | tr '[:upper:]' '[:lower:]')"
    case "$ident_lower" in
        "apple development"*|"apple distribution"*|"developer id"*|"mac developer"*|"3rd party mac developer"*|"iphone "*)
            return 1
            ;;
    esac

    local find_cmd=(security find-identity -v -p codesigning)
    local cert_cmd=(security find-certificate -a -Z -p)
    if [ -n "${SIGNING_KEYCHAIN_PATH:-}" ]; then
        find_cmd+=("$SIGNING_KEYCHAIN_PATH")
        cert_cmd+=("$SIGNING_KEYCHAIN_PATH")
    fi

    local find_out
    if ! find_out="$("${find_cmd[@]}" 2>/dev/null)"; then
        echo -e "${RED}ERROR: keychain inspection failed while running 'security find-identity'; refusing to guess signing mode.${NC}" >&2
        return 2
    fi
    local matched_rows
    matched_rows="$(TARGET="$identity" awk '
        BEGIN {
            target = ENVIRON["TARGET"]
            target_up = toupper(target)
            is_sha = (target ~ /^[0-9A-Fa-f]{40}$/)
        }
        $1 ~ /^[0-9]+\)$/ {
            sha = toupper($2)
            line = $0
            if (match(line, /"[^"]*"/)) {
                cn = substr(line, RSTART + 1, RLENGTH - 2)
                if ((is_sha && sha == target_up) || (!is_sha && cn == target)) {
                    print sha "\t" cn
                }
            }
        }
    ' <<< "$find_out")"
    local match_count
    match_count="$(awk 'NF { c++ } END { print c + 0 }' <<< "$matched_rows")"
    [ "$match_count" -eq 1 ] || return 1

    local target_sha resolved_cn resolved_cn_lower
    target_sha="$(awk -F'\t' 'NF { print $1; exit }' <<< "$matched_rows")"
    resolved_cn="$(awk -F'\t' 'NF { print $2; exit }' <<< "$matched_rows")"
    resolved_cn_lower="$(printf '%s' "$resolved_cn" | tr '[:upper:]' '[:lower:]')"
    case "$resolved_cn_lower" in
        "apple development"*|"apple distribution"*|"developer id"*|"mac developer"*|"3rd party mac developer"*|"iphone "*|*"@"*)
            return 1
            ;;
    esac

    local certs_out pem
    if ! certs_out="$("${cert_cmd[@]}" 2>/dev/null)"; then
        echo -e "${RED}ERROR: keychain inspection failed while running 'security find-certificate'; refusing to guess signing mode.${NC}" >&2
        return 2
    fi
    pem="$(TARGET_SHA="$target_sha" awk '
        BEGIN { want = toupper(ENVIRON["TARGET_SHA"]); hit = 0; printing = 0; found = 0 }
        found { next }
        /^SHA-1 hash:/ {
            h = $0
            sub(/^SHA-1 hash:[[:space:]]*/, "", h)
            gsub(/[[:space:]]/, "", h)
            hit = (toupper(h) == want)
            printing = 0
            next
        }
        hit && /^-----BEGIN CERTIFICATE-----$/ { printing = 1 }
        printing { print }
        printing && /^-----END CERTIFICATE-----$/ { printing = 0; hit = 0; found = 1 }
    ' <<< "$certs_out")"
    [ -n "$pem" ] || return 1

    # Cryptographically verify self-signature against the cert's own public key, strict CN-only
    # RFC2253 Subject=Issuer=CN=<resolved_cn>, zero email/SAN, and Code Signing X509v3 EKU.
    CERT_PEM="$pem" python3 - "$resolved_cn" <<'PY' || return 1
import os, subprocess, sys, tempfile
from pathlib import Path

expected_cn = sys.argv[1]
pem_bytes = os.environ["CERT_PEM"].encode("utf-8")

def read_tlv(buf: bytes, off: int):
    tag = buf[off]
    b1 = buf[off + 1]
    if b1 < 0x80:
        length, hdr = b1, 2
    else:
        n = b1 & 0x7F
        length = int.from_bytes(buf[off + 2 : off + 2 + n], "big")
        hdr = 2 + n
    return tag, off, off + hdr, off + hdr + length

with tempfile.TemporaryDirectory(prefix="pc-cert-verify-") as d:
    p = Path(d)
    cert_pem = p / "cert.pem"
    cert_der = p / "cert.der"
    pub_pem = p / "pub.pem"
    tbs_der = p / "tbs.der"
    sig_bin = p / "sig.bin"
    cert_pem.write_bytes(pem_bytes)

    def x509(*args: str) -> str:
        return subprocess.check_output(["/usr/bin/openssl", "x509", "-in", str(cert_pem), *args], text=True, stderr=subprocess.DEVNULL)

    try:
        subj = x509("-noout", "-subject", "-nameopt", "RFC2253").split("=", 1)[1].strip()
        iss = x509("-noout", "-issuer", "-nameopt", "RFC2253").split("=", 1)[1].strip()
        email = x509("-noout", "-email").strip()
        exts = x509(
            "-noout", "-text", "-certopt",
            "no_header,no_version,no_serial,no_signame,no_validity,no_subject,no_issuer,no_pubkey,no_sigdump,no_aux",
        )
        full_text = x509("-noout", "-text")
        pub_pem.write_text(x509("-noout", "-pubkey"), encoding="utf-8")
        subprocess.run(["/usr/bin/openssl", "x509", "-in", str(cert_pem), "-outform", "DER", "-out", str(cert_der)], check=True, capture_output=True)
    except Exception:
        sys.exit(1)

    if not subj or subj != f"CN={expected_cn}" or iss != f"CN={expected_cn}":
        sys.exit(1)
    if email or "@" in exts or "emailaddress" in exts.lower() or "subject alternative name" in exts.lower():
        sys.exit(1)

    in_eku = False
    has_codesign_eku = False
    for line in exts.splitlines():
        if line.lstrip().startswith("X509v3 "):
            in_eku = "X509v3 Extended Key Usage:" in line
            continue
        if in_eku:
            for item in line.split(","):
                if item.strip() in ("Code Signing", "1.3.6.1.5.5.7.3.3"):
                    has_codesign_eku = True
            in_eku = False
    if not has_codesign_eku:
        sys.exit(1)

    hash_flag = None
    for line in full_text.splitlines():
        low = line.strip().lower()
        if low.startswith("signature algorithm:"):
            for alg, flag in (("sha256", "-sha256"), ("sha384", "-sha384"), ("sha512", "-sha512"), ("sha1", "-sha1")):
                if alg in low:
                    hash_flag = flag
                    break
            break
    if not hash_flag:
        sys.exit(1)

    try:
        der = cert_der.read_bytes()
        t0, _, c0, e0 = read_tlv(der, 0)
        t1, s1, _, e1 = read_tlv(der, c0)
        t2, _, _, e2 = read_tlv(der, e1)
        t3, _, c3, e3 = read_tlv(der, e2)
        if not (t0 == 0x30 and e0 == len(der) and t1 == 0x30 and t2 == 0x30 and t3 == 0x03 and der[c3] == 0x00 and e3 == e0):
            sys.exit(1)
        tbs_der.write_bytes(der[s1:e1])
        sig_bin.write_bytes(der[c3 + 1 : e3])
        res = subprocess.run(
            ["/usr/bin/openssl", "dgst", hash_flag, "-verify", str(pub_pem), "-signature", str(sig_bin), str(tbs_der)],
            capture_output=True, text=True,
        )
        if res.returncode != 0 or "Verified OK" not in res.stdout:
            sys.exit(1)
    except Exception:
        sys.exit(1)
PY

    LOCAL_SELF_SIGNED_SHA="$target_sha"
    return 0
}

if [ "$REQUIRE_PRODUCTION_SIGNING" = "1" ]; then
    validate_production_signing_identity "$SIGNING_IDENTITY" || exit 1
fi
LOCAL_SELF_SIGNED=0
LOCAL_SELF_SIGNED_SHA=""
if [ "$REQUIRE_PRODUCTION_SIGNING" != "1" ] && [ "$SIGNING_IDENTITY" != "-" ]; then
    SS_RC=0
    is_local_self_signed_identity "$SIGNING_IDENTITY" || SS_RC=$?
    if [ "$SS_RC" -eq 0 ]; then
        LOCAL_SELF_SIGNED=1
    elif [ "$SS_RC" -ne 1 ]; then
        exit 1
    fi
fi

echo -e "${BLUE}============================================${NC}"
echo -e "${BLUE}  PathChanger macOS App Bundle Builder  ${NC}"
echo -e "${BLUE}============================================${NC}"
echo ""

# Display signing mode
if [ "$SIGNING_IDENTITY" = "-" ]; then
    echo -e "${YELLOW}⚠ Building with AD-HOC signing (development only — not publishable)${NC}"
    echo -e "${YELLOW}  For production: REQUIRE_PRODUCTION_SIGNING=1 ./build-app-bundle.sh \"Developer ID Application: Your Name\"${NC}"
    echo ""
else
    echo -e "${GREEN}✓ Building with signing identity: $SIGNING_IDENTITY${NC}"
    if [ "$REQUIRE_PRODUCTION_SIGNING" = "1" ]; then
        echo -e "${GREEN}✓ Production signing enforced${NC}"
    fi
    echo ""
fi

# Step 1: Build the executable
echo -e "${BLUE}Step 1: Building Swift package ($BUILD_CONFIGURATION mode)...${NC}"
swift build -c "$BUILD_CONFIGURATION"
BUILD_BIN_PATH="$(swift build -c "$BUILD_CONFIGURATION" --show-bin-path)"
echo -e "${GREEN}✓ Build complete${NC}"

# Step 2: Create app bundle structure
echo -e "${BLUE}Step 2: Creating app bundle structure...${NC}"
rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR"
mkdir -p "$RESOURCES_DIR"
mkdir -p "$FRAMEWORKS_DIR"
echo -e "${GREEN}✓ Directory structure created${NC}"

# Step 3: Copy executable
echo -e "${BLUE}Step 3: Copying executable...${NC}"
cp "$BUILD_BIN_PATH/$APP_NAME" "$MACOS_DIR/$APP_NAME"
chmod +x "$MACOS_DIR/$APP_NAME"
echo -e "${GREEN}✓ Executable copied${NC}"

# Step 3.1: Add rpath for embedded frameworks
echo -e "${BLUE}Step 3.1: Adding rpath for embedded frameworks...${NC}"
if ! install_name_tool -add_rpath "@executable_path/../Frameworks" "$MACOS_DIR/$APP_NAME" 2>/dev/null; then
    # Already present is acceptable; anything else is not.
    if ! otool -l "$MACOS_DIR/$APP_NAME" | grep -q "@executable_path/../Frameworks"; then
        echo -e "${RED}✗ Failed to add/verify @executable_path/../Frameworks rpath${NC}" >&2
        exit 1
    fi
fi
echo -e "${GREEN}✓ Rpath present${NC}"

# Step 3.5: Copy Sparkle framework (AUDIT-06: deterministic resolution)
echo -e "${BLUE}Step 3.5: Copying Sparkle framework...${NC}"
SPARKLE_FRAMEWORK=""
if [ -d "$BUILD_BIN_PATH/Sparkle.framework" ]; then
    SPARKLE_FRAMEWORK="$BUILD_BIN_PATH/Sparkle.framework"
else
    for candidate in \
        .build/artifacts/*/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework \
        .build/artifacts/*/Sparkle/Sparkle.xcframework/macos-arm64/Sparkle.framework \
        .build/artifacts/*/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework \
        .build/artifacts/*/Sparkle.xcframework/macos-arm64/Sparkle.framework; do
        if [ -d "$candidate" ]; then
            SPARKLE_FRAMEWORK="$candidate"
            break
        fi
    done
fi
if [ -n "$SPARKLE_FRAMEWORK" ] && [ -d "$SPARKLE_FRAMEWORK" ]; then
    cp -R "$SPARKLE_FRAMEWORK" "$FRAMEWORKS_DIR/"
    echo -e "${GREEN}✓ Sparkle framework copied from $SPARKLE_FRAMEWORK${NC}"
else
    if [ "$REQUIRE_PRODUCTION_SIGNING" = "1" ]; then
        echo -e "${RED}✗ Sparkle.framework not found in $BUILD_BIN_PATH or .build/artifacts — cannot produce a production bundle${NC}" >&2
        exit 1
    fi
    echo -e "${YELLOW}⚠ Sparkle.framework not found in $BUILD_BIN_PATH or .build/artifacts (ad-hoc dev build continues)${NC}"
fi

# Step 4: Copy Info.plist
echo -e "${BLUE}Step 4: Copying Info.plist...${NC}"
cp "Resources/Info.plist" "$CONTENTS_DIR/Info.plist"
# Local personal builds (anonymous self-signed or free Apple Development) use the isolated
# prerelease personal-feed appcast so personal updates never mix with the production
# /releases/latest/download/appcast.xml feed. Production builds (REQUIRE_PRODUCTION_SIGNING=1
# / Developer ID Application) keep Resources/Info.plist untouched.
if [ "$REQUIRE_PRODUCTION_SIGNING" != "1" ]; then
    USE_PERSONAL_FEED=0
    if [ "$LOCAL_SELF_SIGNED" = "1" ]; then
        USE_PERSONAL_FEED=1
    else
        case "$SIGNING_IDENTITY" in
            "Apple Development:"*)
                USE_PERSONAL_FEED=1
                ;;
        esac
    fi
    if [ "$USE_PERSONAL_FEED" = "1" ]; then
        /usr/libexec/PlistBuddy -c \
            "Set :SUFeedURL https://github.com/abyssbugg/PathChanger/releases/download/personal-feed/appcast.xml" \
            "$CONTENTS_DIR/Info.plist"
        echo -e "${GREEN}✓ Personal local build pointed at isolated personal-feed appcast${NC}"
    fi
fi
echo -e "${GREEN}✓ Info.plist copied${NC}"

# NOTE (F-21): entitlements are deliberately NOT copied into Contents/Resources.
# They belong in the code signature (CODE_SIGN_ENTITLEMENTS / --entitlements
# below); bundling them as resources was wrong and has been removed.

# Step 5.5: Copy app icon
echo -e "${BLUE}Step 5.5: Copying app icon...${NC}"
if [ -f "Resources/AppIcon.icns" ]; then
    cp "Resources/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"
    echo -e "${GREEN}✓ App icon copied${NC}"
else
    echo -e "${YELLOW}⚠ AppIcon.icns not found in Resources${NC}"
fi

# Step 5.6: Copy persistent location bridge (joystick / multi-spot updates)
echo -e "${BLUE}Step 5.6: Copying location bridge script...${NC}"
if [ -f "scripts/location_bridge.py" ]; then
    cp "scripts/location_bridge.py" "$RESOURCES_DIR/location_bridge.py"
    echo -e "${GREEN}✓ location_bridge.py copied${NC}"
else
    echo -e "${RED}✗ scripts/location_bridge.py not found${NC}" >&2
    exit 1
fi

# P1-2: the managed runtime installer reads this hashed lock; without it the
# app refuses to build its runtime, so a missing lock fails the bundle.
if [ -f "scripts/requirements-location.lock" ]; then
    cp "scripts/requirements-location.lock" "$RESOURCES_DIR/requirements-location.lock"
    echo -e "${GREEN}✓ requirements-location.lock copied${NC}"
else
    echo -e "${RED}✗ scripts/requirements-location.lock not found${NC}"
    exit 1
fi

# Step 5.7: Copy Organic fonts
echo -e "${BLUE}Step 5.7: Copying Organic fonts...${NC}"
mkdir -p "$RESOURCES_DIR/Fonts"
if [ -d "PathChanger/Resources/Fonts" ]; then
    cp PathChanger/Resources/Fonts/*.ttf "$RESOURCES_DIR/Fonts/" 2>/dev/null || true
    cp PathChanger/Resources/Fonts/*.ttf "$RESOURCES_DIR/" 2>/dev/null || true
    echo -e "${GREEN}✓ Fonts copied${NC}"
else
    echo -e "${YELLOW}⚠ Fonts folder not found${NC}"
fi

# Step 5.8: Copy localizations (AUD2-1). The app reads strings from Bundle.main,
# so en.lproj and ja.lproj go into Contents/Resources; a missing or malformed
# table stops the bundle (set -euo pipefail).
echo -e "${BLUE}Step 5.8: Copying localizations...${NC}"
bash scripts/bundle-localizations.sh "$BUILD_BIN_PATH" "$RESOURCES_DIR"
echo -e "${GREEN}✓ en.lproj and ja.lproj copied${NC}"

# Step 6: Create PkgInfo
echo -e "${BLUE}Step 6: Creating PkgInfo...${NC}"
echo -n "APPL????" > "$CONTENTS_DIR/PkgInfo"
echo -e "${GREEN}✓ PkgInfo created${NC}"

# Step 7: Clean extended attributes and resource forks
echo -e "${BLUE}Step 7: Cleaning extended attributes and resource forks...${NC}"
# Remove all extended attributes
xattr -cr "$APP_DIR"
# Remove any .DS_Store files
find "$APP_DIR" -name ".DS_Store" -delete 2>/dev/null || true
# Remove any ._* resource fork files
find "$APP_DIR" -name "._*" -delete 2>/dev/null || true
echo -e "${GREEN}✓ Extended attributes and resource forks cleaned${NC}"

# Step 8: Code sign with entitlements
echo -e "${BLUE}Step 8: Code signing...${NC}"

# F-03: signing commands run WITHOUT `|| true` and without output-filtering
# pipes — a codesign failure must abort the build, not be swallowed.

# Sign frameworks from inside out — Sparkle contains nested XPC services and helper apps.
# AUDIT-06: never pass Apple-deprecated `--deep` to `codesign --sign`; every nested
# production Mach-O/bundle receives `--options runtime --timestamp`.
if [ -d "$FRAMEWORKS_DIR/Sparkle.framework" ]; then
    echo -e "${BLUE}  Signing Sparkle framework components (inside-out)...${NC}"
    SPARKLE_V="$FRAMEWORKS_DIR/Sparkle.framework/Versions/B"
    if [ "$SIGNING_IDENTITY" = "-" ]; then
        # Local ad-hoc builds must not use hardened runtime library validation.
        if [ -d "$SPARKLE_V/XPCServices" ]; then
            for xpc in "$SPARKLE_V/XPCServices"/*.xpc; do
                [ -d "$xpc" ] || continue
                codesign --force --sign - "$xpc"
            done
        fi
        if [ -f "$SPARKLE_V/Autoupdate" ]; then
            codesign --force --sign - "$SPARKLE_V/Autoupdate"
        fi
        if [ -d "$SPARKLE_V/Updater.app" ]; then
            codesign --force --sign - "$SPARKLE_V/Updater.app"
        fi
        codesign --force --sign - "$FRAMEWORKS_DIR/Sparkle.framework"
    elif [ "$REQUIRE_PRODUCTION_SIGNING" != "1" ] && [ "$LOCAL_SELF_SIGNED" = "1" ]; then
        # Local anonymous self-signed builds sign inside-out by exact resolved SHA-1 with
        # --timestamp=none and without --options runtime (self-signed certs have
        # TeamIdentifier=not set, so Hardened Runtime library validation can block loading
        # embedded Sparkle.framework; signing by SHA-1 avoids CN ambiguity/TOCTOU).
        LOCAL_SELF_SIGNED_IDENTITY="${LOCAL_SELF_SIGNED_SHA:-$SIGNING_IDENTITY}"
        SIGNING_KEYCHAIN_ARGS=()
        if [ -n "${SIGNING_KEYCHAIN_PATH:-}" ]; then
            SIGNING_KEYCHAIN_ARGS=(--keychain "$SIGNING_KEYCHAIN_PATH")
        fi
        if [ -d "$SPARKLE_V/XPCServices" ]; then
            for xpc in "$SPARKLE_V/XPCServices"/*.xpc; do
                [ -d "$xpc" ] || continue
                codesign --force --timestamp=none ${SIGNING_KEYCHAIN_ARGS[@]+"${SIGNING_KEYCHAIN_ARGS[@]}"} --sign "$LOCAL_SELF_SIGNED_IDENTITY" "$xpc"
            done
        fi
        if [ -f "$SPARKLE_V/Autoupdate" ]; then
            codesign --force --timestamp=none ${SIGNING_KEYCHAIN_ARGS[@]+"${SIGNING_KEYCHAIN_ARGS[@]}"} --sign "$LOCAL_SELF_SIGNED_IDENTITY" "$SPARKLE_V/Autoupdate"
        fi
        if [ -d "$SPARKLE_V/Updater.app" ]; then
            codesign --force --timestamp=none ${SIGNING_KEYCHAIN_ARGS[@]+"${SIGNING_KEYCHAIN_ARGS[@]}"} --sign "$LOCAL_SELF_SIGNED_IDENTITY" "$SPARKLE_V/Updater.app"
        fi
        codesign --force --timestamp=none ${SIGNING_KEYCHAIN_ARGS[@]+"${SIGNING_KEYCHAIN_ARGS[@]}"} --sign "$LOCAL_SELF_SIGNED_IDENTITY" "$FRAMEWORKS_DIR/Sparkle.framework"
    else
        SIGNING_KEYCHAIN_ARGS=()
        if [ -n "${SIGNING_KEYCHAIN_PATH:-}" ]; then
            SIGNING_KEYCHAIN_ARGS=(--keychain "$SIGNING_KEYCHAIN_PATH")
        fi
        if [ -d "$SPARKLE_V/XPCServices" ]; then
            for xpc in "$SPARKLE_V/XPCServices"/*.xpc; do
                [ -d "$xpc" ] || continue
                codesign --force --options runtime --timestamp ${SIGNING_KEYCHAIN_ARGS[@]+"${SIGNING_KEYCHAIN_ARGS[@]}"} --sign "$SIGNING_IDENTITY" "$xpc"
            done
        fi
        if [ -f "$SPARKLE_V/Autoupdate" ]; then
            codesign --force --options runtime --timestamp ${SIGNING_KEYCHAIN_ARGS[@]+"${SIGNING_KEYCHAIN_ARGS[@]}"} --sign "$SIGNING_IDENTITY" "$SPARKLE_V/Autoupdate"
        fi
        if [ -d "$SPARKLE_V/Updater.app" ]; then
            codesign --force --options runtime --timestamp ${SIGNING_KEYCHAIN_ARGS[@]+"${SIGNING_KEYCHAIN_ARGS[@]}"} --sign "$SIGNING_IDENTITY" "$SPARKLE_V/Updater.app"
        fi
        codesign --force --options runtime --timestamp ${SIGNING_KEYCHAIN_ARGS[@]+"${SIGNING_KEYCHAIN_ARGS[@]}"} --sign "$SIGNING_IDENTITY" "$FRAMEWORKS_DIR/Sparkle.framework"
    fi
fi

if [ ! -f "$ENTITLEMENTS_FILE" ] && { [ "$REQUIRE_PRODUCTION_SIGNING" = "1" ] || [ "$SIGNING_IDENTITY" != "-" ]; }; then
    echo -e "${RED}✗ Entitlements file not found at $ENTITLEMENTS_FILE — refusing production sign without entitlements${NC}" >&2
    exit 1
fi

if [ -f "$ENTITLEMENTS_FILE" ]; then
    if [ "$SIGNING_IDENTITY" = "-" ]; then
        # Ad-hoc signing with entitlements
        codesign --force --sign - \
            --entitlements "$ENTITLEMENTS_FILE" \
            "$APP_DIR"
        echo -e "${GREEN}✓ Code signed (ad-hoc with entitlements)${NC}"
    elif [ "$REQUIRE_PRODUCTION_SIGNING" != "1" ] && [ "$LOCAL_SELF_SIGNED" = "1" ]; then
        # Local anonymous self-signed build (inside-out by exact SHA-1, no --deep, no --options runtime)
        LOCAL_SELF_SIGNED_IDENTITY="${LOCAL_SELF_SIGNED_SHA:-$SIGNING_IDENTITY}"
        SIGNING_KEYCHAIN_ARGS=()
        if [ -n "${SIGNING_KEYCHAIN_PATH:-}" ]; then
            SIGNING_KEYCHAIN_ARGS=(--keychain "$SIGNING_KEYCHAIN_PATH")
        fi
        codesign --force --sign "$LOCAL_SELF_SIGNED_IDENTITY" \
            ${SIGNING_KEYCHAIN_ARGS[@]+"${SIGNING_KEYCHAIN_ARGS[@]}"} \
            --entitlements "$ENTITLEMENTS_FILE" \
            --timestamp=none \
            "$APP_DIR"
        echo -e "${GREEN}✓ Code signed with local self-signed identity (inside-out, persistent cert DR)${NC}"
    else
        # Developer ID signing with entitlements and hardened runtime (inside-out, no --deep)
        SIGNING_KEYCHAIN_ARGS=()
        if [ -n "${SIGNING_KEYCHAIN_PATH:-}" ]; then
            SIGNING_KEYCHAIN_ARGS=(--keychain "$SIGNING_KEYCHAIN_PATH")
        fi
        codesign --force --sign "$SIGNING_IDENTITY" \
            ${SIGNING_KEYCHAIN_ARGS[@]+"${SIGNING_KEYCHAIN_ARGS[@]}"} \
            --entitlements "$ENTITLEMENTS_FILE" \
            --options runtime \
            --timestamp \
            "$APP_DIR"
        echo -e "${GREEN}✓ Code signed with signing identity and hardened runtime${NC}"
    fi
else
    codesign --force --sign - "$APP_DIR"
    echo -e "${GREEN}✓ Code signed (ad-hoc without entitlements)${NC}"
fi

# Step 9: Verify signature — FATAL on failure (previously printed red but exited 0)
echo -e "${BLUE}Step 9: Verifying signature...${NC}"
codesign --verify --deep --strict --verbose=2 "$APP_DIR"
echo -e "${GREEN}✓ Signature verified${NC}"

# Step 10: Check entitlements (informational display only)
echo -e "${BLUE}Step 10: Checking entitlements...${NC}"
codesign -d --entitlements - "$APP_DIR" 2>/dev/null | head -20 || true
echo -e "${GREEN}✓ Entitlements check complete${NC}"

# Step 11: Summary
echo ""
echo -e "${GREEN}============================================${NC}"
echo -e "${GREEN}✓ App bundle created successfully!${NC}"
echo -e "${GREEN}============================================${NC}"
echo ""
case "$APP_DIR" in
    /*) APP_DISPLAY_PATH="$APP_DIR" ;;
    *) APP_DISPLAY_PATH="$(pwd)/$APP_DIR" ;;
esac
echo -e "Location: ${BLUE}$APP_DISPLAY_PATH${NC}"
echo -e "Size:     ${BLUE}$(du -sh "$APP_DIR" | cut -f1)${NC}"
echo -e "Signing:  ${BLUE}$SIGNING_IDENTITY${NC}"
echo ""

# Production instructions
if [ "$SIGNING_IDENTITY" = "-" ]; then
    echo -e "${YELLOW}FOR PRODUCTION DISTRIBUTION:${NC}"
    echo -e "1. Get an Apple Developer ID certificate"
    echo -e "2. Run: REQUIRE_PRODUCTION_SIGNING=1 ./build-app-bundle.sh \"Developer ID Application: Your Name (TEAM_ID)\""
    echo -e "3. Notarize: xcrun notarytool submit $APP_DIR --apple-id YOUR_EMAIL --team-id TEAM_ID"
    echo -e "4. Staple: xcrun stapler staple $APP_DIR"
    echo ""
fi

echo -e "To install explicitly: ${BLUE}./install.sh${NC}"
echo ""
