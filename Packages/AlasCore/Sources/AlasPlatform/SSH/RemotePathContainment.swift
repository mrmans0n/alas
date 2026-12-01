import Foundation
import AlasFoundation
import AlasModel

public enum RemotePathContainment: Sendable {
    public enum ContainmentError: Error, LocalizedError, Sendable {
        case outsideWorktree(String)

        public var errorDescription: String? {
            switch self {
            case let .outsideWorktree(path): "Path is outside the worktree: \(path)"
            }
        }
    }

    public static func lexicallyResolveInsideWorktree(path rawPath: String, worktreeRoot: String) throws -> String {
        // Agents report real paths; a remote worktree root is virtual.
        let path = RemotePath.virtualizing(rawPath, like: worktreeRoot)
        let absolute = path.hasPrefix("/") ? path : worktreeRoot + "/" + path
        let normalized = URL(fileURLWithPath: absolute).standardizedFileURL.path
        guard normalized == worktreeRoot || normalized.hasPrefix(worktreeRoot + "/") else {
            throw ContainmentError.outsideWorktree(rawPath)
        }
        return normalized
    }

    public static func containmentProbeCommand(path: String, worktreeRoot: String) -> String {
        let root = SSHCommand.shellQuote(worktreeRoot)
        let target = SSHCommand.shellQuote(path)
        return """
        root=\(root); target=\(target); parent=$(dirname "$target"); existing="$parent"; \
        while [ ! -e "$existing" ]; do next=$(dirname "$existing"); [ "$next" = "$existing" ] && exit 3; existing="$next"; done; \
        root_phys=$(cd "$root" && pwd -P) || exit 4; existing_phys=$(cd "$existing" && pwd -P) || exit 5; \
        case "$existing_phys" in "$root_phys"|"$root_phys"/*) exit 0 ;; *) exit 6 ;; esac
        """
    }

    /// Like `containmentProbeCommand`, but fully resolves the ENTIRE target
    /// path (not just its parent) to its physical/canonical form and rejects
    /// when any resulting path component, relative to the worktree's own
    /// canonical root, case-insensitively equals `.git`.
    ///
    /// This closes a gap `containmentProbeCommand` alone does not: a
    /// directory symlink alias to `.git` (e.g. `alias -> .git` inside the
    /// worktree) physically resolves to a location that IS still under the
    /// worktree root, so a request for `alias/config` passes plain
    /// containment while actually serving `.git/config` — which can contain
    /// remote URLs with embedded credentials.
    ///
    /// Exit codes: 0 = contained and outside `.git`; 3 = no existing
    /// ancestor found; 4/5 = `cd`/`pwd -P` failed; 6 = resolves outside the
    /// worktree root; 7 = resolves inside `.git`.
    public static func containmentExcludingGitProbeCommand(path: String, worktreeRoot: String) -> String {
        let root = SSHCommand.shellQuote(worktreeRoot)
        let target = SSHCommand.shellQuote(path)
        return """
        root=\(root); target=\(target); root_phys=$(cd "$root" && pwd -P) || exit 4; \
        existing="$target"; tail=""; \
        while [ ! -e "$existing" ]; do \
        comp=$(basename "$existing"); \
        if [ -z "$tail" ]; then tail="$comp"; else tail="$comp/$tail"; fi; \
        next=$(dirname "$existing"); [ "$next" = "$existing" ] && exit 3; existing="$next"; \
        done; \
        if [ -d "$existing" ]; then existing_phys=$(cd "$existing" && pwd -P) || exit 5; else \
        comp=$(basename "$existing"); existing=$(dirname "$existing"); \
        if [ -z "$tail" ]; then tail="$comp"; else tail="$comp/$tail"; fi; \
        existing_phys=$(cd "$existing" && pwd -P) || exit 5; \
        fi; \
        full_phys="$existing_phys"; [ -n "$tail" ] && full_phys="$existing_phys/$tail"; \
        case "$full_phys" in \
        "$root_phys") rel="" ;; \
        "$root_phys"/*) rel=${full_phys#"$root_phys"/} ;; \
        *) exit 6 ;; \
        esac; \
        rest="$rel"; \
        while [ -n "$rest" ]; do \
        case "$rest" in \
        */*) comp=${rest%%/*}; rest=${rest#*/} ;; \
        *) comp="$rest"; rest="" ;; \
        esac; \
        case "$comp" in .[Gg][Ii][Tt]) exit 7 ;; esac; \
        done; \
        exit 0
        """
    }

