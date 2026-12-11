# Pidlyse — Technical Specification

## Overview

A native macOS menu bar app for Apple Silicon that surfaces stray and zombie processes and lets you kill them with one click. No Electron, no Node — Swift + SwiftUI only.

---

## Tech Stack

- **Language / UI**: Swift + SwiftUI, macOS 14+ target
- **Menu bar**: AppKit `NSStatusItem` bridge (managed by `AppDelegate`) hosting SwiftUI views — left-click opens the popover, right-click shows a Quit menu. (`MenuBarExtra` was retired in PID-023 because it exposes only left-click.)
- **Process enumeration**: `ps -axww` shell-out (column-formatted); port-listener detection via `lsof -nPi -sTCP:LISTEN`. (`sysctl` is used in `KillCore` for the PID-reuse start-time guard, not for enumeration.)
- **No helper daemon** for v1. XPC service / `launchd` plist deferred to post-v1 if background scanning proves necessary.

---

## Project Structure

```
Pidlyse/
  Pidlyse.xcodeproj
  Packages/
    PidlyseCore/                  # pure, injectable, unit-tested core (SPM package)
      Sources/PidlyseCore/
        ScanCore.swift            # ps parse + stray detection + risk-tier classification
        ScanPipeline.swift        # the one scan pipeline app + CLI call (ScanRequest → ScanSnapshot) + shared protected/port-bound/sweep predicates
        ScanSettings.swift        # the five scan-relevant `UserDefaults` keys (`SettingsKey`) + the one load of them (`ScanSettings.load(from:)` → raw saved values, `.request`) the app and CLI both read through
        ProcessItem.swift         # model: pid, ppid, command, elapsed, tty, kind, riskTier, cpu%, rss, owning uid, scan-time argv; derived bucket + displayName (row name read from the command)
        PortRegistry.swift        # compiled port table + user-override merge + lsof listener parse
        CwdResolver.swift         # lsof cwd parse + git-root project label & root path (row descriptor + protect scope)
        AncestryResolver.swift    # pure `ps -axo pid/ppid/tty/comm` parse (tty + app-bundle flag per node); `processTable(psOutput:)` + `ancestorChain(ofPPID:in:)` cycle-guarded walk to launchd
        OpenFilesResolver.swift   # on-demand `lsof -p <pid>` parse; `OpenFile`/`OpenFileList` model + `openFiles(forPID:)` composer; REG+socket filter
        IgnoreRule.swift          # model: command-substring ignore, optionally scoped to a cwd path prefix
        CustomRule.swift          # model: user-defined command-substring rule + friendly label (Needs Review; keeps a matched built-in's tier)
        ScanHistory.swift         # rolling-window per-process CPU cache (PID+startTime keyed) + sustained-low-CPU query
        RespawnHistory.swift      # session-only respawn cache: command-signature normalization + per-identity windowed watches on verified kills
        StrayVerdict.swift        # pure stray verdict over a whole scan: session ended (no tty/app anchor up to launchd) / duplicate / idle / running
        Killability.swift         # pure killability overlay: killable / unkillable (foreign owner) / respawner derivation + the one explanation sentence
        KillFeedback.swift        # pure kill-feedback vocabulary: KillPhase (per-row lifecycle label) + KillReport (honest Clean-all tally + summary line)
        CleanEvent.swift          # Codable model: kind rawValue, project label, rssKB, timestamp; no command line (privacy-first)
        CleanLog.swift            # pure rolling-window stats (count, RAM reclaimed, top kinds) + count-cap retention
        DockerCore.swift          # pure `docker ps` / `docker stats` output parsing
        Container.swift           # models: Container (id, name, image, status, ports, composeProject) + ContainerStats (cpu, memory)
        DockerService.swift       # impure docker CLI access: trusted-path resolution, shell-out, container listing
        KillCore.swift            # synchronous kill path: SIGTERM → 2 s grace → SIGKILL → death check; PID-reuse identity guards; EPERM → unkillable
        CleanLogFile.swift        # shared clean-log disk I/O (load / append-capped / atomic save; append flocks clean-log.json.lock) — one format for both writers
        CLICore.swift             # pure cli-companion command grammar (list/clean/kill/help) + table formatting
        Shell.swift               # shared subprocess primitive (Process/Pipe drain, per-caller deadline) — all shell-out sites delegate
      Sources/PidlyseCLI/
        main.swift                # `pidlyse` executable: defaults-domain settings read, one shared `ScanPipeline.run` call, command dispatch
      Tests/PidlyseCoreTests/     # one XCTest file per core type; `swift test --package-path Packages/PidlyseCore`
  Pidlyse/
    PidlyseApp.swift          # @main; required (inert) Settings scene + NSApplicationDelegateAdaptor
    AppDelegate.swift         # NSStatusItem bridge: icon, popover, right-click Quit, self-managed Settings window
    MenuBarView.swift         # popover UI — Processes/Containers toggle + process list
    ContainersView.swift      # popover UI — read-only running-container list (one-shot CPU/mem sample, compose-project grouping)
    CleanedView.swift         # popover UI — "Cleaned" tab: kill-history stats (count, RAM reclaimed, top kinds)
    ScanEngine.swift          # app-side scan lifecycle: timer, persistence, notifications (drives ScanCore)
    CleanLogStore.swift       # app-side @Published binding for kill history; record's flock wait is off the main thread, disk I/O delegated to core CleanLogFile
    DockerService+Async.swift # SwiftUI-facing async wrappers over the core DockerService (main-queue delivery)
    KillService.swift         # thin async wrapper over KillCore (background-queue kill, main-queue callbacks)
    SettingsView.swift        # scan interval, thresholds, ignored substrings (+ per-project scoping), custom rules, protected projects, launch-at-login, notifications
  PidlyseTests/                 # Xcode unit-test target for app-lifecycle tests; core suite lives in PidlyseCoreTests
  logo.png                    # master brand/icon source (532×543 RGBA); wired into AppIcon.appiconset as 7 PNG sizes (16–1024px)
  brand/                       # public identity kit (BRAND.md blurb, logo.svg/favicon.svg hand-redrawn from logo.png, PROMPTS.md provenance) — natabula fleet-brand standard
```

