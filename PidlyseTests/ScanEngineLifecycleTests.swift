import XCTest
import PidlyseCore
@testable import Pidlyse

/// App-side `ScanEngine` lifecycle, driven through its injected seams (PID-078.3):
/// canned scan snapshots, a fake kill, an isolated defaults suite, a temp clean
/// log, and a short linger. Nothing here runs `ps` / `lsof` / `docker`, sends a
/// signal, or touches the user's settings or clean log.
final class ScanEngineLifecycleTests: XCTestCase {

    /// Serves canned snapshots to the engine's background scan, one per scan, then
    /// repeats the last. `hold()` blocks scans until `release()`, which keeps one in
    /// flight on purpose. Read from the scan queue and the test thread, so locked.
    private final class FakeSource: @unchecked Sendable {
        private let lock = NSLock()
        private var snapshots: [ScanSnapshot]
        private var gate: DispatchSemaphore?
        private var seen: [ScanRequest] = []
        /// Signalled each time a scan reaches the source.
        let started = DispatchSemaphore(value: 0)

        init(_ snapshots: ScanSnapshot...) {
            self.snapshots = snapshots
        }

        var requests: [ScanRequest] { lock.withLock { seen } }

        func hold() { lock.withLock { gate = DispatchSemaphore(value: 0) } }

        func release() {
            let held = lock.withLock { () -> DispatchSemaphore? in
                defer { gate = nil }
                return gate
            }
            held?.signal()
        }

        func scan(_ request: ScanRequest) -> ScanSnapshot {
            let (held, snapshot) = lock.withLock { () -> (DispatchSemaphore?, ScanSnapshot) in
                seen.append(request)
                return (gate, snapshots.count > 1 ? snapshots.removeFirst() : snapshots[0])
            }
            started.signal()
            held?.wait()
            return snapshot
        }
    }

    private var suiteNames: [String] = []
    private var logURL: URL!

    override func setUp() {
        super.setUp()
        logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pidlyse-lifecycle-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("clean-log.json")
    }

