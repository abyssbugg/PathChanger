# PathChanger Code Signing & Notarization Procedures

> **Status note (2026-12-31, hybrid signing, anonymous local self-signed personal updates, & `macos-26` release runners):**
> the supported production publishing path is `.github/workflows/release.yml` — it runs on
> GitHub-hosted `macos-26` with `/Applications/Xcode_26.6.app/Contents/Developer` (PR #57
> `00a0876`, moving off stalled `xcode-27` acquisition seen in runs `51751328081` and
> `52250173205`), fails closed on missing secrets, imports the Developer ID certificate into
> a hardened temporary keychain, builds via `build-app-bundle.sh` under
> `REQUIRE_PRODUCTION_SIGNING=1`, notarizes and staples the DMG, verifies Gatekeeper/spctl,
> and Sparkle-signs the artifact. Non-publishing paid release validation drills run through
> the same fail-closed build, `Developer ID Application` signing, notarization, stapling,
> Gatekeeper (`spctl`), and Sparkle pipeline via `.github/workflows/release-validation.yml`
> (`macos-26` / `Xcode_26.6.app`) OR CircleCI's opt-in `main`-only `release-validation`
> workflow (`run_release_validation=true`, `release_tag=v1.0.0`, pinned to `xcode: 27.2.0`,
> secrets isolated in CircleCI Context `pathchanger-release-signing`, additionally enforcing
> DMG container signing/verification, `arm64`/`requirements-location.lock`/fail-closed
> `xattr`/tag-`HEAD` checks, and `CryptoKit` verification against bundled `SUPublicEDKey`).
> For personal local installs and isolated personal Sparkle updates on the owner's own Mac
> with **zero personal name or Apple ID email metadata** in signed binaries or public GitHub
> prerelease DMGs, use [Anonymous Local Self-Signed Signing](#anonymous-local-self-signed-signing-recommended-for-personal-use)
> and [Personal In-App Sparkle Updates](#personal-in-app-sparkle-updates-isolated-prerelease-channel)
> below (PR #59 `7b65b9d`). Free `Apple Development` (Personal Team) signing remains documented
> for local-only builds on your own Mac, but `scripts/publish-personal-update.sh` refuses
> Apple-issued personal certificates so no personal email leaks into public prerelease assets.
> Ad-hoc (`codesign -s -`) output is never a release artifact. PathChanger is
> **deliberately unsandboxed** (owner decision): the only entitlement in
> `Resources/PathChanger.entitlements` is `com.apple.security.cs.allow-jit = false`,
> and `ENABLE_HARDENED_RUNTIME=YES` applies to the Release configuration only.

## Table of Contents
1. [Anonymous Local Self-Signed Signing (Recommended for Personal Use)](#anonymous-local-self-signed-signing-recommended-for-personal-use)
2. [Personal In-App Sparkle Updates (Isolated Prerelease Channel)](#personal-in-app-sparkle-updates-isolated-prerelease-channel)
3. [Free Local Signing (Apple Development / Personal Team)](#free-local-signing-apple-development--personal-team)
4. [Distribution Signing](#distribution-signing)
5. [Notarization Process](#notarization-process)
6. [Troubleshooting](#troubleshooting)

---

## Anonymous Local Self-Signed Signing (Recommended for Personal Use)

If you want persistent local signing and in-app Sparkle updates on **your own Mac** without paying for an Apple Developer Program membership **and** without embedding your real name or Apple ID email into signed binaries or public GitHub prerelease DMGs, create a local self-signed Code Signing certificate with the fixed, non-identifying Common Name **`PathChanger Local Signing`**.

| Signing Tier | Apple Account Needed | Embeds Personal Name / Email? | Persists TCC / Keychain Grants Across Updates? | Supported in `publish-personal-update.sh`? | Hardened Runtime + Notarization + Gatekeeper on Other Macs? | Supported in `release.yml`? |
|---|---|---|---|---|---|---|
| **Ad-hoc (`-`)** | None | No | No (per-binary `cdhash` resets grants on rebuild) | **No** | No | **No** (`REQUIRE_PRODUCTION_SIGNING=1` rejects `-` / empty) |
| **Anonymous Local Self-Signed (`PathChanger Local Signing`)** | None | **No** (strictly `CN=PathChanger Local Signing`, no email/SAN/O=) | **Yes** (persistent `certificate leaf = H"<sha1>"` DR; 15-yr validity) | **Yes** (only accepted signer) | **No** (local Mac only; signed without Hardened Runtime so `Sparkle.framework` loads when `TeamIdentifier=not set`) | **No** (`REQUIRE_PRODUCTION_SIGNING=1` rejects non-`Developer ID Application:` identity names; notarization/`spctl` require Apple-issued Developer ID) |
| **Free `Apple Development` (Personal Team)** | Free Apple ID in Xcode | **Yes** (embeds Apple ID email / name; expires periodically) | Yes (while certificate is valid) | **No** (refused to avoid leaking personal Apple ID metadata into public prerelease assets) | **No** (local Mac only; cannot notarize or pass Gatekeeper elsewhere) | **No** (`REQUIRE_PRODUCTION_SIGNING=1` rejects non-`Developer ID Application:` identity names; notarization/`spctl` also reject them) |
| **Paid `Developer ID Application`** | Paid Apple Developer Program | Org/individual developer identity | Yes | **No** (use `release.yml` instead) | **Yes** (`notarytool` + `stapler` + `spctl`) | **Yes** (supported production path) |

> **Release contract unchanged:** `.github/workflows/release.yml`, `.github/workflows/release-validation.yml`, CircleCI's opt-in `main`-only `release-validation` workflow (`context: pathchanger-release-signing`), and `build-app-bundle.sh` under `REQUIRE_PRODUCTION_SIGNING=1` remain fail-closed for paid `Developer ID Application` signing, notarization, stapling, `spctl`, and Sparkle signing (with CircleCI also cryptographically verifying the DMG Sparkle signature against the app's bundled `SUPublicEDKey`). `REQUIRE_PRODUCTION_SIGNING` accepts only unset, `0`, or `1` (explicitly empty `""` fails closed). In `build-app-bundle.sh`, `REQUIRE_PRODUCTION_SIGNING=1` acts as a fail-closed identity-name guard — it rejects empty, `-`, `"PathChanger Local Signing"`, `Apple Development`, `Mac Developer`, missing/untrusted, ambiguous, or any keychain identity whose name does not start with `Developer ID Application:` (resolved against `SIGNING_KEYCHAIN_PATH` or the default keychain) before `swift build`, and forwards `--keychain "$SIGNING_KEYCHAIN_PATH"` to production `codesign` calls; it does not independently verify the Apple Developer ID certificate chain, which is enforced by the release workflows' paid Developer ID certificate import plus `notarytool` notarization and `spctl` Gatekeeper verification. Never set `REQUIRE_PRODUCTION_SIGNING=1` locally with a self-signed or free identity, and never commit a personal `DEVELOPMENT_TEAM` ID to `project.yml` or `PathChanger.xcodeproj/project.pbxproj`.
>
> **Agent boundary (`CLAUDE.md` §10):** `build-app-bundle.sh`, `build.sh`, `install.sh`, `scripts/publish-personal-update.sh`, and `scripts/setup-local-signing-cert.sh` remain owner-run scripts; coding agents must never execute them (only `--dry-run` of `setup-local-signing-cert.sh` is exercised inside isolated unit tests).

### Step 1: Create, Import, Trust, and Back Up `"PathChanger Local Signing"`

Run the owner-only certificate helper from the repository root:

```bash
# 1. Safe dry-run first (verifies RSA-4096 cert, extensions, and zero email/SAN; writes nothing):
./scripts/setup-local-signing-cert.sh --dry-run

# 2. Generate the 15-year (5475-day) anonymous Code Signing certificate, import into your
#    login keychain restricted to /usr/bin/codesign, trust strictly for Code Signing in your
#    user trust store, and write an encrypted 0600 backup .p12 OUTSIDE the git repository:
./scripts/setup-local-signing-cert.sh
```

What `./scripts/setup-local-signing-cert.sh` enforces:
- **Fixed non-identifying identity:** strictly `CN=PathChanger Local Signing` (no `emailAddress`, no Subject Alternative Name, no `O=`/`L=` personal fields), `CA:FALSE`, `Digital Signature`, and critical `Code Signing` EKU, generated with macOS `/usr/bin/openssl` (LibreSSL) for native Keychain PKCS#12 compatibility.
- **Safe storage & rollback:** runs under `umask 077`, serializes via `O_NOFOLLOW` + kernel `fcntl.flock` (`~/.local/state/pathchanger/local-cert-setup.lock`), prompts interactively for the `.p12` password (never passes `-P` on argv or `-A` allow-any-app), refuses any `--output` or `TMPDIR` inside a git repository/worktree, writes `~/.config/pathchanger/signing/PathChanger-Local-Signing.p12` (`0600`) atomically **only after** Keychain import, trust, and identity verification succeed, and rolls back incomplete Keychain imports (`security delete-identity -Z`) on error or interruption so retries stay clean.
- **Backup & restore on another Mac you own:** store `~/.config/pathchanger/signing/PathChanger-Local-Signing.p12` in a password manager or encrypted drive (never inside git). To restore and trust the exact same identity safely on another Mac (using a private `0700` temp directory so no predictable `/tmp` file can be substituted):
  ```bash
  (
    set -euo pipefail
    umask 077
    BACKUP_P12="/path/to/PathChanger-Local-Signing.p12"
    TMP_DIR="$(mktemp -d)"
    trap 'rm -rf "$TMP_DIR"' EXIT

    security import "$BACKUP_P12" \
      -k ~/Library/Keychains/login.keychain-db \
      -f pkcs12 \
      -T /usr/bin/codesign

    /usr/bin/openssl pkcs12 -in "$BACKUP_P12" -clcerts -nokeys -out "${TMP_DIR}/cert.pem"
    security add-trusted-cert \
      -r trustRoot \
      -p codeSign \
      -k ~/Library/Keychains/login.keychain-db \
      "${TMP_DIR}/cert.pem"
  )
  ```

### Step 2: One-Time Local Install & Verification (Required When Migrating Signers)

Because Sparkle validates code-signing continuity against the **currently installed** app bundle, run a one-time local reinstall with `"PathChanger Local Signing"` to migrate from any previous ad-hoc or `Apple Development` install:

```bash
# Owner-only local install into /Applications (requires write permission on /Applications):
./install.sh "PathChanger Local Signing"
APP_PATH="/Applications/PathChanger.app"

# Fallback if /Applications is not writable:
#   ./build.sh "PathChanger Local Signing"
#   APP_PATH="dist/PathChanger.app"        # or copy to ~/Applications and set APP_PATH="$HOME/Applications/PathChanger.app"

# Verify strict deep signature, zero personal metadata, persistent DR, and personal Sparkle feed
# against the exact bundle selected above:
codesign --verify --deep --strict --verbose=2 "$APP_PATH"
codesign -dvv "$APP_PATH" 2>&1 | grep -E 'Identifier=|Authority=|TeamIdentifier='
codesign -d -r- "$APP_PATH"
defaults read "${APP_PATH}/Contents/Info" SUFeedURL
```

Expected verification output:
- `Identifier=com.pathchanger.app`
- Exactly one `Authority=PathChanger Local Signing` (zero `@`, zero Apple ID, zero real name)
- `TeamIdentifier=not set` (and no Hardened Runtime `runtime` flag on the self-signed bundle, so macOS Library Validation does not reject embedded `Sparkle.framework` signed by the same self-signed cert)
- Designated Requirement pinned to `designated => identifier "com.pathchanger.app" and certificate leaf = H"<40-hex-sha1>"` (no per-binary `cdhash`)
- `SUFeedURL`: `https://github.com/abyssbugg/PathChanger/releases/download/personal-feed/appcast.xml`

Note: `build-app-bundle.sh` automatically classifies verified self-signed Code Signing certificates cryptographically (verifying the DER `tbsCertificate` self-signature, CN-only Subject/Issuer, and X509v3 `Code Signing` EKU), signs embedded `Sparkle.framework` components and the outer app inside-out by exact SHA-1 with `--timestamp=none` (no `--deep`, no `--options runtime`), and rewrites **only** the built bundle's `Contents/Info.plist` `SUFeedURL` to `personal-feed/appcast.xml`.

---

## Personal In-App Sparkle Updates (Isolated Prerelease Channel)

Once your installed `PathChanger.app` (`"$APP_PATH"` from Step 2 — `/Applications/PathChanger.app`, `~/Applications/PathChanger.app`, or `dist/PathChanger.app`) is signed with **`"PathChanger Local Signing"`**, you can check for and install subsequent personal updates directly from **PathChanger → Check for Updates…** or **Settings → About → Updates** without rebuilding manually each time.

How channel isolation and privacy protection work (PR #56 `8111b15` + PR #57 `00a0876` + PR #59 `7b65b9d`):

- **`Resources/Info.plist` stays production-only:** `SUFeedURL` in git always points at `https://github.com/abyssbugg/PathChanger/releases/latest/download/appcast.xml`.
- **Automatic bundle feed scoping for local non-production builds:** When `build-app-bundle.sh` signs locally with a verified anonymous self-signed certificate (or local `Apple Development:` identity) without `REQUIRE_PRODUCTION_SIGNING=1`, it rewrites **only** the built bundle's `Contents/Info.plist` `SUFeedURL` to `https://github.com/abyssbugg/PathChanger/releases/download/personal-feed/appcast.xml`. Production builds under `REQUIRE_PRODUCTION_SIGNING=1` never touch `SUFeedURL`.
- **Zero personal metadata in public prereleases:** `./scripts/publish-personal-update.sh` accepts **only** the fixed non-identifying self-signed certificate `"PathChanger Local Signing"`, verifies its cryptographic self-signature, CN-only DN, and `Code Signing` EKU, and asserts that both the outer app and embedded `Sparkle.framework` carry a single `Authority=PathChanger Local Signing`, no Hardened Runtime flag, no `cdhash` DR, and zero `@`/Apple-ID strings before packaging the DMG. Apple-issued `Apple Development` / `Developer ID` certificates and arbitrary custom CNs are rejected fail-closed.
- **Isolated prerelease tags (public repo visibility):** `./scripts/publish-personal-update.sh` publishes immutable `--prerelease` tags `v<VERSION>-personal.<BUILD>` (holding `PathChanger-<VERSION>.dmg` and `appcast.xml`) and updates the `--prerelease` `personal-feed` release pointer. Public production users on `/releases/latest/download/appcast.xml` never receive un-notarized personal builds automatically, and `.github/workflows/release.yml` skips all prereleases, `-personal` tags, and `personal-feed`. Because `abyssbugg/PathChanger` is a **public** GitHub repository, prerelease DMG and `appcast.xml` assets uploaded to GitHub Releases remain publicly visible and downloadable — using `"PathChanger Local Signing"` ensures those assets expose no personal name or Apple ID email.
- **xattr hygiene on modern macOS:** Both `scripts/publish-personal-update.sh` and the production/validation CI workflows reject forbidden extended attributes (`com.apple.FinderInfo`, `com.apple.ResourceFork`, `com.apple.quarantine`, `com.apple.fileprovider.fpfs#P`) fail-closed while allowing kernel-protected `com.apple.provenance` stamped by macOS 15+/26+ on local files.
- **Cryptographic Sparkle verification & local serialization:** Updates are signed with your Sparkle Ed25519 key in login Keychain (or `--ed-key-file`) and verified natively with `CryptoKit` against bundled `SUPublicEDKey` before upload. The script's `O_NOFOLLOW` + `fcntl.flock` lock (`$HOME/.local/state/pathchanger/personal-release.lock`) serializes concurrent runs for the **same macOS user account (`$HOME`) on one Mac only**; do not publish personal builds concurrently from different user accounts or Macs, because GitHub `personal-feed` updates are not locked across accounts or machines.

Owner-only workflow to publish a personal update (coding agents never run `scripts/publish-personal-update.sh` per `CLAUDE.md` §10):

1. Bump `CFBundleVersion` in `Resources/Info.plist` (must be a positive whole integer strictly greater than any previously published personal build; update `CFBundleShortVersionString` in `Resources/Info.plist` too if changing the marketing version), commit, and push `main`.
2. Dry-run locally first (builds, signs, verifies, and generates `appcast.xml` in a temporary directory without creating any GitHub release):
   ```bash
   # First personal release ever (when no personal prerelease exists yet):
   ./scripts/publish-personal-update.sh --dry-run --first-release

   # Subsequent personal releases (after bumping CFBundleVersion):
   ./scripts/publish-personal-update.sh --dry-run
   ```
3. Publish to the isolated personal prerelease channel (if you keep untracked local scratch folders such as `semantic-review/` in your checkout, either exclude them via `.git/info/exclude` or pass `--allow-dirty` once `git status` shows only intentional untracked scratch files):
   ```bash
   # First personal release ever:
   ./scripts/publish-personal-update.sh --first-release

   # Subsequent personal releases:
   ./scripts/publish-personal-update.sh
   ```
4. In your installed `PathChanger.app` (`"$APP_PATH"` from Step 2 — `/Applications/PathChanger.app`, `~/Applications/PathChanger.app`, or `dist/PathChanger.app`), open **PathChanger → Check for Updates…** (or **Settings → About → Updates**) to download, Ed25519-verify, and install the update in place while preserving your `"PathChanger Local Signing"` bundle identity and macOS privacy grants.

---

## Free Local Signing (Apple Development / Personal Team)

If you prefer not to create a self-signed certificate and only want to build and run PathChanger locally on **your own Mac** (without publishing personal Sparkle prereleases to GitHub), you can still sign local builds with a free Apple ID (`Apple Development` Personal Team certificate). Note that `Apple Development` certificates embed your personal name and Apple ID email inside `codesign -dvv`, expire periodically, and are **intentionally rejected** by `scripts/publish-personal-update.sh` to keep personal metadata out of public GitHub Releases.

### Step 1: Create Your Free `Apple Development` Certificate in Xcode

1. Open **Xcode** → **Settings** (`⌘,`) → **Accounts**.
2. Click **+** → **Apple Account** and sign in with your free Apple ID. It appears as **Your Name (Personal Team)**.
3. Select that Personal Team and click **Manage Certificates…**.
4. Click **+** and choose **Apple Development**. Xcode generates and installs a free `Apple Development` certificate in your login keychain.

### Step 2: Confirm Your Signing Identity

```bash
# List valid code-signing identities in your login keychain
security find-identity -v -p codesigning

# Expected output includes a line like:
# 1) A1B2C3D4E5F6... "Apple Development: your-email@example.com (XXXXXXXXXX)"
```

Use the quoted identity string in Step 3 Option B below. Check the certificate's Organizational Unit (`OU`) — reported as `TeamIdentifier=` by `codesign -dv --verbose=4` below (or in Keychain Access) — as the authoritative Personal Team ID, since the parenthetical suffix in an `Apple Development` Common Name is not guaranteed to match `OU` in every account configuration.

### Step 3: Build Locally Without Touching Committed Project Settings

- **Option A — Xcode GUI (owner manual workflow; agent-driven builds/tests/runs must use FlowDeck per `AGENTS.md` decision 7):**
  1. Open `PathChanger.xcodeproj` in Xcode.
  2. Select the **PathChanger** target → **Signing & Capabilities**.
  3. Temporarily enable **Automatically manage signing** and select your **Personal Team**, then build and run locally (`⌘R`).
  4. Revert any temporary project edits before committing (`project.yml` intentionally stays `CODE_SIGN_STYLE: Manual` and `CODE_SIGN_IDENTITY: "-"` so CI and other machines stay reproducible without personal Team IDs).
- **Option B — Owner local app bundle in `dist/` (do NOT set `REQUIRE_PRODUCTION_SIGNING=1`):**
  ```bash
  # Owner-only local convenience build (coding agents never run build.sh/install.sh/build-app-bundle.sh).
  # Replace IDENTITY with the exact quoted Personal Team identity printed by Step 2
  # (using a subshell with set -euo pipefail so an invalid/missing identity aborts even in interactive shells):
  (
    set -euo pipefail
    IDENTITY="Apple Development: your-email@example.com (XXXXXXXXXX)"
    [[ "$IDENTITY" == "Apple Development:"* ]] || { echo "Set IDENTITY to your Step 2 Apple Development identity" >&2; exit 1; }
    security find-identity -v -p codesigning | grep -F "\"$IDENTITY\"" >/dev/null

    # Sign and bundle locally (build-app-bundle.sh passes --options runtime --timestamp, so signing needs network access)
    ./build.sh "$IDENTITY"

    # Verify the local signature and inspect Authority / TeamIdentifier
    codesign --verify --deep --strict --verbose=2 dist/PathChanger.app
    codesign -dv --verbose=4 dist/PathChanger.app 2>&1 | grep -E 'Authority=|TeamIdentifier=|flags='
  )
  ```
  To install that locally signed bundle to `/Applications` (build → verify → backup → restore), run a single `./install.sh "$IDENTITY"` inside the same validated subshell (do not run concurrent installs). Installing into `/Applications` requires write permission on `/Applications` (standard macOS admin account); if your account cannot write to `/Applications`, launch `dist/PathChanger.app` directly or copy it into `~/Applications`.
- **Option C — SwiftPM compile check (unsigned CLI check):**
  ```bash
  swift build
  ```

### Limitations of Local & Personal Signing

- **Cannot notarize or distribute:** `xcrun notarytool` and `spctl -a -v` Gatekeeper acceptance on other Macs require a paid **Developer ID Application** certificate (see [Distribution Signing](#distribution-signing) below). Both self-signed (`"PathChanger Local Signing"`) and free `Apple Development` builds are **un-notarized**, intended strictly for the owner's own Mac, and personal prereleases remain publicly downloadable on GitHub Releases because `abyssbugg/PathChanger` is a public repository.
- **Periodic renewal (`Apple Development`):** Free Personal Team certificates expire periodically; reopen **Xcode → Settings → Accounts → Manage Certificates…** to renew, or switch to the 15-year anonymous `"PathChanger Local Signing"` certificate above.
- **No release claims:** Neither an anonymous self-signed build, a local `Apple Development` build, nor a personal prerelease satisfies `OWN-01` / `OWN-02` (paid `Developer ID` release signing, notarization, and public Sparkle release gates).

---

## Distribution Signing

### Prerequisites
- **Developer ID Application Certificate** (not Mac Development)
- Must be obtained from: https://developer.apple.com/account/resources/certificates
- Import certificate into Keychain (double-click .cer file or use Keychain Access)

### Step 1: Obtain Developer ID Certificate

1. Visit Apple Developer Account
2. Go to **Certificates, Identifiers & Profiles** → **Certificates**
3. Click **+** to create new certificate
4. Select **Developer ID Application**
5. Follow CSR upload process
6. Download and import certificate

### Step 2: Configure Distribution Signing

```bash
# Verify Developer ID certificate is installed
security find-identity -v -p codesigning | grep "Developer ID Application"

# Output example:
# A1B2C3D4E5F6G7H8I9J0 "Developer ID Application: Your Name (XXXXXXXXXX)"
```

### Step 3: Entitlements for Distribution

The authoritative file is `Resources/PathChanger.entitlements` (referenced by
`CODE_SIGN_ENTITLEMENTS` in `project.yml`; it is **not** copied into the bundle's
resource payload). Its current, deliberate contents are:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <!-- JIT Compilation: DISABLED (hardened-runtime entitlement; the app is
         deliberately UNSANDBOXED — see the file's own comments and F-21) -->
    <key>com.apple.security.cs.allow-jit</key>
    <false/>
</dict>
</plist>
```

Do **not** add App Sandbox category keys (`com.apple.security.network.*`,
`device.*`, `files.*`, `personal-information.*`): they are inert without the
`com.apple.security.app-sandbox` master key and the CI entitlements gate
(CircleCI `security-scan` → Check Entitlements) fails the build if they appear. Likewise do not
add `com.apple.security.get-task-allow` (breaks notarization) or
`com.apple.security.automation.apple-events` (no AppleEvents usage exists;
`NSAppleEventsUsageDescription` was removed from `Resources/Info.plist`).

### Step 4: Build for Distribution

The automated release workflow builds and signs the bundle via `swift build -c release`
followed by `./build-app-bundle.sh` under `REQUIRE_PRODUCTION_SIGNING=1`. The manual
signing, verification, packaging, and notarization steps below (Steps 5–6, Notarization
Steps 2–6, and the `notarize.sh` example) require the `xcodebuild archive` bundle
(`./PathChanger.xcarchive/Products/Applications/PathChanger.app`); owner reference only
(agent-driven work must use FlowDeck, never raw Apple CLIs):

```bash
# Archive via the XcodeGen-generated project (required for Steps 5–6 and Notarization below)
xcodebuild archive \
  -scheme PathChanger \
  -configuration Release \
  -archivePath ./PathChanger.xcarchive \
  -derivedDataPath ./build \
  -destination 'platform=macOS'
```

### Step 5: Code Sign the App

```bash
# Option A: Using codesign command (manual inside-out signing; avoids Apple-deprecated --deep
# for signing — matches build-app-bundle.sh, which signs Sparkle components and the outer app inside-out since PR #28 / ef4261e)
set -euo pipefail
IDENTITY="Developer ID Application: Your Name (TEAM_ID)"
APP="./PathChanger.xcarchive/Products/Applications/PathChanger.app"
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"

# 1. Sign nested Sparkle XPC services, Autoupdate, Updater.app, and Sparkle.framework
codesign --force --options runtime --timestamp --sign "$IDENTITY" "$SPARKLE/Versions/B/XPCServices/Installer.xpc"
codesign --force --options runtime --timestamp --sign "$IDENTITY" "$SPARKLE/Versions/B/XPCServices/Downloader.xpc"
codesign --force --options runtime --timestamp --sign "$IDENTITY" "$SPARKLE/Versions/B/Autoupdate"
codesign --force --options runtime --timestamp --sign "$IDENTITY" "$SPARKLE/Versions/B/Updater.app"
codesign --force --options runtime --timestamp --sign "$IDENTITY" "$SPARKLE"

# 2. Sign the outer app bundle with its entitlements
codesign --force \
  --options runtime \
  --timestamp \
  --verbose \
  --sign "$IDENTITY" \
  --entitlements Resources/PathChanger.entitlements \
  "$APP"

# After signing above, store notarization credentials in a keychain profile —
# omit --password so notarytool prompts interactively (never pass secrets on argv,
# which are visible to every local process via `ps`) — then zip the signed app bundle
# (`notarytool submit` accepts a ZIP, DMG, or PKG, not a raw `.app`).
notarytool store-credentials "pathchanger-notary" \
  --apple-id your-apple-id@example.com \
  --team-id XXXXXXXXXX

ditto -c -k --keepParent "$APP" PathChanger.zip

notarytool submit PathChanger.zip \
  --keychain-profile pathchanger-notary \
  --wait
```

### Step 6: Verify Code Signature

```bash
APP="./PathChanger.xcarchive/Products/Applications/PathChanger.app"

# Recursively verify the outer app and all nested Sparkle signatures
codesign --verify --deep --strict --verbose=2 "$APP"

# Check entitlements
codesign --display --entitlements - "$APP"

# Detailed signature info
spctl -a -v "$APP"
```

---

## Notarization Process

### Prerequisites
1. Developer ID Application certificate (already obtained above)
2. Apple ID with Developer Team membership
3. App-specific password for CI/CD (or use interactive mode)

### Step 1: Generate App-Specific Password

1. Visit: https://appleid.apple.com/account/manage
2. Go to **Security** → **App-Specific Passwords**
3. Generate new password for "PathChanger Deployment"
4. Save password securely (will use for notarization)

### Step 2: Create Notarization-Ready App

```bash
APP="./PathChanger.xcarchive/Products/Applications/PathChanger.app"

# Create DMG or ZIP for distribution from the signed archive app
# Option A: DMG (recommended for macOS apps)
hdiutil create -volname PathChanger \
  -srcfolder "$APP" \
  -ov -format UDZO \
  ./PathChanger.dmg

# Option B: ZIP
ditto -c -k --keepParent \
  "$APP" \
  PathChanger.zip
```

### Step 3: Submit for Notarization

```bash
# Using notarytool (newer, recommended - Xcode 13.1+)
# --keychain-profile reads the stored credentials; --password on argv is
# prohibited because argv is world-readable via `ps`.
notarytool submit PathChanger.dmg \
  --keychain-profile pathchanger-notary \
  --wait

# Output example:
# Submitting file for notarization...
# Request ID: 12345678-1234-1234-1234-123456789012
# Notarizing...
# Notarization complete! Status: Accepted
```

### Step 4: Retrieve Notarization Log

```bash
# Get submission info
notarytool info 12345678-1234-1234-1234-123456789012 \
  --keychain-profile pathchanger-notary

# Download detailed log
notarytool log 12345678-1234-1234-1234-123456789012 \
  --keychain-profile pathchanger-notary \
  > notarization-log.json

# Review for any issues
cat notarization-log.json
```

### Step 5: Staple Ticket to App

```bash
# After successful notarization, staple the ticket
xcrun stapler staple PathChanger.dmg

# Verify ticket is attached
xcrun stapler validate PathChanger.dmg

# Output should show: "The file PathChanger.dmg is notarized."
```

### Step 6: Final Distribution

```bash
# Create final distributable version
# The DMG now includes the notarization ticket and is ready for distribution

# Verify before distribution
codesign --verify --deep --verbose PathChanger.dmg
xcrun stapler validate PathChanger.dmg
spctl -a -v PathChanger.dmg
```

---

## Automated Notarization Script

For CI/CD environments, use this script:

```bash
#!/bin/zsh
# notarize.sh - Automated notarization script
# Credentials come from a keychain profile created once via (notarytool prompts for the password):
#   notarytool store-credentials "pathchanger-notary" \
#     --apple-id <id> --team-id <team>
# Omit --password and never pass it as a script argument — argv is world-readable via `ps`.

set -e

APP_PATH="${1:?Error: App path required}"
PROFILE="${2:-pathchanger-notary}"

# Create DMG
echo "Creating DMG..."
hdiutil create -volname PathChanger \
  -srcfolder "$APP_PATH" \
  -ov -format UDZO \
  ./PathChanger.dmg

# Submit for notarization with --wait flag (blocks until complete)
echo "Submitting for notarization..."
SUBMISSION=$(notarytool submit PathChanger.dmg \
  --keychain-profile "$PROFILE" \
  --wait 2>&1)

echo "$SUBMISSION"

# Extract Request ID
REQUEST_ID=$(echo "$SUBMISSION" | grep "Request ID:" | awk '{print $NF}')

if [ -z "$REQUEST_ID" ]; then
    echo "Error: Failed to extract Request ID"
    exit 1
fi

# Check status
STATUS=$(echo "$SUBMISSION" | grep "Status:" | awk '{print $NF}')

if [ "$STATUS" = "Accepted" ]; then
    echo "✓ Notarization accepted"
    
    # Get log
    echo "Downloading log..."
    notarytool log "$REQUEST_ID" \
      --keychain-profile "$PROFILE" \
      > notarization-log.json
    
    # Staple ticket
    echo "Stapling ticket..."
    xcrun stapler staple PathChanger.dmg
    
    echo "✓ Notarization complete"
    exit 0
else
    echo "✗ Notarization rejected: $STATUS"
    exit 1
fi
```

Usage:
```bash
chmod +x notarize.sh
./notarytool-store-credentials-first   # one-time: store the keychain profile
./notarize.sh ./PathChanger.xcarchive/Products/Applications/PathChanger.app pathchanger-notary
```

---

## Troubleshooting

### Issue: "Invalid signing identity"
**Solution:**
```bash
# List available identities
security find-identity -v -p codesigning

# Use exact certificate name from output
```

### Issue: "Code object is not signed at all"
**Solution:**
```bash
# Re-sign for LOCAL development only — ad-hoc output is never a release artifact
codesign -s - --force PathChanger.app
```

### Issue: "Notarization request denied - Invalid code signature"
**Checklist:**
- [ ] Using Developer ID Application certificate (not Developer ID Installer)
- [ ] Removed get-task-allow entitlement
- [ ] Included secure timestamp (automatic with codesign)
- [ ] All frameworks are code signed
- [ ] No unsigned binaries embedded

### Issue: "Hardened Runtime required"
**Solution:**
Hardened Runtime is a build setting, not an entitlement: `ENABLE_HARDENED_RUNTIME=YES`
is set for the **Release** configuration in `project.yml` (Debug and ReleaseTesting
stay ad-hoc/dev-signed). Verify the shipped signature carries the runtime flag:

```bash
codesign -dv --verbose=4 PathChanger.app 2>&1 | grep -i runtime
```

### Issue: "Notarization takes too long"
**Status check:**
```bash
notarytool info REQUEST_ID \
  --keychain-profile pathchanger-notary
```

---

## Security Checklist

- [ ] Using Developer ID Application certificate
- [ ] Removed all debug entitlements (get-task-allow)
- [ ] Included Hardened Runtime entitlements
- [ ] Code signed with timestamp
- [ ] All embedded frameworks code signed
- [ ] No unsigned binaries in bundle
- [ ] Notarization ticket stapled to DMG
- [ ] Tested on clean macOS system
- [ ] Verified with spctl
- [ ] Git tag created for release

---

## References

- [Apple Notarization Documentation](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)
- [Code Signing Guide](https://developer.apple.com/library/archive/documentation/Security/Conceptual/CodeSigningGuide/)
- [Hardened Runtime Capabilities](https://developer.apple.com/documentation/security/hardened-runtime)