---

## Scan Engine

Runs on a configurable timer (default: every 2 min). Shells out to `ps -axww -o pid=,ppid=,etime=,tty=,pcpu=,rss=,args=` to enumerate processes. Matches against a pattern set:

| Pattern | `kind` | Category |
|---------|--------|----------|
| *user-defined substring* (Settings → Custom rules) | `custom` | Consulted **ahead of** all built-ins; carries the user's friendly label, always Needs Review, and keeps a matched built-in kind's tier when more cautious |
| `playwright-mcp` / `@playwright/mcp` | `playwrightMCP` | Orphaned MCP browser tooling |
| `@modelcontextprotocol` / `mcp-server-*` | `mcpServer` | Orphaned MCP servers (filesystem/git/etc.) |
| `pytest`, `vitest`, `jest`, `playwright test` | `pytest` / `vitest` / `jest` / `playwrightTest` | Hung test runners |
| Chrome processes under `ms-playwright-mcp/` user-data dirs, or Playwright's isolated temp profile (`playwright_chromiumdev_profile`) | `chromeHelper` | Zombie browser helpers |
| `docker` (CLI and anything else outside Docker Desktop) | `docker` | Real dev infra — never an easy kill. Docker Desktop's own processes (`Docker.app/Contents/…`, `/Library/PrivilegedHelperTools/com.docker.*`) are not candidates ([[PID-086.2]]) |
| `uvicorn` | `uvicorn` | Backend dev server — never an easy kill |
| `next` / `next-server` | `nextjs` | Next.js dev server |
| `astro` | `astro` | Astro dev server |
| `cargo` | `cargo` | Rust build/run tool |
| `go run …` (command form only) | `goRun` | Go run launcher |
| `node_modules/electron` (project-local) | `electron` | Electron dev app (installed Electron apps excluded) |
| `ollama`, `llama-server` / `llama-cli` | `llmServer` | Local LLM server — never an easy kill |
| `npm` | `npm` | Dev tooling / servers |
| `vite` | `vite` | Dev server (Vite) — also catches SvelteKit, which runs on Vite |
| `bun` | `bun` | JS runtime / package manager |
| `node` | `node` | Node.js runtime |

User-defined **custom rules** (one command substring → a friendly label, edited in Settings and persisted to UserDefaults) are consulted before the built-in patterns: a match surfaces the process as `kind == custom` under the user's label and is always classified Needs Review. The label changes, the kill-safety doesn't: the tier is the more cautious of `moderate` and the tier the built-in `kind` would have given it, so a labelled `node` / `uvicorn` / `docker` / LLM server stays `high` and out of "Clean all"; a custom-only match (no built-in `kind`) is `moderate` and, like any moderate row, can be swept once it reads as a stray. The detected built-in kind also stays on the row (`ProcessItem.detectedKind`, [[PID-111]]), and every kind-keyed rule reads it: a labelled MCP server is still session tooling, tree collapse links on the real kinds and never folds a labelled child into a non-launcher parent with a different label (two custom-only rows link only under the same rule). Switching a kind off in Settings does not hide a custom-rule match of that kind, nor the processes that fold into its row: the explicit rule outranks the broad toggle ([[PID-115]]). A process that matches neither a custom rule nor a built-in `kind` is not a stray candidate and is excluded.

