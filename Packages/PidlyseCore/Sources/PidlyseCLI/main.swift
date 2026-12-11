import Foundation
import PidlyseCore

// pidlyse — terminal companion to the Pidlyse menu bar app (PID-EPIC-57).
// A thin impure shell over PidlyseCore: reads the app's defaults domain for
// full rule parity, runs the same core ScanPipeline as the app, and routes kills
// through the same KillCore path (SIGTERM → 2 s grace → SIGKILL, identity
// guards, EPERM → unkillable) the app uses. One-shot by design — it never
// kills without an explicit `clean` / `kill` invocation, and confirmed kills
// append to the same clean-log the app's "Cleaned" tab reads.
//
// The pure command grammar + table formatting live in PidlyseCore.CLICore
// (tested from PidlyseCoreTests); only orchestration and I/O live here.

/// The app's preferences domain (its bundle identifier) — the CLI reads the
/// same settings the app's Settings window writes, so the two surfaces can
/// never disagree on what counts as a stray.
private let defaultsDomain = "com.fakeneuron.pidlyse"

/// The scan-relevant slice of the app's settings, read once per invocation.
/// `scanInterval` / `notificationsEnabled` are app-lifecycle settings with no
/// CLI meaning; the app's dismissals are session-only (never persisted),
/// so a one-shot CLI correctly has no dismissed set.
private struct Settings {
    let request: ScanRequest
    let protectedProjects: [String]

    static func load() -> Settings {
        let saved = UserDefaults(suiteName: defaultsDomain).map(ScanSettings.load(from:)) ?? ScanSettings()
        return Settings(request: saved.request, protectedProjects: saved.protectedProjects)
    }
}

/// One completed scan through the shared core `ScanPipeline` (PID-079.6) — the
/// same call the app's `ScanEngine` makes. `protectedPIDs` and `verdicts` are the
/// protected overlay and the stray verdict (PID-086.2) resolved eagerly (the CLI has
/// no reactive layer to defer them to); `mayBeProtectedPIDs` is what `clean` holds
/// back, adding rows whose cwd didn't resolve while a project is protected
/// (PID-119); `listeningPorts` feeds the port-bound sweep
/// exclusion (PID-088), and `portScanUnavailable` / `cwdScanUnavailable` block it
/// when that scan's port or cwd `lsof` gave no answer (PID-090, PID-117.2);
/// `psScanUnavailable` marks a scan whose `ps` gave no answer (PID-117.5), so its
/// empty `items` is a failure, not a clean result.
private struct ScanResult {
    let items: [ProcessItem]
    let cwds: [Int32: ProcessCwd]
    let listeningPorts: [Int32: Set<Int>]
    let portScanUnavailable: Bool
    let cwdScanUnavailable: Bool
    let protectedPIDs: Set<Int32>
    let mayBeProtectedPIDs: Set<Int32>
    let verdicts: [Int32: StrayVerdict]
    let psScanUnavailable: Bool
}

private func runScan(_ settings: Settings) -> ScanResult {
    let snapshot = ScanPipeline.run(settings.request)
    let protectedPIDs = Set(snapshot.items.filter {
        ScanPipeline.isProtected($0, cwds: snapshot.cwds, protectedProjects: settings.protectedProjects)
    }.map { $0.pid })
    let mayBeProtectedPIDs = Set(snapshot.items.filter {
        ScanPipeline.mayBeProtected($0, cwds: snapshot.cwds, protectedProjects: settings.protectedProjects)
    }.map { $0.pid })
    // A one-shot CLI has no scan history, so "quiet" is this scan's single CPU
    // sample against the app's low-CPU line.
    let verdicts = StrayVerdict.derive(snapshot.items, cwds: snapshot.cwds,
                                       processTable: snapshot.processTable,
                                       isQuiet: { $0.cpuPercent < ScanHistory.defaultLowCPUThreshold })
    return ScanResult(items: snapshot.items, cwds: snapshot.cwds,
                      listeningPorts: snapshot.listeningPorts,
                      portScanUnavailable: snapshot.portScanUnavailable,
                      cwdScanUnavailable: snapshot.cwdScanUnavailable, protectedPIDs: protectedPIDs,
                      mayBeProtectedPIDs: mayBeProtectedPIDs, verdicts: verdicts,
                      psScanUnavailable: snapshot.psScanUnavailable)
}

