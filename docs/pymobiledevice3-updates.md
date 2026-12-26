# pymobiledevice3 updates

PathChanger runs `pymobiledevice3` from a managed runtime it builds itself (`~/Library/Application Support/PathChanger/runtime/location`). The app is not sandboxed, so every package in that runtime runs with the user's full rights. For that reason the runtime is built only from a tested, hashed lock (owner decision 2026-11-30, `AGENTS.md` decision 15).

## The rule

- **Exact pin with hashes.** `scripts/requirements-location.in` names one exact version (`pymobiledevice3==11.49.1`, the device-tested version). `scripts/requirements-location.lock` lists every package with its hashes. The app installs with `--require-hashes --only-binary :all:`, so there are no source builds and no unhashed packages.
- **Python 3.13 only.** Any 3.13 patch release is fine; 3.14 or later and 3.12 or earlier are refused. The app looks for the newest pyenv 3.13.x first, then Homebrew `python@3.13`. With neither, it says: "Install Python 3.13 (brew install python@3.13, or pyenv install 3.13), then press Install pymobiledevice3."
- **Apple Silicon only** for v1 (`PRODUCT_REQUIREMENTS.md` §2.4). The lock is verified against PyPI for `macosx_14_0_arm64`.
- **Seven-day minimum age.** A new version is proposed only once it has been on PyPI for at least seven days, and the lock is compiled with `--exclude-newer` set to that cutoff, so no dependency is newer either.
- **Nothing updates by itself.** The app never runs `pip install -U`. Diagnostics reports, as a warning, when the installed runtime differs from the tested lock ("Tested lock"); it never blocks location work.

The tool behind all of this is `scripts/pymobiledevice3_lock.py` (`select`, `cutoff`, `check-lock`, `verify-pypi`, `probe-script`, `probe-check`); its tests run with `scripts/run-python-tests.sh`.

## Normal bump (weekly workflow)

`.github/workflows/pymobiledevice3-bump.yml` runs every Monday and can be started by hand (Actions → pymobiledevice3 Weekly Bump → Run workflow). It is **off** until the owner sets the repository variable `PYMOBILEDEVICE3_BUMP_ENABLED` to `true`.

When it runs, it:

1. Picks the newest `pymobiledevice3` at least seven days old (or the exact version typed into the manual run, which must also be seven days old). If that is already the pinned version, it stops.
2. Writes the new pin and compiles a universal hashed lock for Python 3.13 with uv 0.13.10, behind the seven-day cutoff.
3. Checks the lock, verifies every file against PyPI for `macosx_14_0_arm64`, installs it hash-checked and wheels-only into a fresh 3.13 venv, and runs the app's own capability probe (extracted from `PathChanger/Core/PythonPathResolver.swift`) against it.
4. Runs the Python tests.
5. Pushes a `pymobiledevice3-bump-<version>` branch and opens a pull request.

It **never merges** and never enables auto-merge. The owner then:

1. Closes and reopens the pull request (or pushes a commit to it) so CI runs; pull requests opened with the workflow token do not start CI by themselves.
2. Waits for every required check, including "Verify Location Lock Against PyPI".
3. Rebuilds a runtime from the new lock on a test Mac (see below) and runs the device test matrix in `PRODUCT_REQUIREMENTS.md` §10 (five modes over USB and Wi-Fi).
4. Merges only after that.

## Emergency bump

Use this only when a fix cannot wait seven days (for example, a security fix or a break with a new iOS release), and only with the owner's explicit approval.

1. Actions → pymobiledevice3 Weekly Bump → Run workflow.
2. Enter the exact version (for example `11.63.1`).
3. Type `APPROVED` in "emergency_owner_approved".

The age limit is lifted only for that manual run, with both fields filled in; a scheduled run never lifts it, and the run stops before doing anything if the version is missing. Every other check still runs, and the result is still only a pull request. Record the reason and the approval in the pull request.

## Rebuilding a runtime

After a merged bump, or when Diagnostics shows "Tested lock" as a warning ("Rebuild recommended"):

1. Make sure Python 3.13 is installed (`brew install python@3.13`, or `pyenv install 3.13`).
2. In PathChanger, press **Install pymobiledevice3** in Diagnostics (under the "Tested lock" warning) or on the dependency screen. The app builds the runtime from the bundled lock, checks the hashes and runs the capability probe.
3. Run Diagnostics again: "Tested lock" should read "Matches the tested lock (pymobiledevice3 <version>, <n> packages)".

Until the rebuild, PathChanger keeps using the current runtime. Never `pip install` into the managed runtime or into Apple's system Python.

## Tracking newer Python minor releases

`.github/workflows/python-compatibility-probe.yml` runs on the first of each month (and on manual `workflow_dispatch` with an optional `python_version` input, defaulting to `3.14`). It holds strictly read-only `contents: read` permissions, never modifies the repository or opens pull requests, and never runs on pushes or pull requests so it cannot block merges.

Each run compiles a temporary hashed lock behind the 7-day cutoff against `scripts/requirements-location.in`, checks `macosx_14_0_arm64` wheels on PyPI for the target Python minor (`scripts/pymobiledevice3_lock.py verify-pypi --python-version`), installs hash-checked wheels only, runs the six-capability probe from `PathChanger/Core/PythonPathResolver.swift`, and runs the Python location-helper unit tests. A failed run means readiness was not established; inspect the failed step to distinguish upstream incompatibility from runner, network, or tooling failures. PathChanger stays safely on Python 3.13. Upgrading to a newer Python minor still requires an intentional, reviewed pull request updating `AGENTS.md` decision 15 and passing the physical-iPhone matrix in `PRODUCT_REQUIREMENTS.md` §10.
