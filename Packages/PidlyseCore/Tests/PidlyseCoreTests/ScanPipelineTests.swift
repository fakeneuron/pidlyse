import XCTest
@testable import PidlyseCore

// MARK: - Shared scan pipeline (PID-079.6)

/// The pure halves of the pipeline both consumers share: the request's ignore split
/// and the protected / sweep predicates. `ScanPipeline.run` itself only sequences
/// already-tested core calls against the live system; `ScanEngineTimeoutTests`
/// drives it through the app's default scan source.
final class ScanPipelineTests: XCTestCase {

    private func item(_ pid: Int32) -> ProcessItem {
        ProcessItem(pid: pid, ppid: 1, command: "node x", elapsed: 0, tty: "??", kind: .node,
                    riskTier: .easy, cpuPercent: 0, rssKB: 0)
    }

    // MARK: - Request

    func testGlobalIgnores_areTheUnscopedSubstrings() {
        let request = ScanRequest(ignoreRules: [IgnoreRule(substring: "vite"),
                                                IgnoreRule(substring: "worker", pathPrefix: "~/code/proj"),
                                                IgnoreRule(substring: "jest")])
        XCTAssertEqual(request.globalIgnores, ["vite", "jest"])
    }

    func testRequestDefaults_matchTheCoreThreshold() {
        let request = ScanRequest()
        XCTAssertEqual(request.elapsedThreshold, ScanCore.defaultElapsedThreshold)
        XCTAssertTrue(request.globalIgnores.isEmpty)
        XCTAssertTrue(request.dismissed.isEmpty)
    }

    // MARK: - Pipeline tail

    func testFinish_appliesTheRequestsScopedRulesOnly() {
        // Two identical commands in different trees, plus one the *global* rule names:
        // global rules already ran inside `enumerate`, so the tail must not re-apply them.
        let worker = ProcessItem(pid: 10, ppid: 1, command: "node worker.js", elapsed: 0, tty: "??",
                                 kind: .node, riskTier: .easy, cpuPercent: 0, rssKB: 0)
        let elsewhere = ProcessItem(pid: 11, ppid: 1, command: "node worker.js", elapsed: 0, tty: "??",
                                    kind: .node, riskTier: .easy, cpuPercent: 0, rssKB: 0)
        let vite = ProcessItem(pid: 12, ppid: 1, command: "node vite", elapsed: 0, tty: "??",
                               kind: .node, riskTier: .easy, cpuPercent: 0, rssKB: 0)
        let cwds: [Int32: ProcessCwd] = [
            10: ProcessCwd(label: "proj", fullPath: "~/code/proj/app"),
            11: ProcessCwd(label: "other", fullPath: "~/code/other"),
            12: ProcessCwd(label: "proj", fullPath: "~/code/proj"),
        ]
        let request = ScanRequest(ignoreRules: [IgnoreRule(substring: "vite"),
                                                IgnoreRule(substring: "worker", pathPrefix: "~/code/proj")])
        XCTAssertEqual(ScanPipeline.finish([worker, elsewhere, vite], cwds: cwds, cwdScanUnavailable: false,
                                           request: request).map(\.pid),
                       [11, 12])
        // With no cwd answer the scoped rule hides by substring, out-of-tree match
        // included, rather than letting the hidden row back in (PID-120).
        XCTAssertEqual(ScanPipeline.finish([worker, elsewhere, vite], cwds: [:], cwdScanUnavailable: true,
                                           request: request).map(\.pid),
                       [12])
    }

    // MARK: - Protected

    func testIsProtected_cwdUnderAProtectedTree() {
        let cwds: [Int32: ProcessCwd] = [10: ProcessCwd(label: "proj", fullPath: "~/code/proj/app")]
        XCTAssertTrue(ScanPipeline.isProtected(item(10), cwds: cwds, protectedProjects: ["~/code/proj"]))
    }

    func testIsProtected_siblingPrefixIsNotProtected() {
        let cwds: [Int32: ProcessCwd] = [10: ProcessCwd(label: "proj2", fullPath: "~/code/proj2")]
        XCTAssertFalse(ScanPipeline.isProtected(item(10), cwds: cwds, protectedProjects: ["~/code/proj"]))
    }

