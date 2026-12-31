#!/bin/bash
# Owner-only local Sparkle update publisher for anonymous self-signed local builds.
#
# PURPOSE:
#   Publishes a Sparkle-signed DMG + appcast.xml to an isolated GitHub PRERELEASE
#   channel so the owner's Mac (running PathChanger signed with the SAME anonymous
#   local self-signed Code Signing certificate) can update in-place via "Check for
#   Updates…" without manual rebuilds, without leaking personal Apple ID/email
#   metadata in public GitHub Release binaries, and WITHOUT ever exposing un-notarized
#   builds to public users on the production /releases/latest/download/appcast.xml feed.
#
# ISOLATED CHANNEL DESIGN:
#   * build-app-bundle.sh automatically sets SUFeedURL on non-production local
#     self-signed (and Apple Development) bundles to:
#       https://github.com/abyssbugg/PathChanger/releases/download/personal-feed/appcast.xml
#   * Production builds (REQUIRE_PRODUCTION_SIGNING=1 / Developer ID Application)
#     keep Resources/Info.plist untouched (/releases/latest/download/appcast.xml).
#   * This script requires the fixed, non-identifying anonymous self-signed Code Signing
#     certificate "PathChanger Local Signing" (created via ./scripts/setup-local-signing-cert.sh),
#     refuses Apple Development / Developer ID / email-bearing / arbitrary user-named
#     certificates so personal metadata cannot leak into public prerelease assets or banners,
#     publishes immutable versioned assets to tag v<VERSION>-personal.<BUILD> marked
#     --prerelease (never /releases/latest), and updates the dedicated --prerelease
#     "personal-feed" release with appcast.xml.
#   * MIGRATION: Because Sparkle verifies code-signing continuity against the currently
#     installed app, perform a one-time local reinstall with "PathChanger Local Signing"
#     (./install.sh "PathChanger Local Signing") to replace any previous ad-hoc or Apple
#     Development install before checking for self-signed updates in-app.
#   * .github/workflows/release.yml skips prereleases, -personal tags, and personal-feed;
#     check_sparkle_build.py separates --channel production and --channel personal sequences.
#
# BOUNDARIES (fail-closed):
#   * NOT for public distribution: self-signed builds are un-notarized and fail
#     Gatekeeper on other Macs.
#   * Refuses to run if REQUIRE_PRODUCTION_SIGNING is set to anything other than 0 (including empty).
#   * Agent-prohibited (CLAUDE.md §10): coding agents never execute this script.
#
# USAGE:
#   ./scripts/publish-personal-update.sh --dry-run [--first-release]
#   ./scripts/publish-personal-update.sh [--first-release] [--identity "PathChanger Local Signing"]
#
# OPTIONS:
#   --dry-run                Build, sign, verify CryptoKit Ed25519 + appcast, stop before gh release.
#   --first-release          Pass --allow-first-release to check_sparkle_build.py (first personal release).
#   --identity NAME          Explicit anonymous self-signed Code Signing CN (default: "PathChanger Local Signing").
#   --tag vX.Y.Z-personal.B  Explicit personal tag (must match Info.plist version and build).
#   --ed-key-file PATH       Optional Sparkle private key file (default: login Keychain Ed25519 key).
#   --notes-file PATH        Optional extra release notes appended below the personal-build banner.
#   --output-dir DIR         Optional directory to copy verified DMG + appcast.xml into.
#   --allow-dirty            Allow publishing from a dirty working tree (off by default).
#   -h, --help               Print this help message and exit 0.

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
BLUE='\033[0;34m'
YELLOW='\033[1;33m'
NC='\033[0m'

REPO="abyssbugg/PathChanger"
DEFAULT_IDENTITY="PathChanger Local Signing"
PERSONAL_FEED_TAG="personal-feed"
PERSONAL_FEED_URL="https://github.com/${REPO}/releases/download/${PERSONAL_FEED_TAG}/appcast.xml"
SPARKLE_VERSION="2.10.1"
SPARKLE_SHA256="1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27"

usage() {
    sed -n '2,47p' "$0" | sed 's/^# \{0,1\}//'
}

# Refuse any set REQUIRE_PRODUCTION_SIGNING other than "0" (including empty ""):
# personal self-signed updates can never masquerade as notarized Developer ID releases,
# and build-app-bundle.sh rejects empty REQUIRE_PRODUCTION_SIGNING fail-closed.
if [ "${REQUIRE_PRODUCTION_SIGNING+set}" = "set" ] && [ "${REQUIRE_PRODUCTION_SIGNING}" != "0" ]; then
    echo -e "${RED}ERROR: REQUIRE_PRODUCTION_SIGNING='${REQUIRE_PRODUCTION_SIGNING}' is forbidden for publish-personal-update.sh.${NC}" >&2
    echo -e "${RED}       Use .github/workflows/release.yml with a paid Developer ID Application certificate for production releases.${NC}" >&2
    exit 1
fi

