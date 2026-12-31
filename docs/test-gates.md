# Test gates: what each one proves

PathChanger has three automated test gates. They differ in build configuration and in what the test host can reach. **No gate here is a device test**: none of them touches an iPhone, starts a tunnel or elevates. Device and privileged tests stay opt-in (`PATHCHANGER_RUN_DEVICE_TESTS=1`, `PATHCHANGER_RUN_PRIVILEGED_TESTS=1`) and are run only by the owner, by hand.

| Gate | Where | Configuration | Managed Python runtime | Proves |
|---|---|---|---|---|
| CI "Build (Debug)" / "Build (Release)" (CircleCI `build-test` job) | CircleCI, Xcode 27.2 (Apple Silicon) | SwiftPM `swift build -c debug` and `-c release` only (A1: no `swift test`, which runs outside the app host) | Not used | The package compiles in Debug and Release. It runs no tests; the scheme gate does. |
| CI "Scheme Gate (ReleaseTesting)" (CircleCI `scheme-gate` job, step "Test Scheme (ReleaseTesting)") | CircleCI, Xcode 27.2 (Apple Silicon) | Xcode scheme test action, `ReleaseTesting` (`xcodebuild test`, ad-hoc signed) | Absent: managed-runtime tests skip | The committed `PathChanger.xcodeproj` (checked against `project.yml` first, never regenerated in CI) builds and its app-hosted suite passes under the release-derived `ReleaseTesting` configuration, with whole-module optimisation. |
| Local FlowDeck gate | Owner's Mac | Xcode scheme test action, `ReleaseTesting` (`flowdeck test`, through the test lock) | Present: `PATHCHANGER_MANAGED_RUNTIME_PRESENT=1` | Everything the scheme gate proves, plus the 71 managed-runtime tests (the real `scripts/location_bridge.py` and the managed runtime's Python), with no device. |

What none of them proves:

- **`ReleaseTesting` is not shipping `Release`.** It is release-derived but keeps testability and the DEBUG-only test hooks. A green gate says nothing about signing, notarization, Gatekeeper or the bundle (`CLAUDE.md` §9–§10).
- **No gate tests a phone.** The five modes over USB and Wi-Fi are checked only by the owner's device matrix (`PRODUCT_REQUIREMENTS.md` §10).
- **The CI gates do not run the managed runtime.** Runners have no managed Python runtime, so the tests that need it are skipped there (`PATHCHANGER_MANAGED_RUNTIME_PRESENT` is `0`); only the local FlowDeck gate runs them.

Environment for the scheme gate: `xcodebuild` passes only `TEST_RUNNER_`-prefixed variables to the test host, so the job sets every opt-in both plainly and with the prefix, all to `0`. `scripts/test_ci_scheme_gate.py` checks this statically, along with the configuration and the committed-project rule.

The scheme gate uses `xcodebuild` inside the CI configuration by owner decision (2026-12-01), because FlowDeck is not available on CI runners. Agents on the owner's Mac still use FlowDeck only (`AGENTS.md` decision 7). CircleCI is the only development CI (owner decision 2026-12-15); its five jobs, including the scheme gate, are required checks on `main` (Xcode 27.2). The GitHub release workflows run on the standard Apple Silicon `macos-26` runner with Xcode 26.6 pinned (avoiding `xcode-27` runner acquisition stalls).