    func testIsProtected_unresolvedCwdIsNotProtected() {
        XCTAssertFalse(ScanPipeline.isProtected(item(10), cwds: [:], protectedProjects: ["~"]))
    }

    // An absolute entry names the same tree the scan reports `~`-abbreviated (PID-105).
    func testIsProtected_absoluteEntryMatchesAbbreviatedCwd() {
        let cwds: [Int32: ProcessCwd] = [10: ProcessCwd(label: "proj", fullPath: "~/code/proj/app")]
        let absolute = NSHomeDirectory() + "/code/proj"
        XCTAssertTrue(ScanPipeline.isProtected(item(10), cwds: cwds, protectedProjects: [absolute]))
        XCTAssertFalse(ScanPipeline.isProtected(item(10), cwds: cwds, protectedProjects: [absolute + "2"]))
    }

    // An entry typed in another letter case than the path `lsof` reports still
    // protects (PID-105), in both the `~` and absolute forms.
    func testIsProtected_entryInADifferentCaseMatchesCwd() {
        let cwds: [Int32: ProcessCwd] = [10: ProcessCwd(label: "MyProj/App", fullPath: "~/Code/MyProj/App")]
        XCTAssertTrue(ScanPipeline.isProtected(item(10), cwds: cwds, protectedProjects: ["~/code/myproj"]))
        XCTAssertTrue(ScanPipeline.isProtected(item(10), cwds: cwds,
                                               protectedProjects: [NSHomeDirectory().uppercased() + "/CODE/MYPROJ"]))
        XCTAssertFalse(ScanPipeline.isProtected(item(10), cwds: cwds, protectedProjects: ["~/code/myproj2"]))
    }

    func testIsProtected_blankEntryProtectsNothing() {
        let cwds: [Int32: ProcessCwd] = [10: ProcessCwd(label: "proj", fullPath: "~/code/proj")]
        XCTAssertFalse(ScanPipeline.isProtected(item(10), cwds: cwds, protectedProjects: ["  "]))
    }

    // MARK: - Protection not ruled out (PID-119)

    func testMayBeProtected_protectedCwdIsHeld() {
        let cwds: [Int32: ProcessCwd] = [10: ProcessCwd(label: "proj", fullPath: "~/code/proj/app")]
        XCTAssertTrue(ScanPipeline.mayBeProtected(item(10), cwds: cwds, protectedProjects: ["~/code/proj"]))
    }

    func testMayBeProtected_unprotectedResolvedCwdIsFree() {
        let cwds: [Int32: ProcessCwd] = [10: ProcessCwd(label: "free", fullPath: "~/code/free")]
        XCTAssertFalse(ScanPipeline.mayBeProtected(item(10), cwds: cwds, protectedProjects: ["~/code/proj"]))
    }

    func testMayBeProtected_missingCwdWithAProtectedProjectIsHeld() {
        // A finished lsof that omitted this PID: its cwd might sit under ~/code/proj.
        let cwds: [Int32: ProcessCwd] = [11: ProcessCwd(label: "free", fullPath: "~/code/free")]
        XCTAssertFalse(ScanPipeline.isProtected(item(10), cwds: cwds, protectedProjects: ["~/code/proj"]),
                       "the 🔒 overlay still shows only known protection")
        XCTAssertTrue(ScanPipeline.mayBeProtected(item(10), cwds: cwds, protectedProjects: ["~/code/proj"]))
    }

    func testMayBeProtected_missingCwdWithNothingProtectedIsFree() {
        XCTAssertFalse(ScanPipeline.mayBeProtected(item(10), cwds: [:], protectedProjects: []))
        XCTAssertFalse(ScanPipeline.mayBeProtected(item(10), cwds: [:], protectedProjects: ["", "  "]),
                       "a blank line protects nothing, so it rules nothing out")
    }

    // MARK: - Group members (PID-117.3)

    /// `npm --prefix ~/code/proj run dev` launched from `~`: the root's cwd is home,
    /// its vite member runs inside the project.
    private func group(memberPID: Int32 = 11) -> ProcessItem {
        ProcessItem(pid: 10, ppid: 1, command: "npm run dev", elapsed: 0, tty: "??",
                    kind: .npm, riskTier: .moderate, cpuPercent: 0, rssKB: 0,
                    members: [item(memberPID)])
    }