Two user-managed override lists (Settings, UserDefaults) further shape results (PID-54.4):

- **Ignored substrings** hide matching processes. A bare line hides globally; a `substring @ ~/path` line (`IgnoreRule`) scopes the ignore to one project tree, hiding matches only when the resolved cwd sits under that prefix. Global ignores filter inside `enumerate`; scoped ignores apply as a post-filter (`ScanCore.applyScopedIgnores`) once the scan's cwd map is resolved. When the cwd scan gives no answer, a scoped rule hides matching rows on its substring alone for that scan, so a hidden row never reappears and announces itself as a new stray (PID-120).
- **Protected projects** keep a project tree's processes out of the "Clean all" bulk sweep (marked 🔒, still individually killable). Each entry is a cwd path prefix, written `~/…` or absolute, in any letter case; a process is protected when its cwd is under any entry (`CwdResolver.covers`, PID-105: both sides `~`-expanded and compared case-insensitively — pure, no filesystem lookup, since it runs per row on the main thread). Scoped ` @ ` ignores match through the same call. Protection is a display/sweep overlay — it does not change the `kind`/`riskTier` — and is toggled from the row's context menu or in Settings. Un-protecting from a row removes only its own entries — those at or below its project root, the path Protect writes (`ScanPipeline.protectionEntries`, PID-112); a broader covering entry (`~/code`) protects other projects too, so the menu names it, disabled, for Settings.

Each match is evaluated on:

- **TTY**: `??` = no controlling terminal → stray indicator
- **Elapsed time**: configurable threshold, default > 30 min
- **Parent PID**: parent dead (reparented to `launchd`, ppid == 1) → orphan

---

## Classification

Each candidate carries a descriptive **`kind`** (see the Scan Engine table) and a 3-level **`riskTier`** — `easy` / `moderate` / `high` — the display gradient (the popover may render all three). The two **kill-action buckets** (`safe` / `needsReview`) are **derived** from the tier and remain the kill-safety model; what "Clean all" sweeps is decided by the stray verdict below, not the bucket:

| `riskTier` | Bucket | When |
|------------|--------|------|
| **easy** | **Safe to kill** | Test runner / playwright-mcp / MCP server / Chrome helper that is a *strong stray*: old elapsed **and** no TTY **and** parent dead |
| **moderate** | **Needs review** | A candidate without all three strong-stray signals (recently started, has a TTY, or parent still alive) |
| **high** | **Needs review** | Real dev infra (`docker`, `uvicorn`, `node`, `llmServer`) — never an easy kill regardless of signals; also the dev-server / build-tool family (`npm`/`vite`/`bun`/`nextjs`/`astro`/`cargo`/`goRun`/`electron`) when not a strong stray |
| **moderate** (floor) | **Needs review** | User-defined `custom`-rule matches — always Needs Review regardless of stray signals; raised to the matched built-in kind's tier when that is higher |

`bucket = (riskTier == .easy) ? .safe : .needsReview`. A process is **never auto-killed**; `safe` items still require an explicit click (per AGENTS.md).

**Stray verdict** ([[PID-086.2]]): on top of the kill-safety tier, every row carries a `StrayVerdict` that says whether it looks forgotten. The verdict drives what the UI leads with and what "Clean all" sweeps. It is derived over the whole scan by the pure `StrayVerdict.derive` in core, and the first matching case names the row:

| Verdict | When |
|---------|------|
| **Session ended** | The row has no tty, and its ancestors reach launchd without passing an *anchor*: a process with a controlling terminal, or one inside a `.app/` bundle (Terminal, VS Code, the Claude app). Covers the plain orphan, and an agent's background shell reparented to launchd while the dev server under it keeps a live parent. An ancestor missing from the process table means "unknown", never "ended" |
| **Duplicate** | Another row runs the exact same command in the exact same cwd and started later; the older copy is the stray. Needs a resolved cwd and no tty of its own (a copy in an open terminal is in use) |
| **Idle** | No tty of its own, at least 2 h old (`StrayVerdict.idleAge`), and quiet CPU: sustained across recent scans in the app (`ScanHistory`), the single sample in the one-shot CLI |
| **Running** | Anything else: in use |

