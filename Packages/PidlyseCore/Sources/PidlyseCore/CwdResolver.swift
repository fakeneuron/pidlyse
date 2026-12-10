import Foundation

/// A resolved working directory for one process: a short, readable `label` (the
/// enclosing git project, e.g. `bidviz` or `bidviz/frontend`) for the row, plus the
/// `~`-abbreviated `fullPath` for the hover tooltip. (PID-038)
public struct ProcessCwd: Equatable {
    /// Project-derived label shown as the row descriptor — the git repo name, plus the
    /// relative subpath when the process runs in a subfolder. Falls back to the leaf
    /// folder name when the cwd isn't inside a git repo.
    public let label: String
    /// The full `~`-abbreviated working directory, for the row's `.help` tooltip so the
    /// complete path is recoverable even when the label is short.
    public let fullPath: String
    /// The `~`-abbreviated git-root path (`~/code/bidviz`) when the cwd is inside a repo,
    /// else `nil`. The per-row 🔒 protect toggle seeds a protected-project prefix from
    /// this (falling back to `fullPath` outside a repo) so protecting one row shields the
    /// whole project tree. (PID-54.4)
    public let projectRoot: String?

    public init(label: String, fullPath: String, projectRoot: String? = nil) {
        self.label = label
        self.fullPath = fullPath
        self.projectRoot = projectRoot
    }
}

/// Resolves each scanned process's current working directory for the row descriptor
/// (PID-038): a bare `npm` / `node` row's executable name is redundant with its group
/// header, so the *project* it runs in (`bidviz`) is what identifies the owner.
///
/// Mirrors `PortRegistry`: a single bulk `lsof` shell-out feeds a pure, injectable
/// parser; the git-root walk and label derivation are likewise injectable/pure.
/// Resolved once per scan in `ScanEngine` and published as a `[Int32: ProcessCwd]` map
/// alongside `listeningPorts`. Empty when nothing resolves — the UI
/// degrades gracefully (falls back to the executable name), like the other hints. An
/// unanswered `lsof` is not "nothing resolves": `scanCwds` returns nil and the scan
/// pauses the sweep (PID-117.2).
public enum CwdResolver {

    /// The scan's cwd map for `pids`, or nil when `lsof` gave no answer (PID-117.2): it
    /// expired or failed to launch (`Shell.runReporting`'s `finished`). A finished run
    /// is data whatever its exit — `lsof` exits 1 when a PID is already gone. No PIDs
    /// runs no `lsof` and is an empty answer. The only live cwd query, mirroring
    /// `PortRegistry.scanListeningPorts`; `lsof` is injectable for tests.
    public static func scanCwds(forPIDs pids: [Int32],
                                lsof: (output: String, ok: Bool, finished: Bool)? = nil,
                                home: String = NSHomeDirectory(),
                                gitRootFinder: (String) -> String? = findGitRoot) -> [Int32: ProcessCwd]? {
        guard !pids.isEmpty else { return [:] }
        let result = lsof ?? runLSOF(pids)
        guard result.finished else { return nil }
        return processCwds(forPIDs: pids, lsofOutput: result.output, home: home, gitRootFinder: gitRootFinder)
    }

    /// Resolve cwd for `pids` from `lsofOutput`, returning PID → `ProcessCwd` (project
    /// label + abbreviated full path). Empty when `pids` is empty or the output names
    /// nothing. Pure over its inputs; the live query is `scanCwds`, which can tell "no
    /// answer" from "nothing resolved". `home` and `gitRootFinder` are injectable for tests.
    public static func processCwds(forPIDs pids: [Int32],
                                   lsofOutput: String,
                                   home: String = NSHomeDirectory(),
                                   gitRootFinder: (String) -> String? = findGitRoot) -> [Int32: ProcessCwd] {
        guard !pids.isEmpty else { return [:] }
        return parseCwds(lsofOutput: lsofOutput).mapValues { raw in
            let gitRoot = gitRootFinder(raw)
            return ProcessCwd(label: projectLabel(forCwd: raw, gitRoot: gitRoot),
                              fullPath: abbreviateHome(raw, home: home),
                              projectRoot: gitRoot.map { abbreviateHome($0, home: home) })
        }
    }

    /// True when `cwd` sits at or under `prefix` — the plain string containment under
    /// `covers` (PID-54.4). Compares the strings as given, so callers matching a stored
    /// entry against a scan cwd go through `covers`, which canonicalizes both first.
    /// A trailing slash on `prefix` is tolerated; an empty `prefix` matches nothing, so a
    /// blank editor line can never protect/ignore everything by accident.
    public static func isUnderPrefix(_ cwd: String, _ prefix: String) -> Bool {
        let p = prefix.hasSuffix("/") ? String(prefix.dropLast()) : prefix
        guard !p.isEmpty else { return false }
        return cwd == p || cwd.hasPrefix(p + "/")
    }

