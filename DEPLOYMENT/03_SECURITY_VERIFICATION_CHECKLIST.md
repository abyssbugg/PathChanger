# PathChanger Security Verification Checklist

> **Status note (2026-11, production remediation):** several items below were
> verified or corrected during the F-01–F-26 remediation lanes — entitlements are
> now deliberately unsandboxed (`allow-jit=false` only), the dormant
> `HealthCheckServer` and the iOS companion host were removed, subprocess
> execution goes through `BoundedProcessRunner`/`ProcessEnvironment` allowlists,
> and CI gained real gates (`check-sensitive-data.py`, entitlements lint,
> lockfile/wrapper validators). Items marked "verify" still need owner sign-off
> on the release candidate; historical coverage percentages are not current
> evidence.

## Pre-Release Security Audit

### 1. Code Security Review
- [ ] **Input Sanitization Verified**
  - File: `Core/ArgumentSanitizer.swift`
  - Status: All command arguments sanitized
  - Test: Run `ArgumentSanitizerTests` suite
  - Command: `./scripts/test.sh --filter ArgumentSanitizerTests` (or FlowDeck `flowdeck test --only PathChangerTests/ArgumentSanitizerTests` for agent-driven runs)

- [ ] **Subprocess Resource Safety**
  - File: `Device/DevLocationBridge.swift`, `Device/TunneldManager.swift`, `Core/PythonPathResolver.swift`, `Core/BoundedProcessRunner.swift`
  - Status: all raw `Process` runners go through `BoundedProcessRunner` — separated stdout/stderr pipes drained and closed, output capped, SIGTERM→SIGKILL escalation, cancellation-aware
  - Test: Run `FileDescriptorLeakTests`
  - Command: `./scripts/test.sh --filter FileDescriptorLeakTests`

- [ ] **Process Timeout Protection**
  - File: `Device/DevLocationBridge.swift`
  - Timeout: 30 seconds per injection
  - Status: Enforced with DispatchSemaphore

- [ ] **Memory Safety**
  - Actor-based concurrency: All main thread access protected
  - No unsafe pointers in production code
  - Status: Swift memory safety enabled (default)

### 2. Cryptography & Entitlements
- [ ] **No Hardcoded Credentials**
  - Searched codebase for API keys, tokens, passwords
  - Status: No hardcoded secrets found

- [ ] **Entitlements Review** (`Resources/PathChanger.entitlements`)
  - [x] NO `com.apple.security.get-task-allow` (debug only)
  - [x] `com.apple.security.cs.allow-jit` = **false** (deliberate; app is unsandboxed)
  - [x] NO App Sandbox keys at all — app is deliberately UNSANDBOXED (owner decision F-21); sandbox category keys are inert and CI-gated out
  - [x] NO `com.apple.security.automation.apple-events` (no AppleEvents usage; `NSAppleEventsUsageDescription` removed)
  - Status: Verified safe for distribution — re-verify on the release candidate

- [ ] **Code Signing**
  - [ ] Uses Developer ID Application certificate
  - [ ] NOT local development certificate
  - [ ] Includes secure timestamp
  - [ ] All frameworks signed

### 3. Dependency Security

**Direct Dependencies:** None (Swift Package Manager only)

**System Dependencies:**
- [ ] pymobiledevice3 (via Python subprocess)
  - [ ] Injection points sanitized: YES
  - [ ] Timeout enforced: 30s per command
  - [ ] Output validated: YES
  - [ ] Error handling: Comprehensive

- [ ] MultipeerConnectivity (Apple framework)
  - [ ] Status: N/A for the shipping macOS app — the iOS companion package is UNSUPPORTED/not distributed and its macOS host service was removed (F-05). Do not reintroduce without owner decision + pairing/auth + device acceptance.

### 4. Network Security
- [ ] **No Hardcoded Network Endpoints**
  - Status: All device communication via local tunnel/helper channels

- [ ] **TLS/Encryption**
  - [ ] Device channels: lockdown/RSD/RemotePairing per pymobiledevice3
  - [ ] Status: Verified — no app-layer listener remains (dormant `HealthCheckServer` on 127.0.0.1:7331 was removed, F-19)

- [ ] **Network Isolation**
  - [ ] No remote API calls
  - [ ] Local-only communication
  - [ ] No data exfiltration vectors

### 5. File System Security
- [ ] **No Unsafe File Operations**
  - Pipe handles: Closed in defer blocks
  - File descriptors: Properly managed
  - Temporary files: Using system tmp directory
  - Status: File handling audit passed

