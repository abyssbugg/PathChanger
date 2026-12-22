# PathChanger Code Signing & Notarization Procedures

> **Status note (2026-11, production remediation F-21/F-22):** the supported
> production signing path is `.github/workflows/release.yml` — it fails closed on
> missing secrets, imports the Developer ID certificate into a hardened temporary
> keychain, builds via `build-app-bundle.sh` under `REQUIRE_PRODUCTION_SIGNING=1`,
> notarizes and staples the DMG, verifies Gatekeeper/spctl, and Sparkle-signs the
> artifact. The manual steps below are reference material for the owner; they are
> not the release path and ad-hoc (`codesign -s -`) output is never a release
> artifact. PathChanger is **deliberately unsandboxed** (owner decision): the only
> entitlement in `Resources/PathChanger.entitlements` is
> `com.apple.security.cs.allow-jit = false`, and `ENABLE_HARDENED_RUNTIME=YES`
> applies to the Release configuration only.

## Table of Contents
1. [Development Signing](#development-signing)
2. [Distribution Signing](#distribution-signing)
3. [Notarization Process](#notarization-process)
4. [Troubleshooting](#troubleshooting)

---

## Development Signing

### Step 1: Set Up Development Signing Identity

```bash
# List available signing identities
security find-identity -v -p codesigning

# Output should show: "iPhone Developer" or "Mac Developer" certificates
```

### Step 2: Configure Xcode for Development

1. Open `PathChanger.xcodeproj` in Xcode
2. Navigate to: **Build Settings** → **Code Signing**
3. Set the following:
   - **Code Signing Identity**: Automatic (Xcode will select)
   - **Provisioning Profile**: Automatic
   - **Team**: Your Apple Developer Team ID

### Step 3: Verify Development Build

```bash
# Build for development
swift build

# Should complete without code signing errors
```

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
