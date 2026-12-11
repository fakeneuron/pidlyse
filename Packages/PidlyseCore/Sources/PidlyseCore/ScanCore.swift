import Foundation

/// Pure scan core: enumerate running processes, match stray candidates, and
/// classify each into a descriptive `kind` + `riskTier` (→ derived
/// `safe`/`needsReview` bucket). Side-effect-light and injectable (all inputs
/// can be supplied for unit testing), so both the Pidlyse app's `ScanEngine`
/// `ObservableObject` and the `pidlyse` CLI (PID-57.3) share one
/// classification path. The app-side timer / persistence / notification
/// lifecycle lives in `ScanEngine`, not here.
public enum ScanCore {
    public static let defaultElapsedThreshold: TimeInterval = 30 * 60

    // MARK: - Enumeration

    /// Parse + classify `ps` output into stray candidates. `psOutput` is required:
    /// the live table comes from the finished-aware `scanPS` (PID-117.5), so a
    /// `ps` with no answer never reads here as an empty table. `registeredPIDs`,
    /// `ignoredNames`, and `dismissed` are injectable for unit testing. When
    /// `registeredPIDs` is nil the live `lsof` query runs.
    /// `portScanUnavailable` says a caller-supplied `registeredPIDs` is empty for want
    /// of an answer (PID-093), so the classifier demotes every easy row; the live
    /// query reports the same fact itself when it gets no answer.
    /// Items whose command args contain any `ignoredNames` entry, that `dismissed`
    /// names (`isDismissed`), or whose `detectedKind` is in `disabledKinds` (unless a
    /// custom rule matched it), are dropped.
    public static func enumerate(elapsedThreshold: TimeInterval = defaultElapsedThreshold,
                                 psOutput: String,
                                 registeredPIDs: Set<Int32>? = nil,
                                 portScanUnavailable: Bool = false,
                                 ignoredNames: [String] = [],
                                 dismissed: [Int32: ProcStartTime?] = [:],
                                 disabledKinds: Set<ProcessKind> = [],
                                 customRules: [CustomRule] = [],
                                 startTimeProvider: ((Int32) -> ProcStartTime?)? = nil,
                                 uidProvider: ((Int32) -> uid_t?)? = nil,
                                 argvProvider: ((Int32) -> [String]?)? = nil) -> [ProcessItem] {
        let output = psOutput
        let ports = resolvePorts(registeredPIDs: registeredPIDs, portScanUnavailable: portScanUnavailable)
        var all = output
            .split(separator: "\n", omittingEmptySubsequences: true)
            .compactMap { makeItem(from: String($0), elapsedThreshold: elapsedThreshold,
                                   registeredPIDs: ports.pids,
                                   portScanUnavailable: ports.unavailable,
                                   customRules: customRules,
                                   startTimeProvider: startTimeProvider,
                                   uidProvider: uidProvider,
                                   argvProvider: argvProvider) }
        if !ignoredNames.isEmpty {
            all = all.filter { item in
                !ignoredNames.contains { prefix in
                    item.command.localizedCaseInsensitiveContains(prefix)
                }
            }
        }
        // Disabled kinds filter per process, *before* the collapse, so a process of a
        // disabled kind is neither hidden inside a visible group (and killed with it)
        // nor hides the enabled members beneath it. (PID-62.4) Keyed on the detected
        // kind (PID-111), but an explicit custom-rule match is never filtered: the
        // rule is the narrower intent, and its tier still folds in the built-in
        // kind's (PID-106), so showing it costs no kill-safety. Its tree comes with
        // it: a process that would fold into a labelled row is kept too, so the row
        // never kills only part of what it stands for. (PID-115)
        if !disabledKinds.isEmpty {
            let byPID = Dictionary(all.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
            all = all.filter { item in
                item.detectedKind.map { !disabledKinds.contains($0) } ?? true
                    || foldsIntoLabelledRow(item, byPID: byPID)
            }
        }
        let collapsed = collapseTrees(all)
        // Dismissals apply to whole rows, so they filter *after* the collapse: a
        // dismissed group's root pid drops the group, rather than leaving its members
        // to re-form a smaller group on the next scan. (PID-62.4)
        guard !dismissed.isEmpty else { return collapsed }
        return collapsed.filter { !isDismissed($0, by: dismissed) }
    }

    /// Whether `item` is the process a session dismissal named: the same pid **and**
    /// the same scan-time start time, so a recycled PID isn't hidden by its previous
    /// occupant's dismissal (PID-099). A dismissal recorded with no start time matches
    /// a row with none — an unverifiable identity stays dismissable (unlike the app's
    /// `killDeniedIdentities`, PID-62.3, which drops a start-time-less denial so it
    /// degrades to killable). `dismissed` maps pid → start time.
    public static func isDismissed(_ item: ProcessItem, by dismissed: [Int32: ProcStartTime?]) -> Bool {
        guard let startTime = dismissed[item.pid] else { return false }
        return startTime == item.startTime
    }

    /// The registered-port facts one `enumerate` classifies with (PID-093). A supplied
    /// `registeredPIDs` is taken as given, `portScanUnavailable` marking it empty for
    /// want of an answer. Nil runs `liveScan`, whose nil is the same "no answer"
    /// (`PortRegistry.scanListeningPorts`' `finished`), so both paths apply one rule.
    static func resolvePorts(registeredPIDs: Set<Int32>?, portScanUnavailable: Bool,
                             liveScan: () -> [Int32: Set<Int>]? = { PortRegistry.scanListeningPorts() })
        -> (pids: Set<Int32>, unavailable: Bool) {
        if let registeredPIDs { return (registeredPIDs, portScanUnavailable) }
        guard let scanned = liveScan() else { return ([], true) }
        return (Set(scanned.keys), false)
    }

    // MARK: - Tree collapse (PID-039, PID-62.4)

    /// Fold every scanned process whose direct parent is also scanned (and belongs
    /// with it — see `belongsWithParent`) into its topmost linked ancestor, so a chain that lives and dies together — `sh -c
    /// npm run dev` → `npm` → `vite`, `uv run` → uvicorn, `next dev` → `next-server`,
    /// playwright-mcp → its Chrome brood — surfaces as one row instead of one per PID.
    /// Generalizes PID-039's 1:1 npm-wrapper merge to any depth and fan-out.
    ///
    /// The group row takes its **identity** (pid/ppid/tty/startTime/uid/elapsed —
    /// the kill target, the PID-reuse guard, the owner) from the root. Its **label**
    /// (kind/command/customLabel) comes from the *representative*: the first member,
    /// breadth-first from the root, that isn't a launcher (npm/npx, a `sh -c` shell,
    /// `uv run`), so the row reads as the real process. The representative's own custom
    /// label wins; when it has none, it takes the nearest label among the launchers
    /// above it (`npx foo = My Tool`), with the `.custom` kind, so a labelled launcher
    /// doesn't lose its label when it folds (PID-114). Its `riskTier` is the most
    /// cautious of any member — a group is never easier to kill than its riskiest
    /// process — and CPU + RAM are summed. The other members ride on `members` so
    /// `KillCore` can kill and verify each one.
    ///
    /// Links are direct parent → child within the scanned set only, and only where the
    /// pair plausibly lives and dies together (`belongsWithParent`); a chain broken by
    /// an unscanned or unrelated process stays separate rows. Docker processes never
    /// group (the daemon tree is Docker Desktop's to manage).
    public static func collapseTrees(_ items: [ProcessItem]) -> [ProcessItem] {
        let groupable = items.filter { $0.detectedKind != .docker }
        let byPID = Dictionary(groupable.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        let linked = groupable.filter { child in
            byPID[child.ppid].map { belongsWithParent(child, $0) } ?? false
        }
        let linkedPIDs = Set(linked.map { $0.pid })
        let childrenByPPID = Dictionary(grouping: linked, by: { $0.ppid })
        guard !childrenByPPID.isEmpty else { return items }
        var consumed = Set<Int32>()
        var groupByRootPID: [Int32: ProcessItem] = [:]
        for root in groupable where !linkedPIDs.contains(root.pid) {
            // Breadth-first: a real process table is acyclic, and every descendant's
            // parent chain ends at this root, so the walk terminates.
            var members: [ProcessItem] = []
            var queue = childrenByPPID[root.pid] ?? []
            while !queue.isEmpty {
                let member = queue.removeFirst()
                members.append(member)
                queue += childrenByPPID[member.pid] ?? []
            }
            guard !members.isEmpty else { continue }
            let all = [root] + members
            let representative = all.first { !isLauncher($0.command) } ?? root
            // An unlabelled representative inherits the nearest label on its own launcher
            // chain up to the root — never a sibling's, which names another process. (PID-114)
            var customLabel = representative.customLabel
            var ancestor = representative
            while customLabel == nil, ancestor.pid != root.pid, let parent = byPID[ancestor.ppid] {
                ancestor = parent
                customLabel = parent.customLabel
            }
            consumed.formUnion(members.map { $0.pid })
            groupByRootPID[root.pid] = ProcessItem(
                pid: root.pid, ppid: root.ppid, command: representative.command,
                elapsed: root.elapsed, tty: root.tty,
                kind: customLabel != nil ? .custom : representative.kind,
                riskTier: all.map { $0.riskTier }.max() ?? root.riskTier,
                cpuPercent: all.reduce(0) { $0 + $1.cpuPercent },
                rssKB: all.reduce(0) { $0 + $1.rssKB },
                startTime: root.startTime, customLabel: customLabel,
                uid: root.uid, members: members, argv: representative.argv,
                detectedKind: representative.detectedKind)
        }
        return items.compactMap { item in
            if let group = groupByRootPID[item.pid] { return group }
            if consumed.contains(item.pid) { return nil }
            return item
        }
    }

    /// Whether `item` carries a custom label, or links up (via `belongsWithParent`,
    /// within `byPID`) to a process that does — i.e. it is, or would fold into, a
    /// labelled row. Docker never groups, so only a labelled Docker item itself counts.
    /// (PID-115)
    private static func foldsIntoLabelledRow(_ item: ProcessItem, byPID: [Int32: ProcessItem]) -> Bool {
        var current = item
        var seen: Set<Int32> = []
        while current.customLabel == nil {
            guard current.detectedKind != .docker, seen.insert(current.pid).inserted,
                  let parent = byPID[current.ppid], parent.detectedKind != .docker,
                  belongsWithParent(current, parent) else { return false }
            current = parent
        }
        return true
    }

    /// Whether a scanned `child` folds into its scanned `parent`'s row. Being in the
    /// scanned set is not enough: a `node`-run agent CLI that starts MCP servers is a
    /// scanned `.node` parent, and folding its children would put the user's live
    /// session behind a stray server's kill button. So a link needs one of these:
    /// - the parent is a launcher (npm/npx, `sh -c`, `uv run`) and exists only to run
    ///   the child;
    /// - both are the same kind (`next dev` → `next-server`, `wrangler` → its worker);
    /// - the child is a Chrome helper, i.e. the browser brood of whatever drives it;
    /// - the child is a generic `.node` worker of a framework parent (turbopack's
    ///   `pool_entry` under `next-server`) — never the reverse.
    ///
    /// Kinds are the detected built-in ones, so a custom label never links two
    /// unrelated processes; a labelled child folds into a non-launcher parent only
    /// when the parent carries the same label, so the label is never hidden inside
    /// another row, and two custom-only matches (no built-in kind) link only under
    /// the same rule. (PID-111)
    private static func belongsWithParent(_ child: ProcessItem, _ parent: ProcessItem) -> Bool {
        if isLauncher(parent.command) { return true }
        if child.customLabel != nil, child.customLabel != parent.customLabel { return false }
        guard let childKind = child.detectedKind else { return parent.detectedKind == nil }
        if childKind == parent.detectedKind { return true }
        if childKind == .chromeHelper { return true }
        return childKind == .node && parent.detectedKind != .node
    }

    /// True when `command` only launches the process that does the real work — an
    /// npm/npx wrapper, a `sh`/`bash`/`zsh -c …` shell, or `uv run` — so a group row
    /// labels itself after the next member instead. (PID-62.4)
    private static func isLauncher(_ command: String) -> Bool {
        if isNpmWrapper(command) { return true }
        let tokens = command.lowercased().split(separator: " ", maxSplits: 2).map(String.init)
        guard tokens.count > 1 else { return false }
        let leaf = (tokens[0] as NSString).lastPathComponent
        let flag = tokens[1]
        if isShellDashC(leaf, flag) { return true }
        return leaf == "uv" && flag == "run"
    }

    /// True when executable leaf `leaf` is `sh`/`bash`/`zsh` (or a login shell's `-zsh`)
    /// and `flag` is a short-flag cluster carrying `c` — a shell running a command
    /// string. Shared by `isLauncher` and `ProcessItem.displayName` (PID-086.3).
    static func isShellDashC(_ leaf: String, _ flag: String) -> Bool {
        let shell = leaf.hasPrefix("-") ? String(leaf.dropFirst()) : leaf
        return ["sh", "bash", "zsh"].contains(shell)
            && flag.hasPrefix("-") && !flag.hasPrefix("--") && flag.contains("c")
    }

    /// True when `command` is an npm/npx launcher invocation — the wrapper-process
    /// shape `collapseTrees` treats as a launcher. Matches a bare `npm`/`npx`,
    /// a path-qualified launcher (`/usr/local/bin/npm run …`), or the
    /// `npm-cli.js` / `npx-cli.js` form. Deliberately command-based, not
    /// `kind`-based: `npm exec @playwright/mcp` classifies as `.playwrightMCP`
    /// (its args contain `@playwright/mcp`), so the wrapper is not always `.npm`.
    private static func isNpmWrapper(_ command: String) -> Bool {
        let s = command.lowercased()
        return s.hasPrefix("npm ") || s == "npm" || s.contains("/npm ") || s.hasSuffix("/npm")
            || s.hasPrefix("npx ") || s == "npx" || s.contains("/npx ") || s.hasSuffix("/npx")
            || s.contains("npm-cli.js") || s.contains("npx-cli.js")
    }

    /// Build one classified `ProcessItem` from a `ps` line, or `nil` if the line
    /// doesn't parse or matches no known `ProcessKind`.
    /// A process whose PID is in `registeredPIDs` is demoted from `.easy` to `.moderate`
    /// so it always lands in the Needs Review bucket. When the port scan gave no answer
    /// (`portScanUnavailable`, PID-093) `registeredPIDs` can't rule a listener out, so
    /// every easy row is demoted: the classifier fails closed like `isPortBound`.
    /// `startTimeProvider` and `uidProvider` are the two scan-time identity reads (both
    /// backed by `KillCore`'s single `kinfo_proc` fetch); omitting either leaves the
    /// corresponding `ProcessItem` field `nil`, which every consumer reads as "unknown".
    /// `argvProvider` reads the real argv (PID-087); it's kept only when it joins back
    /// to the `ps` args exactly, so a PID recycled between the two reads, or a process
    /// that rewrote its title, falls back to the `ps` string instead of misnaming.
    /// User `customRules` are consulted **ahead of** `detectKind`: a custom-rule
    /// match relabels the process (`.custom` kind + `customLabel`) even when a
    /// built-in kind would also match, and always lands in Needs Review. (PID-54.3)
    /// Its tier is the more cautious of `.moderate` and that built-in kind's tier, so
    /// relabelling real dev infra never makes it sweepable. (PID-106)
    public static func makeItem(from line: String, elapsedThreshold: TimeInterval,
                                registeredPIDs: Set<Int32> = [],
                                portScanUnavailable: Bool = false,
                                customRules: [CustomRule] = [],
                                startTimeProvider: ((Int32) -> ProcStartTime?)? = nil,
                                uidProvider: ((Int32) -> uid_t?)? = nil,
                                argvProvider: ((Int32) -> [String]?)? = nil) -> ProcessItem? {
        guard let p = parsePSLine(line) else { return nil }
        let kind: ProcessKind
        let customLabel: String?
        let builtinKind = detectKind(p.args)
        if let rule = CustomRule.firstMatch(p.args, in: customRules) {
            kind = .custom
            customLabel = rule.label
        } else if let detected = builtinKind {
            kind = detected
            customLabel = nil
        } else {
            return nil
        }

        let elapsed = parseElapsed(p.etime)
        let cpuPercent = Double(p.pcpu) ?? 0.0
        let rssKB = Int(p.rss) ?? 0
        let hasTTY = ProcessItem.isTTYAttached(p.tty)
        let isOrphan = p.ppid == 1
        let isOld = elapsed >= elapsedThreshold
        var tier = riskTier(kind: kind, hasTTY: hasTTY, isOrphan: isOrphan, isOld: isOld)
        // A custom rule changes the label, never the kill-safety: keep the built-in
        // kind's tier when it is more cautious, so a labelled `node` stays `.high`. (PID-106)
        if kind == .custom, let builtin = builtinKind {
            tier = max(tier, riskTier(kind: builtin, hasTTY: hasTTY, isOrphan: isOrphan, isOld: isOld))
        }
        if (portScanUnavailable || registeredPIDs.contains(p.pid)) && tier == .easy { tier = .moderate }
        // Capture the scan-time start-time identity token (when a provider is
        // supplied) so the kill path can detect PID reuse before SIGTERM. (PID-35.3)
        let startTime = startTimeProvider.flatMap { $0(p.pid) }
        // Capture the owning uid the same way, so a foreign-owned process can be shown
        // as unkillable without a dead-end click first. (PID-62.3)
        let uid = uidProvider.flatMap { $0(p.pid) }
        let argv = argvProvider.flatMap { $0(p.pid) }.flatMap { $0.joined(separator: " ").trimmingCharacters(in: .whitespaces) == p.args ? $0 : nil }
        return ProcessItem(pid: p.pid, ppid: p.ppid, command: p.args,
                           elapsed: elapsed, tty: p.tty, kind: kind, riskTier: tier,
                           cpuPercent: cpuPercent, rssKB: rssKB, startTime: startTime,
                           customLabel: customLabel, uid: uid, argv: argv,
                           detectedKind: builtinKind)
    }

    // MARK: - Scoped ignores (PID-54.4)

    /// Drop items hidden by a **scoped** ignore rule — one carrying a `pathPrefix`. An
    /// item is removed when its command contains the rule's substring (case-insensitive)
    /// **and** its resolved cwd sits under the rule's prefix. Global rules
    /// (`pathPrefix == nil`) are handled upstream inside `enumerate` via `ignoredNames`
    /// and skipped here. Applied by `ScanPipeline.run` (its `finish` tail) after
    /// `CwdResolver.scanCwds`, since `enumerate` itself has no cwd data. On an answered
    /// cwd scan, an item whose cwd didn't resolve can't be scoped, so it's kept
    /// (graceful degrade). When the whole cwd scan gave no answer (`cwdScanUnavailable`,
    /// PID-120), no rule's prefix can be ruled out, so the substring alone hides the
    /// item. Otherwise a hidden row would reappear for one scan and announce itself as
    /// a new stray. The cost is that a matching row outside the tree is also hidden for
    /// that scan. It drops out of the app's CPU history, so it can't read as Idle until
    /// the window refills. That is the cautious direction: fewer sweeps, never more.
    /// Pure; `cwds` is the scan's PID→cwd map.
    public static func applyScopedIgnores(_ items: [ProcessItem],
                                          cwds: [Int32: ProcessCwd],
                                          rules: [IgnoreRule],
                                          cwdScanUnavailable: Bool) -> [ProcessItem] {
        let scoped = rules.filter { $0.pathPrefix != nil }
        guard !scoped.isEmpty else { return items }
        return items.filter { item in
            guard let cwd = cwds[item.pid]?.fullPath else {
                return !(cwdScanUnavailable
                         && scoped.contains { item.command.localizedCaseInsensitiveContains($0.substring) })
            }
            return !scoped.contains { rule in
                item.command.localizedCaseInsensitiveContains(rule.substring)
                    && CwdResolver.covers(entry: rule.pathPrefix!, cwd: cwd)
            }
        }
    }

    // MARK: - Pure parsing helpers

    /// Split a `ps -o pid=,ppid=,etime=,tty=,pcpu=,rss=,args=` line into its fields. The
    /// first six columns are whitespace-delimited; everything after is the
    /// (space-containing) command line.
    public static func parsePSLine(_ line: String) -> (pid: Int32, ppid: Int32, etime: String, tty: String, pcpu: String, rss: String, args: String)? {
        var remainder = Substring(line)
        var fields: [Substring] = []
        for _ in 0..<6 {
            while let c = remainder.first, c == " " || c == "\t" { remainder = remainder.dropFirst() }
            guard let space = remainder.firstIndex(where: { $0 == " " || $0 == "\t" }) else { return nil }
            fields.append(remainder[..<space])
            remainder = remainder[space...]
        }
        let args = remainder.trimmingCharacters(in: .whitespaces)
        guard let pid = Int32(fields[0]), let ppid = Int32(fields[1]), !args.isEmpty else { return nil }
        return (pid, ppid, String(fields[2]), String(fields[3]), String(fields[4]), String(fields[5]), args)
    }

    /// Parse a `ps` etime string (`[[DD-]HH:]MM:SS`) into seconds.
    public static func parseElapsed(_ etime: String) -> TimeInterval {
        var rest = etime.trimmingCharacters(in: .whitespaces)
        var days = 0
        if let dash = rest.firstIndex(of: "-") {
            days = Int(rest[..<dash]) ?? 0
            rest = String(rest[rest.index(after: dash)...])
        }
        let parts = rest.split(separator: ":").map { Int($0) ?? 0 }
        var hours = 0, minutes = 0, seconds = 0
        switch parts.count {
        case 3: hours = parts[0]; minutes = parts[1]; seconds = parts[2]
        case 2: minutes = parts[0]; seconds = parts[1]
        case 1: seconds = parts[0]
        default: break
        }
        return TimeInterval(((days * 24 + hours) * 60 + minutes) * 60 + seconds)
    }

    /// Map a command line to a `ProcessKind`, or `nil` if it's not a stray
    /// candidate. Order matters: Chrome-helper matching is tested before the
    /// generic playwright-mcp case (a persistent `ms-playwright-mcp` user-data-dir
    /// contains the `playwright-mcp` substring too). Isolated playwright-mcp
    /// launches via `browserType.launch()`, whose temp profile is
    /// `playwright_chromiumdev_profile-` — no `ms-playwright-mcp` token. (PID-071)
    public static func detectKind(_ args: String) -> ProcessKind? {
        let s = args.lowercased()

        // Claude Code session shells (`/bin/zsh -c source …/shell-snapshots/…`)
        // inline the snapshot's command text. A token match inside that text
        // (npm, node, …) describes the snapshot, not this process. (PID-072)
        if isShellSnapshotWrapper(s) { return nil }

        if (s.contains("chrome") || s.contains("chromium")),
           s.contains("ms-playwright-mcp") || s.contains("playwright_chromiumdev_profile") {
            return .chromeHelper
        }
        if s.contains("@playwright/mcp") || s.contains("playwright-mcp") {
            return .playwrightMCP
        }
        // Generic MCP servers (filesystem/git/etc.) beyond Playwright's — checked
        // after the playwright cases so `@playwright/mcp` keeps its own kind.
        if s.contains("@modelcontextprotocol") || s.contains("mcp-server-") {
            return .mcpServer
        }
        if s.contains("playwright") && s.contains("test") {
            return .playwrightTest
        }
        if hasTokenBoundary(s, "pytest")  { return .pytest }
        if hasTokenBoundary(s, "vitest")  { return .vitest }
        if hasTokenBoundary(s, "vite")    { return .vite }
        if hasTokenBoundary(s, "jest")    { return .jest }
        if hasTokenBoundary(s, "uvicorn") { return .uvicorn }
        // Docker Desktop's own helpers (backend, vmnetd, virtualization, the GUI) are
        // the app the user manages Docker with, not strays (PID-086.2). The `docker`
        // CLI and anything else matching the token stay `.docker`.
        if isDockerDesktopHelper(s)       { return nil }
        if hasTokenBoundary(s, "docker")  { return .docker }
        // Expanded dev-server / build-tool / local-infra kinds (PID-54.2), slotted
        // before the generic node/npm fallbacks so a framework dev server isn't
        // swallowed by `.node`. SvelteKit is intentionally absent — its dev server
        // runs as Vite and is already caught by `.vite`.
        if hasTokenBoundary(s, "next") || s.contains("next-server") { return .nextjs }
        if hasTokenBoundary(s, "astro")  { return .astro }
        if hasTokenBoundary(s, "cargo")  { return .cargo }
        if isGoRun(s)                    { return .goRun }
        if hasTokenBoundary(s, "ollama") || s.contains("llama-server") || s.contains("llama-cli") {
            return .llmServer
        }
        if s.contains("node_modules/electron") || s.contains("node_modules/.bin/electron") {
            return .electron
        }
        if hasTokenBoundary(s, "npm")     { return .npm }
        if hasTokenBoundary(s, "bun")     { return .bun }
        if hasTokenBoundary(s, "node")    { return .node }
        return nil
    }

    /// True for a shell `-c` that sources a Claude Code `shell-snapshots` file.
    /// The wrapper's argv carries the snapshot body, so later token matches
    /// would classify the shell itself. (PID-072)
    private static func isShellSnapshotWrapper(_ s: String) -> Bool {
        guard s.contains("shell-snapshot") else { return false }
        // `/bin/sh` and `sh -c` stay delimited. `/bin/shell-snapshots` contains
        // the characters `/bin/sh`, and `crash -c` contains `sh -c`.
        let isShell = s.contains("/bin/zsh") || s.contains("/bin/bash") || s.contains("/bin/sh ")
            || s.hasPrefix("zsh ") || s.contains(" zsh ")
            || s.hasPrefix("bash ") || s.contains(" bash ")
            || s.hasPrefix("sh ") || s.contains(" sh ")
        let isDashC = s.contains(" -c ") || s.contains(" -lc ")
        return isShell && isDashC
    }

    /// True for Docker Desktop's own processes — the executables in its bundle's
    /// `Contents/MacOS/` (backend, virtualization, the GUI and its helpers, wherever
    /// installed) or its privileged helper (`/Library/PrivilegedHelperTools/com.docker.*`).
    /// CLI tools it ships under `Contents/Resources/` (the `docker` binary, compose
    /// plugins) stay `.docker`. (PID-086.2)
    private static func isDockerDesktopHelper(_ s: String) -> Bool {
        s.contains("docker.app/contents/macos/") || s.contains("/privilegedhelpertools/com.docker.")
    }

    /// True when `s` is an explicit `go run …` launcher. Bare `go` is too short
    /// and common to token-match safely, and the durable server `go run` spawns
    /// is a temp binary — so we key on the launcher command form. (PID-54.2)
    private static func isGoRun(_ s: String) -> Bool {
        s.hasPrefix("go run ") || s.contains("/go run ")
    }

    /// True when `token` appears at a word boundary in `s` — preceded by the
    /// start of string, a slash, a period, or a space; followed by the end of
    /// string, a slash, a period, or a space. Prevents tokens like "npm" from
    /// matching "pnpm", or "jest" from matching "/path/jest-examples/server".
    private static func hasTokenBoundary(_ s: String, _ token: String) -> Bool {
        // Standalone command: "npm run dev" / "uvicorn …" / bare "bun"
        if s.hasPrefix(token + " ") || s == token { return true }
        // Path segment: "/usr/bin/npm …" or "node_modules/.bin/jest --watch"
        if s.contains("/" + token + " ") || s.hasSuffix("/" + token) { return true }
        // Reverse-DNS component: "com.docker.backend"
        if s.contains("." + token + ".") || s.hasSuffix("." + token) { return true }
        // Argument position: "python -m pytest tests/"
        if s.contains(" " + token + " ") || s.hasSuffix(" " + token) { return true }
        return false
    }

    /// Risk tier = base risk by kind, adjusted by stray signals. A process is a
    /// "strong stray" only when it has no terminal, is orphaned, and is old.
    public static func riskTier(kind: ProcessKind, hasTTY: Bool, isOrphan: Bool, isOld: Bool) -> RiskTier {
        // Real dev infra — never an easy kill regardless of signals.
        if kind == .docker || kind == .uvicorn || kind == .node || kind == .llmServer { return .high }

        let strongStray = !hasTTY && isOrphan && isOld
        switch kind {
        case .pytest, .vitest, .jest, .playwrightTest, .playwrightMCP, .chromeHelper, .mcpServer:
            return strongStray ? .easy : .moderate
        case .npm, .vite, .bun, .nextjs, .astro, .cargo, .goRun, .electron:
            return strongStray ? .moderate : .high
        case .custom:
            return .moderate   // user-defined match: never easy → always needsReview; makeItem raises it to a matching built-in's tier (PID-106)
        case .docker, .uvicorn, .node, .llmServer:
            return .high   // handled above; keeps the switch exhaustive
        }
    }

    // MARK: - Process enumeration

    /// The scan's `ps` table, or nil when `ps` gave no answer (PID-117.5): it expired,
    /// failed to launch (`Shell.runReporting`'s `finished`), exited non-zero, or printed
    /// nothing. Unlike `lsof`, a finished `ps -ax` that exits non-zero or prints an empty
    /// table has nothing true to say — the table always holds at least `ps` itself — so
    /// it counts as no answer too (`Shell` reports stdout that isn't UTF-8 as not
    /// `finished`, PID-124). `ps` is injectable for tests; nil runs the live query.
    public static func scanPS(ps: (output: String, ok: Bool, finished: Bool)? = nil) -> String? {
        let result = ps ?? runPS()
        guard result.finished, result.ok,
              !result.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return result.output
    }

    static func runPS() -> (output: String, ok: Bool, finished: Bool) {
        Shell.runReporting("/bin/ps", ["-axww", "-o", "pid=,ppid=,etime=,tty=,pcpu=,rss=,args="],
                           timeout: Shell.Budget.ps)
    }
}