- [ ] **GPX File Parsing**
  - File: `GPX/GPXParser.swift`
  - [ ] XML injection prevention: XMLParser safe, regular files only
  - [ ] Path traversal prevention: NO path concatenation
  - [ ] Size/depth caps enforced: 20 MB file limit, 200,000-point cap (`GPXParser.maximumFileBytes`/`maximumPointCount`); import runs off-main via `RouteLibraryManager`

### 6. Process Security
- [ ] **Subprocess Hardening**
  - [ ] ASLR enabled: YES (system default)
  - [ ] Stack canaries: YES (system default)
  - [ ] Position-independent executable: YES (Xcode default)
  - [ ] No shell injection: YES (sanitized arguments)

- [ ] **Child Process Cleanup**
  - [ ] Process termination: Guaranteed on scope exit
  - [ ] Signal handling: SIGTERM + SIGKILL fallback
  - [ ] Zombie process prevention: YES

### 7. User Data Protection
- [ ] **Local Persistence & Sensitive Data Posture**
  - [ ] User-saved Favorites/Recents (`UserDefaults`), saved routes (`routes.json`), and managed-helper session recovery state (`helper.json`, mode `0o600`) persist coordinates intentionally; production logs redact labeled coordinates (without a leading `+` sign, so `lat=+37.5` is not matched), parenthesized decimal `(lat, lon)` pairs where both values include decimals, and bare unparenthesized decimal coordinate pairs in valid latitude/longitude ranges (`-90..90`, `-180..180`) with at least two fractional digits and optional `+`/`-` signs (leaving three-part semantic versions such as `11.49.1`, single-decimal versions such as `17.4`, timestamps, hyphenated tokens, unit suffixes, and integer pairs such as `(37, -122)` intact, while comma-separated two-decimal numbers in range can still match; see `PathChanger/Core/Logger.swift`), and `FileLogger` is disabled by default
  - [ ] Device credentials not stored
  - [ ] Tunnel tokens not logged
  - [x] Tracked `HEAD` and CircleCI fail-closed scans (`scripts/check-secrets.py`, `scripts/check-sensitive-data.py` with `PATHCHANGER_PERSONAL_NAMES`) are clean; pre-remediation git commit history (containing no live credentials or signing keys) is intentionally kept immutable to preserve tags and audit evidence hashes (owner retains the option to perform a coordinated history rewrite before any public marketing release)

- [ ] **Logging Security**
  - File: `Core/Logger.swift`
  - [ ] Sensitive data sanitized in logs
  - [ ] No passwords/tokens in debug output
  - [ ] Log rotation enabled (if persistent)

### 8. Runtime Security
- [ ] **Memory Corruption Prevention**
  - Swift memory safety: YES (default)
  - No buffer overflows possible
  - Bounds checking: Automatic

- [ ] **Exception Handling**
  - All try/catch blocks present
  - No unhandled exceptions
  - Graceful error recovery

- [ ] **Race Conditions**
  - Actor-based isolation: YES
  - No shared mutable state: Verified
  - Concurrent access: Safe via MainActor

### 9. Reverse Engineering Prevention
- [ ] **Debugging Disabled in Release**
  - [ ] NO get-task-allow entitlement
  - [ ] Debugger cannot attach
  - [ ] Status: Verified in entitlements

- [ ] **Symbols Stripped (Optional)**
  - [ ] Debug symbols removed in release build
  - [ ] Binary size optimized
  - [ ] Note: stripping must happen before/with signing — stripping a signed bundle invalidates the signature; verify with `codesign --verify` afterward

### 10. Threat Modeling Review

#### Threat: Location Data Interception
- **Mitigation:** Tunnel-based communication (encrypted by iOS system)
- **Status:** ✓ PROTECTED

#### Threat: Command Injection via GPS Coordinates
- **Mitigation:** Argument sanitization in ArgumentSanitizer
- **Status:** ✓ PROTECTED

#### Threat: File Descriptor Exhaustion DoS
- **Mitigation:** Defer blocks ensure cleanup (2 FDs/call max, freed immediately)
- **Status:** ✓ PROTECTED

#### Threat: Process Credential Exposure
- **Mitigation:** No credential persistence, timeout enforcement
- **Status:** ✓ PROTECTED

#### Threat: Malicious GPX File Parsing
- **Mitigation:** XML safe parsing (XMLParser), size limits, coordinate validation
- **Status:** ✓ PROTECTED

#### Threat: Side-Channel Attacks
- **Mitigation:** Timing-constant operations not critical path
- **Status:** ✓ ACCEPTABLE RISK

### 11. Compliance Review
- [ ] **macOS Compatibility**
  - Minimum deployment target: macOS 14.0 (`project.yml` / `Package.swift` platforms)
  - Status: Modern, supported versions