/// Kill `items` concurrently and block until every grace period resolves —
/// the CLI's run-loop-free equivalent of KillService's bulk shape (DispatchGroup
/// + global queue), so a multi-item `clean` doesn't serialize 2 s graces.
private func killAll(_ items: [ProcessItem]) -> [Int32: KillCore.KillOutcome] {
    let group = DispatchGroup()
    let lock = NSLock()
    var outcomes: [Int32: KillCore.KillOutcome] = [:]
    for item in items {
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = KillCore.kill(item)
            lock.lock()
            outcomes[item.pid] = outcome
            lock.unlock()
            group.leave()
        }
    }
    group.wait()
    return outcomes
}

/// Append confirmed kills to the shared clean-log — same rule as
/// `ScanEngine.recordCleaned`: only `.confirmed` outcomes are logged (PID-53.2),
/// each built by the shared `CleanEvent(item:cwd:)` (PID-079.6).
private func recordCleaned(_ items: [ProcessItem],
                           outcomes: [Int32: KillCore.KillOutcome],
                           cwds: [Int32: ProcessCwd]) {
    let events = items.filter { outcomes[$0.pid] == .confirmed }.map { item in
        CleanEvent(item: item, cwd: cwds[item.pid])
    }
    CleanLogFile.append(events)
}

