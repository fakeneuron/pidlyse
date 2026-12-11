import Foundation

/// The settings one scan runs with (PID-079.6). Both consumers build one — the app
/// from its `@Published` settings, the CLI from the app's defaults domain — and hand
/// it to `ScanPipeline.run`, so neither re-derives the ignore split.
public struct ScanRequest {
    public var elapsedThreshold: TimeInterval
    /// Every parsed ignore line, global and cwd-scoped (`IgnoreRule`, PID-54.4).
    public var ignoreRules: [IgnoreRule]
    /// Session-only dismissals (app), pid → scan-time start time (`ScanCore.isDismissed`,
    /// PID-099); a one-shot CLI has none.
    public var dismissed: [Int32: ProcStartTime?]
    public var disabledKinds: Set<ProcessKind>
    public var customRules: [CustomRule]

    public init(elapsedThreshold: TimeInterval = ScanCore.defaultElapsedThreshold,
                ignoreRules: [IgnoreRule] = [],
                dismissed: [Int32: ProcStartTime?] = [:],
                disabledKinds: Set<ProcessKind> = [],
                customRules: [CustomRule] = []) {
        self.elapsedThreshold = elapsedThreshold
        self.ignoreRules = ignoreRules
        self.dismissed = dismissed
        self.disabledKinds = disabledKinds
        self.customRules = customRules
    }

    /// The bare-substring ignores, which hide matches inside `enumerate`. Scoped
    /// rules need the cwd map, so they apply after it (`ScanCore.applyScopedIgnores`).
    public var globalIgnores: [String] {
        ignoreRules.filter { $0.pathPrefix == nil }.map { $0.substring }
    }
}

/// Everything one scan read from the system (PID-079.6). `items` is final: global
/// and scoped ignores, disabled kinds, and dismissals are already applied — by
/// `ScanPipeline.run`, and by contract by anything else standing in for it (the
/// app's injected `scanSource`), since consumers publish `items` as-is.
public struct ScanSnapshot {
    public var items: [ProcessItem]
    public var listeningPorts: [Int32: Set<Int>]
    /// The registered-port `lsof` gave no data (PID-090), so `listeningPorts` is
    /// empty for want of an answer, not because nothing listens.
    public var portScanUnavailable: Bool
    public var cwds: [Int32: ProcessCwd]
    /// The cwd `lsof` gave no answer (PID-117.2), so `cwds` is empty for want of an
    /// answer: no row's protection can be ruled out, and the sweep admits nothing.
    /// `items` has already had cwd-scoped ignores applied by substring alone (PID-120).
    public var cwdScanUnavailable: Bool
    public var processTable: [Int32: ProcessNode]
    /// The `ps` enumeration gave no answer (PID-117.5), so `items` is empty for want
    /// of an answer, not because nothing runs. A consumer reports a failed scan, and
    /// the app keeps its previous rows rather than publishing this empty list.
    public var psScanUnavailable: Bool

    public init(items: [ProcessItem],
                listeningPorts: [Int32: Set<Int>] = [:],
                portScanUnavailable: Bool = false,
                cwds: [Int32: ProcessCwd] = [:],
                cwdScanUnavailable: Bool = false,
                processTable: [Int32: ProcessNode] = [:],
                psScanUnavailable: Bool = false) {
        self.items = items
        self.listeningPorts = listeningPorts
        self.portScanUnavailable = portScanUnavailable
        self.cwds = cwds
        self.cwdScanUnavailable = cwdScanUnavailable
        self.processTable = processTable
        self.psScanUnavailable = psScanUnavailable
    }
}

/// The one scan pipeline and the sweep predicates both consumers share (PID-079.6).
/// `ScanEngine` (via its default `scanSource`) and `PidlyseCLI` each make one `run`
/// call, so the two surfaces can't disagree on what a scan finds or what a sweep
/// takes. Session facts only the app holds — respawns, `EPERM` memory, kill phases —
/// layer on top of the shared predicates in `ScanEngine`.
public enum ScanPipeline {