- [ ] **Privacy Compliance**
  - [ ] NO unauthorized location tracking
  - [ ] Explicit user consent required
  - [ ] NO personal data collection
  - [ ] NO analytics/telemetry

- [ ] **Export Compliance**
  - [ ] Not subject to EAR encryption regulations
  - [ ] Only uses standard Apple-exempt HTTPS/TLS (Sparkle feed checks, MapKit) and local USB/Wi-Fi device channels (lockdown/RSD/RemotePairing); MultipeerConnectivity is not used in the shipping macOS app (F-05)
  - [ ] Status: Self-certified for export

### 12. Performance Security
- [ ] **DoS Prevention**
  - [ ] Rate limiting: per-priority sliding-window caps — high 2/s, normal 5/s, low 10/s (`AppConstants.PriorityLimits`, `Core/Constants.swift`); the dev bridge's `RateLimiter` admits 12 tokens/s refill with capacity 10 and a 50 ms floor (`DevLocationBridge.makeRateLimiter`)
  - [ ] Timeout: bounded subprocess execution via `BoundedProcessRunner` (stream caps, SIGTERM→SIGKILL escalation)
  - [ ] Memory limits: <150MB sustained
  - File: `Core/RateLimiter.swift`, `Core/BoundedProcessRunner.swift`

- [ ] **Resource Exhaustion**
  - [ ] CPU: <20% during single injection
  - [ ] Memory: <150MB during operation
  - [ ] File descriptors: <100 active
  - Status: Performance tests verify

### 13. Third-Party Code Review
- [ ] **No third-party frameworks**
  - Status: Pure Swift + Apple frameworks only
  - External dependency: pymobiledevice3 (via subprocess, not linked)

- [ ] **Apple Frameworks Security**
  - SwiftUI: ✓ Secure by default
  - MultipeerConnectivity: N/A in shipping macOS app (`PathChangerCompanion` is unsupported/not distributed; macOS companion host removed in F-05)
  - Foundation: ✓ Audited

### 14. Test Coverage Review

Historical percentages below predate the remediation suite (~2,200 tests); treat as
stale until re-measured on the release candidate. Canonical local verification:
app-hosted `ReleaseTesting` scheme gate via FlowDeck (see `docs/test-gates.md`),
`scripts/run-python-tests.sh`, `scripts/lint.sh --base-ref origin/main`,
and `python3 scripts/check-sensitive-data.py`. `PATHCHANGER_RUN_DEVICE_TESTS=1`
and `PATHCHANGER_RUN_PRIVILEGED_TESTS=1` stay unset — device and privileged tests remain skipped.

| Test Suite | Coverage | Critical | Status |
|-----------|----------|----------|--------|
| ArgumentSanitizerTests | historical | YES | re-verify |
| GPXParserTests | historical | YES | re-verify |
| LocationCoordinateTests | historical | YES | re-verify |
| RateLimiterTests | historical | MEDIUM | re-verify |
| PerformanceTests | historical | MEDIUM | re-verify |
| FileDescriptorLeakTests | historical | CRITICAL | re-verify |

### 15. Release Build Verification

Run before release:
```bash
# Full security verification
./DEPLOYMENT/01_PRE_DEPLOYMENT_VERIFICATION.sh

# Expected: All checks pass
# Required: 0 failed checks
```

---

## Sign-Off

### Security Lead Review
- [ ] Name: _______________________
- [ ] Date: ________________________
- [ ] Approved for Release: YES / NO

### Development Lead Review
- [ ] Name: _______________________
- [ ] Date: ________________________
- [ ] Approved for Release: YES / NO

### Final Release Approval
- [ ] All security checks passed
- [ ] No outstanding vulnerabilities
- [ ] Code signing ready
- [ ] Notarization ready

---

## Post-Release Monitoring

After release, monitor:
1. User crash reports (if crash reporting enabled)
2. macOS unified log / `~/Library/Logs/PathChanger/` for security-category `[SECURITY]` audit lines
3. Security advisories (Apple security updates)
4. Notarization failures (if resubmitting)

---

## Emergency Security Contact

In case of security vulnerability discovery:
1. Do NOT publicly disclose
2. Create private security patch
3. Contact apple-security@apple.com if framework issue
4. Prepare emergency notarization bundle

---

## References

- [OWASP macOS Security](https://owasp.org/www-community/attacks/Privilege_escalation)
- [Apple Security Guidelines](https://developer.apple.com/documentation/security)
- [CWE/SANS Top 25](https://cwe.mitre.org/top25/)