private func printErr(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

// MARK: - Commands

private func commandList(showAll: Bool) -> Int32 {
    let scan = runScan(Settings.load())
    // No process list is a failed scan, not "no strays" (PID-117.5).
    if scan.psScanUnavailable {
        printErr("pidlyse: \(ScanPipeline.psScanUnavailableNote)")
        return 1
    }
    // Without cwds no row shows 🔒 or a project, so say why (PID-117.2).
    if scan.cwdScanUnavailable { printErr("pidlyse: \(ScanPipeline.cwdScanUnavailableNote)") }
    let items = CLICore.listItems(scan.items, verdicts: scan.verdicts, showAll: showAll)
    guard !items.isEmpty else {
        print(showAll ? "No stray candidates." : "No likely strays. `pidlyse list --all` also shows processes in use.")
        return 0
    }
    print(CLICore.listTable(items: items, cwds: scan.cwds, protectedPIDs: scan.protectedPIDs,
                            verdicts: scan.verdicts))
    return 0
}

private func commandClean() -> Int32 {
    let scan = runScan(Settings.load())
    // The app's "Clean all" sweep set: likely strays that aren't high-risk (PID-086.2),
    // minus protected or possibly protected (PID-54.4, PID-119), minus registered-port listeners (PID-088), minus
    // foreign-owned processes no signal of ours can reach (PID-62.3). The app also
    // excludes known respawners, which a one-shot CLI has no session memory of — the
    // respawn half of the overlay stays app-only (PID-62.1 clarification #4). The
    // predicate itself is the app's, shared through core (PID-079.6).
    let currentUID = getuid()
    func isSweepable(_ item: ProcessItem, portScanUnavailable: Bool) -> Bool {
        ScanPipeline.isSweepable(
            verdict: scan.verdicts[item.pid] ?? .running,
            riskTier: item.riskTier,
            mayBeProtected: scan.mayBeProtectedPIDs.contains(item.pid),
            isPortBound: ScanPipeline.isPortBound(item, listeningPorts: scan.listeningPorts,
                                                  portScanUnavailable: portScanUnavailable),
            killability: Killability.derive(for: item, currentUID: currentUID,
                                            killDenied: false, isRespawner: false, manager: nil),
            cwdScanUnavailable: scan.cwdScanUnavailable)
    }
    let sweepable = scan.items.filter { isSweepable($0, portScanUnavailable: scan.portScanUnavailable) }
    guard !sweepable.isEmpty else {
        // A failed `ps` (PID-117.5) or cwd scan (PID-117.2), or a failed port scan that held back rows a
        // sweep would otherwise take (PID-090; the app's `sweepPauseNote` folds the same),
        // is not a clean result.
        let portScanPaused = scan.portScanUnavailable
            && scan.items.contains(where: { isSweepable($0, portScanUnavailable: false) })
        if let note = CLICore.cleanPauseNote(psScanUnavailable: scan.psScanUnavailable,
                                             cwdScanUnavailable: scan.cwdScanUnavailable,
                                             portScanPaused: portScanPaused) {
            printErr("pidlyse: \(note)")
            return 1
        }
        print("Nothing to clean — no likely strays that are unprotected, off registered ports, and killable.")
        return 0
    }
    let outcomes = killAll(sweepable)
    recordCleaned(sweepable, outcomes: outcomes, cwds: scan.cwds)
    // Same phase labels and tally as the app (PID-62.5). No respawn check: a
    // one-shot CLI has no follow-up scan or session memory to detect one.
    let phases = outcomes.mapValues(KillPhase.init)
    for item in sweepable {
        let phase = phases[item.pid]
        let mark = (phase == .gone ? "✓ " : "✗ ") + (phase?.label ?? "?").padding(toLength: 10, withPad: " ", startingAt: 0)
        print("\(mark)  \(item.pid)  \(item.displayName)  \(scan.cwds[item.pid]?.label ?? item.displayPath)")
    }
    let report = KillReport(items: sweepable, phases: phases)
    print(report.summaryLine)
    return CLICore.cleanExitStatus(report: report)
}

private func commandKill(pid: Int32) -> Int32 {
    let scan = runScan(Settings.load())
    // A failed `ps` has no candidates to match against — say so (PID-117.5).
    if scan.psScanUnavailable {
        printErr("pidlyse: \(ScanPipeline.psScanUnavailableNote)")
        return 1
    }
    // Only scanned candidates are killable: the identity token + classification
    // exist only for items the scan surfaced, and refusing arbitrary PIDs keeps
    // the tool scoped to what `pidlyse list --all` shows (any bucket — an explicit
    // per-PID kill mirrors the app's per-row kill button, protection included).
    guard let item = scan.items.first(where: { $0.pid == pid }) else {
        // With no cwd answer, scoped ignores hide on substring alone (PID-120), so the
        // PID may be missing for that reason — say so.
        if scan.cwdScanUnavailable { printErr("pidlyse: \(ScanPipeline.cwdScanUnavailableNote)") }
        printErr("pidlyse: PID \(pid) is not a scan candidate — only processes `pidlyse list --all` surfaces can be killed")
        return 1
    }
    let outcome = KillCore.kill(item)
    recordCleaned([item], outcomes: [pid: outcome], cwds: scan.cwds)
    switch outcome {
    case .confirmed:
        print("✓ killed  \(pid)  \(item.displayName)  \(scan.cwds[pid]?.label ?? item.displayPath)")
        return 0
    case .survived:
        printErr("pidlyse: PID \(pid) survived — SIGTERM and SIGKILL delivered, process still running")
        return 1
    case .unkillable:
        printErr("pidlyse: PID \(pid) is owned by another user — pidlyse never escalates, so no signal of ours reaches it")
        return 1
    case .notKilled:
        printErr("pidlyse: PID \(pid) not killed — gone or recycled since the scan")
        return 1
    }
}

// MARK: - Entry

switch CLICore.parse(Array(CommandLine.arguments.dropFirst())) {
case .success(.help):
    print(CLICore.usage)
    exit(0)
case .success(.list(let showAll)):
    exit(commandList(showAll: showAll))
case .success(.clean):
    exit(commandClean())
case .success(.kill(let pid)):
    exit(commandKill(pid: pid))
case .failure(let error):
    printErr("pidlyse: \(CLICore.message(for: error))\n\n\(CLICore.usage)")
    exit(64) // EX_USAGE
}
