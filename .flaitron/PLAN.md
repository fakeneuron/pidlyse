# Pidlyse — PLAN.md

## Vision

Pidlyse is a native macOS menu bar app (Swift + SwiftUI, M-series) that scans for stray and zombie processes — orphaned test runners, playwright-mcp instances, zombie Chrome helpers — and surfaces them with a badge count. One click expands a tray UI that leads with the likely strays, grouped by why each reads as stray, with in-use processes folded away and a per-row kill plus a bounded "Clean all". The goal is to replace the manual `ps aux | grep` ritual with a permanent, low-friction process hygiene tool that lives beside the clock.

See [`SPEC.md`](../SPEC.md) for the canonical workflow contract.

## High

(none)

## Medium

- [ ] **PID-113** [moderate]🧩 | tty-respawn-blind — TTY comebacks skip respawn detection (`RespawnHistory.swift:183`), so a supervisor restarting a server on a tty never sets `isRespawner` and Clean all keeps killing it. Unverified; from [[PID-112]] review.

- [ ] **PID-114** [moderate]🧩 | launcher-label-lost — A custom label on a launcher parent (`npx foo = My Tool`) is lost when its child folds in (`ScanCore.swift:252` launcher shortcut runs before the label check). Unverified; from [[PID-112]] review.

## Low

- [ ] **PID-092** [light] | readme-screenshots — Re-record `docs/screenshots/popover.png` and `clean-all.gif`: both date from 2026-07-03 and show the pre-[[PID-EPIC-086]] popover (PID-titled rows, kind groups, a Needs review section). Operator-recorded; refresh the alt text if the framing changes. From [[PID-086.N]] audit.

- [ ] **PID-110** [light]🔧 | release-gitleaks — `release.yml` runs no secret scan, unlike `test.yml`'s gitleaks step, so a `v*` tag on a commit that skipped `test.yml` publishes a DMG unscanned. Add the same gitleaks step ahead of `make build-release`. Surfaced by [[PID-108]]'s External review.

- [ ] **PID-115** [moderate]🧩 | disabled-kind-hides-rule — Unchecking a built-in kind silently hides custom-rule matches of that kind (`ScanCore.swift:218`). Decide if intended; else let explicit rules bypass `disabledKinds`. From [[PID-112]] review.

## Future Opportunities

- [ ] **PID-030** [medium]🧠 | notarize-and-sign — Replace ad-hoc signing with Developer ID + Apple notarization + stapling (and the Hardened Runtime entitlement notarization requires). Removes the Gatekeeper "Apple could not verify…" warning on the public download. **Deferred 2026-06-28** — gated on $99/yr Apple Developer Program enrollment (operator opted to defer). Until then the public-trust story rests on the public source + SHA-256 checksum (shipped via `make dmg` + release.yml) + the honest right-click→Open install note in the README "Security" section. (Confirmed home for the no-sandbox / Hardened-Runtime posture by the [[PID-EPIC-35]] security sweep — F3/F4 folded here, no duplicate child filed.)

## Completed

- [x] **PID-112** [moderate]🧩 | unprotect-removes-parent — Completed 2026-11-27.
- [x] **PID-107** [moderate]🧩 | respawn-vs-rerun — Completed 2026-11-26.
- [x] **PID-105** [moderate]🧩 | protected-path-match — Completed 2026-11-26.
- [x] **PID-111** [moderate]🧩 | custom-label-keeps-kind — Completed 2026-11-26.
- [x] **PID-106** [moderate]🧩 | custom-rule-keeps-risk — Completed 2026-11-26.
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

<!--
Task-line grammar (see .flaitron/core/SPEC.md §"Task-line format"):

  - [ ] **TASK-ID** [!critical] [model] | shortname — long description

All of `[!critical]`, `[model]`, and `| shortname` are optional.
-->
