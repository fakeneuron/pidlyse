import Foundation
import UserNotifications
import PidlyseCore

/// App-side scan lifecycle: owns the auto-scan `Timer`, the published `items`,
/// `UserDefaults`-backed config, the dismissed/previous baselines, and the
/// new-stray notification. The pure enumeration + classification it drives lives
/// in `PidlyseCore.ScanCore` (per AGENTS.md, all scan + classification logic stays
/// in one place).
final class ScanEngine: ObservableObject {
    static let defaultScanInterval: TimeInterval = 120

    /// Reads one scan's snapshot (`PidlyseCore.ScanRequest` → `ScanSnapshot`, the
    /// types the CLI shares). Called on a background queue with the request captured
    /// on the main thread. Injected so tests can drive the lifecycle without `ps` /
    /// `lsof` / `docker` (PID-078.3); the default is the shared core pipeline
    /// (PID-079.6).
    typealias ScanSource = (ScanRequest) -> ScanSnapshot

    /// Kills rows and reports every outcome once, on the main queue. Injected so
    /// tests can drive the kill lifecycle without signalling anything (PID-078.3).
    typealias Killer = ([ProcessItem], @escaping ([Int32: KillService.KillOutcome]) -> Void) -> Void

    /// Posts the new-stray notification (title, body). Injected so tests can see what
    /// a scan would announce without touching Notification Center (PID-086.4).
    typealias Notifier = (_ title: String, _ body: String) -> Void

    @Published private(set) var items: [ProcessItem] = []
    @Published private(set) var isScanning: Bool = false

    /// PID → the registered ports it listens on, captured at scan time for the
    /// per-row provenance hint (PID-036.3). Computed once per scan; its keys are
    /// the same set `enumerate` uses for port-demotion (so no second `lsof` runs).
    @Published private(set) var listeningPorts: [Int32: Set<Int>] = [:]

    /// This scan's registered-port `lsof` gave no data (PID-090). While set, every
    /// row counts as port-bound, so nothing is swept until a scan reads ports again.
    @Published private(set) var portScanUnavailable = false

    /// This scan's cwd `lsof` gave no answer (PID-117.2). While set, no row's
    /// protection can be ruled out, so nothing is swept until a scan reads cwds again.
    @Published private(set) var cwdScanUnavailable = false

    /// This scan's `ps` gave no answer (PID-117.5). The engine keeps the previous
    /// scan's rows, maps, and verdicts in place of the empty list, so while set they
    /// are stale: the icon and popover say the scan failed, nothing is swept or
    /// announced, and per-row ✕ still runs through the kill path's identity guard.
    /// The next healthy scan clears it.
    @Published private(set) var psScanUnavailable = false

    /// PID → its working-directory provenance (project label + abbreviated full path),
    /// captured at scan time (PID-038). Resolved once per scan via a single bulk `lsof`
    /// over the scanned PIDs; consumed by the row descriptor (showing the git-project
    /// `bidviz`/`bidviz/frontend`) so a bare `npm`/`node` row is identifiable beyond the
    /// executable name. Empty when nothing resolves. Mirrors `listeningPorts`.
    @Published private(set) var cwds: [Int32: ProcessCwd] = [:]

    /// PID → its process-table node (parent pid + compact executable label) for the
    /// whole system, captured at scan time (PID-52.2). Resolved once per scan via a
    /// single bulk `ps -axo pid=,ppid=,comm=`; consumed by the inspector's parent-chain
    /// hint (`AncestryResolver.ancestorChain`) to walk every ancestor up to launchd —
    /// including non-stray shells / `login` outside the scanned stray set.
    /// Empty when nothing resolves. Mirrors `listeningPorts` / `cwds`.
    @Published private(set) var processTable: [Int32: ProcessNode] = [:]

    /// PID → its open files + sockets, fetched **on-demand** when a row expands
    /// (PID-52.3) — never during a scan, unlike every map above. Populated lazily by
    /// `loadOpenFiles(for:)` via a single per-PID `lsof -p <pid>`; read through
    /// `openFiles(for:)` by the inspector's open-files list. Cached per session (fetch
    /// once per process, empty results included) so re-expanding a row doesn't
    /// re-spawn `lsof`; bounded to the rows the user has inspected. Each entry keeps
    /// the scan-time start time it was fetched for, so a recycled PID never shows the
    /// previous process's files (PID-099).
    @Published private var openFilesCache: [Int32: CachedOpenFiles] = [:]

    private struct CachedOpenFiles {
        let startTime: ProcStartTime?
        let list: OpenFileList
    }

    /// PID → this scan's stray verdict (PID-086.2): session ended / duplicate / idle /
    /// running. Derived once per scan by the pure `PidlyseCore.StrayVerdict` over the
    /// whole snapshot, with idle fed by `scanHistory`. Read through `verdict(_:)`.
    @Published private(set) var verdicts: [Int32: StrayVerdict] = [:]