Session tooling (`playwrightMCP`, `mcpServer`, `chromeHelper`, read from the detected kind, so a custom label doesn't lift it) is never Idle or Duplicate. It lives exactly as long as its agent session, is quiet by nature, and every session runs its own copy, so only a gone session makes it a stray. The process table behind the session walk (`AncestryResolver`, `pid ppid tty comm`) is read once per scan by both the app and the CLI.

**Sweep set**: "Clean all" (the popover, the external launchers, and CLI `clean`) takes rows that are a likely stray (`verdict.isStray`) **and** not high-risk **and** not protected **and** not port-bound **and** killable. That is the core `ScanPipeline.isSweepable(verdict:riskTier:mayBeProtected:isPortBound:killability:cwdScanUnavailable:)`, where "protected" is `ScanPipeline.mayBeProtected` ([[PID-119]]); the app adds respawners and in-flight kills on top (`ScanEngine.isSweepable` / `sweepableStrays`). The bucket no longer gates the sweep. A session-ended `playwright-mcp` (moderate) is swept, while a session-ended `wrangler dev` (`.node`, always high) is listed but left to a per-row kill.

Tree collapse ([[PID-039]], [[PID-62.4]]): `ScanCore.collapseTrees` folds every scanned process whose direct parent is also scanned *and belongs with it* (the parent is a launcher, the two share a kind, or the child is a Chrome helper / generic `.node` worker — so a `node`-run agent CLI never swallows the MCP servers it starts) into its topmost linked ancestor, so a chain that lives and dies together (`sh -c npm run dev` → `npm` → `vite`, `uv run` → uvicorn, `next dev` → `next-server`, playwright-mcp → its Chrome brood) is **one row**. The row keeps the root's identity (pid, start-time token, owner — the kill target), labels itself after the first member that isn't a launcher (npm/npx, `sh -c`, `uv run`) — keeping a labelled launcher's custom label when that member has none ([[PID-114]]) — takes the **most cautious** `riskTier` of any member, and sums CPU/RAM. The members ride on `ProcessItem.members` and appear as a read-only "group of N" inspector line and a ×N row count. "Clean all", the section counts, the clean log and respawn signatures all see one logical unit. A group is foreign-owned (unkillable) if any member is. Docker processes never group. Disabled kinds filter per process before grouping, sparing custom-rule matches ([[PID-115]]). Links read the detected kind, not a custom label ([[PID-111]]). Dismissing a group row dismisses the whole group.

Port registry awareness ([[PID-005]]): any process listening on a port in the localhost port registry (the live natabula registry named by its `port_registry` config key; natabula `docs/PORT-REGISTRY.md` is the row-less template) is automatically demoted to "needs review" — never auto-killed — and, as a sweep overlay like 🔒, is kept out of "Clean all" ([[PID-088]]): the row or any process folded into it listening on a registered port (`ScanPipeline.isPortBound`, from the scan's `listeningPorts`) leaves it a listed, individually killable per-row call even when its stray verdict says session ended or idle. The verdict, badge counts, and Likely-strays listing are unchanged. The exclusion fails closed ([[PID-090]]): when the registered-port `lsof` gives no answer (it expired, failed to launch, or printed non-UTF-8 output ([[PID-124]]): `Shell.runReporting`'s `finished` is false; a finished run that exits 1 with no output is "no listeners"), the snapshot sets `portScanUnavailable` and `isPortBound` treats every row as bound. That scan sweeps nothing. When that holds back rows a healthy scan would sweep, every clean surface says why with `ScanPipeline.portScanUnavailableNote`: the popover under the Likely-strays header, the Shortcut dialog, and `pidlyse clean` (stderr, exit 1). A cwd scan with no answer ([[PID-117.2]]) pauses the sweep the same way with `ScanPipeline.cwdScanUnavailableNote`, and wins over the port note; the app reads both from `ScanEngine.sweepPauseNote`, folded by the CLI's `CLICore.cleanPauseNote` ([[PID-117.4]]). A `ps` enumeration with no answer ([[PID-117.5]]: expired, failed to launch, exited non-zero, or printed nothing — `ScanCore.scanPS`, the only live `ps` table) is a failed scan, not an empty system: the snapshot sets `psScanUnavailable` with no items, and `ScanPipeline.psScanUnavailableNote` wins over both notes. The app keeps the previous scan's rows up (stale; per-row ✕ still runs through the identity guard), sweeps and announces nothing, shows a warning-triangle menu-bar icon, and the popover shows the note; `pidlyse list`, `clean` and `kill` print it and exit 1. Per-row ✕ is unaffected, and the next healthy scan clears it. The demotion fails closed too ([[PID-093]]): on that scan the classifier reads the missing answer as "may be listening" and demotes every easy row to needs-review (`portScanUnavailable` into `ScanCore.enumerate` / `makeItem`), so no row reads as an easy kill on an empty map; the next healthy scan restores the tiers. `enumerate`'s own live fallback reads the same finished-aware `PortRegistry.scanListeningPorts()`.

Protected-projects awareness (PID-54.4): a process that isn't high-risk and whose working directory sits under a user-protected project tree stays *listed* (badged 🔒) but is excluded from the "Clean all" sweep and the reclaimable total — a display/sweep overlay, not a bucket change. Its individual kill button still works. Protection fails closed ([[PID-117.2]]): when the cwd `lsof` gives no answer (`Shell.runReporting`'s `finished` is false; the only live cwd query is `CwdResolver.scanCwds`, which returns nil), the snapshot sets `cwdScanUnavailable` and `ScanPipeline.isSweepable` admits nothing for that scan — an empty cwd map can't rule protection out. `pidlyse clean` prints `ScanPipeline.cwdScanUnavailableNote` (stderr, exit 1) and `pidlyse list` prints it as a warning; rows stay listed with their ✕, and the next healthy scan clears it. Per row it fails closed too ([[PID-119]]): when a finished scan omits a row's cwd (the process exited mid-scan, or another user owns it) and at least one non-blank project is protected, `ScanPipeline.mayBeProtected` holds that row out of the sweep, since its protection can't be ruled out. It shows no 🔒 (`isProtected` stays the overlay) and keeps its ✕; with nothing protected, a missing cwd changes nothing. A group row is judged by all its processes ([[PID-117.3]]): the scan resolves member cwds too, so a root launched outside a protected tree (`npm --prefix ~/code/proj run dev` from `~`) is 🔒 and held when a member runs inside it, and a member whose cwd is missing holds the row under the same rule (`ScanPipeline.coveringEntries` names the covering entries). A member that exited between `ps` and the cwd `lsof` (a Chrome renderer) is dropped from its row first ([[PID-121]]: `ScanPipeline.dropDepartedMembers`, using the kill path's death check `KillCore.isStillRunning` — gone, recycled, or zombie), so it no longer holds a session-ended group out of the sweep; the row's ×N count, CPU and memory then cover live processes only. A live member with no cwd still holds the row. Such a row has no protection of its own to toggle, so its context menu names the member's entries, disabled, for Settings.