    func testIsProtected_aMemberUnderAProtectedTreeLocksTheRow() {
        let cwds: [Int32: ProcessCwd] = [10: ProcessCwd(label: "~", fullPath: "~"),
                                         11: ProcessCwd(label: "proj", fullPath: "~/code/proj")]
        XCTAssertTrue(ScanPipeline.isProtected(group(), cwds: cwds, protectedProjects: ["~/code/proj"]))
        XCTAssertTrue(ScanPipeline.mayBeProtected(group(), cwds: cwds, protectedProjects: ["~/code/proj"]))
        XCTAssertEqual(ScanPipeline.coveringEntries(group(), cwds: cwds,
                                                    protectedProjects: ["~/code/proj", "~/code/other"]),
                       ["~/code/proj"])
    }

    func testIsProtected_membersOutsideEveryTreeLeaveTheRowFree() {
        let cwds: [Int32: ProcessCwd] = [10: ProcessCwd(label: "~", fullPath: "~"),
                                         11: ProcessCwd(label: "free", fullPath: "~/code/free")]
        XCTAssertFalse(ScanPipeline.isProtected(group(), cwds: cwds, protectedProjects: ["~/code/proj"]))
        XCTAssertFalse(ScanPipeline.mayBeProtected(group(), cwds: cwds, protectedProjects: ["~/code/proj"]))
        XCTAssertTrue(ScanPipeline.coveringEntries(group(), cwds: cwds, protectedProjects: ["~/code/proj"]).isEmpty)
    }

    func testMayBeProtected_aMemberWithNoCwdHoldsTheRowWhileAProjectIsProtected() {
        // The root resolved outside every tree; the member's cwd is missing (PID-119 rule).
        let cwds: [Int32: ProcessCwd] = [10: ProcessCwd(label: "~", fullPath: "~")]
        XCTAssertFalse(ScanPipeline.isProtected(group(), cwds: cwds, protectedProjects: ["~/code/proj"]),
                       "no 🔒 without a cwd that shows it")
        XCTAssertTrue(ScanPipeline.mayBeProtected(group(), cwds: cwds, protectedProjects: ["~/code/proj"]))
        XCTAssertFalse(ScanPipeline.mayBeProtected(group(), cwds: cwds, protectedProjects: []),
                       "nothing protected, nothing to rule out")
    }

    // MARK: - Departed members (PID-121)

    /// A Chrome-style group: the root resolved outside every tree, member 11 resolved
    /// too, and members 12 and 13 were omitted by the cwd `lsof`. The row's sums are
    /// root (0.5 %, 100 KB) + three members (1 %, 300 KB each), as `collapseTrees` adds them.
    private func churningGroup() -> ProcessItem {
        let members = [Int32(11), 12, 13].map {
            ProcessItem(pid: $0, ppid: 10, command: "renderer", elapsed: 0, tty: "??", kind: .chromeHelper,
                        riskTier: .easy, cpuPercent: 1, rssKB: 300)
        }
        return ProcessItem(pid: 10, ppid: 1, command: "chrome", elapsed: 5, tty: "??",
                           kind: .chromeHelper, riskTier: .moderate, cpuPercent: 3.5, rssKB: 1000,
                           startTime: ProcStartTime(sec: 1, usec: 0), uid: 501, members: members)
    }

    private let churnCwds: [Int32: ProcessCwd] = [10: ProcessCwd(label: "~", fullPath: "~"),
                                                  11: ProcessCwd(label: "free", fullPath: "~/code/free")]

    func testDropDepartedMembers_dropsOnlyAnUnresolvedMemberThatIsGone() {
        var asked: [Int32] = []
        let pruned = ScanPipeline.dropDepartedMembers([churningGroup()], cwds: churnCwds, isRunning: {
            asked.append($0.pid)
            return $0.pid == 13
        })
        XCTAssertEqual(pruned.map { $0.members.map(\.pid) }, [[11, 13]],
                       "12 exited; 13 is live with no cwd and stays")
        XCTAssertEqual(asked, [12, 13], "a member with a resolved cwd is never checked, nor is the root")
        let row = pruned[0]
        XCTAssertEqual(row.pid, 10)
        XCTAssertEqual(row.command, "chrome")
        XCTAssertEqual(row.riskTier, .moderate)
        XCTAssertEqual(row.cpuPercent, 2.5, "the departed member's CPU leaves the row's sum")
        XCTAssertEqual(row.rssKB, 700, "and so does its memory, so the reclaimable total counts live processes")
        XCTAssertEqual(row.startTime, ProcStartTime(sec: 1, usec: 0))
        XCTAssertEqual(row.uid, 501)
    }

