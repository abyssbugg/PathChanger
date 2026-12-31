#!/bin/bash
# Owner-only setup helper for an anonymous local self-signed macOS Code Signing certificate.
#
# PURPOSE:
#   Creates a reusable, long-lived (default: 15 years) self-signed Code Signing
#   certificate with NO personal name, NO email address, and NO Apple ID metadata
#   (Subject is strictly CN=<CN>), exports an encrypted .p12 backup strictly outside
#   any git repository, imports it into the login keychain restricted to /usr/bin/codesign,
#   and trusts it solely for Code Signing (-p codeSign) in the user trust store.
#
# WHY:
#   * Signing public GitHub prerelease DMGs with a free "Apple Development" certificate
#     embeds your Apple ID / iCloud email inside the Mach-O signature for anyone to read
#     via `codesign -dvv`, and expires annually.
#   * Signing with a reusable local self-signed certificate keeps the macOS Designated
#     Requirement anchored to your certificate hash (not a per-build CDHash), preserving
#     TCC permissions and Sparkle in-place updates on your Mac with zero personal metadata.
#   * NOTE: Self-signed builds are un-notarized and still trigger Gatekeeper on other Macs.
#     Public distribution still requires paid Developer ID Application + notarization via
#     .github/workflows/release.yml under REQUIRE_PRODUCTION_SIGNING=1.
#
# BOUNDARIES:
#   * Owner-only script (agent-prohibited per CLAUDE.md §10): coding agents never execute it
#     in live mode (only --dry-run is exercised in isolated unit tests).
#   * Never writes private keys or .p12 files inside any git repository or worktree.
#   * Never passes passphrases on argv (no -P or -passout); prompts interactively.
#   * Never grants unrestricted key access (-A); restricts to /usr/bin/codesign (-T).
#
# USAGE:
#   ./scripts/setup-local-signing-cert.sh --dry-run [--cn "PathChanger Local Signing"] [--days 5475]
#   ./scripts/setup-local-signing-cert.sh [--cn "PathChanger Local Signing"] [--days 5475] [--output PATH]
#
# OPTIONS:
#   --cn NAME        Certificate Common Name (default: "PathChanger Local Signing").
#                    Allowed: 1-64 ASCII [A-Za-z0-9 ._-] (starting with alphanumeric,
#                    no trailing space/dot, no Apple/Developer prefixes).
#   --days N         Validity period in days (default: 5475 ~= 15 years; range: 365-7300).
#   --output PATH    Encrypted .p12 backup path outside any git repository
#                    (default: ~/.config/pathchanger/signing/<slug>.p12).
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

DEFAULT_CN="PathChanger Local Signing"
DEFAULT_DAYS=5475
MAX_DAYS=7300
OPENSSL_BIN="/usr/bin/openssl"

usage() {
    sed -n '2,44p' "$0" | sed 's/^# \{0,1\}//'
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

CN="$DEFAULT_CN"
DAYS="$DEFAULT_DAYS"
OUTPUT_P12=""
DRY_RUN=0
EXPORT_ONLY=0
FORCE=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --cn)
            [ "$#" -ge 2 ] && [ -n "$2" ] || { echo -e "${RED}ERROR: --cn requires a non-empty value.${NC}" >&2; exit 1; }
            CN="$2"
            shift 2
            ;;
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

# Validate Common Name with a strict printable ASCII allowlist (blocks OpenSSL .cnf injection
# like '#', '$', '"', '=', newlines, tabs, slashes, emails, leading/trailing spaces/dots, and >64 bytes).
if [[ ! "$CN" =~ ^[A-Za-z0-9][A-Za-z0-9\ ._-]{0,63}$ ]] || [[ "$CN" =~ [\ .]$ ]]; then
    echo -e "${RED}ERROR: --cn must be 1-64 ASCII characters [A-Za-z0-9 ._-], start with an alphanumeric, and not end with space or dot.${NC}" >&2
    exit 1
fi
CN_LOWER="$(printf '%s' "$CN" | tr '[:upper:]' '[:lower:]')"
case "$CN_LOWER" in
    "apple development"*|"apple distribution"*|"developer id"*|"mac developer"*|"3rd party mac developer"*|"iphone "*)
        echo -e "${RED}ERROR: --cn must not use an Apple-managed certificate prefix.${NC}" >&2
        exit 1
        ;;
