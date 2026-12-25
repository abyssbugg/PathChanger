> **Status correction (2026-10-25):** this document predates the August-2026 audit
> lineage, which rates production-release confidence "not acceptable"
> (see `docs/archive/2026-08-audit/Consolidated-Source-Of-Truth-Aug-23-2026.md` §A). Treat historical claims here as
> superseded by the audit lineage and the requirements ledger in
> docs/requirements-ledger-2026-10-25.md.

# PathChanger Deployment and Acceptance

> **Remediation update (2026-11):** the production-remediation program hardened the
> packaging path. `build-app-bundle.sh` is now fail-closed (`REQUIRE_PRODUCTION_SIGNING=1`
> rejects ad-hoc/empty identities and makes signing/verification fatal — this is the
> path `release.yml`/`release-validation.yml` use), `install.sh` is non-destructive
> (build → verify → backup → restore, never deletes the installed app up front), and
> `build.sh`/`install.sh` are local-only conveniences not invoked by any release
> workflow. The supported release path is a published GitHub release (`v*` tag) →
> `release.yml` (signed, notarized, stapled, Sparkle-signed DMG + appcast).

## Current status

**Not release-ready / NOT PRODUCTION READY.** Automated tests are necessary but do not replace physical USB/Wi-Fi acceptance, visual review, signing, notarization, or owner sign-off. Stage 2 device-acceptance gates G1–G3 are **not passed** (owner decision 2026-11-23: close with the Wi-Fi discovery visibility limitation documented). Historical performance numbers and unchecked templates are not release evidence.

## Safety rules

- Build and test the feature branch before integration.
- Keep the protected `main` checkout available as rollback until acceptance completes.
- Never run the entire hardware-gated test class against an attached phone.
- Never start an elevated tunnel without explicit owner approval.
- Never report Apply or Clear success without provider acknowledgement.
- Never include raw device identifiers, private endpoints, or credentials in evidence.
- Do not publish a GitHub release during local acceptance.

## Artifact construction

Supported build paths, in order of authority:

1. **Release workflow (production):** publish a GitHub release with a `vMAJOR.MINOR.PATCH` tag matching `Info.plist`. `release.yml` validates config/lockfiles/wrapper parity, requires all signing+notarization+Sparkle secrets (fail-closed), builds via `swift build -c release` + `build-app-bundle.sh` under `REQUIRE_PRODUCTION_SIGNING=1`, verifies bundle hygiene, creates and notarizes/staples the DMG, Sparkle-signs it, and generates `appcast.xml`.
2. **Local development:** Xcode (`PathChanger.xcodeproj`, regenerated from `project.yml` via XcodeGen) or FlowDeck for agent-driven builds/tests/runs — Debug, Release, and the `ReleaseTesting` test configuration.
3. **Local convenience scripts (owner-run, never a release artifact):**
   - `./build.sh [identity]` — builds a local bundle into `dist/` (ad-hoc `-` by default, or pass a local `Apple Development` Personal Team identity string; see `02_CODE_SIGNING_PROCEDURES.md`).
   - `./build-app-bundle.sh [identity]` — fail-closed bundler; without `REQUIRE_PRODUCTION_SIGNING=1` it produces local dev builds only (ad-hoc `-` by default, or a local `Apple Development` identity; not publishable).
   - `./install.sh [identity]` — non-destructive local install to `/Applications` (build → verify → backup → restore; requires write permission on `/Applications` and should not be run concurrently).

Agent-driven Apple builds, tests, launches, logs, and UI automation must use FlowDeck.
## Required gates

1. Confirm feature and remote commit identities match.
2. Resolve the managed Python dependency snapshot and verify required capabilities.
3. Run focused tests for changed components.
4. Run the complete `ReleaseTesting` suite with zero failures.
5. Build one fresh Release bundle from that exact commit.
6. Complete visual review in light/dark appearance and accessibility inspection.
7. Complete ten core physical cases: five user modes over USB and Wi-Fi.
8. Verify interruption, disconnect, helper death, preserve-and-quit, relaunch adoption, and explicit Clear.
9. Confirm no app, helper, location, or tunnel process remains after teardown.
10. Perform code signing, notarization, and owner sign-off before distribution.

## Physical case evidence

For every case record the selected device alias, observed physical transport, actual DVT channel, requested coordinate, acknowledged coordinate, generation, request suffix, hold interval, independent phone observation, and final teardown state. Redact device IDs and endpoint addresses.

Stop preserves the last acknowledged coordinate. Explicit Clear is the only normal destructive reset. A timeout is uncertain until reconciliation proves the durable provider result.

## Supporting documents

- `TUNNEL_MODES.md` — transport/channel selection and safety
- `02_CODE_SIGNING_PROCEDURES.md` — signing and notarization
- `03_SECURITY_VERIFICATION_CHECKLIST.md` — security review
- `04_PERFORMANCE_BASELINE.md` — template for fresh measurements
- `05_UAT_SIGN_OFF.md` — owner acceptance record

A checked box, old benchmark, or UI-only exercise is not proof of hardware correctness. Release readiness exists only after all current gates have dated evidence tied to the exact release commit.