    func testDropDepartedMembers_neverDropsTheRoot() {
        // The root's cwd is missing and it reports gone: still listed (PID-119 judges it).
        let pruned = ScanPipeline.dropDepartedMembers([item(20)], cwds: [:], isRunning: { _ in false })
        XCTAssertEqual(pruned.map(\.pid), [20])
    }

    func testDropDepartedMembers_releasesTheGroupFromTheProtectionHold() {
        let protected = ["~/code/proj"]
        XCTAssertTrue(ScanPipeline.mayBeProtected(churningGroup(), cwds: churnCwds, protectedProjects: protected),
                      "before: any missing member cwd holds the group")
        let allGone = ScanPipeline.dropDepartedMembers([churningGroup()], cwds: churnCwds, isRunning: { _ in false })
        XCTAssertFalse(ScanPipeline.mayBeProtected(allGone[0], cwds: churnCwds, protectedProjects: protected),
                       "every unresolved member has exited, so nothing is left to rule out")
        let oneLive = ScanPipeline.dropDepartedMembers([churningGroup()], cwds: churnCwds,
                                                       isRunning: { $0.pid == 12 })
        XCTAssertTrue(ScanPipeline.mayBeProtected(oneLive[0], cwds: churnCwds, protectedProjects: protected),
                      "a live member with no cwd still holds it (PID-119)")
    }

    func testIsProtected_noProtectedProjects() {
        let cwds: [Int32: ProcessCwd] = [10: ProcessCwd(label: "proj", fullPath: "~/code/proj")]
        XCTAssertFalse(ScanPipeline.isProtected(item(10), cwds: cwds, protectedProjects: []))
    }

    // MARK: - Protection entries (PID-112)

    // Un-protecting ~/code/proj must not remove ~/code, which protects every project.
    func testProtectionEntries_parentEntryIsInheritedNotOwn() {
        let cwd = ProcessCwd(label: "proj", fullPath: "~/code/proj", projectRoot: "~/code/proj")
        let split = ScanPipeline.protectionEntries(for: cwd, protectedProjects: ["~/code", "~/code/proj"])
        XCTAssertEqual(split.own, ["~/code/proj"])
        XCTAssertEqual(split.inherited, ["~/code"])
    }

    // A row in a repo subfolder owns entries at the repo root and below it.
    func testProtectionEntries_subfolderCwdOwnsRootAndBelow() {
        let cwd = ProcessCwd(label: "proj/app", fullPath: "~/code/proj/app", projectRoot: "~/code/proj")
        let split = ScanPipeline.protectionEntries(for: cwd,
                                                   protectedProjects: ["~/code/proj/app", "~/code/proj", "~"])
        XCTAssertEqual(split.own, ["~/code/proj/app", "~/code/proj"])
        XCTAssertEqual(split.inherited, ["~"])
    }

    // Outside a repo the seed is the cwd itself, as Protect writes it.
    func testProtectionEntries_nonRepoSeedIsTheCwd() {
        let cwd = ProcessCwd(label: "tmp", fullPath: "~/tmp/x")
        let split = ScanPipeline.protectionEntries(for: cwd, protectedProjects: ["~/tmp/x", "~/tmp"])
        XCTAssertEqual(split.own, ["~/tmp/x"])
        XCTAssertEqual(split.inherited, ["~/tmp"])
    }

    // Any accepted entry form classifies the same way (PID-105), and entries that
    // don't cover the row (a sibling, a blank line) land in neither list.
    func testProtectionEntries_anyFormAndNonCoveringExcluded() {
        let cwd = ProcessCwd(label: "Proj", fullPath: "~/Code/Proj", projectRoot: "~/Code/Proj")
        let absoluteOwn = NSHomeDirectory() + "/code/proj"
        let split = ScanPipeline.protectionEntries(
            for: cwd, protectedProjects: [absoluteOwn, "~/CODE", "~/code/proj2", "  "])
        XCTAssertEqual(split.own, [absoluteOwn])
        XCTAssertEqual(split.inherited, ["~/CODE"])
    }