CALLER_PWD="$(pwd)"
resolve_caller_path() {
    local path="$1"
    case "$path" in
        /*) printf '%s\n' "$path" ;;
        *) printf '%s/%s\n' "$CALLER_PWD" "$path" ;;
    esac
}

DRY_RUN=0
FIRST_RELEASE=0
ALLOW_DIRTY=0
EXPLICIT_IDENTITY=""
TAG=""
ED_KEY_FILE=""
NOTES_FILE=""
OUTPUT_DIR=""

ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
    case "$1" in
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --first-release)
            FIRST_RELEASE=1
            shift
            ;;
        --allow-dirty)
            ALLOW_DIRTY=1
            shift
            ;;
        --identity)
            [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "ERROR: --identity requires a non-empty value" >&2; exit 1; }
            EXPLICIT_IDENTITY="$2"
            shift 2
            ;;
        --tag)
            [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "ERROR: --tag requires a non-empty value" >&2; exit 1; }
            TAG="$2"
            shift 2
            ;;
        --ed-key-file)
            [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "ERROR: --ed-key-file requires a non-empty value" >&2; exit 1; }
            ED_KEY_FILE="$(resolve_caller_path "$2")"
            shift 2
            ;;
        --notes-file)
            [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "ERROR: --notes-file requires a non-empty value" >&2; exit 1; }
            NOTES_FILE="$(resolve_caller_path "$2")"
            shift 2
            ;;
        --output-dir)
            [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "ERROR: --output-dir requires a non-empty value" >&2; exit 1; }
            OUTPUT_DIR="$(resolve_caller_path "$2")"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "ERROR: unknown argument: $1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

resolve_personal_signing_identity() {
    local requested="$1"
    local target="${requested:-$DEFAULT_IDENTITY}"

    case "$target" in
        *$'\n'*|*$'\r'*)
            echo -e "${RED}ERROR: signing identity must not contain newlines.${NC}" >&2
            return 1
            ;;
        "-")
            echo -e "${RED}ERROR: ad-hoc '-' is forbidden; personal updates require the fixed anonymous self-signed Code Signing certificate '${DEFAULT_IDENTITY}'.${NC}" >&2
            return 1
            ;;
    esac
    local target_lower
    target_lower="$(printf '%s' "$target" | tr '[:upper:]' '[:lower:]')"
    case "$target_lower" in
        "apple development"*|"apple distribution"*|"developer id"*|"mac developer"*|"3rd party mac developer"*|"iphone "*)
            echo -e "${RED}ERROR: personal updates require an anonymous self-signed Code Signing certificate ('${DEFAULT_IDENTITY}'), not Apple-issued '${target}' (which embeds Apple ID / personal metadata).${NC}" >&2
            echo -e "${RED}       Create it with: ./scripts/setup-local-signing-cert.sh${NC}" >&2
            return 1
            ;;
        *"@"*)
            echo -e "${RED}ERROR: signing identity must not contain an email address ('@'); refusing to publish personal metadata.${NC}" >&2
            return 1
            ;;
    esac
    if [ -z "${target//[[:space:]]/}" ]; then
        echo -e "${RED}ERROR: signing identity must not be blank.${NC}" >&2
        return 1
    fi
    if [ "$target" != "$DEFAULT_IDENTITY" ]; then
        echo -e "${RED}ERROR: personal prereleases require the fixed non-identifying CN '${DEFAULT_IDENTITY}' (got '${target}') so caller-supplied names cannot leak into public release metadata.${NC}" >&2
        return 1
    fi

    local find_out
    if ! find_out="$(security find-identity -v -p codesigning 2>/dev/null)"; then
        echo -e "${RED}ERROR: failed to query login keychain identities via 'security find-identity'.${NC}" >&2
        return 1
    fi
    local matched_shas
    matched_shas="$(TARGET="$target" awk '
        BEGIN { target = ENVIRON["TARGET"] }
        $1 ~ /^[0-9]+\)$/ {
            sha = toupper($2)
            line = $0
            if (match(line, /"[^"]*"/)) {
                cn = substr(line, RSTART + 1, RLENGTH - 2)
                if (cn == target) {
                    print sha
                }
            }
        }
    ' <<< "$find_out")"
    local match_count
    match_count="$(awk 'NF { c++ } END { print c + 0 }' <<< "$matched_shas")"
    if [ "$match_count" -ne 1 ]; then
        echo -e "${RED}ERROR: could not find a unique valid keychain identity matching '${target}' (found ${match_count}).${NC}" >&2
        if [ "$match_count" -eq 0 ]; then
            echo -e "${RED}       Create '${DEFAULT_IDENTITY}' with: ./scripts/setup-local-signing-cert.sh${NC}" >&2
        fi
        return 1
    fi

    local target_sha certs_out cert_pem
    target_sha="$(awk 'NF { print; exit }' <<< "$matched_shas")"
    if ! certs_out="$(security find-certificate -a -Z -p 2>/dev/null)"; then
        echo -e "${RED}ERROR: failed to read keychain certificates via 'security find-certificate'.${NC}" >&2
        return 1
    fi
    cert_pem="$(TARGET_SHA="$target_sha" awk '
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
    if [ -z "$cert_pem" ]; then
        echo -e "${RED}ERROR: could not inspect X.509 certificate for '${target}' (${target_sha}).${NC}" >&2
        return 1
    fi

    # Cryptographically verify self-signature against the cert's own public key, strict CN-only
    # RFC2253 Subject=Issuer=CN=<target>, zero email/SAN/Apple metadata, and Code Signing EKU.
    CERT_PEM="$cert_pem" python3 - "$target" <<'PY' || return 1
import os, subprocess, sys, tempfile
from pathlib import Path

target = sys.argv[1]
pem_bytes = os.environ["CERT_PEM"].encode("utf-8")

def fail(msg: str) -> None:
    sys.stderr.write(f"ERROR: {msg}\n")
    sys.exit(1)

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

with tempfile.TemporaryDirectory(prefix="pc-pub-cert-verify-") as d:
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
        fail(f"failed to parse X.509 certificate for '{target}'.")

    if not subj or subj != iss:
        fail(f"certificate '{target}' is not self-signed (subject != issuer).")
    low_meta = (subj + "\n" + exts).lower()
    if email or any(tok in low_meta for tok in ("@", "emailaddress", "subject alternative name", "apple development", "apple distribution", "developer id", "3rd party mac developer", "apple worldwide developer relations", "apple inc.")):
        fail(f"certificate '{target}' contains email, SAN, or Apple-issued metadata; refusing to publish personal data.")
    if subj != f"CN={target}":
        fail(f"certificate '{target}' has unexpected Subject DN attributes ('{subj}'); expected strictly 'CN={target}' with no personal O/OU/L/ST/C/email fields.")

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
        fail(f"certificate '{target}' lacks X509v3 Extended Key Usage Code Signing.")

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
        fail(f"certificate '{target}' uses an unsupported signature algorithm.")

    try:
        der = cert_der.read_bytes()
        t0, _, c0, e0 = read_tlv(der, 0)
        t1, s1, _, e1 = read_tlv(der, c0)
        t2, _, _, e2 = read_tlv(der, e1)
        t3, _, c3, e3 = read_tlv(der, e2)
        if not (t0 == 0x30 and e0 == len(der) and t1 == 0x30 and t2 == 0x30 and t3 == 0x03 and der[c3] == 0x00 and e3 == e0):
            fail(f"certificate '{target}' has malformed DER structure.")
        tbs_der.write_bytes(der[s1:e1])
        sig_bin.write_bytes(der[c3 + 1 : e3])
        res = subprocess.run(
            ["/usr/bin/openssl", "dgst", hash_flag, "-verify", str(pub_pem), "-signature", str(sig_bin), str(tbs_der)],
            capture_output=True, text=True,
        )
        if res.returncode != 0 or "Verified OK" not in res.stdout:
            fail(f"certificate '{target}' failed cryptographic self-signature verification (not signed by its own key).")
    except SystemExit:
        raise
    except Exception:
        fail(f"certificate '{target}' failed cryptographic self-signature verification.")
PY

    printf '%s\t%s\n' "$target" "$target_sha"
}

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SCRIPT_ABS="${SCRIPT_DIR}/$(basename "$0")"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# Acquire a kernel-atomic exclusive flock BEFORE changing directories so relative CLI
# paths resolve identically after re-exec (held via inherited FD across exec, released
# automatically by the OS on exit or crash — zero TOCTOU mkdir/pid race).
# Always validate the inherited FD, file identity, owner PID, and active kernel lock
# rather than trusting PATHCHANGER_PERSONAL_LOCK_FD presence alone.
LOCK_ROOT="${HOME}/.local/state/pathchanger"
LOCK_FILE="${LOCK_ROOT}/personal-release.lock"
mkdir -p "$LOCK_ROOT"
if ! python3 - "$LOCK_FILE" "$$" <<'PY'
import fcntl, os, stat, sys
lock_file, bash_pid = sys.argv[1], sys.argv[2]
raw_fd = os.environ.get("PATHCHANGER_PERSONAL_LOCK_FD", "")
if not raw_fd.isdigit():
    sys.exit(1)
fd = int(raw_fd)
if fd <= 2:
    sys.exit(1)
try:
    fd_st = os.fstat(fd)
    path_st = os.lstat(lock_file)
except OSError:
    sys.exit(1)
if (
    (fd_st.st_dev, fd_st.st_ino) != (path_st.st_dev, path_st.st_ino)
    or not stat.S_ISREG(fd_st.st_mode)
    or not stat.S_ISREG(path_st.st_mode)
):
    sys.exit(1)
try:
    owner = os.pread(fd, 64, 0).decode("utf-8", errors="replace").strip()
except OSError:
    sys.exit(1)
if owner != bash_pid:
    sys.exit(1)
try:
    probe_fd = os.open(lock_file, os.O_RDONLY | os.O_NOFOLLOW)
except OSError:
    sys.exit(1)
try:
    try:
        fcntl.flock(probe_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        sys.exit(0)
    else:
        fcntl.flock(probe_fd, fcntl.LOCK_UN)
        sys.exit(1)
finally:
    os.close(probe_fd)
PY
then
    exec python3 - "$LOCK_FILE" "$SCRIPT_ABS" "${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}" <<'PY'
import fcntl, os, stat, sys
lock_file, script, *args = sys.argv[1:]
try:
    fd = os.open(lock_file, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
except OSError as exc:
    sys.stderr.write(f"ERROR: lock file {lock_file} cannot be opened safely ({exc.strerror or exc}).\n")
    sys.exit(1)
if not stat.S_ISREG(os.fstat(fd).st_mode):
    os.close(fd)
    sys.stderr.write(f"ERROR: lock file {lock_file} cannot be opened safely (not a regular file).\n")
    sys.exit(1)
try:
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    os.lseek(fd, 0, os.SEEK_SET)
    holder = os.read(fd, 64).decode("utf-8", errors="replace").strip()
    sys.stderr.write(f"ERROR: another personal release publish is already running (PID {holder or 'unknown'}).\n")
    sys.exit(1)
os.ftruncate(fd, 0)
os.lseek(fd, 0, os.SEEK_SET)
os.write(fd, f"{os.getpid()}\n".encode("ascii"))
os.set_inheritable(fd, True)
os.environ["PATHCHANGER_PERSONAL_LOCK_FD"] = str(fd)
os.execv("/bin/bash", ["/bin/bash", script, *args])
PY
fi
unset PATHCHANGER_PERSONAL_LOCK_FD

cd "$PROJECT_ROOT"

if [ "$DRY_RUN" -eq 0 ] && [ "$ALLOW_DIRTY" -eq 0 ]; then
    if [ -n "$(git status --porcelain)" ]; then
        echo -e "${RED}ERROR: working tree has uncommitted or untracked files. Commit/clean first or pass --allow-dirty.${NC}" >&2
        exit 1
    fi
fi

# Always use the default keychain search list consistently for both lookup and signing.
unset SIGNING_KEYCHAIN_PATH

RESOLVED_IDENTITY_PAIR="$(resolve_personal_signing_identity "$EXPLICIT_IDENTITY")"
IDENTITY="${RESOLVED_IDENTITY_PAIR%%$'\t'*}"
IDENTITY_SHA="${RESOLVED_IDENTITY_PAIR#*$'\t'}"
echo -e "${GREEN}✓ Personal signing identity: ${IDENTITY} (${IDENTITY_SHA})${NC}"

WORK_DIR=""
cleanup() {
    if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
        rm -rf "$WORK_DIR"
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

echo -e "${BLUE}Step 1: Validating release configuration, lockfiles, and Xcode wrapper...${NC}"
./scripts/validate-release-config.sh
./scripts/validate-w1-convergence-lock.sh
python3 scripts/validate-xcode-wrapper.py

VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Resources/Info.plist)"
BUILD="$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" Resources/Info.plist)"
[[ "$BUILD" =~ ^[0-9]+$ ]] || {
    echo -e "${RED}ERROR: CFBundleVersion must be numeric (got '$BUILD').${NC}" >&2
    exit 1
}
if [ -z "$TAG" ]; then
    TAG="v${VERSION}-personal.${BUILD}"
fi
[[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+-personal\.[0-9]+$ ]] || {
    echo -e "${RED}ERROR: personal tag must use vMAJOR.MINOR.PATCH-personal.BUILD format (got '$TAG').${NC}" >&2
    exit 1
}
TAG_VERSION="${TAG#v}"
TAG_VERSION="${TAG_VERSION%%-personal.*}"
TAG_BUILD="${TAG##*-personal.}"
[ "$TAG_VERSION" = "$VERSION" ] || {
    echo -e "${RED}ERROR: tag version ($TAG_VERSION) does not match Resources/Info.plist ($VERSION).${NC}" >&2
    exit 1
}
[ "$TAG_BUILD" = "$BUILD" ] || {
    echo -e "${RED}ERROR: tag build suffix ($TAG_BUILD) does not match CFBundleVersion ($BUILD).${NC}" >&2
    exit 1
}
echo -e "${GREEN}✓ Version ${VERSION} (build ${BUILD}), personal prerelease tag ${TAG}${NC}"

GH_TOKEN_VAL="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
if [ -z "$GH_TOKEN_VAL" ] && command -v gh >/dev/null 2>&1; then
    GH_TOKEN_VAL="$(gh auth token 2>/dev/null || true)"
fi

check_personal_build_monotonicity() {
    local first_args=()
    if [ "$FIRST_RELEASE" -eq 1 ]; then
        first_args=(--allow-first-release)
    fi
    if [ -n "$GH_TOKEN_VAL" ]; then
        GH_TOKEN="$GH_TOKEN_VAL" python3 scripts/check_sparkle_build.py \
            --repo "$REPO" \
            --channel personal \
            --current-tag "$TAG" \
            --build "$BUILD" \
            --info-plist Resources/Info.plist \
            ${first_args[@]+"${first_args[@]}"}
    else
        python3 scripts/check_sparkle_build.py \
            --repo "$REPO" \
            --channel personal \
            --current-tag "$TAG" \
            --build "$BUILD" \
            --info-plist Resources/Info.plist \
            ${first_args[@]+"${first_args[@]}"}
    fi
}

echo -e "${BLUE}Step 2: Checking personal-channel CFBundleVersion monotonicity...${NC}"
check_personal_build_monotonicity

TARGET_COMMIT="$(git rev-parse HEAD)"
EXISTING_IS_DRAFT=0
FEED_ONLY_RECOVERY=0

TMP_BASE="${TMPDIR:-/tmp}"
TMP_BASE="${TMP_BASE%/}"
WORK_DIR="$(mktemp -d "${TMP_BASE}/pathchanger-personal-update.XXXXXX")"

if [ "$DRY_RUN" -eq 0 ]; then
    command -v gh >/dev/null 2>&1 || { echo -e "${RED}ERROR: gh CLI is required to publish a GitHub release.${NC}" >&2; exit 1; }
    if [ -z "$GH_TOKEN_VAL" ]; then
        gh auth status >/dev/null
    fi

    # Verify HEAD is pushed to origin so the GitHub release target matches this build.
    if [ -z "$(git branch -r --contains "$TARGET_COMMIT" 2>/dev/null | grep -E '^\s*origin/' || true)" ]; then
        echo -e "${RED}ERROR: HEAD (${TARGET_COMMIT}) is not pushed to origin. Push before publishing a personal release.${NC}" >&2
        exit 1
    fi

    # Verify any existing local or remote tag resolves to TARGET_COMMIT (never attach to a different commit).
    LOCAL_TAG_COMMIT="$(git rev-parse --verify -q "refs/tags/${TAG}^{commit}" 2>/dev/null || true)"
    if [ -n "$LOCAL_TAG_COMMIT" ] && [ "$LOCAL_TAG_COMMIT" != "$TARGET_COMMIT" ]; then
        echo -e "${RED}ERROR: local tag ${TAG} points to ${LOCAL_TAG_COMMIT}, not HEAD (${TARGET_COMMIT}).${NC}" >&2
        exit 1
    fi
    REMOTE_TAG_LINES="$(git ls-remote --tags origin "refs/tags/${TAG}" "refs/tags/${TAG}^{}")"
    if [ -n "$REMOTE_TAG_LINES" ]; then
        REMOTE_DEREF="$(printf '%s\n' "$REMOTE_TAG_LINES" | awk '/\^\{\}$/ { print $1; exit }')"
        REMOTE_DIRECT="$(printf '%s\n' "$REMOTE_TAG_LINES" | awk '!/\^\{\}$/ { print $1; exit }')"
        REMOTE_TAG_COMMIT="${REMOTE_DEREF:-$REMOTE_DIRECT}"
        if [ "$REMOTE_TAG_COMMIT" != "$TARGET_COMMIT" ]; then
            echo -e "${RED}ERROR: remote tag ${TAG} on origin points to ${REMOTE_TAG_COMMIT}, not HEAD (${TARGET_COMMIT}).${NC}" >&2
            exit 1
        fi
    fi

    if EXISTING_JSON="$(gh release view "$TAG" --repo "$REPO" --json isDraft,isPrerelease,targetCommitish,assets 2>/dev/null)"; then
        EXISTING_DRAFT="$(printf '%s' "$EXISTING_JSON" | python3 -c 'import json,sys; d=json.load(sys.stdin); print("1" if d.get("isDraft") else "0")')"
        EXISTING_PRE="$(printf '%s' "$EXISTING_JSON" | python3 -c 'import json,sys; d=json.load(sys.stdin); print("1" if d.get("isPrerelease") else "0")')"
        EXISTING_TARGET="$(printf '%s' "$EXISTING_JSON" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("targetCommitish",""))')"
        EXISTING_ASSETS="$(printf '%s' "$EXISTING_JSON" | python3 -c 'import json,sys; d=json.load(sys.stdin); print("\n".join(a.get("name","") for a in d.get("assets",[])))')"
        if [ -n "$EXISTING_TARGET" ] && [ "$EXISTING_TARGET" != "$TARGET_COMMIT" ]; then
            echo -e "${RED}ERROR: existing release ${TAG} targets ${EXISTING_TARGET}, not HEAD (${TARGET_COMMIT}).${NC}" >&2
            exit 1
        fi
        if [ "$EXISTING_DRAFT" = "1" ]; then
            EXISTING_IS_DRAFT=1
            echo -e "${YELLOW}Resuming incomplete draft release ${TAG} for ${TARGET_COMMIT}.${NC}"
        else
            # If the versioned prerelease already published with both assets for this exact HEAD
            # but personal-feed missed the update (transient failure), allow feed-only recovery.
            if [ "$EXISTING_PRE" = "1" ] \
               && printf '%s\n' "$EXISTING_ASSETS" | grep -Fx "PathChanger-${VERSION}.dmg" >/dev/null \
               && printf '%s\n' "$EXISTING_ASSETS" | grep -Fx "appcast.xml" >/dev/null; then
                FEED_ALREADY_POINTS=0
                FEED_TMP="${WORK_DIR}/feed-check"
                mkdir -p "$FEED_TMP"
                if FEED_STATE_JSON="$(gh release view "$PERSONAL_FEED_TAG" --repo "$REPO" --json isDraft,isPrerelease 2>/dev/null)"; then
                    FEED_IS_DRAFT="$(printf '%s' "$FEED_STATE_JSON" | python3 -c 'import json,sys; print("1" if json.load(sys.stdin).get("isDraft") else "0")')"
                    FEED_IS_PRE="$(printf '%s' "$FEED_STATE_JSON" | python3 -c 'import json,sys; print("1" if json.load(sys.stdin).get("isPrerelease") else "0")')"
                    if [ "$FEED_IS_DRAFT" = "0" ] && [ "$FEED_IS_PRE" = "1" ] \
                       && gh release download "$PERSONAL_FEED_TAG" --repo "$REPO" -p "appcast.xml" -D "$FEED_TMP" >/dev/null 2>&1 \
                       && grep -F "/releases/download/${TAG}/PathChanger-${VERSION}.dmg" "${FEED_TMP}/appcast.xml" >/dev/null 2>&1; then
                        FEED_ALREADY_POINTS=1
                    fi
                fi
                if [ "$FEED_ALREADY_POINTS" -eq 0 ]; then
                    FEED_ONLY_RECOVERY=1
                    echo -e "${YELLOW}Release ${TAG} is already published for ${TARGET_COMMIT}; recovering ${PERSONAL_FEED_TAG} appcast pointer only.${NC}"
                else
                    echo -e "${RED}ERROR: published release ${TAG} already exists and is live in ${PERSONAL_FEED_TAG}. Bump CFBundleVersion instead of overwriting.${NC}" >&2
                    exit 1
                fi
            else
                echo -e "${RED}ERROR: published release ${TAG} already exists in ${REPO}. Bump CFBundleVersion instead of overwriting.${NC}" >&2
                exit 1
            fi
        fi
    fi
fi

update_personal_feed() {
    local appcast_file="$1"
    local feed_notes="${WORK_DIR}/personal-feed-notes.md"
    printf 'Isolated Sparkle appcast feed for owner personal self-signed builds (un-notarized prerelease channel; zero personal Apple ID/email metadata). Latest personal build: %s (%s, build %s).\n' "$TAG" "$VERSION" "$BUILD" > "$feed_notes"

    if FEED_JSON="$(gh release view "$PERSONAL_FEED_TAG" --repo "$REPO" --json isPrerelease 2>/dev/null)"; then
        FEED_IS_PRE="$(printf '%s' "$FEED_JSON" | python3 -c 'import json,sys; print("1" if json.load(sys.stdin).get("isPrerelease") else "0")')"
        [ "$FEED_IS_PRE" = "1" ] || {
            echo -e "${RED}ERROR: ${PERSONAL_FEED_TAG} release exists as a non-prerelease; refusing to touch it.${NC}" >&2
            exit 1
        }
        gh release upload "$PERSONAL_FEED_TAG" "$appcast_file" --repo "$REPO" --clobber
        gh release edit "$PERSONAL_FEED_TAG" --repo "$REPO" --draft=false --prerelease --notes-file "$feed_notes"
    else
        gh release create "$PERSONAL_FEED_TAG" "$appcast_file" \
            --repo "$REPO" \
            --target "$TARGET_COMMIT" \
            --prerelease \
            --title "PathChanger Personal Update Feed" \
            --notes-file "$feed_notes"
    fi
}

if [ "$FEED_ONLY_RECOVERY" -eq 1 ]; then
    echo -e "${BLUE}Step 8 (recovery): Downloading verified appcast.xml from ${TAG} and updating ${PERSONAL_FEED_TAG}...${NC}"
    gh release download "$TAG" --repo "$REPO" -p "appcast.xml" -D "$WORK_DIR"
    APPCAST_PATH="${WORK_DIR}/appcast.xml"
    test -s "$APPCAST_PATH"
    grep -F "/releases/download/${TAG}/PathChanger-${VERSION}.dmg" "$APPCAST_PATH" >/dev/null || {
        echo -e "${RED}ERROR: downloaded appcast.xml from ${TAG} does not reference ${TAG} DMG.${NC}" >&2
        exit 1
    }
    update_personal_feed "$APPCAST_PATH"
    echo -e "${GREEN}✓ Recovered ${PERSONAL_FEED_TAG} for ${TAG} (build ${BUILD})!${NC}"
    exit 0
fi

echo -e "${BLUE}Step 3: Building and signing personal arm64 app bundle...${NC}"
APP_BUILD_ROOT="${WORK_DIR}/app-build"
env -u SIGNING_KEYCHAIN_PATH BUILD_CONFIGURATION=release APP_BUNDLE_BUILD_ROOT="$APP_BUILD_ROOT" \
    REQUIRE_PRODUCTION_SIGNING=0 \
    ./build-app-bundle.sh "$IDENTITY_SHA"

APP="${APP_BUILD_ROOT}/PathChanger.app"
SPARKLE="${APP}/Contents/Frameworks/Sparkle.framework"
EXECUTABLE="${APP}/Contents/MacOS/PathChanger"

test -d "$APP"
test -d "$SPARKLE"
test -x "$EXECUTABLE"
test -f "${APP}/Contents/Resources/location_bridge.py"
test -f "${APP}/Contents/Resources/requirements-location.lock"

BUNDLED_FEED="$(/usr/libexec/PlistBuddy -c "Print :SUFeedURL" "${APP}/Contents/Info.plist")"
[ "$BUNDLED_FEED" = "$PERSONAL_FEED_URL" ] || {
    echo -e "${RED}ERROR: built personal bundle SUFeedURL is '${BUNDLED_FEED}', expected '${PERSONAL_FEED_URL}'.${NC}" >&2
    exit 1
}

ARCHS="$(lipo -archs "$EXECUTABLE")"
[ "$ARCHS" = "arm64" ] || {
    echo -e "${RED}ERROR: expected arm64 executable, got '$ARCHS'.${NC}" >&2
    exit 1
}

OTOOL_OUT="$(otool -L "$EXECUTABLE")"
printf '%s\n' "$OTOOL_OUT" | grep -F "@rpath/Sparkle.framework" >/dev/null || {
    echo -e "${RED}ERROR: executable does not link @rpath/Sparkle.framework.${NC}" >&2
    exit 1
}

codesign --verify --deep --strict --verbose=2 "$APP"
codesign --verify --deep --strict --verbose=2 "$SPARKLE"
CODESIGN_INFO="$(codesign -dv --verbose=4 "$APP" 2>&1)"
SPARKLE_CODESIGN_INFO="$(codesign -dv --verbose=4 "$SPARKLE" 2>&1)"
CODESIGN_NO_EXEC="$(printf '%s\n' "$CODESIGN_INFO" | grep -v '^Executable=')"
printf '%s\n' "$CODESIGN_INFO" | grep -Fx 'Identifier=com.pathchanger.app' >/dev/null || {
    echo -e "${RED}ERROR: signed app Identifier is not com.pathchanger.app.${NC}" >&2
    exit 1
}
printf '%s\n' "$CODESIGN_INFO" | grep -Fx "Authority=${IDENTITY}" >/dev/null || {
    echo -e "${RED}ERROR: signed app Authority does not match '${IDENTITY}'.${NC}" >&2
    exit 1
}
APP_AUTH_COUNT="$(printf '%s\n' "$CODESIGN_INFO" | grep -c '^Authority=' || true)"
[ "$APP_AUTH_COUNT" -eq 1 ] || {
    echo -e "${RED}ERROR: expected exactly 1 Authority on self-signed app, found ${APP_AUTH_COUNT}.${NC}" >&2
    exit 1
}
printf '%s\n' "$SPARKLE_CODESIGN_INFO" | grep -Fx "Authority=${IDENTITY}" >/dev/null || {
    echo -e "${RED}ERROR: embedded Sparkle.framework Authority does not match '${IDENTITY}'.${NC}" >&2
    exit 1
}
if printf '%s\n' "$CODESIGN_INFO" | grep -E '^CodeDirectory .*flags=.*runtime' >/dev/null; then
    echo -e "${RED}ERROR: unexpected Hardened Runtime flag on self-signed app (breaks Sparkle.framework library validation when TeamIdentifier is unset).${NC}" >&2
    exit 1
fi
if printf '%s\n' "$CODESIGN_NO_EXEC" | grep -iE '(^Signature=adhoc$|@|Apple Development|Apple Distribution|Developer ID|3rd Party Mac Developer)' >/dev/null; then
    echo -e "${RED}ERROR: signed app metadata contains ad-hoc signature, email, or Apple-issued identity.${NC}" >&2
    exit 1
fi
DR_INFO="$(codesign -d -r- "$APP" 2>&1)"
DR_REQ_LINES="$(printf '%s\n' "$DR_INFO" | grep -v '^Executable=')"
if printf '%s\n' "$DR_REQ_LINES" | grep -iE 'cdhash' >/dev/null; then
    echo -e "${RED}ERROR: Designated Requirement uses per-binary cdhash instead of persistent certificate hash (DR: ${DR_INFO}).${NC}" >&2
    exit 1
fi
printf '%s\n' "$DR_REQ_LINES" | grep -iE "^designated => identifier \"com\\.pathchanger\\.app\" and certificate (leaf|root) = H\"${IDENTITY_SHA}\"$" >/dev/null || {
    echo -e "${RED}ERROR: Designated Requirement is not pinned to resolved certificate hash ${IDENTITY_SHA} (DR: ${DR_INFO}).${NC}" >&2
    exit 1
}

for lang in en ja; do
    TABLE="${APP}/Contents/Resources/${lang}.lproj/Localizable.strings"
    test -f "$TABLE"
    plutil -lint "$TABLE"
done
resolve_setting_title() {
    plutil -convert json -o - "${APP}/Contents/Resources/$1.lproj/Localizable.strings" \
        | python3 -c 'import json,sys; print(json.load(sys.stdin)["settings.title"])'
}
test "$(resolve_setting_title en)" = "Settings" || { echo -e "${RED}ERROR: en settings.title mismatch${NC}" >&2; exit 1; }
test "$(resolve_setting_title ja)" = "設定" || { echo -e "${RED}ERROR: ja settings.title mismatch${NC}" >&2; exit 1; }

# Reject extended attributes that corrupt bundles or trigger quarantine/cloud-stub failures.
# macOS 15+/26+/27+ kernel stamps com.apple.provenance on files written by local shells/codesign
# and xattr -cr cannot remove it; it is harmless and does not affect codesign validity.
APP_XATTRS="$(xattr -lr "$APP")"
if printf '%s\n' "$APP_XATTRS" | grep -E 'com\.apple\.(FinderInfo|ResourceFork|quarantine|fileprovider\.fpfs#P)'; then
    echo -e "${RED}ERROR: forbidden extended attributes remain in app bundle.${NC}" >&2
    exit 1
fi

echo -e "${BLUE}Step 4: Creating clean DMG...${NC}"
DMG_PATH="${WORK_DIR}/PathChanger-${VERSION}.dmg"
hdiutil create \
    -volname "PathChanger" \
    -srcfolder "$APP" \
    -ov \
    -format UDZO \
    "$DMG_PATH"
test -s "$DMG_PATH"
xattr -c "$DMG_PATH"
hdiutil verify "$DMG_PATH"
DMG_XATTRS="$(xattr -l "$DMG_PATH")"
if printf '%s\n' "$DMG_XATTRS" | grep -E 'com\.apple\.(FinderInfo|ResourceFork|quarantine|fileprovider\.fpfs#P)'; then
    echo -e "${RED}ERROR: forbidden extended attributes remain on DMG.${NC}" >&2
    exit 1
fi

echo -e "${BLUE}Step 5: Downloading and verifying pinned Sparkle ${SPARKLE_VERSION} tools...${NC}"
SPARKLE_ARCHIVE="${WORK_DIR}/sparkle.tar.xz"
SPARKLE_DIR="${WORK_DIR}/sparkle-tools"
curl --fail --location --retry 3 --connect-timeout 30 --max-time 300 --speed-time 30 --speed-limit 1024 \
    -o "$SPARKLE_ARCHIVE" \
    "https://github.com/sparkle-project/Sparkle/releases/download/${SPARKLE_VERSION}/Sparkle-${SPARKLE_VERSION}.tar.xz"
printf '%s  %s\n' "$SPARKLE_SHA256" "$SPARKLE_ARCHIVE" | shasum -a 256 -c -
mkdir -p "$SPARKLE_DIR"
tar -xf "$SPARKLE_ARCHIVE" -C "$SPARKLE_DIR"
test -x "${SPARKLE_DIR}/bin/sign_update"

echo -e "${BLUE}Step 6: Signing DMG with Sparkle Ed25519 and verifying against bundled SUPublicEDKey...${NC}"
if [ -n "$ED_KEY_FILE" ]; then
    test -f "$ED_KEY_FILE" && test -r "$ED_KEY_FILE"
    SIGN_UPDATE_OUTPUT="$("${SPARKLE_DIR}/bin/sign_update" "$DMG_PATH" -f "$ED_KEY_FILE")"
else
    SIGN_UPDATE_OUTPUT="$("${SPARKLE_DIR}/bin/sign_update" "$DMG_PATH")"
fi

SIGNATURE="$(SIGN_UPDATE_OUTPUT="$SIGN_UPDATE_OUTPUT" python3 - <<'PY'
import os, re
output = os.environ["SIGN_UPDATE_OUTPUT"].strip()
match = re.search(r'sparkle:edSignature="([^"]+)"', output)
if not match:
    raise SystemExit("sign_update output lacks sparkle:edSignature")
print(match.group(1))
PY
)"
[ -n "$SIGNATURE" ]

SPARKLE_PUB="$(/usr/libexec/PlistBuddy -c "Print :SUPublicEDKey" "${APP}/Contents/Info.plist")"
DMG_PATH="$DMG_PATH" SPARKLE_SIG="$SIGNATURE" SPARKLE_PUB="$SPARKLE_PUB" swift -e '
import CryptoKit
import Foundation
let env = ProcessInfo.processInfo.environment
guard let path = env["DMG_PATH"],
      let sigB64 = env["SPARKLE_SIG"],
      let pubB64 = env["SPARKLE_PUB"],
      let sig = Data(base64Encoded: sigB64),
      let pub = Data(base64Encoded: pubB64),
      let key = try? Curve25519.Signing.PublicKey(rawRepresentation: pub),
      let payload = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe),
      key.isValidSignature(sig, for: payload) else {
  fputs("Sparkle Ed25519 signature does not verify against bundled SUPublicEDKey\n", stderr)
  exit(1)
}
print("Sparkle Ed25519 signature verified against bundled SUPublicEDKey")
'

echo -e "${BLUE}Step 7: Generating Sparkle appcast.xml...${NC}"
APPCAST_PATH="${WORK_DIR}/appcast.xml"
BANNER="Personal prerelease update (${VERSION}, build ${BUILD}) signed with the local self-signed Code Signing certificate ('${DEFAULT_IDENTITY}', zero personal Apple ID/email metadata) for the owner's Mac. This build is un-notarized (not Developer ID notarized for public Gatekeeper distribution) and is published only to the isolated personal-feed channel. Existing ad-hoc or Apple Development installs require a one-time local reinstall with '${DEFAULT_IDENTITY}' before Sparkle can update in-place."
EXTRA_NOTES=""
if [ -n "$NOTES_FILE" ]; then
    test -f "$NOTES_FILE" && test -r "$NOTES_FILE"
    EXTRA_NOTES="$(cat -- "$NOTES_FILE")"
fi
if [ -n "$EXTRA_NOTES" ]; then
    RELEASE_NOTES="$(printf '%s\n\n%s\n' "$BANNER" "$EXTRA_NOTES")"
else
    RELEASE_NOTES="$BANNER"
fi

RELEASE_NOTES="$RELEASE_NOTES" SIGNATURE="$SIGNATURE" python3 scripts/gen_appcast.py \
    --version "$VERSION" \
    --build "$BUILD" \
    --dmg-path "$DMG_PATH" \
    --repo "$REPO" \
    --tag "$TAG" \
    --output "$APPCAST_PATH"

if [ -n "$OUTPUT_DIR" ]; then
    mkdir -p -- "$OUTPUT_DIR"
    cp -- "$DMG_PATH" "$OUTPUT_DIR/"
    cp -- "$APPCAST_PATH" "$OUTPUT_DIR/"
    echo -e "${GREEN}✓ Copied verified artifacts to ${OUTPUT_DIR}${NC}"
fi

if [ "$DRY_RUN" -eq 1 ]; then
    echo ""
    echo -e "${GREEN}============================================${NC}"
    echo -e "${GREEN}✓ Personal update dry-run succeeded!${NC}"
    echo -e "${GREEN}============================================${NC}"
    echo -e "  Tag:       ${TAG} (prerelease, version ${VERSION}, build ${BUILD})"
    echo -e "  Feed URL:  ${PERSONAL_FEED_URL}"
    echo -e "  Identity:  ${IDENTITY}"
    echo -e "  Ed25519:   Verified against SUPublicEDKey"
    echo -e "  Upload:    Skipped (--dry-run)"
    exit 0
fi

echo -e "${BLUE}Step 8: Publishing isolated prerelease ${TAG} and updating ${PERSONAL_FEED_TAG} (${REPO})...${NC}"
# Re-verify personal-channel build monotonicity right before publishing while holding the local lock.
check_personal_build_monotonicity

NOTES_OUT="${WORK_DIR}/release-notes.md"
printf '%s\n' "$RELEASE_NOTES" > "$NOTES_OUT"

# Publish atomically via draft -> asset upload -> verify assets -> mark published prerelease
# so a failed upload never leaves a broken published release.
if [ "$EXISTING_IS_DRAFT" -eq 1 ]; then
    gh release upload "$TAG" "$DMG_PATH" "$APPCAST_PATH" --repo "$REPO" --clobber
else
    gh release create "$TAG" "$DMG_PATH" "$APPCAST_PATH" \
        --repo "$REPO" \
        --target "$TARGET_COMMIT" \
        --draft \
        --prerelease \
        --title "PathChanger ${VERSION} (Personal Build ${BUILD})" \
        --notes-file "$NOTES_OUT"
fi

UPLOADED_ASSETS="$(gh release view "$TAG" --repo "$REPO" --json assets --jq '[.assets[].name] | join(",")')"
printf '%s\n' "$UPLOADED_ASSETS" | grep -F "PathChanger-${VERSION}.dmg" >/dev/null || {
    echo -e "${RED}ERROR: draft release ${TAG} is missing PathChanger-${VERSION}.dmg.${NC}" >&2
    exit 1
}
printf '%s\n' "$UPLOADED_ASSETS" | grep -F "appcast.xml" >/dev/null || {
    echo -e "${RED}ERROR: draft release ${TAG} is missing appcast.xml.${NC}" >&2
    exit 1
}

gh release edit "$TAG" --repo "$REPO" --draft=false --prerelease --notes-file "$NOTES_OUT"

# Update the dedicated prerelease personal-feed pointer with appcast.xml (never touching /releases/latest).
update_personal_feed "$APPCAST_PATH"

echo ""
echo -e "${GREEN}============================================${NC}"
echo -e "${GREEN}✓ Published personal prerelease ${TAG} (build ${BUILD})!${NC}"
echo -e "${GREEN}============================================${NC}"
echo -e "  Feed: ${PERSONAL_FEED_URL}"
echo -e "${YELLOW}Open PathChanger and click Settings → About → Check for Updates… (or PathChanger → Check for Updates…).${NC}"