    /// How often (seconds) the background timer auto-scans. Persisted to UserDefaults.
    @Published var scanInterval: TimeInterval = 120 {
        didSet {
            defaults.set(scanInterval, forKey: "scanInterval")
            startTimer()
        }
    }

    /// Elapsed-time threshold above which a process counts as "old". Persisted to UserDefaults.
    @Published var elapsedThreshold: TimeInterval = 30 * 60 {
        didSet {
            defaults.set(elapsedThreshold, forKey: SettingsKey.elapsedThreshold)
        }
    }

    /// Command-substring ignores, one raw editor line each (case-insensitive). A bare
    /// line hides matches globally; a `substring @ ~/path` line scopes the ignore to one
    /// project tree (`IgnoreRule` grammar, PID-54.4). Persisted to UserDefaults as a
    /// string array; parsed into `IgnoreRule`s at scan time.
    @Published var ignoredNames: [String] = [] {
        didSet {
            defaults.set(ignoredNames, forKey: SettingsKey.ignoredNames)
        }
    }

    /// Project trees whose processes are kept out of the "Clean all" bulk sweep
    /// (marked 🔒, still individually killable) — the protected-list override (PID-54.4).
    /// Each entry is a path prefix (`~/…` or absolute, any case); a process is protected
    /// when its resolved cwd sits under any entry (`CwdResolver.covers`, PID-105). Edited via the
    /// per-row 🔒 toggle or the Settings list. Persisted to UserDefaults as a `[String]`.
    /// Not threaded into the scan — protection is a view-side overlay so lock/un-lock is
    /// instant (no rescan). Empty = nothing protected (the default).
    @Published var protectedProjects: [String] = [] {
        didSet {
            defaults.set(protectedProjects, forKey: SettingsKey.protectedProjects)
        }
    }

    /// Process kinds the user has switched off — skipped during the scan. A
    /// category-level complement to the substring `ignoredNames` ignore. Persisted
    /// to UserDefaults as a `[String]` of `ProcessKind` raw values. Empty = scan
    /// everything (the default).
    @Published var disabledKinds: Set<ProcessKind> = [] {
        didSet {
            defaults.set(disabledKinds.map { $0.rawValue }, forKey: SettingsKey.disabledKinds)
        }
    }

    /// User-defined detection rules (substring → friendly label), consulted ahead
    /// of the built-in kinds and always surfaced in Needs Review (PID-54.3), keeping a
    /// matched built-in kind's risk tier when it is more cautious (PID-106). The
    /// substring-ignore complement to `ignoredNames`: where an ignore *hides* a
    /// match, a custom rule *adds* one. Persisted to UserDefaults as a `[String]`
    /// of `substring = label` lines. Empty = built-in detection only (the default).
    @Published var customRules: [CustomRule] = [] {
        didSet {
            defaults.set(customRules.map(CustomRule.serialize), forKey: SettingsKey.customRules)
        }
    }

    /// When true, fires a macOS system notification when a scan surfaces new likely strays.
    /// Persisted to UserDefaults. Permission is requested the first time it is enabled.
    @Published var notificationsEnabled: Bool = false {
        didSet {
            defaults.set(notificationsEnabled, forKey: "notificationsEnabled")
            if notificationsEnabled && !oldValue {
                UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { [weak self] granted, _ in
                    if !granted {
                        DispatchQueue.main.async { self?.notificationsEnabled = false }
                    }
                }
            }
        }
    }

    /// Persistent log of confirmed cleans (PID-53.2). Owns disk I/O; the pure
    /// aggregation lives in `PidlyseCore.CleanLog`. Exposed so the PID-53.3
    /// "Cleaned" tab can bind to its `events`.
    let cleanLog: CleanLogStore

    /// Processes dismissed for this session, pid → scan-time start time, so a recycled
    /// PID isn't hidden by its previous occupant's dismissal (`ScanCore.isDismissed`,
    /// PID-099). Not persisted — cleared on app restart.
    private(set) var dismissed: [Int32: ProcStartTime?] = [:]

    /// Every process (pid + start time) that has read as a likely stray this session —
    /// the new-stray baseline (PID-086.4). Remembered, not just last scan's set, so a
    /// row whose Idle / Duplicate verdict flickers is announced once, not on every flip.
    /// `nil` = no scan yet.
    private var announcedStrays: Set<StrayIdentity>?

    private struct StrayIdentity: Hashable {
        let pid: Int32
        let startTime: ProcStartTime?
    }

    /// Bumped each scan that surfaces a likely stray not seen this session (the first
    /// scan counts when it finds any). The menu-bar icon pulses on a change (PID-026),
    /// independent of the notifications setting (PID-086.4).
    @Published private(set) var strayArrivals = 0