    /// True when a user-entered project path (`entry`: a protected project, or a scoped
    /// ignore's ` @ ` prefix) covers the scan's `cwd` (`ProcessCwd.fullPath`). The one
    /// matcher the protect overlay, the un-protect toggle, and scoped ignores share
    /// (PID-105). Both sides are canonicalized and compared case-insensitively, so
    /// `~/code/x`, `/Users/me/code/x`, and `~/Code/X` all cover a cwd under `~/Code/x`.
    /// Deliberately pure — no `realpath(3)`: this runs per row on the main thread, and a
    /// filesystem lookup could stall on a stale network volume or fail in a TCC-guarded
    /// folder. Case-insensitive matches the default APFS volume; on a case-sensitive one
    /// it errs toward covering more. The cwd side needs no symlink resolution — `lsof`
    /// reports the kernel's real path. A blank entry matches nothing.
    public static func covers(entry: String, cwd: String,
                              home: String = NSHomeDirectory()) -> Bool {
        isUnderPrefix(canonicalPath(cwd, home: home), canonicalPath(entry, home: home))
    }

    /// The comparison form of a path a user typed or a scan reported: whitespace
    /// trimmed, a leading `~` expanded against `home`, lowercased. Pure.
    public static func canonicalPath(_ path: String, home: String) -> String {
        expandHome(path.trimmingCharacters(in: .whitespaces), home: home).lowercased()
    }

    /// Inverse of `abbreviateHome`: a leading `~` (alone or as `~/…`) becomes `home`.
    /// `~user` forms and every other path are returned unchanged.
    public static func expandHome(_ path: String, home: String) -> String {
        guard !home.isEmpty else { return path }
        if path == "~" { return home }
        if path.hasPrefix("~/") { return home + path.dropFirst() }
        return path
    }

    /// Parse `lsof -Fpn` field output into PID → cwd path. A `p<pid>` line opens a
    /// process set; the following `n<path>` line is its cwd (we request only the cwd
    /// descriptor via `-d cwd`, so there is exactly one `n` per process). Lines with an
    /// unparseable PID or empty path are skipped. Injectable for unit tests.
    public static func parseCwds(lsofOutput: String) -> [Int32: String] {
        var result = [Int32: String]()
        var currentPID: Int32?
        for line in lsofOutput.split(separator: "\n", omittingEmptySubsequences: true) {
            let s = String(line)
            guard let tag = s.first else { continue }
            let value = String(s.dropFirst())
            switch tag {
            case "p": currentPID = Int32(value)
            case "n": if let pid = currentPID, !value.isEmpty { result[pid] = value }
            default: break
            }
        }
        return result
    }

    /// Derive the short project label from an absolute cwd and its enclosing git root.
    /// In a repo: the repo folder name (`bidviz`), plus the relative subpath when the
    /// cwd is below the root (`bidviz/frontend`). Outside any repo: the leaf folder
    /// name — short and readable, never the full path. Pure; `gitRoot` is injectable.
    public static func projectLabel(forCwd cwd: String, gitRoot: String?) -> String {
        guard let root = gitRoot, !root.isEmpty else {
            let leaf = (cwd as NSString).lastPathComponent
            return leaf.isEmpty ? cwd : leaf
        }
        let repoName = (root as NSString).lastPathComponent
        if cwd == root { return repoName }
        if cwd.hasPrefix(root + "/") { return repoName + cwd.dropFirst(root.count) }
        return repoName
    }

    /// Collapse a leading home-directory prefix to `~` (`/Users/x/code/bidviz` →
    /// `~/code/bidviz`; the home dir itself → `~`). Paths outside `home`, and an empty
    /// `home`, are returned unchanged. Pure; `home` is injectable for tests.
    public static func abbreviateHome(_ path: String, home: String) -> String {
        guard !home.isEmpty else { return path }
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }

    /// Walk up from `path` to the first ancestor containing a `.git` entry (dir or
    /// file — covers worktrees/submodules), returning that directory, or nil if none is
    /// found before `/`. Impure (filesystem), so it's injected into `processCwds`; a
    /// permission-denied / unreadable ancestor simply isn't a match (graceful degrade).
    public static func findGitRoot(_ path: String) -> String? {
        let fm = FileManager.default
        var dir = path
        while dir.hasPrefix("/") && dir != "/" {
            if fm.fileExists(atPath: dir + "/.git") { return dir }
            let parent = (dir as NSString).deletingLastPathComponent
            if parent == dir { break }
            dir = parent
        }
        return nil
    }

    // MARK: - lsof shell-out

    /// `-a` ANDs `-p` (the scanned PIDs) with `-d cwd` (the cwd descriptor only);
    /// `-Fpn` emits machine-parseable `p<pid>` / `n<path>` field lines.
    static func runLSOF(_ pids: [Int32]) -> (output: String, ok: Bool, finished: Bool) {
        let list = pids.map(String.init).joined(separator: ",")
        return Shell.runReporting("/usr/sbin/lsof", ["-a", "-p", list, "-d", "cwd", "-Fpn"], timeout: Shell.Budget.lsof)
    }
}