Killability awareness ([[PID-62.3]]): a row Pidlyse cannot honestly kill carries a killability state (`Killability`) — **unkillable** when the process belongs to another user (owning uid read at scan time from the same `kinfo_proc` `KillCore` uses, with an observed `EPERM` outcome as the backstop; Pidlyse never escalates) or **respawner** when [[PID-62.2]]'s respawn detection saw it come back after a verified kill (attributed to its nearest ancestor). The row stays *listed* in its section, but a badge (🚫 unkillable / ↻ respawner) replaces the ✕ button, its tooltip and an inspector line carry the one explanation sentence, and it is excluded from "Clean all", ⌘⌫, and the reclaimable total through the engine-side `ScanEngine.isSweepable(_:)` predicate the popover shares (built on core `ScanPipeline.isSweepable`, which the CLI calls too). Same overlay shape as 🔒 — `riskTier` and `bucket` are untouched. Unkillable outranks respawner; an unresolved uid degrades to killable. The CLI's `clean` excludes foreign-owned rows too; the respawn half stays app-only (a one-shot CLI has no session memory).

---

## Kill Flow

1. User clicks kill button for a safe process.
2. `KillService` sends `SIGTERM` (via the shared `KillCore` in `PidlyseCore`).
3. After 2 s, if process still alive → `SIGKILL` fallback.
4. **Death check** ([[PID-62.2]]): after the `SIGKILL` fallback, `KillCore` re-reads the process table before reporting success. The outcome is `confirmed` only when the process is verified gone — no entry, PID recycled, or an unreaped zombie — and `survived` when it is still running under the same identity. (A process that exits during the grace period needs no probe; it is already observed gone.) Together with `notKilled` (identity guard refused) and `unkillable` (`EPERM` — a foreign owner, [[PID-62.3]]) these are the four honest answers a kill can give, and only `confirmed` is written to the clean log, so the "RAM reclaimed" figure counts real deaths only.
5. **Group rows** ([[PID-62.4]]): the root goes through steps 2–4 first, which takes a well-behaved tree down inside its grace period. Then every member runs the same identity-guarded path concurrently: a member that died with its root is simply gone, and one that didn't (a `sh -c` root doesn't forward signals) gets its own SIGTERM → grace → SIGKILL. An `unkillable` root stops the group kill before any member is signalled. `KillCore.groupOutcome` reports `confirmed` only when every member is verified gone, and `survived` when any member lives on (including a foreign-owned one).
6. Rescan triggered immediately after kill. A scan requested while another is in flight queues one follow-up rather than being dropped, so the killed row can't be left up by a scan that enumerated before the death ([[PID-62.5]]).
7. **Per-row lifecycle** ([[PID-62.5]]): every trigger (row ✕, ⌘⌫, Clean all, headless) runs through `ScanEngine.kill`. The row shows `killing…` in place of its ✕, then the verified verdict as a `KillPhase`: `gone`, `didn't die` (survived), `can't kill` (unkillable), or `skipped` (identity guard refused). After the follow-up scan, a verified death whose signature came back under a new PID reads `respawned` instead of `gone`. If that scan's `ps` or cwd scan failed, nothing was checked (a cwd-less signature can't match the watch), so an unanswered death reads `gone?` (`goneUnchecked`) rather than claiming it stayed gone ([[PID-122]]). The state is keyed by pid + scan-time start time, so an intervening scan doesn't reset it, and a row in any phase is out of the sweep set. It clears ~3 s after the final phase. A gone row lingers dimmed for that window, then leaves the list.

