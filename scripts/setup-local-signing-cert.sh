#!/bin/bash
# Owner-only setup helper for an anonymous local self-signed macOS Code Signing certificate.
#
# PURPOSE:
#   Creates a reusable, long-lived (default: 15 years) self-signed Code Signing
#   certificate using the fixed, non-identifying Common Name "PathChanger Local Signing"
#   with NO personal name, NO email address, and NO Apple ID metadata (Subject and Issuer
#   are strictly CN=PathChanger Local Signing), imports it into the login keychain
#   restricted to /usr/bin/codesign, trusts it solely for Code Signing (-p codeSign) in
#   the user trust store, and writes an encrypted .p12 backup strictly outside any git
#   repository only after Keychain import, trust, and verification succeed.
#
# WHY:
#   * Signing public GitHub prerelease DMGs with a free "Apple Development" certificate
#     embeds your Apple ID / iCloud email inside the Mach-O signature for anyone to read
#     via `codesign -dvv`, and expires annually.
#   * A fixed non-identifying CN prevents real names from ever entering public release
#     binaries or release banners.
#   * Signing with a reusable local self-signed certificate keeps the macOS Designated
#     Requirement anchored to your certificate hash (not a per-build CDHash), preserving
#     TCC permissions and Sparkle in-place updates on your Mac with zero personal metadata.
#   * MIGRATION: Because Sparkle enforces matching code-signing identity across updates,
#     perform one local reinstall with "PathChanger Local Signing" to replace any existing
#     ad-hoc or Apple Development install before using Check for Updates… on self-signed
#     prereleases.
#   * NOTE: Self-signed builds are un-notarized and still trigger Gatekeeper on other Macs.
#     Public distribution still requires paid Developer ID Application + notarization via
#     .github/workflows/release.yml under REQUIRE_PRODUCTION_SIGNING=1.
#
# BOUNDARIES:
#   * Owner-only script (agent-prohibited per CLAUDE.md §10): coding agents never execute it
#     in live mode (only --dry-run is exercised in isolated unit tests).
#   * Never writes temporary keys or .p12 files inside any git repository or worktree.
#   * Never passes passphrases on argv (no -P or -passout); prompts interactively.
#   * Never grants unrestricted key access (-A); restricts to /usr/bin/codesign (-T).
#
# USAGE:
#   ./scripts/setup-local-signing-cert.sh --dry-run [--days 5475]
#   ./scripts/setup-local-signing-cert.sh [--days 5475] [--output PATH]
#
# OPTIONS:
#   --days N         Validity period in days (default: 5475 ~= 15 years; range: 365-7300).
#   --output PATH    Encrypted .p12 backup path outside any git repository
#                    (default: ~/.config/pathchanger/signing/PathChanger-Local-Signing.p12).
#   --export-only    Generate and export encrypted .p12 without importing into Keychain.
#   --force          Overwrite an existing regular .p12 file at --output (never symlinks).
#   --dry-run        Generate and verify the certificate in a temp dir only; write no .p12
#                    and make no Keychain changes.
#   -h, --help       Show this help message and exit 0.

set -euo pipefail
umask 077

RED='\033[0;31m'
GREEN='\033[0;32m'
BLUE='\033[0;34m'
YELLOW='\033[1;33m'
NC='\033[0m'

FIXED_CN="PathChanger Local Signing"
CN="$FIXED_CN"
DEFAULT_DAYS=5475
MAX_DAYS=7300
OPENSSL_BIN="/usr/bin/openssl"

usage() {
    sed -n '2,49p' "$0" | sed 's/^# \{0,1\}//'
}