    public static func verifyRemoteContainment(host: String, path: String, worktreeRoot: String) async throws {
        let target = try lexicallyResolveInsideWorktree(path: path, worktreeRoot: worktreeRoot)
        let result = try await RemoteExec.run(
            host: host, cwd: nil,
            command: containmentExcludingGitProbeCommand(path: target, worktreeRoot: worktreeRoot))
        if RemoteExec.isConnectionFailure(exitCode: result.exitCode) {
            throw RemoteFileAccessError.connectionFailed(result.stderr)
        }
        guard result.exitCode == 0 else {
            throw ContainmentError.outsideWorktree(path)
        }
    }

    /// Exit codes for `containedReadScript`, layered on top of
    /// `containmentExcludingGitProbeCommand`'s own 3/4/5/6/7 (see that
    /// function's doc comment): 8 = symlink resolution failed; 9 = resolves to a
    /// directory; 10 = missing target without following a final symlink; 11 =
    /// symlink resolution or `stat` failed; 12 = resolves to something other
    /// than a regular file (a FIFO, socket, or device — reading one of these
    /// would otherwise block indefinitely); 13 = the root is not a directory,
    /// only with `missingRootIsMissing`, and parsed as `.missing`.
    public enum ContainedReadOutcome: Equatable, Sendable {
        case ok(byteSize: Int, prefix: Data)
        case outsideWorktree
        case symlink
        case directory
        case missing
        case unreadable
    }