Bulk action: "Clean all" applies the same flow to the sweep set and reports a `KillReport` — `Cleaned N of M` plus any respawned / respawn unchecked / didn't die / can't kill / skipped counts and the RAM freed by rows that stayed gone. A respawn-unchecked row is a verified death, so it counts in `N` and the RAM freed. The popover shows it under the Likely strays header for ~8 s. The Shortcuts dialog and CLI `clean` print the same line (the CLI has no follow-up scan, so it never reports respawns).

**Respawn detection** ([[PID-62.2]]): each verified kill arms its own watch, per killed identity ([[PID-069]]), on that process's *command signature* — its command line (lowercased, whitespace-collapsed, with per-launch temp paths and IPC-handle flags stripped) plus its resolved working directory. If a later scan surfaces that signature under a **different** PID, started after the kill began, within the detection window (default 5 min), with **no controlling terminal**, something restarted it and killing it again won't stick, so `RespawnHistory` counts it as a respawn. A comeback attached to a terminal is the user re-running the command, not a supervisor, so it doesn't count. It doesn't consume the watch either, but it is claimed, so it stays a re-run even if it later loses its terminal ([[PID-107]]). A re-run with no terminal still reads as a respawn: an agent's non-interactive shell tool, `nohup`, a self-daemonizing command. The cost is a false negative for a supervisor that runs inside a terminal (`nodemon`, `cargo watch`): its restarted child keeps its ✕, and a second kill comes back too. That is the accepted trade, because the alternative hides ✕ on a process the user can kill for the whole session. A same-signature sibling that was already running at kill time doesn't count ([[PID-62.5]]), and one new process answers at most one watch, so identical rows killed in separate clicks never share or overwrite a verdict. `ScanEngine.kill` asks per killed identity (`didRespawn`) whether it came back. The ↻ badge (`isRespawner`) stays signature-wide. The cache is a pure value type owned by `ScanEngine` (same split as `ScanHistory`) and is session-only: respawn memory earned before a relaunch says nothing about the current session, so a respawner re-earns its badge after one kill attempt. Signal-only — it never feeds the risk tier, the bucket, or the kill bar.

Dismiss / ignore: snoozes that PID for the session (does not survive restart).

Each process row is **one dense line** ([[PID-086.3]]): risk dot (🔒 when protected), the process's **name**, the **project it runs in**, the PID in grey, then the kill control. The name is the core `ProcessItem.displayName`, read from the command (tokenised from the real argv, read via `sysctl` `KERN_PROCARGS2` at scan time, so a path containing a space stays whole; a process whose argv can't be read, or no longer matches `ps`, falls back to splitting the `ps` string): a custom rule's label, else a friendly dev-server name (`Vite dev server`, `Next.js dev server`), the bin plus its subcommand (`wrangler dev`, `npm run dev`, `cargo run`), or a script's basename (`import-scraper.js`). Interpreters (`node`, `python`, …), their flags and leading `VAR=value` env are skipped, a `sh -c` shell names what it runs, and a script inside `node_modules/<pkg>/` names its package. A group row's name is its representative's, followed by its ×N count. The name never truncates: the project label gives way first, and an overlong name wraps. The project is the enclosing git repo (`bidviz`, or `bidviz/frontend` when the process runs in a subfolder) resolved from the process's working directory via `lsof` (full path on hover), omitted when no cwd resolves (PID-038). Under a Running repo sub-header the row shows only its subfolder (`frontend`), since the header names the repo; the Running summary counts repos, so `bidviz` and `bidviz/frontend` are one project. Clicking the row opens the inspector; CPU, RAM and age live there, and protect / ignore live in the row's context menu beside the copy actions.