    override func tearDown() {
        suiteNames.forEach { UserDefaults().removePersistentDomain(forName: $0) }
        try? FileManager.default.removeItem(at: logURL.deletingLastPathComponent())
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeSuite() -> UserDefaults {
        let name = "pidlyse-lifecycle-\(UUID().uuidString)"
        suiteNames.append(name)
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private func makeEngine(_ source: FakeSource,
                            defaults: UserDefaults? = nil,
                            killer: @escaping ScanEngine.Killer = { _, _ in XCTFail("unexpected kill") },
                            linger: TimeInterval = 0.2,
                            notifier: @escaping ScanEngine.Notifier = { _, _ in },
                            openFilesLoader: @escaping ScanEngine.OpenFilesLoader = { _, _ in
                                XCTFail("unexpected open-files fetch")
                                return OpenFileList(files: [], total: 0)
                            }) -> ScanEngine {
        ScanEngine(defaults: defaults ?? makeSuite(),
                   scanSource: source.scan,
                   killer: killer,
                   cleanLog: CleanLogStore(fileURL: logURL),
                   killFeedbackLinger: linger,
                   notifier: notifier,
                   openFilesLoader: openFilesLoader)
    }

    private func item(_ pid: Int32, command: String = "node server.js", tier: RiskTier = .easy,
                      uid: uid_t? = getuid(), start: Int = 1, tty: String = "??") -> ProcessItem {
        ProcessItem(pid: pid, ppid: 1, command: command, elapsed: 3600, tty: tty, kind: .node,
                    riskTier: tier, cpuPercent: 0, rssKB: 1024,
                    startTime: ProcStartTime(sec: start, usec: 0), uid: uid)
    }

    private func snapshot(_ items: [ProcessItem], cwds: [Int32: ProcessCwd] = [:],
                          listeningPorts: [Int32: Set<Int>] = [:]) -> ScanSnapshot {
        ScanSnapshot(items: items, listeningPorts: listeningPorts, cwds: cwds)
    }

    private func scanAndWait(_ engine: ScanEngine) {
        let done = expectation(description: "scan published")
        engine.scan { done.fulfill() }
        wait(for: [done], timeout: 5)
    }

    /// `DispatchQueue.main` work is not guaranteed to run inside `RunLoop.run`.
    /// Waiting on a block queued here drains everything already queued ahead of it.
    private func drainMain(for delay: TimeInterval) {
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { drained.fulfill() }
        wait(for: [drained], timeout: delay + 1)
    }

    /// `CleanLogStore.record` appends on its own queue. Poll the injected file until
    /// the append lands, so a test neither races it nor ends with one still queued
    /// (which would recreate the temp directory after `tearDown`).
    private func waitForLoggedCleans(_ count: Int, timeout: TimeInterval = 3,
                                     file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, CleanLogFile.load(from: logURL).count != count {
            drainMain(for: 0.02)
        }
        XCTAssertEqual(CleanLogFile.load(from: logURL).count, count, file: file, line: line)
    }

    // MARK: - Defaults suite

    func testSettingsPersistToInjectedSuite() {
        let suite = makeSuite()
        let standardBefore = UserDefaults.standard.stringArray(forKey: "ignoredNames")
        let engine = makeEngine(FakeSource(snapshot([])), defaults: suite)

        engine.ignoredNames = ["pidlyse-078-3-probe"]
        engine.protectedProjects = ["~/code/probe"]
        engine.elapsedThreshold = 600

        XCTAssertEqual(suite.stringArray(forKey: "ignoredNames"), ["pidlyse-078-3-probe"])
        XCTAssertEqual(UserDefaults.standard.stringArray(forKey: "ignoredNames"), standardBefore)
        let reloaded = makeEngine(FakeSource(snapshot([])), defaults: suite)
        XCTAssertEqual(reloaded.ignoredNames, ["pidlyse-078-3-probe"])
        XCTAssertEqual(reloaded.protectedProjects, ["~/code/probe"])
        XCTAssertEqual(reloaded.elapsedThreshold, 600)
    }

    /// Every ignore line rides the request — global and cwd-scoped alike — and the
    /// shared core pipeline applies both (PID-079.6); the engine publishes the
    /// snapshot's items as they come back, minus only its own dismissals.
    func testScanRequestCarriesEveryIgnoreRule() {
        let source = FakeSource(snapshot([item(10), item(11)]))
        let engine = makeEngine(source)
        engine.ignoredNames = ["vite", "worker @ ~/code/proj"]

        scanAndWait(engine)

        XCTAssertEqual(source.requests.first?.ignoreRules,
                       [IgnoreRule(substring: "vite"), IgnoreRule(substring: "worker", pathPrefix: "~/code/proj")])
        XCTAssertEqual(engine.items.map(\.pid), [10, 11])
    }

    // MARK: - Rescan queueing

    func testScanDuringFlightQueuesExactlyOneFollowUp() {
        let source = FakeSource(snapshot([item(10)]), snapshot([item(11)]))
        source.hold()
        let engine = makeEngine(source)
        var published: [String: [Int32]] = [:]

        let first = expectation(description: "in-flight scan published")
        engine.scan {
            published["first"] = engine.items.map(\.pid)
            first.fulfill()
        }
        XCTAssertEqual(source.started.wait(timeout: .now() + 2), .success)

        let second = expectation(description: "follow-up scan published")
        engine.scan {
            published["second"] = engine.items.map(\.pid)
            second.fulfill()
        }
        engine.scan()
        XCTAssertTrue(engine.isScanning)
        XCTAssertEqual(source.requests.count, 1)

        source.release()
        wait(for: [first, second], timeout: 5, enforceOrder: true)

        // A completion waits for a scan that started after it was requested.
        XCTAssertEqual(published["first"], [10])
        XCTAssertEqual(published["second"], [11])
        drainMain(for: 0.1)
        XCTAssertEqual(source.requests.count, 2, "three requests in flight collapse to one follow-up")
        XCTAssertFalse(engine.isScanning)
    }

    // MARK: - Dismissal re-application

    func testDismissDuringFlightStaysHiddenUntilRescan() {
        let source = FakeSource(snapshot([item(10), item(11)]))
        source.hold()
        let engine = makeEngine(source)

        let first = expectation(description: "in-flight scan published")
        engine.scan { first.fulfill() }
        XCTAssertEqual(source.started.wait(timeout: .now() + 2), .success)
        // The in-flight request was built before this dismissal.
        engine.dismiss(item(10))
        XCTAssertEqual(source.requests.first?.dismissed, [:])
        source.release()
        wait(for: [first], timeout: 5)
        XCTAssertEqual(engine.items.map(\.pid), [11])

        scanAndWait(engine)
        XCTAssertEqual(source.requests.last?.dismissed, [10: item(10).startTime])
        XCTAssertEqual(engine.items.map(\.pid), [11])

        // `rescan()` starts a scan; this request queues behind it, so its
        // completion fires once a scan with the cleared set has published.
        engine.rescan()
        scanAndWait(engine)
        XCTAssertEqual(source.requests.last?.dismissed, [:])
        XCTAssertEqual(engine.items.map(\.pid), [10, 11])
    }

    /// PID-103: the external `scan` verb (`pidlyse://scan` and the Scan Now Shortcut)
    /// routes through `handle(_:)` to a plain `scan()`. Other apps can trigger both,
    /// so it must keep the session's dismissals (PID-098) rather than act as the ↺
    /// `rescan()` — which would empty the engine's set and let pid 10 back in at publish.
    func testExternalScanVerbKeepsDismissals() {
        let source = FakeSource(snapshot([item(10), item(11)]))
        let engine = makeEngine(source)
        scanAndWait(engine)
        engine.dismiss(item(10))

        // `handle` starts a scan; this request queues behind it, so its completion
        // fires once a scan started after the verb has published.
        engine.handle(.scan)
        scanAndWait(engine)

        XCTAssertEqual(source.requests.count, 3)
        XCTAssertEqual(source.requests[1].dismissed, [10: item(10).startTime], "the verb's own scan")
        XCTAssertEqual(engine.items.map(\.pid), [11])
    }

    /// PID-099: a dismissal hides one process identity. The engine's publish-time
    /// re-filter (the fake source applies no dismissals) lets a recycled PID — same
    /// number, new start time — back in, without any rescan.
    func testDismissalDoesNotHideARecycledPID() {
        let source = FakeSource(snapshot([item(10, start: 1)]), snapshot([item(10, start: 1)]),
                                snapshot([item(10, start: 2)]))
        let engine = makeEngine(source)
        scanAndWait(engine)

        engine.dismiss(item(10, start: 1))
        XCTAssertTrue(engine.items.isEmpty)
        scanAndWait(engine)
        XCTAssertTrue(engine.items.isEmpty, "the dismissed identity stays hidden")

        scanAndWait(engine)
        XCTAssertEqual(engine.items.map(\.startTime), [ProcStartTime(sec: 2, usec: 0)],
                       "a new process on the same PID is not the dismissed one")
    }

    // MARK: - Open-files cache (PID-099)

    func testOpenFilesCacheIsKeyedByProcessIdentity() {
        var fetched: [Int32] = []
        let lists = [OpenFileList(files: [OpenFile(name: "~/old.log", isSocket: false)], total: 1),
                     OpenFileList(files: [OpenFile(name: "~/new.log", isSocket: false)], total: 1)]
        let engine = makeEngine(FakeSource(snapshot([])), openFilesLoader: { pid, _ in
            let call = DispatchQueue.main.sync { () -> Int in
                fetched.append(pid)
                return fetched.count
            }
            return lists[min(call - 1, 1)]
        })
        let old = item(10, start: 1)
        let recycled = item(10, start: 2)

        engine.loadOpenFiles(for: old)
        drainMain(for: 0.2)
        XCTAssertEqual(engine.openFiles(for: old), lists[0])
        XCTAssertNil(engine.openFiles(for: recycled), "a recycled PID never shows its predecessor's files")

        engine.loadOpenFiles(for: old)
        drainMain(for: 0.2)
        XCTAssertEqual(fetched, [10], "a re-expand of the same process reuses the cache")

        engine.loadOpenFiles(for: recycled)
        drainMain(for: 0.2)
        XCTAssertEqual(fetched, [10, 10], "the recycled PID is fetched afresh")
        XCTAssertEqual(engine.openFiles(for: recycled), lists[1])
    }

    // MARK: - Kill lifecycle

    func testKillPhasesLingerThenClear() {
        let gone = item(10)
        let stuck = item(11)
        let source = FakeSource(snapshot([gone, stuck]), snapshot([stuck]))
        var killed: [[Int32]] = []
        let engine = makeEngine(source, killer: { targets, done in
            killed.append(targets.map(\.pid))
            DispatchQueue.main.async { done([10: .confirmed, 11: .survived]) }
        })
        scanAndWait(engine)

        let reported = expectation(description: "kill reported")
        var report: KillReport?
        engine.kill([gone, stuck]) {
            report = $0
            reported.fulfill()
        }
        XCTAssertEqual(killed, [[10, 11]])
        XCTAssertEqual(engine.killPhase(for: gone), .killing)
        XCTAssertEqual(engine.killPhase(for: stuck), .killing)
        XCTAssertFalse(engine.isSweepable(gone), "a row mid-kill is out of the sweep")

        wait(for: [reported], timeout: 5)
        XCTAssertEqual(report?.gone, 1)
        XCTAssertEqual(report?.survived, 1)
        XCTAssertEqual(engine.killPhase(for: gone), .gone)
        XCTAssertEqual(engine.killPhase(for: stuck), .survived)
        XCTAssertEqual(engine.departedItems.keys.sorted(), [10], "only a verified death lingers as departed")
        XCTAssertEqual(engine.items.map(\.pid), [11], "the follow-up scan dropped the dead row")

        drainMain(for: 0.4)
        XCTAssertTrue(engine.killStatuses.isEmpty)
        XCTAssertTrue(engine.departedItems.isEmpty)
        // Only `.confirmed` is logged, and only to the injected log.
        waitForLoggedCleans(1)
    }

    func testNewerKillSurvivesOlderLingerClear() {
        let row = item(10)
        var pendingKills: [([Int32: KillService.KillOutcome]) -> Void] = []
        let engine = makeEngine(FakeSource(snapshot([row])), killer: { _, done in
            pendingKills.append(done)
        })
        scanAndWait(engine)

        let first = expectation(description: "first kill reported")
        engine.kill([row]) { _ in first.fulfill() }
        pendingKills.removeFirst()([10: .survived])
        wait(for: [first], timeout: 5)
        XCTAssertEqual(engine.killPhase(for: row), .survived)

        // A second kill lands before the first one's linger expires.
        let second = expectation(description: "second kill reported")
        engine.kill([row]) { _ in second.fulfill() }
        drainMain(for: 0.4)
        XCTAssertEqual(engine.killPhase(for: row), .killing, "the first kill's clear must not wipe the second")
        XCTAssertNil(engine.killPhase(for: item(10, start: 2)), "a recycled PID doesn't inherit the phase")

        pendingKills.removeFirst()([10: .survived])
        wait(for: [second], timeout: 5)
        XCTAssertEqual(engine.killPhase(for: row), .survived)
        drainMain(for: 0.4)
        XCTAssertNil(engine.killPhase(for: row))
    }

    /// A verified death back under a new PID by the follow-up scan reads
    /// `.respawned`, and its replacement leaves the sweep as a respawner.
    func testRespawnedKillLeavesTheSweep() {
        let row = item(10, start: 1)
        let comeback = item(20, start: Int(Date().timeIntervalSince1970) + 60)
        let source = FakeSource(snapshot([row]), snapshot([comeback]))
        let engine = makeEngine(source, killer: { _, done in
            DispatchQueue.main.async { done([10: .confirmed]) }
        })
        scanAndWait(engine)

        let reported = expectation(description: "kill reported")
        var report: KillReport?
        engine.kill([row]) {
            report = $0
            reported.fulfill()
        }
        wait(for: [reported], timeout: 5)

        XCTAssertEqual(report?.respawned, 1)
        XCTAssertEqual(report?.gone, 0)
        XCTAssertEqual(engine.killPhase(for: row), .respawned)
        XCTAssertTrue(engine.isRespawner(comeback))
        XCTAssertFalse(engine.isSweepable(comeback))
        XCTAssertTrue(engine.sweepableStrays.isEmpty)
        waitForLoggedCleans(1)
    }

    /// The same command re-run in a terminal after a verified kill is the user, not
    /// a supervisor (PID-107). The kill reads `.gone` and the re-run keeps its ✕.
    func testTerminalRerunAfterKillIsNotARespawn() {
        let row = item(10, start: 1)
        let rerun = item(20, start: Int(Date().timeIntervalSince1970) + 60, tty: "ttys003")
        let source = FakeSource(snapshot([row]), snapshot([rerun]))
        let engine = makeEngine(source, killer: { _, done in
            DispatchQueue.main.async { done([10: .confirmed]) }
        })
        scanAndWait(engine)

        let reported = expectation(description: "kill reported")
        var report: KillReport?
        engine.kill([row]) {
            report = $0
            reported.fulfill()
        }
        wait(for: [reported], timeout: 5)

        XCTAssertEqual(report?.respawned, 0)
        XCTAssertEqual(report?.gone, 1)
        XCTAssertEqual(engine.killPhase(for: row), .gone)
        XCTAssertFalse(engine.isRespawner(rerun))
        XCTAssertEqual(engine.killability(rerun), .killable)
        waitForLoggedCleans(1)
    }

    // MARK: - isSweepable fold

    func testPortBoundStrayIsListedAndKillableButNotSwept() {
        // PID-088: a session-ended stray on a registered port stays a per-row call.
        let bound = item(10, tier: .moderate)
        let free = item(11, tier: .moderate)
        let source = FakeSource(snapshot([bound, free], listeningPorts: [10: [5173]]))
        let engine = makeEngine(source)
        scanAndWait(engine)

        XCTAssertEqual(engine.verdict(bound), .sessionEnded)
        XCTAssertEqual(engine.killability(bound), .killable, "its own ✕ still works")
        XCTAssertFalse(engine.isSweepable(bound))
        XCTAssertTrue(engine.isSweepable(free))
        XCTAssertEqual(engine.sweepableStrays.map(\.pid), [11])
    }

    func testUnavailablePortScanBlocksTheSweepUntilAHealthyScan() {
        // PID-090: an empty port map from a failed lsof can't rule a listener out.
        let stray = item(10, tier: .moderate)
        var blind = snapshot([stray])
        blind.portScanUnavailable = true
        let source = FakeSource(blind, snapshot([stray]))
        let engine = makeEngine(source)
        scanAndWait(engine)

        XCTAssertTrue(engine.portScanUnavailable)
        XCTAssertEqual(engine.items.map(\.pid), [10], "still listed")
        XCTAssertEqual(engine.killability(stray), .killable, "its own ✕ still works")
        XCTAssertTrue(engine.sweepableStrays.isEmpty)
        XCTAssertEqual(engine.sweepPauseNote, ScanPipeline.portScanUnavailableNote)

        scanAndWait(engine)
        XCTAssertFalse(engine.portScanUnavailable)
        XCTAssertNil(engine.sweepPauseNote)
        XCTAssertEqual(engine.sweepableStrays.map(\.pid), [10])
    }

    func testUnavailablePortScanIsNotAPauseWhenNothingWouldBeSwept() {
        // PID-090: a high-risk stray is a per-row call either way, so nothing is held back.
        var blind = snapshot([item(10, tier: .high)])
        blind.portScanUnavailable = true
        let engine = makeEngine(FakeSource(blind))
        scanAndWait(engine)

        XCTAssertTrue(engine.portScanUnavailable)
        XCTAssertNil(engine.sweepPauseNote)
    }

    func testUnavailableCwdScanBlocksTheSweepUntilAHealthyScan() {
        // PID-117.2: an empty cwd map from a failed lsof can't rule protection out.
        let stray = item(10, tier: .moderate)
        var blind = snapshot([stray])
        blind.cwdScanUnavailable = true
        let source = FakeSource(blind, snapshot([stray]))
        let engine = makeEngine(source)
        scanAndWait(engine)

        XCTAssertTrue(engine.cwdScanUnavailable)
        XCTAssertEqual(engine.items.map(\.pid), [10], "still listed")
        XCTAssertEqual(engine.killability(stray), .killable, "its own ✕ still works")
        XCTAssertFalse(engine.isSweepable(stray))
        XCTAssertTrue(engine.sweepableStrays.isEmpty)
        XCTAssertEqual(engine.sweepPauseNote, ScanPipeline.cwdScanUnavailableNote)

        scanAndWait(engine)
        XCTAssertFalse(engine.cwdScanUnavailable)
        XCTAssertNil(engine.sweepPauseNote)
        XCTAssertEqual(engine.sweepableStrays.map(\.pid), [10])
    }

    func testUnavailableCwdScanNoteWinsOverAPortPause() {
        // PID-117.4: same precedence as `pidlyse clean` — the cwd pause is the wider one.
        var blind = snapshot([item(10, tier: .moderate)])
        blind.cwdScanUnavailable = true
        blind.portScanUnavailable = true
        let engine = makeEngine(FakeSource(blind))
        scanAndWait(engine)

        XCTAssertEqual(engine.sweepPauseNote, ScanPipeline.cwdScanUnavailableNote)
    }

    func testFailedPSKeepsThePreviousScanAndPausesUntilAHealthyScan() {
        // PID-117.5: a `ps` with no answer is a failed scan, not an empty system.
        let defaults = makeSuite()
        defaults.set(true, forKey: "notificationsEnabled")
        let stray = item(10, tier: .moderate)
        let cwds = [Int32(10): ProcessCwd(label: "proj", fullPath: "~/code/proj")]
        var failed = snapshot([])
        failed.psScanUnavailable = true
        let source = FakeSource(snapshot([stray], cwds: cwds), failed,
                                snapshot([stray, item(20, command: "node b.js")], cwds: cwds))
        var posted: [String] = []
        let engine = makeEngine(source, defaults: defaults, notifier: { title, _ in posted.append(title) })
        scanAndWait(engine)
        XCTAssertEqual(engine.sweepableStrays.map(\.pid), [10])

        scanAndWait(engine)
        XCTAssertTrue(engine.psScanUnavailable)
        XCTAssertFalse(engine.isScanning)
        XCTAssertEqual(engine.items.map(\.pid), [10], "the previous rows stay up")
        XCTAssertEqual(engine.cwds[10]?.label, "proj", "and their cwds")
        XCTAssertEqual(engine.verdict(stray), .sessionEnded, "and their verdicts")
        XCTAssertEqual(engine.killability(stray), .killable, "its own ✕ still works")
        XCTAssertTrue(engine.sweepableStrays.isEmpty, "stale rows never sweep")
        XCTAssertEqual(engine.sweepPauseNote, ScanPipeline.psScanUnavailableNote)

        scanAndWait(engine)
        XCTAssertFalse(engine.psScanUnavailable)
        XCTAssertNil(engine.sweepPauseNote)
        XCTAssertEqual(engine.sweepableStrays.map(\.pid), [10, 20])
        XCTAssertEqual(posted, ["New likely stray"], "only 20 is new; the failed scan announced nothing")
    }

    func testKillUnderAFailedPSDropsTheDeadRowFromTheKeptScan() {
        // PID-117.5 review: the kept rows must not resurrect a verified death once
        // its kill feedback lingers out.
        let gone = item(10)
        let stuck = item(11)
        var failed = snapshot([])
        failed.psScanUnavailable = true
        let engine = makeEngine(FakeSource(snapshot([gone, stuck]), failed), killer: { _, done in
            DispatchQueue.main.async { done([10: .confirmed, 11: .survived]) }
        })
        scanAndWait(engine)

        let reported = expectation(description: "kill reported")
        engine.kill([gone, stuck]) { _ in reported.fulfill() }
        wait(for: [reported], timeout: 5)
        XCTAssertTrue(engine.psScanUnavailable)
        XCTAssertEqual(engine.items.map(\.pid), [11], "the survivor stays; the dead row goes")
        XCTAssertEqual(engine.departedItems.keys.sorted(), [10], "still lingers as departed")

        drainMain(for: 0.4)
        XCTAssertEqual(engine.items.map(\.pid), [11], "and doesn't come back after the linger")
        waitForLoggedCleans(1)
    }

    /// PID-122: a failed follow-up `ps` folds nothing into the respawn cache, so a
    /// verified death can't claim it stayed gone — it reads unchecked, still cleaned.
    func testKillUnderAFailedPSReportsRespawnUnchecked() {
        let row = item(10)
        var failed = snapshot([])
        failed.psScanUnavailable = true
        let engine = makeEngine(FakeSource(snapshot([row]), failed), killer: { _, done in
            DispatchQueue.main.async { done([10: .confirmed]) }
        })
        scanAndWait(engine)

        let reported = expectation(description: "kill reported")
        var report: KillReport?
        engine.kill([row]) {
            report = $0
            reported.fulfill()
        }
        wait(for: [reported], timeout: 5)

        XCTAssertEqual(engine.killPhase(for: row), .goneUnchecked)
        XCTAssertEqual(report?.gone, 0)
        XCTAssertEqual(report?.unchecked, 1)
        XCTAssertEqual(report?.headline, "Cleaned 1 of 1")
        XCTAssertEqual(engine.departedItems.keys.sorted(), [10])
        waitForLoggedCleans(1)
    }

    /// PID-122 review: a failed follow-up cwd scan builds cwd-less signatures that
    /// can't match the armed watch, so a comeback goes unseen — unchecked too.
    func testKillUnderAFailedCwdScanReportsRespawnUnchecked() {
        let row = item(10, start: 1)
        let comeback = item(20, start: Int(Date().timeIntervalSince1970) + 60)
        let cwd = ProcessCwd(label: "app", fullPath: "~/code/app")
        var blind = snapshot([comeback])
        blind.cwdScanUnavailable = true
        let engine = makeEngine(FakeSource(snapshot([row], cwds: [10: cwd]), blind), killer: { _, done in
            DispatchQueue.main.async { done([10: .confirmed]) }
        })
        scanAndWait(engine)

        let reported = expectation(description: "kill reported")
        var report: KillReport?
        engine.kill([row]) {
            report = $0
            reported.fulfill()
        }
        wait(for: [reported], timeout: 5)

        XCTAssertEqual(engine.killPhase(for: row), .goneUnchecked)
        XCTAssertEqual(report?.unchecked, 1)
        XCTAssertEqual(report?.gone, 0)
        waitForLoggedCleans(1)
    }

    func testFailedFirstPSStillReleasesInitialScanWaiters() {
        // PID-117.5: a cold-launch Shortcut waits on the first scan; a failed one must
        // still answer it, with the ps note rather than an empty clean result.
        var failed = snapshot([])
        failed.psScanUnavailable = true
        failed.cwdScanUnavailable = true
        let engine = makeEngine(FakeSource(failed))
        let answered = expectation(description: "initial-scan waiter ran")
        engine.afterInitialScan { answered.fulfill() }
        engine.scan()
        wait(for: [answered], timeout: 5)

        XCTAssertTrue(engine.items.isEmpty)
        XCTAssertEqual(engine.sweepPauseNote, ScanPipeline.psScanUnavailableNote, "wins over the cwd note")
    }

    func testIsSweepableFoldsVerdictProtectedOwnerAndKillPhase() {
        // `item` rows are orphans with no tty → session ended (PID-086.2).
        let plain = item(10)
        let locked = item(11)
        let foreign = item(12, uid: getuid() == 0 ? 1 : 0)
        let busy = item(13)
        let infra = item(14, tier: .high)
        let attached = ProcessItem(pid: 15, ppid: 500, command: "node server.js", elapsed: 3600,
                                   tty: "ttys001", kind: .node, riskTier: .moderate,
                                   cpuPercent: 0, rssKB: 1024, uid: getuid())
        let review = item(16, tier: .moderate)
        // Every unprotected row has a cwd, so each is held only for its stated reason —
        // with a project protected, a row with no cwd is held too (PID-119).
        let source = FakeSource(snapshot([plain, locked, foreign, busy, infra, attached, review], cwds: [
            10: ProcessCwd(label: "free", fullPath: "~/code/free"),
            11: ProcessCwd(label: "proj", fullPath: "~/code/proj/app"),
            12: ProcessCwd(label: "free", fullPath: "~/code/free/12"),
            13: ProcessCwd(label: "free", fullPath: "~/code/free/13"),
            14: ProcessCwd(label: "free", fullPath: "~/code/free/14"),
            15: ProcessCwd(label: "free", fullPath: "~/code/free/15"),
            16: ProcessCwd(label: "free", fullPath: "~/code/free/16"),
        ]))
        var killed: [[Int32]] = []
        let engine = makeEngine(source, killer: { targets, _ in
            killed.append(targets.map(\.pid))
        })
        engine.protectedProjects = ["~/code/proj"]
        scanAndWait(engine)
        engine.kill([busy])

        XCTAssertEqual(engine.verdict(plain), .sessionEnded)
        XCTAssertEqual(engine.verdict(attached), .running)
        XCTAssertTrue(engine.isSweepable(plain))
        XCTAssertFalse(engine.isSweepable(locked), "protected project")
        XCTAssertFalse(engine.isSweepable(foreign), "owned by another user")
        XCTAssertFalse(engine.isSweepable(busy), "kill in flight")
        XCTAssertFalse(engine.isSweepable(infra), "high-risk strays stay a per-row call")
        XCTAssertFalse(engine.isSweepable(attached), "in use, not a stray")
        XCTAssertTrue(engine.isSweepable(review), "a needs-review stray is swept — the bucket no longer gates it")
        XCTAssertEqual(engine.sweepableStrays.map(\.pid), [10, 16])

        engine.cleanAllSafe()
        XCTAssertEqual(killed, [[13], [10, 16]], "Clean all kills exactly the sweepable stray set")
    }

    func testRowWithNoCwdIsHeldOnlyWhileAProjectIsProtected() {
        // PID-119: the cwd scan finished but omitted pid 11, so its protection can't be
        // ruled out while any project is protected. The 🔒 overlay stays truthful.
        let resolved = item(10)
        let unresolved = item(11)
        let source = FakeSource(snapshot([resolved, unresolved], cwds: [
            10: ProcessCwd(label: "free", fullPath: "~/code/free"),
        ]))
        let engine = makeEngine(source)
        scanAndWait(engine)
        XCTAssertEqual(engine.sweepableStrays.map(\.pid), [10, 11], "nothing protected, nothing to rule out")

        engine.protectedProjects = ["~/code/proj"]
        XCTAssertTrue(engine.isSweepable(resolved))
        XCTAssertFalse(engine.isSweepable(unresolved), "its cwd might sit under ~/code/proj")
        XCTAssertFalse(engine.isProtected(unresolved), "no 🔒 without a cwd that shows it")
        XCTAssertEqual(engine.sweepableStrays.map(\.pid), [10])
    }

    func testGroupRowIsLockedByAMemberUnderAProtectedTree() {
        // PID-117.3: `npm --prefix ~/code/proj run dev` from `~` — the root's cwd is home,
        // its member runs inside the protected project.
        let base = item(10, command: "npm run dev")
        let group = ProcessItem(pid: base.pid, ppid: base.ppid, command: base.command, elapsed: base.elapsed,
                                tty: base.tty, kind: base.kind, riskTier: base.riskTier,
                                cpuPercent: 0, rssKB: 1024, startTime: base.startTime, uid: base.uid,
                                members: [item(11)])
        let source = FakeSource(snapshot([group], cwds: [
            10: ProcessCwd(label: "~", fullPath: "~"),
            11: ProcessCwd(label: "proj", fullPath: "~/code/proj"),
        ]))
        let engine = makeEngine(source)
        scanAndWait(engine)
        XCTAssertTrue(engine.isSweepable(group), "nothing protected yet")

        engine.protectedProjects = ["~/code/proj"]
        XCTAssertTrue(engine.isProtected(group), "the row shows 🔒")
        XCTAssertFalse(engine.isSweepable(group))
        XCTAssertTrue(engine.sweepableStrays.isEmpty)
    }

    // MARK: - Strays-first popover feeds (PID-086.4)

    func testDepartedRowKeepsItsKillTimeVerdict() {
        // An orphan with no tty → session ended; once killed, no scan sees it again.
        let gone = item(10)
        let source = FakeSource(snapshot([gone]), snapshot([]))
        let engine = makeEngine(source, killer: { _, done in
            DispatchQueue.main.async { done([10: .confirmed]) }
        })
        scanAndWait(engine)
        XCTAssertEqual(engine.verdict(gone), .sessionEnded)

        let reported = expectation(description: "kill reported")
        engine.kill([gone]) { _ in reported.fulfill() }
        wait(for: [reported], timeout: 5)
        XCTAssertTrue(engine.items.isEmpty, "the follow-up scan dropped the dead row")
        XCTAssertEqual(engine.departedItems.keys.sorted(), [10])
        XCTAssertEqual(engine.verdict(gone), .sessionEnded, "lingers under Likely strays, not Running")

        drainMain(for: 0.4)
        XCTAssertEqual(engine.verdict(gone), .running, "forgotten with the departed row")
    }

    func testNotificationsAnnounceOnlyNewlyStrayRows() {
        let defaults = makeSuite()
        defaults.set(true, forKey: "notificationsEnabled")
        func attached(_ pid: Int32) -> ProcessItem {
            ProcessItem(pid: pid, ppid: 500, command: "node server.js", elapsed: 3600, tty: "ttys001",
                        kind: .node, riskTier: .moderate, cpuPercent: 0, rssKB: 1024, uid: getuid())
        }
        let source = FakeSource(
            snapshot([item(10), attached(15)]),
            // 15's session ended; 20 is a new stray; 21 is new but in use.
            snapshot([item(10), item(15), item(20, command: "node b.js"), attached(21)]),
            snapshot([item(10), item(15), item(20, command: "node b.js"), attached(21)]),
            // 20 flickers back to in use, then stray again.
            snapshot([item(10), item(15), attached(20), attached(21)]),
            snapshot([item(10), item(15), item(20, command: "node b.js"), attached(21)])
        )
        var posted: [(title: String, body: String)] = []
        let engine = makeEngine(source, defaults: defaults, notifier: { posted.append(($0, $1)) })

        scanAndWait(engine)
        XCTAssertTrue(posted.isEmpty, "the first scan sets the baseline")
        XCTAssertEqual(engine.strayArrivals, 1, "the first scan's strays pulse the icon once")

        scanAndWait(engine)
        XCTAssertEqual(posted.count, 1)
        XCTAssertEqual(posted.first?.title, "2 new likely strays", "15 turned stray, 20 is new; 21 is running")
        XCTAssertEqual(engine.strayArrivals, 2)

        scanAndWait(engine)
        scanAndWait(engine)
        scanAndWait(engine)
        XCTAssertEqual(posted.count, 1, "an unchanged or flickering stray set announces nothing")
        XCTAssertEqual(engine.strayArrivals, 2, "nor pulses the icon")
    }
}
