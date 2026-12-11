# AGENTS.md — Pidlyse

Native macOS menu bar app. Full design in [`SPEC.md`](SPEC.md).

## Workflow

This project uses **flaitron** for task tracking. The canonical workflow contract lives at `.flaitron/core/SPEC.md` — read it before starting non-trivial work.

- Plans live in `.flaitron/PLAN.md`. Once `## Completed` outgrows its bound, closed rows rotate verbatim into an append-only `.flaitron/PLAN-ARCHIVE.md` (absent until the first rotation) — `.flaitron/core/SPEC/plan-filing.md` §"`## Completed` rotation".
- Tasknotes live in `.flaitron/tasknote/<TASK-ID>.md` while active and `.flaitron/tasknote/archive/<area>/<TASK-ID>.md` once closed.
- Start a task with `/ft-task <TASK-ID>`: it scaffolds the tasknote and drives Phase 1 Discovery before any code is written. Agents without `/ft-task` follow `.flaitron/core/SPEC/procedures/ft-task.md` (via `.flaitron/core/<platform>/procedures/ft-task.md` where one exists).
- `/ft-task` flags: `--debug` (hypothesis-first bug cadence), `--loop` (iterate Phase 2↔3 to a machine-checkable target — `.flaitron/core/SPEC/loop.md`), `--micro` (one `## ⚡ Notes` log in place of the phase checklists), `--fast` (suppresses conditional gates; `/ft-refactor`'s own `--fast` only skips its review pause), and `--unattended` (no operator present: gates park the tasknote instead of asking; never together with `--fast` — `.flaitron/core/SPEC/gate-postures.md` §"`--unattended` operator posture"). `/ft-close-epic` and `/ft-file-task` take `--unattended` too.
- Peer skills: `/ft-file-task [ID]` (`--park`, `--starter`), `/ft-open-epic [ID]` (`--deep`), `/ft-close-epic <ID>`, `/ft-refactor <target>` (plans only: a read-only survey, then an epic of children — it never edits source). Which shape fits which work: `.flaitron/core/SPEC/tasknote-selection.md` §"When to use a tasknote (and when not to)"; epics: `.flaitron/core/SPEC/epic.md`.
- Utilities: `/ft-seed-unattended` seeds `[unattended]` across an existing plan, preparing the rows its predicate declines, and never writes unconfirmed (`.flaitron/core/SPEC/unattended-candidacy.md` §"Seeding an existing plan"); `/ft-import-task` files notes written elsewhere into this plan, read-only on the source (`.flaitron/core/SPEC/starter.md` §"Importing a starter"); `/ft-update` bumps the flaitron pin.
- Filing a task, or a mid-flow decision that changes direction, runs a downstream-impact reconciliation scan against active PLAN entries; the plan is never rewritten without your confirm — `.flaitron/core/SPEC/tasknote-selection.md` §"Downstream-impact reconciliation".
- Optional, by hand: parallel epic children in worktrees (`.flaitron/core/docs/WORKTREES.md`), review-first specs that never file or scaffold (`.flaitron/core/templates/spec-template.md` → `.flaitron/specs/<slug>.md`), recurring heartbeat loops (`.flaitron/core/templates/loop-heartbeat-template.md`).
- Standard tasknotes (`/ft-task`) run the 4-phase workflow in serial order per `.flaitron/core/SPEC.md` §"The 4-phase workflow", followed by the post-closure protocol (commit + next-task suggestion). Do not skip phases once a tasknote is open — whether a change needs a tasknote at all is decided by `.flaitron/core/SPEC/tasknote-selection.md` §"When to use a tasknote (and when not to)".
- Each PLAN.md task line carries a `[model]` segment naming the model tier or name the task should run on end-to-end; adopters may use any short token. If the loaded model doesn't match, surface the mismatch before continuing. Contract: `.flaitron/core/SPEC/model.md` §"Model field".
- The `.flaitron/core/` submodule is read-only here. Edits go upstream to flaitron and arrive via deliberate version bumps — see `.flaitron/core/SPEC/versioning.md`. The pin is the submodule gitlink (`git -C .flaitron/core describe --tags`), also readable as the `**Version:**` line of `.flaitron/core/SPEC.md`; no project file restates it.

## Tech stack

- Swift + SwiftUI, macOS 14+, Apple Silicon target
- AppKit `NSStatusItem` bridge (`AppDelegate`) for the tray icon — hosts SwiftUI views; needed for right-click (`MenuBarExtra` exposes only left-click)
- `sysctl` / `ps aux` for process enumeration
- Xcode project, no backend

## Build

Open `Pidlyse.xcodeproj` in Xcode, ⌘R to run. App appears in menu bar only (`LSUIElement = YES`). Run the test suite from the command line with `make test` (the app scheme, then `swift test` for PidlyseCore). Build a Release app: `make build-release` (ad-hoc signed, output: `build/Release/Pidlyse.app`). Install to `/Applications`: `make install`. Package a DMG: `make dmg` (output: `build/Pidlyse.dmg`). Build the `pidlyse` terminal companion: `make build-cli` (output: `Packages/PidlyseCore/.build/release/pidlyse`); install to `/usr/local/bin`: `make install-cli`.

## Conventions

- All scan + classification logic lives in the `PidlyseCore` package. The app side (`ScanEngine` and the views) owns only lifecycle, persistence, and rendering. Live system access stays behind `ScanEngine`'s injectable seams, never inline in `scan()` / `kill()`.
- Never kill without explicit user action (row ✕, ⌘⌫, Clean all, `pidlyse kill` / `clean`). Two classification buckets only, `safe` and `needsReview`; a `safe` row still needs a click, and "Clean all" never sweeps a high-risk row.
- Kill flow is always SIGTERM first, SIGKILL fallback after 2 s — never skip the grace period. Every kill trigger goes through `ScanEngine.kill(_:completion:)`; never call `KillService.kill` from a view. A kill reports what actually happened (`KillOutcome`), never what was attempted.
- The `pidlyse://` URL scheme carries no destructive verb: any web page or app can open a URL, so never add a kill or clean verb to it.
- Read each shared fact from its core owner, never re-derive it in a consumer: the stray verdict (`StrayVerdict`), the sweep set (`ScanPipeline.isSweepable` / `ScanEngine.isSweepable` / `sweepableStrays`), tree grouping (`ScanCore.collapseTrees`), settings keys (`SettingsKey`), and reason order (`StrayVerdict.displayOrder`).
- All subprocess spawning goes through `Shell.run` — never hand-roll a `Process()`. Every `docker` invocation goes through `DockerService`.
- The clean log never persists a command line (privacy-first).
- `PortRegistry.swift` stays in sync with the live natabula port registry when ports are added (the file natabula's `port_registry` config key names).
- **Module map:** [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) — what lives in core vs. app-side, each seam's owner, and the PID history behind it. Read it before editing `PidlyseCore`, `ScanEngine`, the kill path, or an integration; when a module or seam changes, update it there, not here.

<!-- grok-tasknotes:start -->
## Grok Task Notes
- For operator-assigned Grok Task Notes, load the private workflow from authorized agent/local instructions, never from identifiers published in this repository.
- If that workflow is unavailable, stop and report before task repo work. Claims and closures are committed repo markers, never Drive edits; do not infer approval.
- Keep private workflow identifiers out of git; pushes, PRs, merges and deploys require the operator’s explicit approval for this repo.
<!-- grok-tasknotes:end -->

<!-- brand-casing:start -->
## Brand casing check

The business is FLAITRON (all capitals) and the framework is flaitron (lowercase), per Fleet HQ's public copy standard §2. Run `uv run --no-project --python '>=3.11' legal/brand-casing-check.py` from the repo root (stdlib Python 3.11+; it never edits, and reads tracked files outside `.flaitron/`). It lists each standalone name in any other casing by `repo:path:line`, classed `visitor`, `comment` or `other`. A `visitor` hit fails the check (exit 1): fix it before you finish. `comment` and `other` hits are listed, never failed. Its params file, `legal/brand-casing.json`, exits 2 until `visitor` lists this repo's visitor-copy source paths (files, directories or globs). `--report-only` lists the same hits and exits 0. Only a `brand-casing: fixture` line is exempt. `legal/brand-casing-check.py` and `legal/ruff.toml` (the script's own ruff rules, which govern `legal/` unless ruff is given an explicit `--config`) are Fleet HQ deposits, refreshed by its install wave (NAT-677.5, NAT-705): never edit them here. The params file is this repo's.
<!-- brand-casing:end -->