    /// Combines containment verification and a bounded content read into a
    /// SINGLE remote script, so there is only one round trip — and, more
    /// importantly, only one PATH RESOLUTION — between "is this path
    /// contained" and "read its bytes".
    ///
    /// `containmentExcludingGitProbeCommand` alone resolves `path` to its
    /// canonical, physical form (`full_phys`) purely to answer a yes/no
    /// containment question; a caller that then wants the file's contents
    /// has historically made a SEPARATE round trip (`RemoteFileAccess.size`
    /// then `.read`), each of which re-resolves the same path STRING from
    /// scratch via its own `[ -L "$f" ]` / `cat`/`head` invocation. Between
    /// those round trips, a concurrently-running remote process can swap a
    /// path component for a symlink: the containment check saw a safe path,
    /// but the later read re-resolves the (now poisoned) string independently
    /// and can escape the worktree.
    ///
    /// This script closes that gap by reusing the SAME `full_phys` value —
    /// computed once, physically resolved via `cd ... && pwd -P` — for both
    /// the containment/`.git`-exclusion check AND the subsequent symlink/
    /// directory/existence checks and the bounded `head -c` read. Nothing
    /// after the initial resolution re-resolves `path` by string.
    ///
    /// Residual risk: this is one shell script, but still several distinct
    /// system calls (`stat`, `head`) against `$full_phys` in sequence, not a
    /// single atomic kernel operation — a component of `$full_phys` could in
    /// principle still be swapped between, say, the `[ -L ]` check and the
    /// `head -c` call. That window is now a handful of shell builtins deep
    /// inside one non-interactive ssh invocation (sub-millisecond on a
    /// healthy connection) rather than the full duration of a separate
    /// round trip (network latency plus whatever else runs between the two
    /// calls on the Swift side) — a substantial, but not perfect,
    /// narrowing. A fully atomic remote primitive would require a small
    /// remote-side helper program doing `openat`-per-component plus
    /// `O_NOFOLLOW`, which is out of scope here.
    ///
    /// `refusingSymlinks` refuses a symlink in any component of `path` below
    /// `worktreeRoot` as `.symlink`: the last one before anything is followed,
    /// whatever it points at; the others once containment holds, so a folder
    /// symlink out of the root is still `.outsideWorktree`. `path` must be
    /// lexically inside `worktreeRoot`, as `containedRead` makes it.
    /// `missingRootIsMissing` reports a root that does not exist as `.missing`
    /// instead of `.unreadable`. The defaults keep the behavior worktree file
    /// reads rely on.
    public static func containedReadScript(
        path: String, worktreeRoot: String, maxBytes: Int, refusingSymlinks: Bool = false,
        missingRootIsMissing: Bool = false
    ) -> String {
        let probe = containmentExcludingGitProbeCommand(path: path, worktreeRoot: worktreeRoot)
        // `containmentExcludingGitProbeCommand` ends in `exit 0` on success
        // with `$full_phys` holding the resolved, contained, non-`.git`
        // path. Splice the read logic in place of that final `exit 0` so it
        // runs in the SAME shell, against the SAME `full_phys` variable,
        // rather than a separate script/round trip.
        var script = probe.hasSuffix("exit 0")
            ? String(probe.dropLast("exit 0".count))
            : probe
        if refusingSymlinks, path.hasPrefix(worktreeRoot + "/") {
            let last = SSHCommand.shellQuote(path)
            script = "[ -L \(last) ] && exit 8; " + script + folderSymlinkCheck(path: path, worktreeRoot: worktreeRoot)
        }
        if missingRootIsMissing {
            script = "[ -d \(SSHCommand.shellQuote(worktreeRoot)) ] || exit 13; " + script
        }
        // Reads ONE byte past `maxBytes`: `stat`'s size header can go stale
        // if the file grows between it and this `head` call (a concurrently
        // running remote process, e.g. the very agent whose worktree this
        // is), and trusting that header alone would let a genuinely
        // oversized-by-then file slip through as a "complete" `maxBytes`
        // read. `containedRead` compares the ACTUAL byte count transferred
        // against `maxBytes` — ground truth from this read, not a
        // point-in-time stat — to decide whether to report the file as too
        // large regardless of what the header claims.
        //
        // `[ -f ]` rejects anything that isn't a regular file — in
        // particular a FIFO, which passes every check above it (not a
        // symlink, not a directory, exists) and then blocks `head`
        // indefinitely waiting for a writer that will never come, stalling
        // this request (and, since the connection serializes messages, every
        // later one) until the process watchdog eventually kills it.
        return script + """
        [ -L "$full_phys" ] && exit 8; \
        [ -d "$full_phys" ] && exit 9; \
        [ -e "$full_phys" ] || exit 10; \
        [ -f "$full_phys" ] || exit 12; \
        size=$(stat -c %s -- "$full_phys" 2>/dev/null || stat -f %z "$full_phys") || exit 11; \
        echo "$size"; \
        head -c \(maxBytes + 1) "$full_phys"
        """
    }

    /// A shell fragment that exits 8 when a folder between `worktreeRoot` and
    /// the last component of `path` is a symlink, or nothing when there is no
    /// such folder. `path` must be lexically inside `worktreeRoot`. Run it once
    /// containment holds, so a folder symlink out of the root is reported as
    /// outside rather than as a symlink.
    public static func folderSymlinkCheck(path: String, worktreeRoot: String) -> String {
        guard path.hasPrefix(worktreeRoot + "/") else { return "" }
        var folders: [String] = []
        var current = worktreeRoot
        for name in path.dropFirst(worktreeRoot.count + 1).split(separator: "/").dropLast() {
            current += "/" + name
            folders.append(SSHCommand.shellQuote(current))
        }
        guard !folders.isEmpty else { return "" }
        return "for component in \(folders.joined(separator: " ")); do [ -L \"$component\" ] && exit 8; done; "
    }