    /// Run one scan against the live system: one `lsof` for registered-port
    /// listeners, one `ps` enumeration, one `lsof` for
    /// cwds, optionally one `ps` for the process table, then the cwd-scoped ignores.
    /// Synchronous; callers own the queue. `includeProcessTable` feeds the stray
    /// verdict's session walk (PID-086.2) and the app's parent-chain hint (PID-52.2);
    /// only a caller that derives neither skips that `ps`.
    public static func run(_ request: ScanRequest, includeProcessTable: Bool = true) -> ScanSnapshot {
        // Resolve the registered-port listeners once: its keys feed the classifier's
        // port-demotion (so `enumerate` doesn't re-run lsof), and the full map drives
        // the per-row port hint (PID-036.3). Nil means no data (PID-090).
        let scannedPorts = PortRegistry.scanListeningPorts()
        let portMap = scannedPorts ?? [:]
        // Nil means `ps` gave no answer (PID-117.5): a failed scan, so nothing below
        // has rows to resolve.
        guard let psOutput = ScanCore.scanPS() else {
            return ScanSnapshot(items: [], listeningPorts: portMap, portScanUnavailable: scannedPorts == nil,
                                psScanUnavailable: true)
        }
        // The start time lets the kill path detect a recycled PID (PID-35.3); the
        // owner uid lets a foreign-owned row show as unkillable pre-click (PID-62.3);
        // the real argv keeps a spaced path whole for the row name (PID-087).
        let items = ScanCore.enumerate(elapsedThreshold: request.elapsedThreshold,
                                       psOutput: psOutput,
                                       registeredPIDs: Set(portMap.keys),
                                       portScanUnavailable: scannedPorts == nil,
                                       ignoredNames: request.globalIgnores,
                                       dismissed: request.dismissed,
                                       disabledKinds: request.disabledKinds,
                                       customRules: request.customRules,
                                       startTimeProvider: KillCore.startTime,
                                       uidProvider: KillCore.ownerUID,
                                       argvProvider: KillCore.argv)
        // One bulk lsof over the matched PIDs (PID-038), group members included so a
        // member under a protected tree protects its row (PID-117.3). Nil means no
        // answer (PID-117.2).
        let scannedCwds = CwdResolver.scanCwds(forPIDs: items.flatMap { [$0.pid] + $0.members.map(\.pid) })
        let cwdMap = scannedCwds ?? [:]
        // A member the cwd `lsof` omitted because it has since exited is no longer part
        // of its group (PID-121). Only an answered scan is checked: a failed one already
        // pauses the sweep (PID-117.2).
        let live = scannedCwds == nil ? items : dropDepartedMembers(items, cwds: cwdMap, isRunning: {
            KillCore.isStillRunning($0.pid, snapshot: $0.startTime)
        })
        // One bulk `ps` the inspector's parent chain walks to launchd (PID-52.2).
        let procTable = includeProcessTable ? AncestryResolver.processTable() : [:]
        return ScanSnapshot(items: finish(live, cwds: cwdMap, cwdScanUnavailable: scannedCwds == nil,
                                          request: request),
                            listeningPorts: portMap, portScanUnavailable: scannedPorts == nil,
                            cwds: cwdMap, cwdScanUnavailable: scannedCwds == nil,
                            processTable: procTable)
    }

    /// The pure tail of `run`: the request's cwd-scoped ignores, which need the cwd
    /// map and so can't run inside `enumerate` (global ones already did). Split out
    /// so the tests pin which rules the pipeline applies. With no cwd answer they hide by
    /// substring alone (PID-120).
    static func finish(_ items: [ProcessItem], cwds: [Int32: ProcessCwd], cwdScanUnavailable: Bool,
                       request: ScanRequest) -> [ProcessItem] {
        ScanCore.applyScopedIgnores(items, cwds: cwds, rules: request.ignoreRules,
                                    cwdScanUnavailable: cwdScanUnavailable)
    }

