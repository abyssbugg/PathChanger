# Code review, quality and CI

The project is in active development and **not production ready**. These services validate
changes; none of them deploys, signs or releases anything.

| Service | Responsibility | Config | Status / owner action |
|---|---|---|---|
| **CircleCI** | CI on every push and pull request: config/lockfile validation, Python tests, PyPI lock check, security scan, SwiftLint (baseline + size ratchet), SwiftPM Debug/Release build and tests, Xcode scheme gate (`ReleaseTesting`). Xcode 27.2, Apple Silicon (`m4pro.medium`). | `.circleci/config.yml` | Compiles (`validate_config`). Owner: in CircleCI, connect the `abyssbugg` GitHub organization and *Set up project* for `PathChanger` (use the existing config). |
| **GitHub Actions** | The same CI jobs (`ci.yml`) plus the release workflows, which stay on GitHub because they use the signing secrets. | `.github/workflows/` | Runner fixed (CI-1). Owner: unlock the GitHub account's Actions billing. |
| **Codacy** | Static analysis, security and duplication: SwiftLint, Pylint, Bandit, ShellCheck, markdownlint, secret scanning. Gate: new issues on pull requests only; no coverage threshold yet. | `.codacy.yml` | Repository followed in Codacy (default coding standard, Codacy gate policy). Owner: confirm the tools above are enabled in the coding standard. |
| **CodeRabbit** | Reviews each pull request into `main`: bugs, state/transport truth, security, maintainability, performance, architecture. Linters already covered by Codacy/CI are disabled to avoid noise. | `.coderabbit.yaml` | Owner: install the CodeRabbit GitHub app on `abyssbugg/PathChanger`. |
| **Sourcery** | Python refactoring suggestions (`scripts/`, `Tests/python/`) and AI pull-request review. Swift is not covered by its rules. Review-only, never auto-applied. | `.sourcery.yaml` | GitHub app already installed (posts a check on pull requests). |

## How a change gets into `main`

1. Branch from the current `main`: `fix/<item>` (one item per branch), optional worktree under
   `~/.config/superpowers/worktrees/PathChanger/<item>`.
2. Failing test first, fix, local FlowDeck gate (`docs/test-gates.md`).
3. Open a pull request into `main`. CircleCI/GitHub Actions run; CodeRabbit, Codacy and Sourcery
   review; the independent reviewer (Agent B) reviews.
4. The owner merges once checks pass and findings are resolved. No direct pushes to `main`,
   no force-push, no history rewrite.
5. Delete the branch and remove the worktree after merge.