    // MARK: - Port-bound (PID-088)

    func testIsPortBound_rowListeningOnARegisteredPort() {
        XCTAssertTrue(ScanPipeline.isPortBound(item(10), listeningPorts: [10: [5173]], portScanUnavailable: false))
    }

    func testIsPortBound_aTreeMemberListeningCountsForTheRow() {
        let vite = item(11)
        let root = ProcessItem(pid: 10, ppid: 1, command: "npm run dev", elapsed: 0, tty: "??",
                               kind: .npm, riskTier: .moderate, cpuPercent: 0, rssKB: 0,
                               members: [vite])
        XCTAssertTrue(ScanPipeline.isPortBound(root, listeningPorts: [11: [5173]], portScanUnavailable: false))
    }

    func testIsPortBound_otherPIDsOrEmptyPortSetsAreNotBound() {
        XCTAssertFalse(ScanPipeline.isPortBound(item(10), listeningPorts: [:], portScanUnavailable: false))
        XCTAssertFalse(ScanPipeline.isPortBound(item(10), listeningPorts: [99: [5173]], portScanUnavailable: false))
        XCTAssertFalse(ScanPipeline.isPortBound(item(10), listeningPorts: [10: []], portScanUnavailable: false))
    }

    func testIsPortBound_unavailablePortScanCountsEveryRowAsBound() {
        // PID-090: an empty map from a failed lsof can't rule a listener out.
        XCTAssertTrue(ScanPipeline.isPortBound(item(10), listeningPorts: [:], portScanUnavailable: true))
    }

    // MARK: - Sweep

    func testIsSweepable_strayNotHighRiskUnprotectedAndKillable() {
        func sweepable(_ verdict: StrayVerdict = .sessionEnded, _ tier: RiskTier = .moderate,
                       protected: Bool = false, portBound: Bool = false,
                       _ killability: Killability = .killable, cwdScanUnavailable: Bool = false) -> Bool {
            ScanPipeline.isSweepable(verdict: verdict, riskTier: tier, mayBeProtected: protected,
                                     isPortBound: portBound, killability: killability,
                                     cwdScanUnavailable: cwdScanUnavailable)
        }
        XCTAssertTrue(sweepable())
        XCTAssertTrue(sweepable(.duplicate, .easy))
        XCTAssertTrue(sweepable(.idle))
        XCTAssertFalse(sweepable(.running), "in use")
        XCTAssertFalse(sweepable(.running, .easy), "the safe bucket alone no longer sweeps")
        XCTAssertFalse(sweepable(.sessionEnded, .high), "real dev infra stays a per-row call")
        XCTAssertFalse(sweepable(protected: true))
        XCTAssertFalse(sweepable(portBound: true), "a registered-port listener stays a per-row call (PID-088)")
        XCTAssertFalse(sweepable(.idle, .easy, portBound: true))
        XCTAssertFalse(sweepable(.sessionEnded, .moderate, .unkillable(owner: "root")))
        XCTAssertFalse(sweepable(.sessionEnded, .moderate, .respawner(manager: nil)))
    }

    func testIsSweepable_unansweredCwdScanAdmitsNothing() {
        // PID-117.2: the scan's cwd lsof gave no answer, so its cwd map is empty and
        // isProtected reads false for every row — a protected project must not sweep.
        let unanswered = (output: "", ok: false, finished: false)
        let cwds = CwdResolver.scanCwds(forPIDs: [10], lsof: unanswered)
        XCTAssertNil(cwds)
        let isProtected = ScanPipeline.isProtected(item(10), cwds: cwds ?? [:],
                                                   protectedProjects: ["~/code/proj"])
        XCTAssertFalse(isProtected, "no cwd, so the overlay alone can't see the protection")
        for verdict in [StrayVerdict.sessionEnded, .idle, .duplicate] {
            for tier in [RiskTier.easy, .moderate] {
                XCTAssertFalse(ScanPipeline.isSweepable(verdict: verdict, riskTier: tier,
                                                        mayBeProtected: isProtected, isPortBound: false,
                                                        killability: .killable,
                                                        cwdScanUnavailable: cwds == nil))
            }
        }
    }
}
