# Contributing to PathChanger

## Code Style

### SwiftLint Enforcement
- All Swift code must pass SwiftLint validation
- CI automatically runs `swiftlint lint` on every PR (see `.github/workflows/ci.yml`)
- Install locally: `brew install swiftlint`
- Run before committing: `swiftlint lint --strict`

### Swift Conventions
- Follow Swift API Design Guidelines
- Use meaningful variable/function names
- Add documentation comments for public APIs
- Maintain existing architectural patterns (SwiftUI, Actors, Combine)

## Pull Request Process

### Before Submitting
1. Fork the repository and create a feature branch
2. Run tests locally: `./scripts/test.sh` (wraps `swift test` with scratch-path/framework-linking workarounds for iCloud-synced checkouts; plain `swift test` also works in a normal checkout)
3. Verify SwiftLint passes: `swiftlint lint --strict`
4. Check code coverage: `./scripts/coverage.sh`

### CI Pipeline
All PRs trigger automated checks (`.github/workflows/ci.yml`):
- **Config & Lockfile Validation**: release-config coherence, W1 SwiftPM/Xcode-wrapper lockfile convergence, generated-project parity — all required gates
- **Build**: Debug + Release configurations via `swift build`
- **Tests**: `swift test --enable-code-coverage` with `PATHCHANGER_RUN_DEVICE_TESTS=0` (SwiftPM Debug; device tests stay skipped)
- **Scheme Gate (ReleaseTesting)**: the Xcode scheme's test action under `ReleaseTesting` on the committed project, with device, privileged and managed-runtime tests off. What each gate proves, and what none proves: [docs/test-gates.md](docs/test-gates.md)
- **Coverage**: `llvm-cov` export to `coverage.lcov` (fails the job on error; no external upload)
- **Lint**: `scripts/lint.sh` (SwiftLint against `.swiftlint-baseline.json`, size rules against `.swiftlint-size-ratchet.json`; install and lint failures fail the job)
- **Security**: secret-pattern scan, `scripts/check-sensitive-data.py` identity gate, entitlements lint (unsandboxed contract enforced)

### Review Process
- PRs target `main` or `develop` branches
- Require 1 approving review
- All CI checks must pass (green status)
- Address review feedback promptly

## Testing Requirements

### Standards
- **All tests must pass** — the suite is 60+ XCTest files / ~2000 tests; CI runs `swift test` with device tests disabled
- **Code coverage** is measured via `scripts/coverage.sh` / CI `llvm-cov` export; there is no enforced percentage threshold — do not claim a coverage number without a fresh measurement
- Add tests for new features/bug fixes; device- and privilege-dependent tests stay opt-in via `PATHCHANGER_RUN_DEVICE_TESTS=1`

### Running Tests
```bash
# Run all tests
swift test

# Run with coverage
swift test --enable-code-coverage

# Generate HTML coverage report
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
feat(device): add iOS 18+ version detection

Implements version parsing in Device model and validation
in DevLocationBridge to detect unsupported iOS versions.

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