    /// Drop the group members that exited after `ps` listed them (PID-121): a member
    /// whose cwd the finished `lsof` omitted and that `isRunning` reports gone (the kill
    /// path's death check, `KillCore.isStillRunning`). Such a member can't sit under a
    /// protected tree, so it must not hold its group out of the sweep under the
    /// PID-119 rule. A member that is still running keeps that rule, and so does the
    /// root, which is never dropped. Only unresolved members are checked. The row's
    /// CPU and memory sums (`collapseTrees` adds root + members) lose the dropped
    /// members' share, so the row and the reclaimable total count live processes only;
    /// every other field stays as scanned. Pure over its inputs.
    static func dropDepartedMembers(_ items: [ProcessItem], cwds: [Int32: ProcessCwd],
                                    isRunning: (ProcessItem) -> Bool) -> [ProcessItem] {
        items.map { item in
            let members = item.members.filter { cwds[$0.pid] != nil || isRunning($0) }
            guard members.count != item.members.count else { return item }
            let kept = Set(members.map(\.pid))
            let dropped = item.members.filter { !kept.contains($0.pid) }
            return ProcessItem(pid: item.pid, ppid: item.ppid, command: item.command,
                               elapsed: item.elapsed, tty: item.tty, kind: item.kind,
                               riskTier: item.riskTier,
                               cpuPercent: dropped.reduce(item.cpuPercent) { $0 - $1.cpuPercent },
                               rssKB: dropped.reduce(item.rssKB) { $0 - $1.rssKB },
                               startTime: item.startTime, customLabel: item.customLabel, uid: item.uid,
                               members: members, argv: item.argv, detectedKind: item.detectedKind)
        }
    }

    // MARK: - Sweep predicates

    /// The protected entries covering a resolved cwd of `item` or of any process folded
    /// into its row (PID-117.3): a root launched outside a protected tree
    /// (`npm --prefix ~/code/proj run dev` from `~`) is still locked by a member that
    /// runs inside it. Entries match in any accepted form (`CwdResolver.covers`, PID-105).
    public static func coveringEntries(_ item: ProcessItem,
                                       cwds: [Int32: ProcessCwd],
                                       protectedProjects: [String]) -> [String] {
        let paths = ([item] + item.members).compactMap { cwds[$0.pid]?.fullPath }
        return protectedProjects.filter { entry in paths.contains { CwdResolver.covers(entry: entry, cwd: $0) } }
    }

    /// Whether `item`, or any process folded into its row, has a resolved cwd under a
    /// protected project tree (PID-54.4, PID-117.3). The 🔒 overlay, never a
    /// classification change. A cwd that didn't resolve counts for nothing here — the
    /// sweep asks `mayBeProtected` instead.
    public static func isProtected(_ item: ProcessItem,
                                   cwds: [Int32: ProcessCwd],
                                   protectedProjects: [String]) -> Bool {
        !coveringEntries(item, cwds: cwds, protectedProjects: protectedProjects).isEmpty
    }