CALLER_PWD="$(pwd)"
resolve_caller_path() {
    local path="$1"
    case "$path" in
        /*) printf '%s\n' "$path" ;;
        *) printf '%s/%s\n' "$CALLER_PWD" "$path" ;;
    esac
}

count_matching_identities() {
    local target="$1"
    local mode="${2:-all}" # "valid" or "all"
    local find_out
    if [ "$mode" = "valid" ]; then
        find_out="$(security find-identity -v -p codesigning 2>/dev/null || true)"
    else
        find_out="$(security find-identity -p codesigning 2>/dev/null || true)"
    fi
    TARGET="$target" awk '
        BEGIN { target = ENVIRON["TARGET"] }
        $1 ~ /^[0-9]+\)$/ {
            sha = toupper($2)
            line = $0
            if (match(line, /"[^"]*"/)) {
                cn = substr(line, RSTART + 1, RLENGTH - 2)
                if (cn == target && !seen[sha]++) { count++ }
            }
        }
        END { print count + 0 }
    ' <<< "$find_out"
}

DAYS="$DEFAULT_DAYS"
OUTPUT_P12=""
DRY_RUN=0
EXPORT_ONLY=0
FORCE=0

ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
    case "$1" in
        --days)
            [ "$#" -ge 2 ] && [ -n "$2" ] || { echo -e "${RED}ERROR: --days requires an integer in 365..${MAX_DAYS}.${NC}" >&2; exit 1; }
            DAYS="$2"
            shift 2
            ;;
        --output)
            [ "$#" -ge 2 ] && [ -n "$2" ] || { echo -e "${RED}ERROR: --output requires a non-empty path.${NC}" >&2; exit 1; }
            OUTPUT_P12="$(resolve_caller_path "$2")"
            shift 2
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --export-only)
            EXPORT_ONLY=1
            shift
            ;;
        --force)
            FORCE=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo -e "${RED}ERROR: unknown argument: $1${NC}" >&2
            usage >&2
            exit 1
            ;;
    esac
done

case "$DAYS" in
    ''|*[!0-9]*)
        echo -e "${RED}ERROR: --days must be a whole number in 365..${MAX_DAYS} (got '$DAYS').${NC}" >&2
        exit 1
        ;;
esac
if [ "$DAYS" -lt 365 ] || [ "$DAYS" -gt "$MAX_DAYS" ]; then
    echo -e "${RED}ERROR: --days must be between 365 and ${MAX_DAYS} (got '$DAYS').${NC}" >&2
    exit 1
fi

[ -x "$OPENSSL_BIN" ] || {
    echo -e "${RED}ERROR: macOS native $OPENSSL_BIN is required.${NC}" >&2
    exit 1
}

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SCRIPT_ABS="${SCRIPT_DIR}/$(basename "$0")"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
GIT_COMMON_DIR="$(git -C "$PROJECT_ROOT" rev-parse --git-common-dir 2>/dev/null || true)"
if [ -n "$GIT_COMMON_DIR" ]; then
    case "$GIT_COMMON_DIR" in
        /*) ;;
        *) GIT_COMMON_DIR="${PROJECT_ROOT}/${GIT_COMMON_DIR}" ;;
    esac
fi

if [ -z "$OUTPUT_P12" ]; then
    OUTPUT_P12="${HOME}/.config/pathchanger/signing/PathChanger-Local-Signing.p12"
fi

# Fail closed if a path resolves inside the git repository, its common git dir/worktree root,
# or ANY git repository. Uses os.path.samefile (st_dev/st_ino) on existing ancestors so APFS
# case-insensitivity, Unicode normalization, symlinks, dangling symlinks, and firmlinks cannot bypass it.
assert_path_outside_git_repos() {
    local check_path="$1"
    local label="$2"
    python3 - "$PROJECT_ROOT" "$GIT_COMMON_DIR" "$check_path" "$label" <<'PY'
import os, sys

repo_root = sys.argv[1]
git_common = sys.argv[2]
raw_target = sys.argv[3]
label = sys.argv[4]

check_roots = [repo_root]
if git_common:
    check_roots.append(git_common)
    parent = os.path.dirname(os.path.realpath(git_common))
    if parent and os.path.isdir(parent):
        check_roots.append(parent)
check_roots = [r for r in check_roots if r and os.path.exists(r)]

resolved = os.path.realpath(raw_target)
candidates = [resolved]
if os.path.islink(raw_target):
    link_dest = os.readlink(raw_target)
    if not os.path.isabs(link_dest):
        link_dest = os.path.join(os.path.dirname(raw_target), link_dest)
    candidates.append(os.path.realpath(link_dest))
    candidates.append(os.path.realpath(os.path.dirname(raw_target)))

for candidate in candidates:
    cur = candidate
    while cur and not os.path.exists(cur):
        nxt = os.path.dirname(cur)
        if nxt == cur:
            break
        cur = nxt
    while cur and os.path.exists(cur):
        for root in check_roots:
            try:
                if os.path.samefile(cur, root):
                    sys.stderr.write(f"ERROR: refusing to use {label} inside the git repository ({raw_target}).\n")
                    sys.exit(1)
            except OSError:
                pass
        if os.path.exists(os.path.join(cur, ".git")):
            sys.stderr.write(f"ERROR: refusing to use {label} inside the git repository ({raw_target}).\n")
            sys.exit(1)
        nxt = os.path.dirname(cur)
        if nxt == cur:
            break
        cur = nxt
PY
}

assert_path_outside_git_repos "$OUTPUT_P12" "private key .p12 output"

TMP_BASE="${TMPDIR:-/tmp}"
TMP_BASE="${TMP_BASE%/}"
[ -n "$TMP_BASE" ] || TMP_BASE="/tmp"
[ -d "$TMP_BASE" ] || {
    echo -e "${RED}ERROR: temporary directory does not exist (${TMP_BASE}).${NC}" >&2
    exit 1
}
assert_path_outside_git_repos "$TMP_BASE" "temporary key directory (TMPDIR)"

# Unconditionally reject symlinks and directories for --output (even under --force or --dry-run).
if [ -L "$OUTPUT_P12" ]; then
    echo -e "${RED}ERROR: refusing to write private key .p12 through a symlink (${OUTPUT_P12}).${NC}" >&2
    exit 1
fi
if [ -d "$OUTPUT_P12" ]; then
    echo -e "${RED}ERROR: --output path is an existing directory (${OUTPUT_P12}).${NC}" >&2
    exit 1
fi

# Serialize concurrent live setup runs with a kernel-atomic exclusive flock across duplicate
# detection, key generation, Keychain import/trust, and .p12 publication.
if [ "$DRY_RUN" -eq 0 ]; then
    LOCK_ROOT="${HOME}/.local/state/pathchanger"
    LOCK_FILE="${LOCK_ROOT}/local-cert-setup.lock"
    mkdir -p "$LOCK_ROOT"
    if ! python3 - "$LOCK_FILE" "$$" <<'PY'
import fcntl, os, stat, sys
lock_file, bash_pid = sys.argv[1], sys.argv[2]
raw_fd = os.environ.get("PATHCHANGER_CERT_SETUP_LOCK_FD", "")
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
    sys.stderr.write(f"ERROR: another local signing certificate setup is already running (PID {holder or 'unknown'}).\n")
    sys.exit(1)
os.ftruncate(fd, 0)
os.lseek(fd, 0, os.SEEK_SET)
os.write(fd, f"{os.getpid()}\n".encode("ascii"))
os.set_inheritable(fd, True)
os.environ["PATHCHANGER_CERT_SETUP_LOCK_FD"] = str(fd)
os.execv("/bin/bash", ["/bin/bash", script, *args])
PY
    fi
    unset PATHCHANGER_CERT_SETUP_LOCK_FD
fi

if [ "$DRY_RUN" -eq 0 ] && [ -e "$OUTPUT_P12" ] && [ "$FORCE" -eq 0 ]; then
    echo -e "${RED}ERROR: ${OUTPUT_P12} already exists. Refusing to overwrite without --force.${NC}" >&2
    exit 1
fi

LOGIN_KEYCHAIN="${HOME}/Library/Keychains/login.keychain-db"
if [ "$DRY_RUN" -eq 0 ] && [ "$EXPORT_ONLY" -eq 0 ]; then
    if [ ! -f "$LOGIN_KEYCHAIN" ]; then
        echo -e "${RED}ERROR: login keychain not found at ${LOGIN_KEYCHAIN}.${NC}" >&2
        exit 1
    fi
    EXISTING_MATCHES="$(count_matching_identities "$CN" all)"
    if [ "$EXISTING_MATCHES" -gt 0 ]; then
        echo -e "${RED}ERROR: an existing Code Signing identity named '${CN}' already exists in your keychain (found ${EXISTING_MATCHES}).${NC}" >&2
        echo -e "${RED}       Reuse it (or delete the old certificate in Keychain Access before recreating) to avoid duplicate identities.${NC}" >&2
        exit 1
    fi
fi

WORK_DIR="$(mktemp -d "${TMP_BASE}/pathchanger-local-cert.XXXXXX")"
STAGED_P12=""
IMPORTED_SHA1=""
SETUP_COMPLETE=0
cleanup() {
    local rc=$?
    if [ "$SETUP_COMPLETE" -eq 0 ] && [ -n "${IMPORTED_SHA1:-}" ] && [ -f "${LOGIN_KEYCHAIN:-}" ]; then
        echo -e "${YELLOW}Rolling back incomplete keychain identity (${IMPORTED_SHA1}) so setup stays retry-safe...${NC}" >&2
        security delete-identity -Z "$IMPORTED_SHA1" -t "$LOGIN_KEYCHAIN" >/dev/null 2>&1 || true
    fi
    if [ -n "${STAGED_P12:-}" ] && [ -f "$STAGED_P12" ]; then
        rm -f "$STAGED_P12"
    fi
    if [ -n "${WORK_DIR:-}" ] && [ -d "$WORK_DIR" ]; then
        rm -rf "$WORK_DIR"
    fi
    return "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

OPENSSL_CFG="${WORK_DIR}/codesign.cnf"
KEY_PEM="${WORK_DIR}/private.key.pem"
CERT_PEM="${WORK_DIR}/certificate.pem"
WORK_P12="${WORK_DIR}/export.p12"
REQ_ERR="${WORK_DIR}/openssl-req.stderr"

cat > "$OPENSSL_CFG" <<EOF
[req]
distinguished_name = req_dn
x509_extensions = v3_codesign
prompt = no

[req_dn]
CN = ${CN}

[v3_codesign]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid:always
EOF

echo -e "${BLUE}Step 1: Generating anonymous RSA-4096 self-signed Code Signing certificate (${DAYS} days)...${NC}"
if ! "$OPENSSL_BIN" req -x509 \
    -newkey rsa:4096 \
    -sha256 \
    -nodes \
    -days "$DAYS" \
    -config "$OPENSSL_CFG" \
    -keyout "$KEY_PEM" \
    -out "$CERT_PEM" >/dev/null 2>"$REQ_ERR"; then
    echo -e "${RED}ERROR: openssl certificate generation failed:${NC}" >&2
    cat "$REQ_ERR" >&2
    exit 1
fi

echo -e "${BLUE}Step 2: Verifying certificate extensions and zero personal metadata...${NC}"
CERT_SUBJECT="$("$OPENSSL_BIN" x509 -in "$CERT_PEM" -noout -subject -nameopt RFC2253)"
CERT_ISSUER="$("$OPENSSL_BIN" x509 -in "$CERT_PEM" -noout -issuer -nameopt RFC2253)"
CERT_EMAIL="$("$OPENSSL_BIN" x509 -in "$CERT_PEM" -noout -email)"
CERT_DATES="$("$OPENSSL_BIN" x509 -in "$CERT_PEM" -noout -dates)"
CERT_SHA1="$("$OPENSSL_BIN" x509 -in "$CERT_PEM" -noout -fingerprint -sha1)"
CERT_SHA1_HEX="$(printf '%s' "${CERT_SHA1#*=}" | tr -d ':' | tr '[:lower:]' '[:upper:]')"
CERT_EXTS="$("$OPENSSL_BIN" x509 -in "$CERT_PEM" -noout -text \
    -certopt no_header,no_version,no_serial,no_signame,no_validity,no_subject,no_issuer,no_pubkey,no_sigdump,no_aux)"

SUBJ_DN="${CERT_SUBJECT#*=}"
SUBJ_DN="${SUBJ_DN#"${SUBJ_DN%%[![:space:]]*}"}"
ISS_DN="${CERT_ISSUER#*=}"
ISS_DN="${ISS_DN#"${ISS_DN%%[![:space:]]*}"}"
[ "$SUBJ_DN" = "CN=${CN}" ] && [ "$ISS_DN" = "CN=${CN}" ] || {
    echo -e "${RED}ERROR: generated certificate Subject/Issuer mismatch (subject='${SUBJ_DN}', issuer='${ISS_DN}', expected 'CN=${CN}').${NC}" >&2
    exit 1
}
if [ -n "$CERT_EMAIL" ] || printf '%s\n' "$CERT_EXTS" | grep -iE '(@|emailAddress|Subject Alternative Name)' >/dev/null; then
    echo -e "${RED}ERROR: generated certificate contains unexpected email or SAN metadata.${NC}" >&2
    exit 1
fi

check_ext_item() {
    local section="$1"
    local wanted="$2"
    SECTION="$section" WANTED="$wanted" awk '
        BEGIN { sec = ENVIRON["SECTION"]; want = ENVIRON["WANTED"]; in_sec = 0; ok = 0 }
        /^[[:space:]]*X509v3 / {
            in_sec = (index($0, sec) > 0)
            next
        }
        in_sec {
            n = split($0, parts, ",")
            for (i = 1; i <= n; i++) {
                v = parts[i]
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
                if (v == want) { ok = 1 }
            }
            in_sec = 0
        }
        END { exit(ok ? 0 : 1) }
    ' <<< "$CERT_EXTS"
}

check_ext_item "X509v3 Basic Constraints:" "CA:FALSE" || {
    echo -e "${RED}ERROR: generated certificate is missing X509v3 Basic Constraints CA:FALSE.${NC}" >&2
    exit 1
}
check_ext_item "X509v3 Key Usage:" "Digital Signature" || {
    echo -e "${RED}ERROR: generated certificate is missing X509v3 Key Usage Digital Signature.${NC}" >&2
    exit 1
}
check_ext_item "X509v3 Extended Key Usage:" "Code Signing" || {
    echo -e "${RED}ERROR: generated certificate is missing X509v3 Extended Key Usage Code Signing.${NC}" >&2
    exit 1
}

echo "  ${CERT_SUBJECT}"
echo "  ${CERT_ISSUER}"
printf '%s\n' "$CERT_DATES" | sed 's/^/  /'
echo "  ${CERT_SHA1}"
echo "  Extensions: CA:FALSE, Digital Signature, Code Signing (email: none)"

if [ "$DRY_RUN" -eq 1 ]; then
    echo ""
    echo -e "${GREEN}DRY-RUN complete: verified anonymous self-signed Code Signing certificate for CN=${CN}.${NC}"
    echo -e "${YELLOW}No .p12 written and no Keychain changes made.${NC}"
    SETUP_COMPLETE=1
    exit 0
fi

echo -e "${BLUE}Step 3: Creating encrypted .p12 bundle in private temporary workspace...${NC}"
echo -e "${YELLOW}Choose a strong backup password when prompted (you will also enter it once during Keychain import).${NC}"
"$OPENSSL_BIN" pkcs12 -export \
    -inkey "$KEY_PEM" \
    -in "$CERT_PEM" \
    -name "$CN" \
    -out "$WORK_P12"
test -s "$WORK_P12"
chmod 600 "$WORK_P12"

if [ "$EXPORT_ONLY" -eq 0 ]; then
    echo -e "${BLUE}Step 4: Importing .p12 into login keychain (restricted to /usr/bin/codesign)...${NC}"
    echo -e "${YELLOW}Enter the .p12 password in the macOS prompt when asked.${NC}"
    IMPORTED_SHA1="$CERT_SHA1_HEX"
    security import "$WORK_P12" \
        -k "$LOGIN_KEYCHAIN" \
        -f pkcs12 \
        -T /usr/bin/codesign

    echo -e "${BLUE}Step 5: Trusting certificate strictly for Code Signing in your user trust store...${NC}"
    echo -e "${YELLOW}Approve the macOS trust prompt (Touch ID / login password) when asked.${NC}"
    security add-trusted-cert \
        -r trustRoot \
        -p codeSign \
        -k "$LOGIN_KEYCHAIN" \
        "$CERT_PEM"

    echo -e "${BLUE}Step 6: Verifying valid Code Signing identity in Keychain...${NC}"
    FINAL_MATCHES="$(count_matching_identities "$CN" valid)"
    [ "$FINAL_MATCHES" -eq 1 ] || {
        echo -e "${RED}ERROR: expected 1 valid Code Signing identity for '${CN}', found ${FINAL_MATCHES}.${NC}" >&2
        exit 1
    }
fi

echo -e "${BLUE}Step 7: Publishing encrypted .p12 backup atomically to ${OUTPUT_P12}...${NC}"
OUT_DIR="$(dirname "$OUTPUT_P12")"
mkdir -p "$OUT_DIR"
STAGED_P12="$(mktemp "${OUT_DIR}/.pathchanger-p12-stage.XXXXXX")"
chmod 600 "$STAGED_P12"
cp "$WORK_P12" "$STAGED_P12"
test -s "$STAGED_P12"
chmod 600 "$STAGED_P12"
mv -f "$STAGED_P12" "$OUTPUT_P12"
STAGED_P12=""
SETUP_COMPLETE=1
echo -e "${GREEN}✓ Encrypted .p12 backup saved at ${OUTPUT_P12} (mode 600)${NC}"

if [ "$EXPORT_ONLY" -eq 1 ]; then
    echo -e "${YELLOW}--export-only set; skipped Keychain import and trust configuration.${NC}"
    exit 0
fi

echo ""
echo -e "${GREEN}============================================${NC}"
echo -e "${GREEN}✓ Anonymous local signing certificate ready!${NC}"
echo -e "${GREEN}============================================${NC}"
echo "  Identity CN: ${CN}"
echo "  SHA-1:       ${CERT_SHA1_HEX}"
echo "  Backup .p12: ${OUTPUT_P12} (keep backed up safely OUTSIDE the git repo)"
echo ""
echo "Next steps (one-time migration from any previous ad-hoc or Apple Development install):"
echo "  1. Install locally into /Applications (requires write access to /Applications):"
echo "       ./install.sh \"${CN}\""
echo "     (If /Applications is not writable, run ./build.sh \"${CN}\" and launch dist/PathChanger.app or copy it into ~/Applications.)"
echo "  2. Verify signature has zero personal metadata:"
echo "       codesign -dvv /Applications/PathChanger.app 2>&1 | grep -E 'Identifier=|Authority=|TeamIdentifier='"
echo "  3. Dry-run and publish personal Sparkle updates:"
echo "       ./scripts/publish-personal-update.sh --dry-run --first-release"
