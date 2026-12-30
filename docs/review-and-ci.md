# Code review, quality and CI

The project is in active development and **not production ready**. The default development CI
and code-review services below validate changes and never deploy, sign, or release anything.
Production release publishing stays in GitHub Actions (`.github/workflows/release.yml`), while
non-publishing signed/notarized/Sparkle release validation drills are supported in a hybrid model
via both `.github/workflows/release-validation.yml` and CircleCI's opt-in `main`-only
`release-validation` workflow (`run_release_validation=true`, isolated to CircleCI context
`pathchanger-release-signing`).

| Service | Responsibility | Config | Status / owner action |
|---|---|---|---|
| **CircleCI** | The only development CI (owner decision 2026-12-15), running its five required jobs (`validate` workflow, default `run_release_validation=false`) on every push and pull request: config/lockfile validation, Python tests, PyPI lock check, security scan, SwiftLint (baseline + size ratchet), SwiftPM Debug/Release builds (no tests), Xcode scheme gate (`ReleaseTesting`, 120 s per-test timeout). Also hosts an opt-in `main`-only non-publishing `release-validation` workflow (`run_release_validation=true`, `context: pathchanger-release-signing`, no shared SPM cache) executing `REQUIRE_PRODUCTION_SIGNING=1 ./build-app-bundle.sh "$MACOS_DEVELOPER_ID_APPLICATION"`, DMG signing/notarization/stapling/`spctl`, and `CryptoKit` `SUPublicEDKey` signature verification. Xcode 27.2, Apple Silicon (`m4pro.medium`). | `.circleci/config.yml` | Connected and enforced: all five `validate` jobs are required status checks on `main` branch protection (`strict: true`, `required_conversation_resolution: true`), and `PATHCHANGER_PERSONAL_NAMES` runs fail-closed in `security-scan`. Owner configures CircleCI context `pathchanger-release-signing` when running paid `run_release_validation=true` drills. |
| **GitHub Actions** | Release workflows (`release.yml`, `release-validation.yml`, which use the signing secrets) and the Python maintenance workflows (`pymobiledevice3-bump.yml`, enabled via `PYMOBILEDEVICE3_BUMP_ENABLED=true`, and monthly read-only `python-compatibility-probe.yml`); they stay on GitHub (owner decision 2026-12-16). No development CI: `ci.yml` was removed because CircleCI runs the same jobs. | `.github/workflows/` | GitHub Pro active. Non-Xcode Python maintenance workflows run on standard Apple Silicon `macos-26` runners (hosted `xcode-27` runner acquisition failed after `15m` on both `release-validation.yml` run `51751328081` and `pymobiledevice3-bump.yml` run `52250173205`). CircleCI's opt-in `main`-only `release-validation` workflow provides the macOS fallback for paid release drills (`OWN-01`/`OWN-02`). |
| **Codacy** | Static analysis, security and duplication: SwiftLint, Pylint, Bandit, ShellCheck, markdownlint, secret scanning. Gate: new issues on pull requests only; no coverage threshold yet. | `.codacy.yml` | Active on pull requests into `main` (posts a PR status check; SwiftLint/Bandit/Pylint/ShellCheck enabled). |
| **CodeRabbit** | Reviews each pull request into `main`: bugs, state/transport truth, security, maintainability, performance, architecture. Linters already covered by Codacy/CI are disabled to avoid noise. | `.coderabbit.yaml` | Active on pull requests into `main` (posts check and inline review comments). |
| **Sourcery** | Python refactoring suggestions (`scripts/`, `Tests/python/`) and AI pull-request review. Swift is not covered by its rules. Review-only, never auto-applied. | `.sourcery.yaml` | Active on pull requests into `main` (posts check and review comments; cubic AI reviewer also active on PRs). |

## How a change gets into `main`

1. Branch from the current `main`: `fix/<item>` (one item per branch), optional worktree under
   `~/.config/superpowers/worktrees/PathChanger/<item>`.
2. Failing test first, fix, local FlowDeck gate (`docs/test-gates.md`).
3. Open a pull request into `main`. CircleCI runs; CodeRabbit, Codacy and Sourcery
   review; the independent reviewer (Agent B) reviews.
4. The owner merges once checks pass and findings are resolved. No direct pushes to `main`,
   no force-push, no history rewrite.
5. Delete the branch and remove the worktree after merge.