    /// Rolling-window CPU-sample history across scans (PID-55.2). Fed once per scan
    /// from `filtered`; consulted by `hasSustainedLowCPU(_:)` (the idle-signal query
    /// PID-55.3 surfaces). In-memory for the session; pure logic lives in
    /// `PidlyseCore.ScanHistory`. Signal-only — never influences the kill bar.
    private var scanHistory = ScanHistory()

    /// Session-only respawn cache (PID-62.2). Armed at the kill-completion hook for
    /// every verified death and folded once per scan from `filtered`; consulted by
    /// `isRespawner(_:)`. In-memory for the session; pure logic lives in
    /// `PidlyseCore.RespawnHistory`. Signal-only — never influences the kill bar.
    private var respawnHistory = RespawnHistory()

    /// Identities whose kill came back `EPERM` this session (PID-62.3) — the backstop
    /// half of the unkillable signal, for anything the scan-time uid read missed.
    /// Stores each denied PID's scan-time start time so a recycled PID doesn't inherit
    /// the state; a denial with no start time is not remembered (an unverifiable
    /// identity degrades to killable, never to a sticky dead end). Session-only and deliberately *not* a `PidlyseCore` value type: it
    /// holds no logic, just a fact the engine observed; the derivation that consumes it
    /// is pure and lives in `Killability`.
    private var killDeniedIdentities: [Int32: ProcStartTime] = [:]

    /// The user Pidlyse runs as. Read once — it cannot change during the process's
    /// lifetime — and compared against each row's scan-time owner. (PID-62.3)
    private let currentUID = getuid()

    /// A `scan()` arrived while one was in flight; run one more when it publishes.
    private var rescanQueued = false

    /// Completions waiting on the next scan to *start* (see `scan(then:)`).
    private var completionsForNextScan: [() -> Void] = []

    /// Completions waiting for the launch scan to publish. External launchers use
    /// this rather than treating the empty pre-scan `items` array as a clean result.
    private var completionsForInitialScan: [() -> Void] = []
    private var hasCompletedInitialScan = false

    private var timer: Timer?

    /// Where settings are read from and written to. `.standard` in the app.
    private let defaults: UserDefaults
    private let scanSource: ScanSource
    private let killer: Killer
    private let notifier: Notifier
    private let openFilesLoader: OpenFilesLoader

    /// Reads one process identity's open files (PID-52.3). Called on a background
    /// queue. Injected so tests can drive the cache without `lsof` (PID-099).
    typealias OpenFilesLoader = (_ pid: Int32, _ startTime: ProcStartTime?) -> OpenFileList

    /// The live loader: one `lsof -p <pid>`, then a start-time re-read. If the PID
    /// was recycled after the scan, the files belong to another process, so the
    /// stale row gets an empty list rather than someone else's (PID-099).
    static func liveOpenFiles(pid: Int32, startTime: ProcStartTime?) -> OpenFileList {
        let list = OpenFilesResolver.openFiles(forPID: pid)
        guard KillCore.startTime(of: pid) == startTime else { return OpenFileList(files: [], total: 0) }
        return list
    }

    /// Every parameter defaults to the live system; tests inject an isolated suite,
    /// canned snapshots, a fake kill, a temp clean log, a short linger (PID-078.3),
    /// a notification recorder (PID-086.4), and an open-files reader (PID-099).
    init(defaults: UserDefaults = .standard,
         scanSource: @escaping ScanSource = { ScanPipeline.run($0) },
         killer: @escaping Killer = { KillService.kill($0, onComplete: $1) },
         cleanLog: CleanLogStore = CleanLogStore(),
         killFeedbackLinger: TimeInterval = ScanEngine.defaultKillFeedbackLinger,
         notifier: @escaping Notifier = ScanEngine.postNotification,
         openFilesLoader: @escaping OpenFilesLoader = ScanEngine.liveOpenFiles) {
        self.defaults = defaults
        self.scanSource = scanSource
        self.killer = killer
        self.notifier = notifier
        self.openFilesLoader = openFilesLoader
        self.cleanLog = cleanLog
        self.killFeedbackLinger = killFeedbackLinger
        let saved = ScanSettings.load(from: defaults)
        let savedInterval = defaults.double(forKey: "scanInterval")
        let savedNotifications = defaults.bool(forKey: "notificationsEnabled")

        if let savedThreshold = saved.elapsedThreshold { _elapsedThreshold = Published(wrappedValue: savedThreshold) }
        _ignoredNames = Published(wrappedValue: saved.ignoredNames)
        _disabledKinds = Published(wrappedValue: saved.disabledKinds)
        _customRules = Published(wrappedValue: saved.customRules)
        _protectedProjects = Published(wrappedValue: saved.protectedProjects)
        if savedInterval > 0 { _scanInterval = Published(wrappedValue: savedInterval) }
        if savedNotifications { _notificationsEnabled = Published(wrappedValue: true) }
        startTimer()
    }

