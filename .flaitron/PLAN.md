# Pidlyse — PLAN.md

## Vision

Pidlyse is a native macOS menu bar app (Swift + SwiftUI, M-series) that scans for stray and zombie processes — orphaned test runners, playwright-mcp instances, zombie Chrome helpers — and surfaces them with a badge count. One click expands a tray UI that leads with the likely strays, grouped by why each reads as stray, with in-use processes folded away and a per-row kill plus a bounded "Clean all". The goal is to replace the manual `ps aux | grep` ritual with a permanent, low-friction process hygiene tool that lives beside the clock.

See [`SPEC.md`](../SPEC.md) for the canonical workflow contract.

## High

- [ ] **PID-105** [moderate]🧩 | protected-path-match — Protected-project entries are compared as raw strings against the scan's `~`-abbreviated cwd (`ScanPipeline.isProtected` → `CwdResolver.isUnderPrefix`), so an entry written as an absolute `/Users/…/code/x` path, or in a different letter case than the cwd `lsof` reports, protects nothing and "Clean all" sweeps that project. Canonicalize both sides once in core (expand `~`, `realpath(3)` for on-disk case) for protected entries and scoped `@` ignores, name the accepted forms in the Settings caption, and add absolute-path and case cases to `ScanPipelineTests`. Surfaced by audit 2026-11-26 (Finding #1, Critical).
- [ ] **PID-106** [moderate]🧩 | custom-rule-keeps-risk — A custom rule relabels its match to `.custom`, whose fixed `.moderate` tier replaces a built-in `.high` (`node`, `uvicorn`, `docker`, LLM server), so labelling a long-running `node` server makes it sweepable by "Clean all" once it reads as a stray. In `ScanCore.makeItem` keep the more cautious of `.moderate` and the built-in kind's tier (the label changes, the kill-safety doesn't); add a `CustomRuleTests` case pinning a `node` match at `.high` and outside `ScanPipeline.isSweepable`; drop the stale "always Needs Review / never auto-killable" wording from the Settings caption, README §Features, SPEC.md (§Classification, file map) and the `ScanEngine.customRules` doc. Surfaced by audit 2026-11-26 (Finding #2, Critical).
- [ ] **PID-111** [moderate]🧩 | custom-label-keeps-kind — A custom label hides the built-in kind from kind-keyed rules: `StrayVerdict.isSessionTooling` (a labelled MCP server can be swept mid-session), `ScanCore.collapseTrees` (folds `.custom` pairs across rules), `disabledKinds`. Keep the detected kind on `ProcessItem` and key those on it; test each. Found in PID-106 review.

## Medium

- [ ] **PID-107** [moderate]🧩 | respawn-vs-rerun — `RespawnHistory.recording` counts any same-signature process started after a verified kill as a respawn, including the user re-running the same command in a terminal, and `ScanEngine.killability` then swaps that signature's ✕ for the respawner badge for the rest of the session. Count a comeback only when the new process has no TTY (carry `hasTTY` on `RespawnHistory.Observation`), weighing the `nodemon`-in-a-terminal false negative in Discovery; cover it in `RespawnHistoryTests` and `ScanEngineLifecycleTests` and update SPEC.md's respawn paragraph. Surfaced by audit 2026-11-26 (Finding #3, Medium).

## Low

- [ ] **PID-092** [light] | readme-screenshots — Re-record `docs/screenshots/popover.png` and `clean-all.gif`: both date from 2026-07-03 and show the pre-[[PID-EPIC-086]] popover (PID-titled rows, kind groups, a Needs review section). Operator-recorded; refresh the alt text if the framing changes. From [[PID-086.N]] audit.

- [ ] **PID-110** [light]🔧 | release-gitleaks — `release.yml` runs no secret scan, unlike `test.yml`'s gitleaks step, so a `v*` tag on a commit that skipped `test.yml` publishes a DMG unscanned. Add the same gitleaks step ahead of `make build-release`. Surfaced by [[PID-108]]'s External review.

## Future Opportunities

- [ ] **PID-030** [medium]🧠 | notarize-and-sign — Replace ad-hoc signing with Developer ID + Apple notarization + stapling (and the Hardened Runtime entitlement notarization requires). Removes the Gatekeeper "Apple could not verify…" warning on the public download. **Deferred 2026-06-28** — gated on $99/yr Apple Developer Program enrollment (operator opted to defer). Until then the public-trust story rests on the public source + SHA-256 checksum (shipped via `make dmg` + release.yml) + the honest right-click→Open install note in the README "Security" section. (Confirmed home for the no-sandbox / Hardened-Runtime posture by the [[PID-EPIC-35]] security sweep — F3/F4 folded here, no duplicate child filed.)

## Completed

- [x] **PID-108** [light]🔧 [unattended] | release-test-gate — Completed 2026-11-26.
- [x] **PID-109** [light] | settings-copy-drift — Two Settings captions predated the stray-first popover: Notifications now says it alerts on likely strays not seen earlier this session (`ScanEngine.newStrays`), and Protected projects says protect / un-protect lives in a row's right-click menu (no 🔒 button, no Safe section). Surfaced by audit 2026-11-26 (Finding #5, Medium), fixed inline.
- [x] **CORE-001** [moderate] | grok-block-adoption — Completed 2026-11-10.
- [x] **PID-104** [light] [unattended] | port-registry-citation — Completed 2026-11-10.
- [x] **PID-103** [moderate] | scan-now-dismissals-and-url-seam — Completed 2026-11-05.
- [x] **PID-099** [medium]🧩 [unattended] | pid-keyed-session-caches — Completed 2026-11-05.
- [x] **PID-100** [light]🔧 [unattended] | dead-test-only-symbols — Completed 2026-11-05.
- [x] **PID-098** [light]🔧 [unattended] | url-scan-keeps-dismissals — Completed 2026-11-05.
- [x] **PID-097** [medium]🧩 | docker-stop-pid-collision — Completed 2026-11-05.
- [x] **PID-102** [light] | stale-core-comments — `ScanCore.swift` header named the abandoned PID-EPIC-27 LaunchAgent helper as a consumer (now the `pidlyse` CLI); `KillService.swift` said "Kill logic lives here" against its own header (it lives in `KillCore`). Comment-only. Surfaced by audit 2026-11-05 (Finding #6, Low), fixed inline.
- [x] **PID-101** [light] | port-registry-pointer — AGENTS.md §Conventions, SPEC.md (2 lines) and `PortRegistry.swift`'s header comments named natabula `docs/PORT-REGISTRY.md`, now a row-less template; they now name the live registry natabula's `port_registry` key resolves to. Surfaced by audit 2026-11-05 (Finding #5, Medium), fixed inline.
- [x] **PID-096** [light]🔧 | ci-workflow-hardening — Completed 2026-10-29.
- [x] **PID-095** [medium]🧩 | nil-token-kill-guard — Completed 2026-10-29.
- [x] **PID-094** [medium]🧩 | url-clean-gate — Completed 2026-10-29.
- [x] **PID-091** [light] | spaced-display-path — Completed 2026-10-18.
- [x] **PID-093** [light] | port-demotion-fail-open — Completed 2026-10-18.
- [x] **PID-090** [medium] | port-scan-fail-open — Completed 2026-10-18.
- [x] **PID-EPIC-086** [heavy]🧠 | stray-utility-ux — Completed 2026-10-17.
  - [x] **PID-086.1** [frontier]💎 | stray-utility-ux discovery — Completed 2026-10-15.
  - [x] **PID-086.2** [heavy]🧠 | stray-verdict-core — Completed 2026-10-16.
  - [x] **PID-086.3** [medium]🧩 | row-identity — Completed 2026-10-17.
  - [x] **PID-086.4** [medium]🧩 | stray-first-popover — Completed 2026-10-17.
  - [x] **PID-086.5** [light]🔧 | cli-stray-parity — Completed 2026-10-17.
  - [x] **PID-086.N** [heavy]🧠 | stray-utility-ux audit — Completed 2026-10-17.
- [x] **PID-089** [light] [unattended] | stray-reason-order — Completed 2026-10-17.
- [x] **PID-087** [light] [unattended] | spaced-path-names — Completed 2026-10-17.
- [x] **PID-088** [light] [unattended] | port-bound-sweep — Completed 2026-10-17.
- [x] **PID-EPIC-079** [heavy]🧠 | consumer-seams — Completed 2026-10-15.
  - [x] **PID-079.2** [light]🔧 | clean-log-merge-on-write — Completed 2026-10-08.
  - [x] **PID-079.3** [medium]🧩 [unattended] | shell-run-timeout — Completed 2026-10-08.
  - [x] **PID-079.4** [light]🔧 [unattended] | scan-on-launch — Completed 2026-10-10.
  - [x] **PID-079.5** [light]🔧 [unattended] | cli-clean-exit-status — Completed 2026-10-10.
  - [x] **PID-079.6** [heavy]🧠 | shared-scan-pipeline — Completed 2026-10-15.
  - [x] **PID-079.7** [light]🔧 | settings-keys-in-core — Completed 2026-10-15.
  - [x] **PID-079.N** [heavy]🧠 | consumer-seams audit — Completed 2026-10-15.
- [x] **PID-EPIC-080** [light]🔧 | docs-plan-currency — Completed 2026-10-15.
  - [x] **PID-080.2** [light]🔧 [unattended] | readme-disk-footprint — Completed 2026-10-08.
  - [x] **PID-080.3** [light]🔧 [unattended] | plan-completed-rotation — Completed 2026-10-08.
  - [x] **PID-080.N** [light]🔧 | docs-plan-currency audit — Completed 2026-10-08.
- [x] **PID-EPIC-078** [heavy]🧠 | test-safety-net — Completed 2026-10-15.
  - [x] **PID-078.2** [medium]🧩 [unattended] | core-test-target — Completed 2026-10-08.
  - [x] **PID-078.3** [heavy]🧠 | engine-lifecycle-tests — Completed 2026-10-15.
  - [x] **PID-078.4** [light]🔧 | core-tests-per-type — Completed 2026-10-15.
  - [x] **PID-078.N** [medium]🧩 [unattended] | test-safety-net audit — Completed 2026-10-15.
- [x] **PID-085** [medium]🧩 [unattended] | clean-log-main-thread — Completed 2026-10-12.
- [x] **PID-084** [medium]🧩 [unattended] | clean-log-lock-hygiene — Completed 2026-10-12.
- [x] **PID-082** [medium]🧩 [unattended] | clean-log-append-lock — Completed 2026-10-12.
- [x] **PID-081** [light]🔧 [unattended] | coverage-follows-core-tests — Completed 2026-10-12.
- [x] **PID-063** [medium]🧠 | docker-scope-trim — Completed 2026-10-07.
- [x] **PID-076** [light] [unattended] | ci-build-cli — Completed 2026-10-07.
- [x] **PID-074** [medium] [unattended] | checkout-action-floor — Completed 2026-10-07.
- [x] **PID-075** [medium] | port-registry-sync — Completed 2026-10-07.
- [x] **PID-077** [light] | docs-layering — Completed 2026-10-07.
- [x] **PID-083** [medium] | flaitron rename review — Completed 2026-10-05.
- [x] **PID-073** [light] | inspector-ppid-grouping — Completed 2026-09-25.
- [x] **PID-069** [medium]🧠 | respawn-per-identity-watches — Completed 2026-09-25.
- [x] **PID-070** [light]🔧 | row-layout-legibility — Completed 2026-09-25.

<!--
Task-line grammar (see .flaitron/core/SPEC.md §"Task-line format"):

  - [ ] **TASK-ID** [!critical] [model] | shortname — long description

All of `[!critical]`, `[model]`, and `| shortname` are optional.
-->
