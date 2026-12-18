# Code review, quality and CI

The project is in active development and **not production ready**. These services validate
changes; none of them deploys, signs or releases anything.

| Service | Responsibility | Config | Status / owner action |
|---|---|---|---|
| **CircleCI** | The only development CI (owner decision 2026-12-15), on every push and pull request; its five jobs are the required checks on `main`: config/lockfile validation, Python tests, PyPI lock check, security scan, SwiftLint (baseline + size ratchet), SwiftPM Debug/Release builds (no tests), Xcode scheme gate (`ReleaseTesting`). Xcode 27.2, Apple Silicon (`m4pro.medium`). | `.circleci/config.yml` | Compiles (`validate_config`). Owner: in CircleCI, connect the `abyssbugg` GitHub organization and *Set up project* for `PathChanger` (use the existing config). |
| **GitHub Actions** | Release workflows (`release.yml`, `release-validation.yml`, which use the signing secrets) and the weekly `pymobiledevice3` bump proposal (off until the owner enables it); they stay on GitHub (owner decision 2026-12-16). No development CI: `ci.yml` was removed because CircleCI runs the same jobs. | `.github/workflows/` | Hosted runners run again since the account moved to GitHub Pro (2026-12-16). |
| **Codacy** | Static analysis, security and duplication: SwiftLint, Pylint, Bandit, ShellCheck, markdownlint, secret scanning. Gate: new issues on pull requests only; no coverage threshold yet. | `.codacy.yml` | Repository followed in Codacy (default coding standard, Codacy gate policy). Owner: confirm the tools above are enabled in the coding standard. |
| **CodeRabbit** | Reviews each pull request into `main`: bugs, state/transport truth, security, maintainability, performance, architecture. Linters already covered by Codacy/CI are disabled to avoid noise. | `.coderabbit.yaml` | Owner: install the CodeRabbit GitHub app on `abyssbugg/PathChanger`. |
| **Sourcery** | Python refactoring suggestions (`scripts/`, `Tests/python/`) and AI pull-request review. Swift is not covered by its rules. Review-only, never auto-applied. | `.sourcery.yaml` | GitHub app already installed (posts a check on pull requests). |

## How a change gets into `main`

1. Branch from the current `main`: `fix/<item>` (one item per branch), optional worktree under
   `~/.config/superpowers/worktrees/PathChanger/<item>`.
2. Failing test first, fix, local FlowDeck gate (`docs/test-gates.md`).
3. Open a pull request into `main`. CircleCI runs; CodeRabbit, Codacy and Sourcery
   review; the independent reviewer (Agent B) reviews.
4. The owner merges once checks pass and findings are resolved. No direct pushes to `main`,
   no force-push, no history rewrite.
5. Delete the branch and remove the worktree after merge.