    /// Whether the sweep must treat `item` as protected (PID-119): it is protected, or
    /// its cwd or a group member's (PID-117.3) didn't resolve while some project is
    /// protected, so protection can't be ruled out. A finished cwd `lsof` that omits a
    /// live PID is the case (a member that has exited is dropped by `run` first,
    /// PID-121); with no protected entries (blank lines protect nothing)
    /// there is nothing to rule out. A whole unanswered scan is `cwdScanUnavailable`
    /// (PID-117.2).
    public static func mayBeProtected(_ item: ProcessItem,
                                      cwds: [Int32: ProcessCwd],
                                      protectedProjects: [String]) -> Bool {
        if isProtected(item, cwds: cwds, protectedProjects: protectedProjects) { return true }
        guard ([item] + item.members).contains(where: { cwds[$0.pid] == nil }) else { return false }
        return protectedProjects.contains { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    /// The protected entries covering `cwd`, split by whose they are (PID-112). `own`
    /// sit at or below the row's seed root (`projectRoot ?? fullPath`, the path Protect
    /// writes), so un-protecting the row removes exactly these. `inherited` sit strictly
    /// above it (`~/code` over `~/code/proj`) and protect other projects too, so the row
    /// never removes them. Matched in any accepted form (`CwdResolver.covers`, PID-105).
    public static func protectionEntries(for cwd: ProcessCwd,
                                         protectedProjects: [String]) -> (own: [String], inherited: [String]) {
        let seed = cwd.projectRoot ?? cwd.fullPath
        let covering = protectedProjects.filter { CwdResolver.covers(entry: $0, cwd: cwd.fullPath) }
        let own = covering.filter { CwdResolver.covers(entry: seed, cwd: $0) }
        return (own, covering.filter { !CwdResolver.covers(entry: seed, cwd: $0) })
    }

    /// Whether `item`, or any process folded into its row, listens on a registered
    /// port (PID-088). `listeningPorts` is the scan's registered-port map, so a
    /// non-empty entry is the fact. A sweep overlay like `isProtected`, never a
    /// classification change. When the port scan gave no data (PID-090) every row
    /// counts as bound: an empty map can't rule a listener out, so the sweep fails
    /// closed for that scan.
    public static func isPortBound(_ item: ProcessItem, listeningPorts: [Int32: Set<Int>],
                                   portScanUnavailable: Bool) -> Bool {
        portScanUnavailable
            || ([item] + item.members).contains { !(listeningPorts[$0.pid] ?? []).isEmpty }
    }

    /// The one sentence every surface shows while a port-scan failure blocks the
    /// sweep (PID-090): the popover note, the Shortcut dialog, and `pidlyse clean`.
    public static let portScanUnavailableNote =
        "Port scan unavailable — the sweep is paused until a scan reads ports again."

    /// Whether a row belongs in a bulk sweep (PID-086.2): a likely stray
    /// (`StrayVerdict`) that isn't high-risk — real dev infra stays a per-row decision
    /// even when forgotten — can't be protected (`mayBeProtected`: PID-54.4, and
    /// PID-119 for a row whose cwd didn't resolve; the label says so, so a caller
    /// can't pass the 🔒 overlay and fail open), isn't bound to a registered
    /// port (PID-088: a dev server on a reserved port is the stray signal's least
    /// trustworthy case, so it stays a per-row decision too), and is something Pidlyse
    /// can honestly kill (PID-62.3). The bucket no longer gates the sweep; it stays
    /// the kill-safety model inside `riskTier`. When the scan's cwd `lsof` gave no
    /// answer (`cwdScanUnavailable`, PID-117.2) it admits nothing: an empty cwd map
    /// can't rule protection out, and the stray verdict's cwd facts are missing too.
    /// Required, never defaulted — a caller that forgot it would fail open.
    public static func isSweepable(verdict: StrayVerdict, riskTier: RiskTier,
                                   mayBeProtected: Bool, isPortBound: Bool,
                                   killability: Killability, cwdScanUnavailable: Bool) -> Bool {
        !cwdScanUnavailable && verdict.isStray && riskTier != .high && !mayBeProtected && !isPortBound
            && killability == .killable
    }

    /// The one sentence every surface shows while a failed `ps` leaves the scan with
    /// no process list (PID-117.5): the popover, the Shortcut dialog, and `pidlyse
    /// list` / `clean` / `kill`. Wins over the cwd and port notes.
    public static let psScanUnavailableNote =
        "Process scan failed — `ps` gave no answer, so nothing listed is current and the sweep is paused until a scan reads processes again."

    /// The one sentence every surface shows while a cwd-scan failure blocks the sweep
    /// (PID-117.2): the popover note, the Shortcut dialog (PID-117.4), and `pidlyse clean`
    /// (`pidlyse list` prints it as a warning).
    public static let cwdScanUnavailableNote =
        "Working-directory scan unavailable — the sweep is paused until a scan reads them again (protected projects can't be told apart)."
}
