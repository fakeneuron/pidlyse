# Pidlyse — PLAN.md

## Vision

Pidlyse is a native macOS menu bar app (Swift + SwiftUI, M-series) that scans for stray and zombie processes — orphaned test runners, playwright-mcp instances, zombie Chrome helpers — and surfaces them with a badge count. One click expands a tray UI that leads with the likely strays, grouped by why each reads as stray, with in-use processes folded away and a per-row kill plus a bounded "Clean all". The goal is to replace the manual `ps aux | grep` ritual with a permanent, low-friction process hygiene tool that lives beside the clock.

See [`SPEC.md`](../SPEC.md) for the canonical workflow contract.

## High

- [ ] **PID-EPIC-117** [heavy]🧠 | scan-input-fail-closed — Make every scan input the sweep depends on fail closed, as PID-090/093 did for the port scan: a cwd `lsof` or `ps` that gives no answer pauses the sweep or reports a failed scan, never reads as "nothing protected" or "no strays". Discovery supplied by audit-repo 2026-12-10. Surfaced by audit-repo 2026-12-10 (Theme: Fail-closed coverage is per-input, not per-scan).
  - [x] **PID-117.2** [moderate]🧩 [unattended] | cwd-scan-fail-closed — Completed 2026-12-10.
  - [x] **PID-117.3** [moderate]🧩 | protect-by-member-cwd — Completed 2026-12-10.
  - [x] **PID-117.4** [light]🔧 | scan-pause-note — Completed 2026-12-10.
  - [ ] **PID-117.5** [moderate]🧩 | ps-scan-unavailable — `ScanCore.runPS` moves to `Shell.runReporting`; an unanswered `ps` marks the snapshot unavailable instead of publishing an empty list, the icon and popover say the scan failed, and `pidlyse list` / `clean` exit non-zero. Decide in Phase 1 whether the engine keeps the previous items or clears them.
  - [ ] **PID-117.N** [heavy]🧠 | scan-input-fail-closed audit

## Medium

- [ ] **PID-120** [moderate]🧩 | scoped-ignore-cwd-fail — While `cwdScanUnavailable` is set, `ScanCore.applyScopedIgnores` sees no cwds, so rows hidden by a cwd-scoped ignore reappear and can fire new-stray notifications. Decide whether to carry the last scan's result or hold their notifications; also fix the stale `ScanCore.swift:321` comment. Surfaced by the PID-117.2 review.
- [ ] **PID-121** [moderate]🧩 | member-cwd-churn — `ScanPipeline.mayBeProtected` holds a whole group out of the sweep when any one member's cwd is missing while a project is protected. A member that exits between `ps` and `lsof` (a Chrome renderer) drops a session-ended group from Clean all with no 🔒 or note. Decide: skip members no longer alive, or surface why. Surfaced by the PID-117.4 review.
- [ ] **PID-122** [moderate] | respawn-check-failed-ps — A kill whose follow-up `ps` fails (PID-117.5) skips the respawn fold, so a respawner reports `.gone`. Report unverified, or check at the next healthy scan.

## Low

- [ ] **PID-092** [light] | readme-screenshots — Re-record `docs/screenshots/popover.png` and `clean-all.gif`: both date from 2026-07-03 and show the pre-[[PID-EPIC-086]] popover (PID-titled rows, kind groups, a Needs review section). Operator-recorded; refresh the alt text if the framing changes. From [[PID-086.N]] audit.
- [ ] **PID-EPIC-118** [light]🔧 | readme-trust-drift — README's public-trust copy trails the code. Discovery supplied by audit-repo 2026-12-10. Surfaced by audit-repo 2026-12-10 (Theme: Docs trail the code at the trust edge).
  - [ ] **PID-118.2** [light]🔧 | readme-security-and-states — §Security says the docker trust check guards "a docker-kill" (PID-097 removed that route; `docker` runs only for Containers-tab listing/stats); §Menu Bar States names a "ghost outline"/"filled icon" and "Safe kills"/"Review items" where `AppDelegate.updateIcon` draws `cpu` / `cpu.fill` / `arrow.2.circlepath`, red = sweepable strays, yellow = strays none sweepable.
  - [ ] **PID-118.N** [light]🔧 | readme-trust-drift audit

## Future Opportunities

- [ ] **PID-030** [medium]🧠 | notarize-and-sign — Replace ad-hoc signing with Developer ID + Apple notarization + stapling (and the Hardened Runtime entitlement notarization requires). Removes the Gatekeeper "Apple could not verify…" warning on the public download. **Deferred 2026-06-28** — gated on $99/yr Apple Developer Program enrollment (operator opted to defer). Until then the public-trust story rests on the public source + SHA-256 checksum (shipped via `make dmg` + release.yml) + the honest right-click→Open install note in the README "Security" section. (Confirmed home for the no-sandbox / Hardened-Runtime posture by the [[PID-EPIC-35]] security sweep — F3/F4 folded here, no duplicate child filed.)

## Completed

- [x] **PID-119** [moderate]🧩 | cwd-missing-per-row — Completed 2026-12-10.
- [x] **PID-116** [light] | brand-casing-visitor-paths — `legal/brand-casing.json` now names `README.md` and `integrations/raycast/README.md` as visitor copy; `brand-casing-check.py` passes strict with 0 hits (no visitor-copy fixes needed); no tasknote. Completed 2026-12-05.
- [x] **PID-115** [moderate]🧩 | disabled-kind-hides-rule — Completed 2026-11-27.
- [x] **PID-114** [moderate]🧩 | launcher-label-lost — Completed 2026-11-27.
- [x] **PID-113** [moderate]🧩 | tty-respawn-blind — Completed 2026-11-27.
- [x] **PID-110** [light]🔧 | release-gitleaks — `release.yml` now runs the same pinned, checksum-verified gitleaks step as `test.yml` right after checkout, ahead of the tests and `make build-release`; no tasknote. Completed 2026-11-27.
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