"Why is this here?" (the row click) expands inline classification reasoning: the row's stray verdict and its one sentence (`StrayVerdict.explanation`, e.g. "Session ended — No terminal or app holds it any more."), the full command line, the stray signals that fired (no TTY / orphan / old) plus raw `cpu · ram · age` and `tty · ppid`, the full ancestor chain to launchd (`child of X ← … ← launchd`, resolved via `AncestryResolver`), and — when resolvable — a provenance hint: the registered port(s) the PID listens on (`:5173 listening`, [[PID-005]] demotion). [[PID-097]] removed the old Docker container-owner hint ([[PID-EPIC-037]]): it matched a container's VM-internal `State.Pid` against host PIDs, so any match it showed was a coincidence. On expand, open files + sockets load on demand via `OpenFilesResolver` (capped at 15 entries, `+N more` when truncated). Hints are omitted when absent. (PID-EPIC-036, [[PID-52]])

---

## Port Registry

`PortRegistry.swift` holds the canonical compiled port table (a snapshot of the live natabula port registry — project ports only, no Supabase / Docker-infra bands or macOS-reserved ports). Loaded at startup.

**User override file ([[PID-025]]):** at startup the app also reads an optional, user-editable JSON file at `~/Library/Application Support/Pidlyse/ports.json`, keyed by project:

```json
{ "siteguy": [3001, 8003], "bidviz": [5181, 8005] }
```

Its port lists are flattened and **unioned** with the compiled defaults (`effectivePorts = registeredPorts ∪ user ports`) — extend-only: a user can add ports without recompiling but cannot remove a built-in. A missing or malformed file falls back silently to the compiled defaults (the file is advisory, never fatal to a scan). This decouples per-project port additions from the manual PORT-REGISTRY.md ↔ `registeredPorts` sync.

Any process matched whose port appears in the merged registry is demoted to "needs review" regardless of other criteria.

---

## Menu Bar States

| State | Icon | Badge |
|-------|------|-------|
| No likely strays | outline cpu | none |
| Likely strays, some sweepable | filled cpu | red count of likely strays |
| Likely strays, none sweepable (all high-risk / protected / port-bound / unkillable, or the sweep is paused) | filled cpu | yellow count of likely strays |
| Process scan failed ([[PID-117.5]]) | warning triangle | none |
| Scanning | spinner | — |

The badge counts likely strays only ([[PID-086.4]]): in-use (Running) processes never badge.

> The icon fires a one-shot pulse (alpha dip-and-restore) when a likely stray not seen
> earlier this session appears — drawing the eye to it, not to a verdict that flickers. Suppressed under Reduce Motion. The
> scanning glyph stays static. See PID-026.

---

## Settings Panel

Configurable at runtime (`SettingsView.swift`):

- **Launch at login** — registers a login item via `SMAppService` (opt-in; [[PID-010]]).
- **Notifications** — "Alert on new strays": a system notification when a scan finds a likely stray not announced earlier this session — a new process, or one whose session just ended; each process is announced once, and in-use processes never notify (opt-in; [[PID-13.5]], [[PID-086.4]]).
- **Scan interval** (default: 2 min).
- **Stale-process threshold** for "old" (default: 30 min).
- **Ignored command substrings** — one per line; matching processes are hidden from scan results (persisted via `UserDefaults`). Distinct from the session-only dismiss/snooze in §"Kill Flow".

---

## CLI Companion

`pidlyse` (PID-EPIC-57) — a terminal binary built from the same `PidlyseCore` package (`.executableTarget` `PidlyseCLI`; `make build-cli` / `make install-cli`). Hand-rolled arg parsing, zero external dependencies.

