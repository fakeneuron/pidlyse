import XCTest
@testable import PidlyseCore

final class CustomRuleTests: XCTestCase {

    // MARK: - CustomRule parsing / matching (PID-54.3)

    func testCustomRule_parse_substringAndLabel() {
        let rule = CustomRule.parse("my-worker = My Background Worker")
        XCTAssertEqual(rule, CustomRule(substring: "my-worker", label: "My Background Worker"))
    }

    func testCustomRule_parse_bareSubstring_labelFallsBackToSubstring() {
        let rule = CustomRule.parse("  sync-daemon  ")
        XCTAssertEqual(rule, CustomRule(substring: "sync-daemon", label: "sync-daemon"))
    }

    func testCustomRule_parse_emptySubstring_isNil() {
        XCTAssertNil(CustomRule.parse(""))
        XCTAssertNil(CustomRule.parse("   "))
        XCTAssertNil(CustomRule.parse(" = orphan label"))
    }

    func testCustomRule_serialize_roundTrip() {
        let rule = CustomRule(substring: "my-worker", label: "My Worker")
        XCTAssertEqual(CustomRule.serialize(rule), "my-worker = My Worker")
        XCTAssertEqual(CustomRule.parse(CustomRule.serialize(rule)), rule)
    }

    func testCustomRule_firstMatch_caseInsensitive_firstWins() {
        let rules = [CustomRule(substring: "worker", label: "First"),
                     CustomRule(substring: "my-worker", label: "Second")]
        // Both substrings appear; the earlier rule wins.
        XCTAssertEqual(CustomRule.firstMatch("node MY-WORKER.js", in: rules)?.label, "First")
        XCTAssertNil(CustomRule.firstMatch("node server.js", in: rules))
    }

    // MARK: - customRules classification via enumerate (PID-54.3)