    /// Runs `containedReadScript` over one `RemoteExec.runData` round trip.
    /// Only ever transfers up to `maxBytes` of the file's body regardless of
    /// its actual size — `head -c` stops the remote `head` process itself,
    /// so an oversized file never gets fully read remotely just to be told
    /// "too large".
    public static func containedRead(
        host: String, path: String, worktreeRoot: String, maxBytes: Int, refusingSymlinks: Bool = false,
        missingRootIsMissing: Bool = false
    ) async throws -> ContainedReadOutcome {
        let target = try lexicallyResolveInsideWorktree(path: path, worktreeRoot: worktreeRoot)
        let result = try await RemoteExec.runData(
            host: host, cwd: nil,
            command: containedReadScript(
                path: target, worktreeRoot: worktreeRoot, maxBytes: maxBytes,
                refusingSymlinks: refusingSymlinks, missingRootIsMissing: missingRootIsMissing))
        if RemoteExec.isConnectionFailure(exitCode: result.exitCode) {
            throw RemoteFileAccessError.connectionFailed(result.stderr)
        }
        return parseContainedReadResult(exitCode: result.exitCode, stdout: result.stdout, maxBytes: maxBytes)
    }

    /// Bounded contained read for the repository hook allowlist. Unlike
    /// `containedReadScript`, it follows the final symlink only after each
    /// resolved target is checked to remain inside the worktree and outside
    /// `.git`. Intermediate path components have already been physically
    /// resolved by `containmentExcludingGitProbeCommand`.
    public static func containedResolvedReadScript(path: String, worktreeRoot: String, maxBytes: Int) -> String {
        let probe = containmentExcludingGitProbeCommand(path: path, worktreeRoot: worktreeRoot)
        let probeWithoutFinalExit = probe.hasSuffix("exit 0")
            ? String(probe.dropLast("exit 0".count))
            : probe
        return probeWithoutFinalExit + """
        current="$full_phys"; depth=0; followed_symlink=0; \
        while [ -L "$current" ]; do \
        [ "$depth" -lt 40 ] || exit 8; \
        followed_symlink=1; \
        link=$(readlink "$current") || exit 11; \
        case "$link" in /*) candidate="$link" ;; *) candidate="$(dirname "$current")/$link" ;; esac; \
        if [ -d "$candidate" ]; then current=$(cd "$candidate" && pwd -P) || exit 11; else \
        parent=$(dirname "$candidate"); base=$(basename "$candidate"); current="$(cd "$parent" && pwd -P)/$base" || exit 11; \
        fi; \
        depth=$((depth + 1)); \
        done; \
        case "$current" in \
        "$root_phys") rel="" ;; \
        "$root_phys"/*) rel=${current#"$root_phys"/} ;; \
        *) exit 6 ;; \
        esac; \
        rest="$rel"; \
        while [ -n "$rest" ]; do \
        case "$rest" in \
        */*) comp=${rest%%/*}; rest=${rest#*/} ;; \
        *) comp="$rest"; rest="" ;; \
        esac; \
        case "$comp" in .[Gg][Ii][Tt]) exit 7 ;; esac; \
        done; \
        [ -d "$current" ] && exit 9; \
        if [ ! -e "$current" ]; then [ "$followed_symlink" -eq 1 ] && exit 11; exit 10; fi; \
        [ -f "$current" ] || exit 12; \
        size=$(stat -c %s -- "$current" 2>/dev/null || stat -f %z "$current") || exit 11; \
        echo "$size"; \
        head -c \(maxBytes + 1) "$current"
        """
    }

    public static func containedResolvedRead(host: String, path: String, worktreeRoot: String, maxBytes: Int) async throws -> ContainedReadOutcome {
        let target = try lexicallyResolveInsideWorktree(path: path, worktreeRoot: worktreeRoot)
        let result = try await RemoteExec.runData(
            host: host,
            cwd: nil,
            command: containedResolvedReadScript(path: target, worktreeRoot: worktreeRoot, maxBytes: maxBytes)
        )
        if RemoteExec.isConnectionFailure(exitCode: result.exitCode) {
            throw RemoteFileAccessError.connectionFailed(result.stderr)
        }
        return parseContainedReadResult(exitCode: result.exitCode, stdout: result.stdout, maxBytes: maxBytes)
    }