    deinit {
        timer?.invalidate()
    }

    // MARK: - Scanning

    /// Kick off a background scan. Must be called from the main thread (timer +
    /// SwiftUI actions always are). A request that lands while a scan is in flight
    /// isn't dropped: it queues exactly one follow-up scan (PID-62.5), because the
    /// in-flight one may have enumerated before whatever prompted the request — a
    /// kill, most often — and would otherwise leave a stale row up until the next
    /// timer tick. `completion` runs on the main thread after a scan that *started*
    /// after this call has published.
    func scan(then completion: (() -> Void)? = nil) {
        if let completion { completionsForNextScan.append(completion) }
        guard !isScanning else {
            rescanQueued = true
            return
        }
        isScanning = true
        let completions = completionsForNextScan
        completionsForNextScan = []
        let request = ScanRequest(elapsedThreshold: elapsedThreshold,
                                  ignoreRules: ignoredNames.compactMap(IgnoreRule.parse),
                                  dismissed: dismissed,
                                  disabledKinds: disabledKinds,
                                  customRules: customRules)
        let source = scanSource
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let snapshot = source(request)
            DispatchQueue.main.async {
                guard let self else { return }
                // A failed `ps` publishes nothing but the flag: the previous scan stays
                // up, and its histories aren't fed an empty scan (PID-117.5).
                self.psScanUnavailable = snapshot.psScanUnavailable
                let visible: [ProcessItem]? = snapshot.psScanUnavailable ? nil : self.publish(snapshot)
                // A verified death still leaves the kept rows, or it would reappear as a
                // live stray once its kill feedback lingers out.
                if visible == nil { self.items.removeAll { self.killPhase(for: $0)?.isDeparted == true } }
                self.isScanning = false
                if !self.hasCompletedInitialScan {
                    self.hasCompletedInitialScan = true
                    let initialCompletions = self.completionsForInitialScan
                    self.completionsForInitialScan = []
                    initialCompletions.forEach { $0() }
                }
                // After the verdicts — only likely strays notify (PID-086.4).
                if let visible {
                    let strays = visible.filter { self.verdict($0).isStray }
                    let fresh = self.newStrays(strays)
                    if self.announcedStrays == nil ? !strays.isEmpty : !fresh.isEmpty {
                        self.strayArrivals += 1
                    }
                    self.announcedStrays = (self.announcedStrays ?? []).union(strays.map(Self.identity))
                    self.fireNotificationIfNeeded(fresh)
                }
                completions.forEach { $0() }
                if self.rescanQueued {
                    self.rescanQueued = false
                    self.scan()
                }
            }
        }
    }

    /// Publish one answered scan's rows, maps, and verdicts, and feed the histories.
    /// Returns the visible rows. Main thread only.
    private func publish(_ snapshot: ScanSnapshot) -> [ProcessItem] {
        // Re-apply dismissals: a row dismissed while this scan ran isn't in
        // the snapshot it started with, and must not come back (PID-62.5).
        let visible = snapshot.items.filter { !ScanCore.isDismissed($0, by: dismissed) }
        items = visible
        listeningPorts = snapshot.listeningPorts
        portScanUnavailable = snapshot.portScanUnavailable
        cwds = snapshot.cwds
        cwdScanUnavailable = snapshot.cwdScanUnavailable
        processTable = snapshot.processTable
        recordScanHistory(visible)
        // After the history fold — idle reads this scan's sample too.
        verdicts = StrayVerdict.derive(visible, cwds: snapshot.cwds,
                                       processTable: snapshot.processTable,
                                       isQuiet: hasSustainedLowCPU)
        // After `cwds` is published — signatures are built from it.
        recordRespawnHistory(visible)
        return visible
    }

    /// Run `completion` after the app's first scan has published. This bridges
    /// cold-launch external actions to the launch scan without requesting another
    /// scan once the engine already has a current snapshot.
    func afterInitialScan(_ completion: @escaping () -> Void) {
        if hasCompletedInitialScan {
            completion()
        } else {
            completionsForInitialScan.append(completion)
        }
    }

    /// `item`'s cached open files, if they were fetched for this identity — a
    /// recycled PID reads nil, not its previous occupant's list (PID-099).
    func openFiles(for item: ProcessItem) -> OpenFileList? {
        guard let cached = openFilesCache[item.pid], cached.startTime == item.startTime else { return nil }
        return cached.list
    }

    /// Fetch a process's open files on-demand when its inspector expands (PID-52.3).
    /// No-op if already cached for this identity (fetch once per process per session —
    /// the guard also stops a re-expand from re-spawning `lsof`); the single
    /// `lsof -p <pid>` runs on a background queue and publishes on the main thread.
    /// Empty results are cached too, so a fileless process isn't re-queried. Safe to
    /// call on every expansion.
    func loadOpenFiles(for item: ProcessItem) {
        guard openFiles(for: item) == nil else { return }
        let pid = item.pid
        let startTime = item.startTime
        let loader = openFilesLoader
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = loader(pid, startTime)
            DispatchQueue.main.async {
                self?.openFilesCache[pid] = CachedOpenFiles(startTime: startTime, list: result)
            }
        }
    }

    /// Hide a process for this session. Removes it from `items` immediately and
    /// excludes this identity from subsequent scans (a recycled PID still shows,
    /// PID-099). A manual rescan (↺) clears the dismissed set.
    func dismiss(_ item: ProcessItem) {
        dismissed.updateValue(item.startTime, forKey: item.pid)
        items = items.filter { $0.pid != item.pid }
    }

    /// Manual rescan: clears all dismissals before scanning so previously
    /// hidden items can reappear. They don't re-announce: the new-stray baseline
    /// remembers every stray seen this session (`announcedStrays`).
    func rescan() {
        dismissed = [:]
        scan()
    }

    /// Run an externally triggered verb (PID-103): the one seam `AppDelegate`'s
    /// `pidlyse://` handler and the Scan Now Shortcut both call, so the routing is
    /// testable. `scan` is a plain `scan()` that keeps the session's dismissals, never
    /// the ↺ `rescan()`: any web page or app can open a URL or run a Shortcut, and
    /// clearing the dismissed set would return "Ignore for session" rows to the
    /// "Clean all" set (PID-098).
    func handle(_ command: URLScheme.Command) {
        switch command {
        case .scan: scan()
        }
    }

    // MARK: - Clean log (PID-53.2)

    /// Record every outcome from a `[pid: outcome]` map, resolving each pid back to
    /// its `ProcessItem` for the kind/rss/label. Called on the main thread from the
    /// kill-completion hook in `kill(_:completion:)`. `preKillCwds` is the cwd map
    /// captured when the kill began: a scan during the ≥ 2 s kill may already have
    /// dropped a dead process's entry from `cwds`.
    private func recordCleaned(_ items: [ProcessItem], outcomes: [Int32: KillService.KillOutcome],
                               preKillCwds: [Int32: ProcessCwd], killStartedAt: Date) {
        for item in items {
            guard let outcome = outcomes[item.pid] else { continue }
            record(item, outcome: outcome, cwd: preKillCwds[item.pid], killStartedAt: killStartedAt)
        }
    }

    /// What each outcome means to the engine, in one place so the single-item and
    /// batch hooks can't diverge. Only `.confirmed` — verified gone, per `KillCore`'s
    /// death check (PID-62.2) — is logged as a clean and arms respawn watching;
    /// `.unkillable` is remembered so the row can say why it kept its process
    /// (PID-62.3); `.survived` and `.notKilled` are neither a clean nor a permanent
    /// fact about the row, so nothing is recorded.
    private func record(_ item: ProcessItem, outcome: KillService.KillOutcome, cwd: ProcessCwd?,
                        killStartedAt: Date) {
        switch outcome {
        case .confirmed:
            armRespawnWatch(item, cwd: cwd, killStartedAt: killStartedAt)
            cleanLog.record(CleanEvent(item: item, cwd: cwd))
        case .unkillable:
            if let startTime = item.startTime { killDeniedIdentities[item.pid] = startTime }
        case .survived, .notKilled:
            break
        }
    }

    // MARK: - Kill lifecycle (PID-62.5)

    /// How long a row keeps showing its kill's final phase ("gone", "didn't die", …)
    /// before it returns to normal — or, for a process that's gone, leaves the list.
    static let defaultKillFeedbackLinger: TimeInterval = 3
    let killFeedbackLinger: TimeInterval

    /// One row's kill, in flight or just answered. `startTime` is the scan-time
    /// identity, so a recycled PID doesn't inherit the state; `token` identifies the
    /// kill that set it, so an older kill's linger timer can't clear a newer one.
    struct KillStatus {
        let startTime: ProcStartTime?
        let phase: KillPhase
        let token: Int
    }

    /// Per-row kill state, keyed by pid (PID-62.5). Survives intervening scans —
    /// a timer scan landing mid-kill re-lists the row, and the row keeps saying
    /// "killing…". Cleared `killFeedbackLinger` after the final phase.
    @Published private(set) var killStatuses: [Int32: KillStatus] = [:]

    /// Rows whose process is verified gone, kept only for the linger window so the
    /// user sees the verdict before the row leaves (PID-62.5). The popover renders
    /// them beside `items`; they're never counted, swept, or logged.
    @Published private(set) var departedItems: [Int32: ProcessItem] = [:]

    /// The verdict each departed row had when its kill started, so it lingers under
    /// the same popover section instead of dropping to Running once a scan no longer
    /// sees it (PID-086.4). Same lifecycle as `departedItems`.
    private var departedVerdicts: [Int32: StrayVerdict] = [:]

    private var killToken = 0

    /// Where `item`'s kill stands, if it has one on this identity.
    func killPhase(for item: ProcessItem) -> KillPhase? {
        guard let status = killStatuses[item.pid], status.startTime == item.startTime else { return nil }
        return status.phase
    }

    /// The one kill path every trigger rides on — row ✕, ⌘⌫, Clean all, and the
    /// headless sweep (PID-62.5). Marks each row `.killing`, kills through
    /// `KillService` (SIGTERM → 2 s → SIGKILL, verified), logs confirmed deaths and
    /// arms respawn watches, then rescans and asks whether each verified death's own
    /// watch was answered: back already means `.respawned`, not `.gone`. A rescan
    /// whose `ps` failed folds nothing, and one whose cwd scan failed builds
    /// signatures that can't match the armed watch, so an unanswered death reads
    /// `.goneUnchecked` rather than claiming it stayed gone (PID-122).
    /// `completion` gets the honest tally on the main thread once that scan has
    /// published. Must be called on the main thread; never kills without an
    /// explicit trigger.
    func kill(_ targets: [ProcessItem], completion: @escaping (KillReport) -> Void = { _ in }) {
        guard !targets.isEmpty else {
            completion(KillReport(items: [], phases: [:]))
            return
        }
        killToken += 1
        let token = killToken
        let startedAt = Date()
        // Snapshot the cwds now: a scan during the kill can drop a dead process's
        // entry, which would strip the cwd from its signature and clean-log label.
        let preKillCwds = cwds.filter { pid, _ in targets.contains { $0.pid == pid } }
        let preKillVerdicts = Dictionary(targets.map { ($0.pid, verdict($0)) }, uniquingKeysWith: { first, _ in first })
        targets.forEach { setKillPhase(.killing, for: $0, token: token) }
        killer(targets) { [weak self] outcomes in
            guard let self else { return }
            self.recordCleaned(targets, outcomes: outcomes, preKillCwds: preKillCwds, killStartedAt: startedAt)
            var phases = outcomes.mapValues(KillPhase.init)
            for item in targets {
                guard let phase = phases[item.pid] else { continue }
                self.setKillPhase(phase, for: item, token: token)
                if phase.isDeparted {
                    self.departedItems[item.pid] = item
                    self.departedVerdicts[item.pid] = preKillVerdicts[item.pid]
                }
            }
            self.scan { [weak self] in
                guard let self else { return }
                // Each killed identity has its own watch and one comeback answers
                // one watch (PID-069), so identical rows — killed together or in
                // separate clicks — never share a verdict.
                // An earlier scan may already have answered the watch, so ask that first.
                for item in targets where phases[item.pid] == .gone {
                    let answer: KillPhase
                    if self.respawnHistory.didRespawn(pid: item.pid, startTime: item.startTime) {
                        answer = .respawned
                    } else if self.psScanUnavailable || self.cwdScanUnavailable {
                        answer = .goneUnchecked
                    } else {
                        continue
                    }
                    phases[item.pid] = answer
                    self.setKillPhase(answer, for: item, token: token)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + self.killFeedbackLinger) { [weak self] in
                    self?.clearKillFeedback(targets, token: token)
                }
                completion(KillReport(items: targets, phases: phases))
            }
        }
    }

    private func setKillPhase(_ phase: KillPhase, for item: ProcessItem, token: Int) {
        killStatuses[item.pid] = KillStatus(startTime: item.startTime, phase: phase, token: token)
    }

    /// Drop the feedback a kill left behind, unless a newer kill of the same row
    /// has since replaced it.
    private func clearKillFeedback(_ targets: [ProcessItem], token: Int) {
        for item in targets where killStatuses[item.pid]?.token == token {
            killStatuses[item.pid] = nil
            departedItems[item.pid] = nil
            departedVerdicts[item.pid] = nil
        }
    }

    // MARK: - Headless clean action (PID-58.2)

    /// Whether `item`'s resolved working directory, or a group member's (PID-117.3),
    /// sits under a protected project tree (PID-54.4), against the live settings and
    /// the last scan's cwds. The
    /// popover ("Clean all") and the headless sweep both read it; the predicate
    /// itself is `ScanPipeline.isProtected`, shared with the CLI (PID-079.6).
    func isProtected(_ item: ProcessItem) -> Bool {
        ScanPipeline.isProtected(item, cwds: cwds, protectedProjects: protectedProjects)
    }

    /// This scan's stray verdict for `item` (PID-086.2); a departed row keeps the one
    /// it had when killed (PID-086.4); `.running` for a row no derivation saw.
    func verdict(_ item: ProcessItem) -> StrayVerdict {
        verdicts[item.pid] ?? departedVerdicts[item.pid] ?? .running
    }

    /// Whether `item` belongs in a bulk sweep: the shared core predicate
    /// (`ScanPipeline.isSweepable` — a stray that isn't high-risk, protected, bound to
    /// a registered port, or unkillable; PID-079.6, PID-086.2, PID-088; a failed port
    /// or cwd scan blocks it, PID-090, PID-117.2) fed with this session's facts. While a
    /// failed `ps` leaves the previous rows up (PID-117.5), they are stale and nothing sweeps. `sweepableStrays`
    /// below and the popover's filtered variant both call it, so a row that shows no
    /// kill button can't still be swept by "Clean all" — nor can a row showing its
    /// kill's phase in place of the button.
    func isSweepable(_ item: ProcessItem) -> Bool {
        isSweepable(item, portScanUnavailable: portScanUnavailable)
    }

    private func isSweepable(_ item: ProcessItem, portScanUnavailable: Bool) -> Bool {
        // A row already being killed — or just answered — isn't swept again (PID-62.5).
        !psScanUnavailable && ScanPipeline.isSweepable(verdict: verdict(item), riskTier: item.riskTier,
                                 mayBeProtected: ScanPipeline.mayBeProtected(item, cwds: cwds,
                                                                             protectedProjects: protectedProjects),
                                 isPortBound: ScanPipeline.isPortBound(item, listeningPorts: listeningPorts,
                                                                       portScanUnavailable: portScanUnavailable),
                                 killability: killability(item),
                                 cwdScanUnavailable: cwdScanUnavailable)
            && killPhase(for: item) == nil
    }

    /// Why a failed scan input paused the sweep, or nil: the one note the popover and
    /// the Shortcut dialog show. A failed `ps` wins (PID-117.5). A cwd scan with no answer always pauses it (PID-117.2);
    /// a failed port scan only when it holds back rows a healthy scan would sweep
    /// (PID-090). Folded by the same `CLICore.cleanPauseNote` as `pidlyse clean` (PID-117.4).
    var sweepPauseNote: String? {
        CLICore.cleanPauseNote(
            psScanUnavailable: psScanUnavailable,
            cwdScanUnavailable: cwdScanUnavailable,
            portScanPaused: portScanUnavailable && items.contains { isSweepable($0, portScanUnavailable: false) })
    }

    /// The "Clean all" sweep set: likely strays (PID-086.2) minus high-risk rows,
    /// protected projects (PID-54.4), registered-port listeners (PID-088), and rows we
    /// can't honestly kill (PID-62.3).
    /// Engine-side SSOT shared by every external trigger (AppIntents; the URL scheme
    /// has no kill verb, PID-094) —
    /// the same set the CLI's `commandClean()` derives.
    var sweepableStrays: [ProcessItem] {
        items.filter(isSweepable)
    }

    /// Headless "Clean all": kill the sweepable set through the one kill path
    /// and report what actually happened. The shared action layer every external
    /// trigger rides on (PID-58.2) — the same set the CLI's `commandClean()` derives.
    /// Must be called on the main thread; `completion` fires on the main thread once
    /// every kill is verified and the follow-up scan has published.
    func cleanAllSafe(completion: @escaping (KillReport) -> Void = { _ in }) {
        kill(sweepableStrays, completion: completion)
    }

    // MARK: - Scan history (PID-55.2)

    /// Fold the completed scan's CPU samples into the rolling window. Called on the
    /// main thread from the scan-publish block; keys each sample by PID+startTime so
    /// a recycled PID starts a fresh series.
    private func recordScanHistory(_ items: [ProcessItem]) {
        scanHistory = scanHistory.recording(items.map {
            ScanHistory.Observation(pid: $0.pid, startTime: $0.startTime, cpuPercent: $0.cpuPercent)
        })
    }

    /// Whether a process has shown sustained low CPU across the scan-history window
    /// (PID-55.2) — the quiet-CPU fact the stray verdict's Idle case reads (PID-086.2),
    /// so through the verdict it shapes the badge and the "Clean all" sweep. Never
    /// influences the risk tier / bucket.
    func hasSustainedLowCPU(_ item: ProcessItem) -> Bool {
        scanHistory.isSustainedLowCPU(pid: item.pid, startTime: item.startTime)
    }

    // MARK: - Respawn detection (PID-62.2)

    /// A process's logical identity, built from its command line plus the scan-time
    /// working directory. Single source of the signature so the kill hook and the
    /// scan feed can't derive it differently.
    private func signature(for item: ProcessItem) -> RespawnHistory.Signature {
        signature(for: item, cwd: cwds[item.pid])
    }

    /// The same signature from an explicit cwd — the kill path passes the one it
    /// snapshotted before signalling (PID-62.5).
    private func signature(for item: ProcessItem, cwd: ProcessCwd?) -> RespawnHistory.Signature {
        RespawnHistory.Signature(command: item.command, cwd: cwd?.fullPath)
    }

    /// Start watching for a verified-dead process coming back under a new PID.
    /// Called from `recordCleaned` on the main thread with the cwd snapshotted when
    /// the kill began, so the signature matches what the process had before it died.
    private func armRespawnWatch(_ item: ProcessItem, cwd: ProcessCwd?, killStartedAt: Date) {
        respawnHistory = respawnHistory.recordingKill(signature: signature(for: item, cwd: cwd),
                                                      pid: item.pid,
                                                      startTime: item.startTime,
                                                      at: killStartedAt)
    }

    /// Fold the completed scan into the respawn cache — a watched signature seen
    /// again under a different identity counts as a respawn. Called on the main
    /// thread from the scan-publish block, after `cwds` is published.
    private func recordRespawnHistory(_ items: [ProcessItem]) {
        respawnHistory = respawnHistory.recording(items.map {
            RespawnHistory.Observation(pid: $0.pid,
                                       startTime: $0.startTime,
                                       signature: signature(for: $0),
                                       hasTTY: $0.hasTTY)
        }, at: Date())
    }

    /// Whether this process has already come back after a verified kill this session
    /// (PID-62.2) — something restarts it, so killing it again won't stick. Advisory
    /// only; `PID-62.3` / `PID-62.5` own how it reaches the user. Never influences
    /// the risk tier / bucket / kill bar.
    func isRespawner(_ item: ProcessItem) -> Bool {
        respawnHistory.isRespawner(signature(for: item))
    }

    // MARK: - Killability overlay (PID-62.3)

    /// Whether an actual kill attempt on *this* identity came back `EPERM` this
    /// session. Identity-checked against the scan-time start time, so a recycled PID
    /// starts clean rather than inheriting the previous occupant's verdict.
    private func wasKillDenied(_ item: ProcessItem) -> Bool {
        guard let denied = killDeniedIdentities[item.pid] else { return false }
        return denied == item.startTime
    }

    /// Whether Pidlyse can honestly offer to kill this row — and if not, why, in a
    /// sentence the user can act on (PID-62.3). Folds the scan-time owner uid, the
    /// session's observed `EPERM`s, the respawn signal (PID-62.2), and the
    /// ancestor attribution into the pure `PidlyseCore.Killability`
    /// derivation. An **overlay**: it removes an affordance and adds an explanation,
    /// but never touches the risk tier, the bucket, or the classification.
    func killability(_ item: ProcessItem) -> Killability {
        let respawner = isRespawner(item)
        // Attribution is only needed for the respawner sentence, so the common
        // killable row doesn't pay for an ancestor walk.
        let manager = respawner
            ? Killability.manager(ancestors: AncestryResolver.ancestorChain(ofPPID: item.ppid,
                                                                           in: processTable))
            : nil
        // The group-aware owner fold is shared with the CLI (PID-079.6).
        return Killability.derive(for: item,
                                  currentUID: currentUID,
                                  killDenied: wasKillDenied(item),
                                  isRespawner: respawner,
                                  manager: manager)
    }

    // MARK: - Notifications

    /// The likely strays in `strays` not seen as strays before this session
    /// (PID-086.4) — a new process, or a running one whose session just ended. Empty
    /// on the first scan (no baseline yet).
    private func newStrays(_ strays: [ProcessItem]) -> [ProcessItem] {
        guard let announced = announcedStrays else { return [] }
        return strays.filter { !announced.contains(Self.identity($0)) }
    }

    private static func identity(_ item: ProcessItem) -> StrayIdentity {
        StrayIdentity(pid: item.pid, startTime: item.startTime)
    }

    private func fireNotificationIfNeeded(_ newStrays: [ProcessItem]) {
        guard notificationsEnabled, !newStrays.isEmpty else { return }
        if newStrays.count == 1 {
            let stray = newStrays[0]
            let project = cwds[stray.pid].map { " · \($0.label)" } ?? ""
            notifier("New likely stray", "\(stray.displayName)\(project) — \(verdict(stray).label)")
        } else {
            notifier("\(newStrays.count) new likely strays", newStrays.map(\.displayName).joined(separator: ", "))
        }
    }

    /// The live `Notifier`: a system notification with the default sound.
    static func postNotification(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    // MARK: - Timer

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: scanInterval, repeats: true) { [weak self] _ in
            self?.scan()
        }
    }
}