esac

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
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
GIT_COMMON_DIR="$(git -C "$PROJECT_ROOT" rev-parse --git-common-dir 2>/dev/null || true)"
if [ -n "$GIT_COMMON_DIR" ]; then
    case "$GIT_COMMON_DIR" in
        /*) ;;
        *) GIT_COMMON_DIR="${PROJECT_ROOT}/${GIT_COMMON_DIR}" ;;
    esac
fi

if [ -z "$OUTPUT_P12" ]; then
    SLUG="$(printf '%s' "$CN" | tr ' ' '-' | tr -cd 'A-Za-z0-9._-')"
    [ -n "$SLUG" ] || SLUG="PathChanger-Local-Signing"
    OUTPUT_P12="${HOME}/.config/pathchanger/signing/${SLUG}.p12"
fi

# Fail closed if OUTPUT_P12 resolves inside the git repository, its common git dir/worktree root,
# or ANY git repository. Uses os.path.samefile (st_dev/st_ino) on existing ancestors so APFS
# case-insensitivity, Unicode normalization, symlinks, dangling symlinks, and firmlinks cannot bypass it.
python3 - "$PROJECT_ROOT" "$GIT_COMMON_DIR" "$OUTPUT_P12" <<'PY'
import os, sys

repo_root = sys.argv[1]
git_common = sys.argv[2]
raw_target = sys.argv[3]

check_roots = [repo_root]
if git_common:
    check_roots.append(git_common)
    parent = os.path.dirname(os.path.realpath(git_common))
    if parent and os.path.isdir(parent):
        check_roots.append(parent)
check_roots = [r for r in check_roots if r and os.path.exists(r)]

# Resolve symlink target (even if dangling) and walk up from deepest existing ancestor.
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
                    sys.stderr.write(f"ERROR: refusing to write private key .p12 inside the git repository ({raw_target}).\n")
                    sys.exit(1)
            except OSError:
                pass
        if os.path.exists(os.path.join(cur, ".git")):
            sys.stderr.write(f"ERROR: refusing to write private key .p12 inside the git repository ({raw_target}).\n")
            sys.exit(1)
        nxt = os.path.dirname(cur)
        if nxt == cur:
            break
        cur = nxt
PY

# Unconditionally reject symlinks and directories for --output (even under --force or --dry-run).
if [ -L "$OUTPUT_P12" ]; then
    echo -e "${RED}ERROR: refusing to write private key .p12 through a symlink (${OUTPUT_P12}).${NC}" >&2
    exit 1
fi
if [ -d "$OUTPUT_P12" ]; then
    echo -e "${RED}ERROR: --output path is an existing directory (${OUTPUT_P12}).${NC}" >&2
    exit 1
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

TMP_BASE="${TMPDIR:-/tmp}"
TMP_BASE="${TMP_BASE%/}"
WORK_DIR="$(mktemp -d "${TMP_BASE}/pathchanger-local-cert.XXXXXX")"
STAGED_P12=""
cleanup() {
    if [ -n "${STAGED_P12:-}" ] && [ -f "$STAGED_P12" ]; then
        rm -f "$STAGED_P12"
    fi
    if [ -n "${WORK_DIR:-}" ] && [ -d "$WORK_DIR" ]; then
        rm -rf "$WORK_DIR"
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

OPENSSL_CFG="${WORK_DIR}/codesign.cnf"
KEY_PEM="${WORK_DIR}/private.key.pem"
CERT_PEM="${WORK_DIR}/certificate.pem"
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
if [ -n "$CERT_EMAIL" ] || printf '%s\n%s\n' "$CERT_SUBJECT" "$CERT_EXTS" | grep -iE '(@|emailAddress|Subject Alternative Name)' >/dev/null; then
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
    exit 0
fi

echo -e "${BLUE}Step 3: Exporting encrypted .p12 backup to ${OUTPUT_P12}...${NC}"
echo -e "${YELLOW}Choose a strong backup password when prompted (you will also enter it once during Keychain import).${NC}"
OUT_DIR="$(dirname "$OUTPUT_P12")"
mkdir -p "$OUT_DIR"
STAGED_P12="$(mktemp "${OUT_DIR}/.pathchanger-p12-stage.XXXXXX")"
chmod 600 "$STAGED_P12"
"$OPENSSL_BIN" pkcs12 -export \
    -inkey "$KEY_PEM" \
    -in "$CERT_PEM" \
    -name "$CN" \
    -out "$STAGED_P12"
test -s "$STAGED_P12"
chmod 600 "$STAGED_P12"
mv -f "$STAGED_P12" "$OUTPUT_P12"
STAGED_P12=""
echo -e "${GREEN}✓ Encrypted .p12 backup saved at ${OUTPUT_P12} (mode 600)${NC}"

if [ "$EXPORT_ONLY" -eq 1 ]; then
    echo -e "${YELLOW}--export-only set; skipping Keychain import and trust configuration.${NC}"
    exit 0
fi

echo -e "${BLUE}Step 4: Importing .p12 into login keychain (restricted to /usr/bin/codesign)...${NC}"
echo -e "${YELLOW}Enter the .p12 password in the macOS prompt when asked.${NC}"
security import "$OUTPUT_P12" \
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

echo ""
echo -e "${GREEN}============================================${NC}"
echo -e "${GREEN}✓ Anonymous local signing certificate ready!${NC}"
echo -e "${GREEN}============================================${NC}"
echo "  Identity CN: ${CN}"
echo "  Backup .p12: ${OUTPUT_P12} (keep backed up safely OUTSIDE the git repo)"
echo ""
echo "Next steps:"
echo "  1. Install locally:   ./install.sh \"${CN}\""
echo "  2. Verify signature:  codesign -dvv /Applications/PathChanger.app 2>&1 | grep -E 'Identifier=|Authority=|TeamIdentifier='"
echo "  3. Dry-run updater:   ./scripts/publish-personal-update.sh --dry-run --first-release"