    /// Pure parsing half of `containedRead`, split out so the
    /// stat-vs-actual-size reconciliation (the fix for the file-grew-during-
    /// read race described on `containedReadScript`) is directly testable
    /// against a synthetic transcript, without a real SSH round trip.
    public static func parseContainedReadResult(exitCode: Int32, stdout: Data, maxBytes: Int) -> ContainedReadOutcome {
        switch exitCode {
        case 0:
            guard let newline = stdout.firstIndex(of: UInt8(ascii: "\n")),
                  let header = String(data: stdout[stdout.startIndex..<newline], encoding: .utf8),
                  let byteSize = Int(header.trimmingCharacters(in: .whitespaces))
            else {
                return .unreadable
            }
            let body = Data(stdout[stdout.index(after: newline)...])
            // More than `maxBytes` actually came back — `containedReadScript`
            // reads one extra byte specifically to catch this: the file grew
            // past `maxBytes` between `stat` and `head` inside the script, so
            // the earlier `byteSize` header is stale. Report the size as
            // definitely over the cap (regardless of what the header said) so
            // the caller's own size gate rejects it, rather than serving a
            // truncated prefix as if it were the file's complete contents.
            guard body.count <= maxBytes else {
                return .ok(byteSize: max(byteSize, maxBytes + 1), prefix: body.prefix(maxBytes))
            }
            return .ok(byteSize: byteSize, prefix: body)
        case 6, 7:
            return .outsideWorktree
        case 8:
            return .symlink
        case 9:
            return .directory
        case 10, 13:
            return .missing
        default:
            return .unreadable
        }
    }

    /// Exit codes for `containedListScript`, layered on top of
    /// `containmentExcludingGitProbeCommand`'s own 3/4/5/6/7: 9 = resolves
    /// to something other than a directory.
    public enum ContainedListOutcome: Sendable {
        case ok(entries: [(name: String, isDirectory: Bool)])
        case outsideWorktree
        case notADirectory
        case unreadable
    }

    /// Same one-script pattern as `containedReadScript`, for listing a
    /// directory instead of reading a file: containment verification and the
    /// listing itself reuse the SAME `full_phys` value, so there is no later,
    /// separate `ls` invocation that re-resolves the path string from
    /// scratch — which is exactly the gap a helperless SSH worktree's
    /// directory expansion had (containment checked once, then a plain `ls`
    /// against the raw path a moment later, wide open to an intermediate
    /// directory being swapped for a symlink in between).
    ///
    /// Lists via `find -print0`, split into a directories batch and a files
    /// batch by `RemoteFileStats.lsSplitMarker` — mirrors
    /// `RemoteFileStats.lsCommand` (see its doc comment for why: `find
    /// -print0` is NUL-safe on BOTH GNU findutils and BSD `find`, unlike
    /// `ls`'s `--zero` mode, which BSD `ls` has no equivalent for at all).
    public static func containedListScript(path: String, worktreeRoot: String) -> String {
        let probe = containmentExcludingGitProbeCommand(path: path, worktreeRoot: worktreeRoot)
        let probeWithoutFinalExit = probe.hasSuffix("exit 0")
            ? String(probe.dropLast("exit 0".count))
            : probe
        return probeWithoutFinalExit + """
        [ -d "$full_phys" ] || exit 9; \
        find "$full_phys" -mindepth 1 -maxdepth 1 -type d -print0; \
        printf '\\0\(RemoteFileStats.lsSplitMarker)\\0'; \
        find "$full_phys" -mindepth 1 -maxdepth 1 ! -type d -print0
        """
    }

    /// Runs `containedListScript` over one `RemoteExec.run` round trip.
    public static func containedList(host: String, path: String, worktreeRoot: String) async throws -> ContainedListOutcome {
        let target = try lexicallyResolveInsideWorktree(path: path, worktreeRoot: worktreeRoot)
        let result = try await RemoteExec.run(
            host: host, cwd: nil,
            command: containedListScript(path: target, worktreeRoot: worktreeRoot))
        if RemoteExec.isConnectionFailure(exitCode: result.exitCode) {
            throw RemoteFileAccessError.connectionFailed(result.stderr)
        }
        switch result.exitCode {
        case 0:
            return .ok(entries: RemoteFileStats.parseLsEntries(result.stdout))
        case 6, 7:
            return .outsideWorktree
        case 9:
            return .notADirectory
        default:
            return .unreadable
        }
    }
}
