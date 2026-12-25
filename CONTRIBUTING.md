# Contributing to PathChanger

## Code Style

### SwiftLint Enforcement
- All Swift code must pass SwiftLint validation
- CI runs `scripts/lint.sh` (SwiftLint plus the size ratchet) on every PR using a SHA-256-pinned SwiftLint `0.65.1` binary (see `.circleci/config.yml`)
- Install locally: `brew install swiftlint` and confirm `swiftlint version` prints `0.65.1`; if Homebrew has moved ahead of CI's pin, install `portable_swiftlint.zip` `0.65.1` from the SwiftLint GitHub release so local lint matches CI
- Run before committing: `scripts/lint.sh --base-ref origin/main` (checks new SwiftLint violations against `.swiftlint-baseline.json` and size rules against `.swiftlint-size-ratchet.json`)

### Swift Conventions
- Follow Swift API Design Guidelines
- Use meaningful variable/function names
- Add documentation comments for public APIs
- Maintain existing architectural patterns (SwiftUI, Actors, Combine)

## Pull Request Process

### Before Submitting
1. Fork the repository and create a feature branch
2. Run the app-hosted `ReleaseTesting` scheme gate via FlowDeck (see [docs/test-gates.md](docs/test-gates.md)) and Python tests (`scripts/run-python-tests.sh`)
3. Verify SwiftLint and size ratchets pass: `scripts/lint.sh --base-ref origin/main`
4. Check SwiftPM-only coverage when needed: `./scripts/coverage.sh` (app-hosted tests are not included)

### CI Pipeline
All PRs trigger automated checks on CircleCI (`.circleci/config.yml`), the only development CI:
- **Config & Lockfile Validation**: release-config coherence, W1 SwiftPM/Xcode-wrapper lockfile convergence, generated-project parity — all required gates
- **Build**: Debug + Release configurations via `swift build`
- **Scheme Gate (ReleaseTesting)**: the Xcode scheme's test action under `ReleaseTesting` on the committed project with a 120 s per-test timeout (`-test-timeouts-enabled YES -default-test-execution-time-allowance 120`) and device, privileged, and managed-runtime tests off. What each gate proves, and what none proves: [docs/test-gates.md](docs/test-gates.md)
- **Coverage**: not measured in CI at present (the SwiftPM test job was retired by A1); measure locally with `scripts/coverage.sh`
- **Lint**: `scripts/lint.sh` (SwiftLint against `.swiftlint-baseline.json`, size rules against `.swiftlint-size-ratchet.json`; install and lint failures fail the job)
- **Security**: secret-pattern scan, `scripts/check-sensitive-data.py` identity gate, entitlements lint (unsandboxed contract enforced)

### Review Process
- PRs target `main` or `develop` branches
- Require 1 approving review
- All CI checks must pass (green status)
- Address review feedback promptly

## Testing Requirements

### Standards
- **All tests must pass** — the suite is 60+ XCTest files / ~2,200 tests (currently ~2,350 across the app-hosted suite); CI runs the app-hosted Scheme Gate (`ReleaseTesting`, 120 s per-test timeout) with device, privileged, and managed-runtime tests disabled; the SwiftPM job only builds
- **Code coverage** (SwiftPM-only, excluding app-hosted tests) is measured via `scripts/coverage.sh`; there is no enforced percentage threshold — do not claim a coverage number without a fresh measurement
- Add tests for new features/bug fixes; device- and privilege-dependent tests stay opt-in via `PATHCHANGER_RUN_DEVICE_TESTS=1` and `PATHCHANGER_RUN_PRIVILEGED_TESTS=1`

### Running Tests
See [docs/test-gates.md](docs/test-gates.md) for what each test gate proves. Plain `swift test` runs outside the app bundle (where `Bundle.main` is `xctest`, so resource, localization, and layout tests skip or fail); use FlowDeck for the full local `ReleaseTesting` scheme gate (including the 71 managed-runtime tests when `PATHCHANGER_MANAGED_RUNTIME_PRESENT=1` and the managed runtime are installed). Agent-driven development must use FlowDeck only for Apple builds and tests (`AGENTS.md` decision 7).

```bash
# Run the full local app-hosted scheme gate (ReleaseTesting) via FlowDeck
PATHCHANGER_MANAGED_RUNTIME_PRESENT=1 flowdeck test -w PathChanger.xcodeproj -s PathChanger -D 'My Mac'

# Run Python helper and tooling tests
scripts/run-python-tests.sh

# Run SwiftLint baseline and size-ratchet check
scripts/lint.sh --base-ref origin/main

# Generate SwiftPM-only HTML coverage report (app-hosted tests are not included)
./scripts/coverage.sh --html
```

### Test Suites
- Unit tests: `Tests/PathChangerTests/`
- Integration tests: Device/tunnel workflows
- Performance tests: Latency/memory benchmarks
- Security tests: Input validation, injection prevention

## Commit Format

Use **Conventional Commits** specification:

```
<type>(<scope>): <subject>

<body>

<footer>
```

### Types
- `feat`: New feature
- `fix`: Bug fix
- `docs`: Documentation changes
- `style`: Code style (formatting, no logic change)
- `refactor`: Code restructuring
- `test`: Adding/updating tests
- `chore`: Maintenance tasks

### Examples
```
feat(device): add iOS 18+ caution indicator

Surfaces an advisory caution banner for iOS 18 and newer devices
without blocking location simulation.

Closes #123
```

```
fix(tunnel): resolve race condition in device cache

Adds proper actor isolation to prevent concurrent access
issues in DeviceManager.

Fixes #456
```

## Good First Issues

New contributors can start with:
- **Add more preset locations** - Expand quick location library
- **Create sample GPX routes** - Add example routes for testing
- **UI/UX improvements** - Enhance interface polish
- **Performance optimizations** - Improve latency/memory usage
- **Documentation translations** - Add localization support

## Development Workflow

1. **Fork** the repository
2. **Create** feature branch: `git checkout -b feature/amazing-feature`
3. **Commit** changes: `git commit -m 'feat: add amazing feature'`
4. **Push** to branch: `git push origin feature/amazing-feature`
5. **Open** Pull Request with clear description

## Questions?

- **Issues**: [GitHub Issues](https://github.com/abyssbugg/PathChanger/issues)
- **Discussions**: [GitHub Discussions](https://github.com/abyssbugg/PathChanger/discussions)

---

**Thank you for contributing to PathChanger!**

## Code review, quality and CI

CircleCI, GitHub Actions, Codacy, CodeRabbit and Sourcery are described in [docs/review-and-ci.md](docs/review-and-ci.md), including the pull-request workflow into `main`.
