# Changelog

> **Status (2026-11, l-docs reconciliation):** the entries below are **historical**.
> The August-2026 audit lineage rated production-release confidence "not acceptable"
> (see `docs/archive/2026-08-audit/Consolidated-Source-Of-Truth-Aug-23-2026.md` §A); the production-remediation program
> (merged into `main` via PR #4 and follow-up PRs #5–#33) has since remediated findings F-01–F-26 and closed
> Stage 2 with owner-accepted device-gate limitations. **The app is NOT PRODUCTION
> READY** — nothing here is a release claim. Current truth lives in `README.md`,
> `AGENTS.md`, and `PRODUCT_REQUIREMENTS.md`.

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

Current unreleased state is the **production-remediation program** merged into
`main` (PR #4 and release-blocking engineering follow-ups PRs #5–#33; pending owner-only acceptance gates). Highlights relative to
the 1.0.0-era entries below: five user modes (Teleport, Jump Teleport, Two-Spot,
Multi-Spot, Joystick); USB/Wi-Fi Preferred Connection only (Auto/Random/Background
Daemon removed); hardened release pipeline (fail-closed signing/notarization,
env-var credential passing, pinned Sparkle); hardened subprocess/IPC/state handling;
dead modules removed (CloudSync, TelemetryService, MultiDeviceCoordinator,
SimulationEngine, MovementPhysics, Mapbox remnants, dead UI, HealthCheckServer,
CompanionHostService); iOS companion unsupported/not distributed. Stage 2 device
gates G1–G3 were NOT passed — Wi-Fi discovery visibility is a documented
real-device limitation (owner decision 2026-11-23, Option B).

### Added
- CI/CD pipeline with GitHub Actions
- Comprehensive error handling documentation
- Device cache race condition fixes with tunnel state observer
- GPX timestamp parsing with fallback formatters
- Joystick direction normalization for consistent movement speed
- Output size limiting for subprocess commands
- Centralized configuration constants

### Changed
- Consolidated hardcoded port values into AppConstants
- Improved error messages with recovery actions

### Fixed
- Device cache invalidation on tunnel disconnect
- Joystick diagonal movement speed consistency

## [1.0.0] - 2024-12-12

> Historical release record. Items below describe the 1.0.0-era codebase, not the
> current app: "Daemon"/"Auto" tunnel modes, multi-device support, and health
> monitoring as listed here were later removed or reworked (see Unreleased above).

### Added
- Initial release of PathChanger
- Support for iOS device location simulation via USB and WiFi tunnels
- Multiple tunnel modes: USB, WiFi, Daemon, Auto *(removed post-1.0.0 — USB/Wi-Fi Preferred Connection only)*
- GPX route import and playback
- Joystick-style manual location control
- Teleport to specific coordinates
- Multi-device support *(removed post-1.0.0 — MultiDeviceCoordinator deleted)*
- Persistent Python bridge for low-latency location updates
- Rate limiting and request queue management
- Health monitoring and automatic recovery *(reworked — bounded, cancelable, unprivileged recovery; no daemon)*
- macOS native SwiftUI interface
- Localization support (English, Japanese)

### Security
- Command validation for privileged operations
- Subprocess output size limiting
- Secure process ownership verification
- Input sanitization for coordinates and paths

[Unreleased]: https://github.com/abyssbugg/PathChanger/compare/v1.0.0...HEAD
[1.0.0]: https://github.com/abyssbugg/PathChanger/releases/tag/v1.0.0