| Command | Does |
|---------|------|
| `pidlyse list [--all]` | One-shot scan; prints likely strays (name, PID, reason, bucket, kind, age, RAM, project, command), grouped by reason in the popover's order. NAME is the core `displayName`, never truncated; REASON is the stray verdict label ([[PID-086.2]]). `--all` adds the running (in-use) rows; the old safe-bucket filter is retired ([[PID-086.5]]). Protected rows carry 🔒 |
| `pidlyse clean` | Kills exactly the app's "Clean all" sweep set — likely strays that aren't high-risk, minus protected projects, registered-port listeners, and foreign-owned rows, through the same core predicate and stray verdict ([[PID-086.2]]; idle reads the single CPU sample; respawners stay app-only, [[PID-62.3]]); prints each row's verdict and the shared `KillReport` summary line |
| `pidlyse kill <pid>` | Kills one *scanned candidate* by PID (any bucket, like the app's per-row kill button); refuses PIDs the scan didn't surface |
| `pidlyse help` | Usage (also the bare-invocation default — never scans or kills) |

Full app parity: settings (threshold, ignores incl. scoped, disabled kinds, custom rules, protected projects) are read from the app's defaults domain (`com.fakeneuron.pidlyse`) through the same core `ScanSettings.load(from:)` the app's `ScanEngine` uses, and scanned through the same core `ScanPipeline.run` call the app makes; kills route through the same `KillCore` path (SIGTERM → 2 s grace → SIGKILL, PID-reuse guards); confirmed kills append to the shared clean-log (`CleanLogFile`), so CLI cleans show up in the app's "Cleaned" tab. One-shot by design — nothing is ever killed without an explicit `clean` / `kill` invocation.

## Integrations (PID-EPIC-58)

External launchers reach Pidlyse's clean/scan actions through one shared engine-side action layer — `ScanEngine.cleanAllSafe` (the `sweepableStrays` set — every row `ScanEngine.isSweepable` admits: a likely stray that isn't high-risk, protected, port-bound, unkillable, a respawner, or mid-kill ([[PID-086.2]], [[PID-62.3]], [[PID-62.5]]) — through `ScanEngine.kill`, clean-log append, a `scan()` re-scan) and the external scan entry point `ScanEngine.handle(.scan)` (Scan Now and the URL verb — a plain `scan()`, [[PID-103]]), the same set CLI `clean` uses. Every trigger is bounded to that sweep set: it never touches a running (in-use) or high-risk row.

| Surface | Entry point | Clean | Scan |
|---------|-------------|-------|------|
| URL scheme | `AppDelegate.application(_:open:)`; pure verb parse in `PidlyseCore.URLScheme` (PID-58.2) | none: `pidlyse://clean` was dropped ([[PID-094]]) because any web page or app can open a URL | `pidlyse://scan` → scan, keeping session dismissals ([[PID-098]]) |
| Shortcuts / Spotlight | `AppShortcutsProvider` + two `AppIntent`s in `PidlyseApp.swift` (PID-58.3) | "Clean Likely Strays" → dialog summary | "Scan Now" → scan, keeping session dismissals |
| Raycast | `integrations/raycast/*.sh` wrapping the installed CLI (PID-58.3) | `pidlyse clean` | `pidlyse list` (view-only) |

The URL scheme and AppIntents run in-app against the live scan. The URL verb and "Scan Now" are a plain `scan()`; only the in-popover ↺ calls `rescan()`, which clears the session's dismissed set. Any web page or app can open a URL or run a Shortcut, so neither may return "Ignore for session" rows to the "Clean all" set ([[PID-098]], [[PID-103]]). On a cold launch, "Clean Likely Strays" waits for the launch scan to publish before consuming `items`; the Raycast scripts shell out to the CLI, which scans fresh per invocation. AppIntents return a dialog as their feedback channel and post no notification. AppleScript is deliberately unsupported (`osascript` users have `do shell script "pidlyse clean"`), keeping the PID-35.1 "no NSAppleScript" security baseline intact.

---

## Non-Goals (v1)

- ~~Docker / container management~~ — **delivered post-v1** (PID-EPIC-28): a Processes / Containers segmented toggle whose Containers tab lists running containers, compose containers grouped under per-project section headers (non-compose ungrouped). Trimmed to metrics-only by [[PID-063]]: the per-row restart / stop / stop+remove buttons are gone (container actions belong in Docker Desktop); the Docker process kind is unchanged. [[PID-097]] removed the container-owner hint and `docker stop` kill routing: both keyed on a VM-internal `State.Pid`, so Docker rows now take the guarded POSIX kill path. All `docker` access stays in `DockerService` (in `PidlyseCore` since PID-57.2); pure parsing in `PidlyseCore.DockerCore`.
- Full Supabase stack awareness
- ~~Auto-start on login~~ — **delivered post-v1** (PID-010): a "Launch at login" toggle in Settings registers a login item via `SMAppService`.
- Animated menu bar icon beyond simple badge (partially delivered post-v1: a one-shot stray-found pulse, PID-026; continuous animation / scanning spinner remain out)
- Daemon / background XPC service

---

## Milestones

1. **Scaffold** — Xcode project, `MenuBarExtra` with static placeholder popover. Runs in menu bar, no Dock icon.
2. **Scan engine** — `ps aux` parsing, pattern matching, TTY + elapsed + parent checks. Returns `[ProcessItem]`.
3. **Popover UI** — Two sections (Safe / Review). Shows PID, command snippet, age, kill button.
4. **Kill action** — `kill(pid, SIGTERM)`, rescan after 2 s, confirm removal from list.
5. **Port registry** — Load table from bundled data; demote registry-port hits to Review.
6. **Polish** — Icon states, badge counts, scan timer, Settings panel.