    func testEnumerate_customRule_catchesOtherwiseUnmatchedProcess() {
        // A bare `my-daemon` matches no built-in kind → normally excluded.
        let output = "  4000     1 01:46:38 ??   0.0  4096   /opt/app/my-daemon --serve"
        XCTAssertEqual(ScanCore.enumerate(elapsedThreshold: 30 * 60, psOutput: output).count, 0)

        let items = ScanCore.enumerate(elapsedThreshold: 30 * 60, psOutput: output,
                                       customRules: [CustomRule(substring: "my-daemon", label: "My Daemon")])
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.kind, .custom)
        XCTAssertEqual(items.first?.customLabel, "My Daemon")
        XCTAssertEqual(items.first?.displayLabel, "My Daemon")
    }

    func testEnumerate_customRule_winsOverBuiltinKind() {
        // `node my-worker.js` is a built-in `.node`; the custom rule relabels it.
        let output = "  4000     1 01:46:38 ??   0.0  4096   node /app/my-worker.js"
        let items = ScanCore.enumerate(elapsedThreshold: 30 * 60, psOutput: output,
                                       customRules: [CustomRule(substring: "my-worker", label: "My Worker")])
        XCTAssertEqual(items.first?.kind, .custom)
        XCTAssertEqual(items.first?.customLabel, "My Worker")
    }

    func testEnumerate_customRule_alwaysNeedsReview_evenAsStrongStray() {
        // Orphaned + old + no TTY would be an easy/safe test-runner, but a custom
        // match with no built-in kind is floored at moderate → needsReview.
        let output = "  4000     1 01:46:38 ??   0.0  4096   /opt/app/my-daemon --serve"
        let items = ScanCore.enumerate(elapsedThreshold: 30 * 60, psOutput: output,
                                       customRules: [CustomRule(substring: "my-daemon", label: "My Daemon")])
        XCTAssertEqual(items.first?.riskTier, .moderate)
        XCTAssertEqual(items.first?.bucket, .needsReview)
    }

    func testEnumerate_customRule_keepsBuiltinHighTier_andStaysOutOfSweep() throws {
        // A labelled long-running `node` server keeps `.node`'s `.high` tier, so a
        // stray verdict can't pull it into "Clean all". (PID-106)
        let output = "  4000     1 01:46:38 ??   0.0  4096   node /app/my-worker.js"
        let items = ScanCore.enumerate(elapsedThreshold: 30 * 60, psOutput: output,
                                       customRules: [CustomRule(substring: "my-worker", label: "My Worker")])
        let item = try XCTUnwrap(items.first)
        XCTAssertEqual(item.kind, .custom)
        XCTAssertEqual(item.riskTier, .high)
        XCTAssertFalse(ScanPipeline.isSweepable(verdict: .sessionEnded, riskTier: item.riskTier,
                                                mayBeProtected: false, isPortBound: false,
                                                killability: .killable, cwdScanUnavailable: false))
    }

    func testEnumerate_customRule_overEasyBuiltin_staysModerate() {
        // An orphaned, old, no-TTY pytest is `.easy` built-in; a custom label keeps
        // the `.moderate` floor rather than adopting the less cautious tier. (PID-106)
        let output = "  4000     1 01:46:38 ??   0.0  4096   python -m pytest tests/my-suite"
        let items = ScanCore.enumerate(elapsedThreshold: 30 * 60, psOutput: output,
                                       customRules: [CustomRule(substring: "my-suite", label: "My Suite")])
        XCTAssertEqual(items.first?.kind, .custom)
        XCTAssertEqual(items.first?.riskTier, .moderate)
        XCTAssertEqual(items.first?.bucket, .needsReview)
    }

    // MARK: - The label keeps the detected kind (PID-111)

    func testEnumerate_customRule_keepsDetectedKind() {
        let output = """
          4000     1 01:46:38 ??   0.0  4096   node /app/my-worker.js
          4001     1 01:46:38 ??   0.0  4096   /opt/app/my-daemon --serve
        """
        let items = ScanCore.enumerate(elapsedThreshold: 30 * 60, psOutput: output,
                                       customRules: [CustomRule(substring: "my-worker", label: "My Worker"),
                                                     CustomRule(substring: "my-daemon", label: "My Daemon")])
        XCTAssertEqual(items.map(\.kind), [.custom, .custom])
        XCTAssertEqual(items.map(\.detectedKind), [.node, nil])
    }

    func testVerdict_labelledMCPServer_staysSessionTooling() throws {
        // Two quiet, old, terminal-less copies of a labelled MCP server in one cwd,
        // under a live (unknown) parent: neither idle nor duplicate, just running.
        let output = """
          4000   200 01:46:38 ??   0.0  4096   node /x/node_modules/@modelcontextprotocol/server-filesystem /repo
          4001   200 00:46:38 ??   0.0  4096   node /x/node_modules/@modelcontextprotocol/server-filesystem /repo
        """
        let items = ScanCore.enumerate(elapsedThreshold: 30 * 60, psOutput: output,
                                       customRules: [CustomRule(substring: "server-filesystem", label: "FS MCP")])
        XCTAssertEqual(items.map(\.detectedKind), [.mcpServer, .mcpServer])
        let cwd = ProcessCwd(label: "repo", fullPath: "/repo")
        let verdicts = StrayVerdict.derive(items, cwds: [4000: cwd, 4001: cwd], processTable: [:],
                                           isQuiet: { _ in true })
        XCTAssertEqual(verdicts[4000], .running)
        XCTAssertEqual(verdicts[4001], .running)
    }

    func testCollapse_differentRulesOverUnrelatedKinds_stayApart() {
        // Both rows used to read `.custom` and fold; uvicorn → pytest is no link.
        let output = """
          4000     1 01:46:38 ??   0.0  4096   uvicorn alpha.app:main
          4001  4000 01:46:38 ??   0.0  4096   python -m pytest beta-suite
        """
        let items = ScanCore.enumerate(elapsedThreshold: 30 * 60, psOutput: output,
                                       customRules: [CustomRule(substring: "alpha", label: "Alpha"),
                                                     CustomRule(substring: "beta-suite", label: "Beta")])
        XCTAssertEqual(items.map(\.pid), [4000, 4001])
        XCTAssertTrue(items.allSatisfy { $0.members.isEmpty })
    }

    func testCollapse_customOnlyPair_foldsOnlyUnderSameRule() {
        let output = """
          4000     1 01:46:38 ??   0.0  4096   /opt/app/my-daemon --serve
          4001  4000 01:46:38 ??   0.0  4096   /opt/app/my-daemon --worker
          5000     1 01:46:38 ??   0.0  4096   /opt/a/alpha-d
          5001  5000 01:46:38 ??   0.0  4096   /opt/b/beta-d
        """
        let items = ScanCore.enumerate(elapsedThreshold: 30 * 60, psOutput: output,
                                       customRules: [CustomRule(substring: "my-daemon", label: "My Daemon"),
                                                     CustomRule(substring: "alpha-d", label: "Alpha"),
                                                     CustomRule(substring: "beta-d", label: "Beta")])
        XCTAssertEqual(items.map(\.pid), [4000, 5000, 5001])
        XCTAssertEqual(items.first?.members.map(\.pid), [4001])
    }

    func testCollapse_labelledSameKindPair_stillFolds() {
        let output = """
          4000     1 01:46:38 ??   0.0  4096   node /app/my-worker.js
          4001  4000 01:46:38 ??   0.0  4096   node /app/my-worker.js --child
        """
        let items = ScanCore.enumerate(elapsedThreshold: 30 * 60, psOutput: output,
                                       customRules: [CustomRule(substring: "my-worker", label: "My Worker")])
        XCTAssertEqual(items.map(\.pid), [4000])
        XCTAssertEqual(items.first?.members.map(\.pid), [4001])
        XCTAssertEqual(items.first?.detectedKind, .node)
    }

    func testCollapse_labelledChildOfUnlabelledSameKindParent_staysVisible() {
        // Folding would hide "My Worker" inside the parent's `.node` row.
        let output = """
          4000     1 01:46:38 ??   0.0  4096   node /app/server.js
          4001  4000 01:46:38 ??   0.0  4096   node /app/my-worker.js
        """
        let items = ScanCore.enumerate(elapsedThreshold: 30 * 60, psOutput: output,
                                       customRules: [CustomRule(substring: "my-worker", label: "My Worker")])
        XCTAssertEqual(items.map(\.pid), [4000, 4001])
        XCTAssertEqual(items.last?.displayLabel, "My Worker")
    }

    func testCollapse_labelledLauncherParent_keepsLabel() {
        // The launcher folds its unlabelled child; the group must not drop "My Tool". (PID-114)
        let output = """
          4000     1 01:46:38 ??   0.0  4096   npx my-tool
          4001  4000 01:46:38 ??   0.0  4096   node /tmp/_npx/bin/cli.js
        """
        let items = ScanCore.enumerate(elapsedThreshold: 30 * 60, psOutput: output,
                                       customRules: [CustomRule(substring: "npx my-tool", label: "My Tool")])
        XCTAssertEqual(items.map(\.pid), [4000])
        XCTAssertEqual(items.first?.members.map(\.pid), [4001])
        XCTAssertEqual(items.first?.displayLabel, "My Tool")
        XCTAssertEqual(items.first?.displayName, "My Tool")
        XCTAssertEqual(items.first?.kind, .custom)
        XCTAssertEqual(items.first?.detectedKind, .node)
    }

    func testCollapse_labelledChildUnderLabelledLauncher_keepsChildLabel() {
        let output = """
          4000     1 01:46:38 ??   0.0  4096   npx my-tool
          4001  4000 01:46:38 ??   0.0  4096   node /tmp/_npx/bin/my-worker.js
        """
        let items = ScanCore.enumerate(elapsedThreshold: 30 * 60, psOutput: output,
                                       customRules: [CustomRule(substring: "npx my-tool", label: "My Tool"),
                                                     CustomRule(substring: "my-worker", label: "My Worker")])
        XCTAssertEqual(items.map(\.pid), [4000])
        XCTAssertEqual(items.first?.displayLabel, "My Worker")
    }

    func testCollapse_labelledSiblingUnderUnlabelledLauncher_doesNotLabelRepresentative() {
        // The worker's label names the worker, not the vite row it folds into. (PID-114 review)
        let output = """
          4000     1 01:46:38 ??   0.0  4096   npm run dev
          4001  4000 01:46:38 ??   0.0  4096   node /app/node_modules/.bin/vite
          4002  4000 01:46:38 ??   0.0  4096   node /app/worker.js
        """
        let items = ScanCore.enumerate(elapsedThreshold: 30 * 60, psOutput: output,
                                       customRules: [CustomRule(substring: "worker.js", label: "Worker")])
        XCTAssertEqual(items.map(\.pid), [4000])
        XCTAssertNil(items.first?.customLabel)
        XCTAssertNotEqual(items.first?.kind, .custom)
    }

    func testEnumerate_disabledKind_keepsLabelledProcess_hidesUnlabelled() {
        let output = """
          4000     1 01:46:38 ??   0.0  4096   node /app/my-worker.js
          4001     1 01:46:38 ??   0.0  4096   /opt/app/my-daemon --serve
          4002     1 01:46:38 ??   0.0  4096   node /app/other.js
        """
        let items = ScanCore.enumerate(elapsedThreshold: 30 * 60, psOutput: output, disabledKinds: [.node],
                                       customRules: [CustomRule(substring: "my-worker", label: "My Worker"),
                                                     CustomRule(substring: "my-daemon", label: "My Daemon")])
        XCTAssertEqual(items.map(\.pid), [4000, 4001])
        // The rule wins over the toggle, but the built-in tier still applies. (PID-106, PID-115)
        XCTAssertEqual(items.first?.detectedKind, .node)
        XCTAssertEqual(items.first?.riskTier, .high)
    }

    func testEnumerate_customRules_empty_noCustomMatches() {
        let output = "  4000     1 01:46:38 ??   0.0  4096   node /app/server.js"
        let items = ScanCore.enumerate(elapsedThreshold: 30 * 60, psOutput: output, customRules: [])
        XCTAssertEqual(items.first?.kind, .node)
        XCTAssertNil(items.first?.customLabel)
    }
}
