# Artifacts, slice 4: Machines and SSH sessions Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** An agent on a Machine (a Machine project's worktree, or an SSH Workspace Checkout) gets `ALAS_ARTIFACTS_DIR`, can publish with `artifact_publish` or `alas artifact publish`, and the user gets the same card, tab, rail, Keep and deletion behavior as for a local owner, with the Machine's 512 KiB version limit.

**Architecture:** The store stays on the host that owns the session. Publishing resolves the owner's root on the Machine and reads the file through the existing contained, bounded SSH read (`RemotePathContainment.containedRead`), then stores the bytes. The SSH MCP relay forwards `artifact_publish` to the host like `visual_show`. A remote folder listing (one SSH command) feeds the same library and rail model; for Machines the rail refreshes when it becomes visible and after each publish, as the spec allows, instead of a file watcher.

**Spec:** `docs/superpowers/specs/2026-11-30-artifacts-design.md`: "Size", "Agent contract" (Folder, Publish, SSH sessions), "Left to the builder" (Machine refresh), slice 4. Scout report with file:line references: `agent://S4Scout`.

## Global Constraints

- **Branch.** `nacho/artifacts-machines` from `main`. Commit this plan with `git add -f`.
- **Owners.** A Machine worktree is `.worktree(id)` whose project has `host != nil`; an SSH checkout is `.workspaceCheckout(id, .ssh(dest))`. The agent sees the real path on the Machine; host-side SSH helpers take the paths they already take (virtual `RemotePath` or host + real path; follow each helper's existing convention).
- **Limit.** 512 KiB per Version on a Machine (`RemoteWorktreeFileAccess.maxFileBytes`), enforced by the bounded read; over it is `too_large` with the size (from the read's outcome or a stat).
- **Path rules.** As local: a regular, visible file inside the owner's Artifacts Folder; final-component symlinks refused; names starting with `.` refused; relative paths resolve against the folder (MCP) and absolute paths must be inside it; containment is checked on the Machine (`RemotePathContainment`), never by string prefix only. Error codes as local (`outside_artifacts_folder`, `not_found`, `symlink`, `too_large`, `unreadable`, `store_failed`).
- **Store and Keep.** Unchanged store on the owning host; Machine owners get a scope (`ArtifactScope.of(project:)` for the worktree's project, `.of(checkout:)` for SSH checkouts), so Keep and owner removal work as for local owners.
- **Refresh.** No watcher for Machines: the rail and an open Working copy refresh when the rail or tab becomes visible, after each publish, and on an explicit Refresh button. Listing is at most 500 files, newest first, as local.
- **Delete on a Machine.** No Trash over SSH: Delete removes the Versions and deletes the file with a contained remove; the confirmation says the file is deleted, not moved to the Trash.
- **Headless.** Host-side code lives in AlasCore (AlasPlatform/AlasFeatures/AlasHostCore) and must build on Linux. UI parts stay in the app.
- **Rust.** `AlasCLI` changes: `cd AlasCLI && cargo test`.
- **Tests.** Swift Testing; pure logic, codecs and shell scripts run through a local `/bin/sh` (the pattern the SSH cases in `AlasTests/Workspace/WorkspaceCheckoutLifecycleTests.swift` use); no view tests; extend existing suites.
- **Formatting.** `swiftformat <touched Swift files> --lint` clean.
- **Builds.** One xcodebuild at a time (wait for `pgrep -x xcodebuild` to be empty). Package: `swift test --package-path Packages/AlasCore --filter <Suite>`.

## Review Focus

1. **A path on the Machine outside the folder, a symlink, or `../`** is refused before any bytes are read. Pinned in Task 3.
2. **A 2 MiB file on a Machine** is `too_large` without transferring more than the limit plus one byte. Pinned in Task 3.
3. **The relay** forwards `artifact_publish` and nothing else new. Pinned in Task 2.
4. **The remote listing script** behaves the same on GNU and BSD userlands, skips dot entries and symlinks, and never lists outside the folder. Pinned in Task 4.
5. **A Machine terminal or agent** gets the real path, not the virtual one. Pinned in Task 1.

---

### Task 1: `ALAS_ARTIFACTS_DIR` and the git exclude on Machines

**Files:** `ACPSessionManager.swift` (remote launch extras), `Alas/Sources/Terminal/TerminalService.swift`, `Packages/AlasCore/Sources/AlasPlatform/SSH/RemoteTerminalScript.swift` (exports), a remote counterpart of `ArtifactFolderGitExclusion` in AlasCore, and tests in the suites that cover those (`ACPSessionManagerAttachRestoreTests` remote env, `ACPRemoteLaunchTests`, `RemoteTerminalScript` tests, a new case for the remote exclude script).

- [ ] Machine ACP launches (worktree and SSH checkout) carry `ALAS_ARTIFACTS_DIR=<real root>/.alas/artifacts` in the extras forwarded over SSH; Machine worktree terminals and SSH checkout terminals export it (extend the remote terminal script's allowed exports for this one key).
- [ ] A remote exclude: on session and terminal start for a git Machine worktree, append `.alas/artifacts/` to the worktree's resolved `info/exclude` over SSH if absent (one SSH command: `git rev-parse --git-path info/exclude`, `grep -qxF` then append). Failures ignored, as locally. Not for folder projects or checkout roots.
- [ ] Tests: env composition (real path), the exclude script run through a local `/bin/sh` on a temp git repo (idempotent, appends once).
- [ ] Commit `feat(artifacts): give Machine agents and terminals an artifacts folder`.

### Task 2: Relay `artifact_publish` over SSH

**Files:** `Packages/AlasCore/Sources/AlasACP/ACP/Session/RemoteVisualMCPBridge.swift`, `AlasCLI/crates/alas/src/mcp.rs`, their tests.

- [ ] Add `artifact_publish` to the Swift relayed tool names and to the Rust `ToolScope::Remote` list, tool definitions and dispatch (same handler as the full scope's `artifact_publish`).
- [ ] Tests: Swift relay registration includes it; Rust: the remote scope lists and accepts it and still rejects other tools.
- [ ] Commit `feat(artifacts): relay artifact publishing from Machines`.

### Task 3: Publish from a Machine

**Files:** `Packages/AlasCore/Sources/AlasHostCore/Core/AlasHost+Artifacts.swift`, `Packages/AlasCore/Sources/AlasFeatures/Artifacts/ArtifactStore.swift` (+ `ArtifactLibrary.swift`), a remote path resolver next to `ArtifactPathPolicy`, tests in `ArtifactTests.swift` and the host API suites.

- [ ] `ArtifactStore.publish` gains a bytes entry point (the file-URL one reads within its limit and calls it); `ArtifactLibrary.publish(relativePath:bytes:…)` likewise.
- [ ] `ArtifactsAPI.publish` for a Machine owner: resolve the folder on the Machine, resolve the given path (absolute or relative) with containment, visibility and symlink rules on the Machine, read with `containedRead(..., maxBytes: RemoteWorktreeFileAccess.maxFileBytes)`, map outcomes to the error codes, and publish the bytes. Remove `machineRefusal`.
- [ ] `scope(of:)` and owner removal admit Machine owners.
- [ ] `remoteRead` (slice 5) keeps working for Machine owners (their store is local to the host).
- [ ] Tests: the resolver's decisions (pure parts) and an end-to-end publish through the local-shell SSH runner the existing SSH tests use, if one exists for `containedRead`; otherwise pin the outcome mapping with a fake reader seam.
- [ ] Commit `feat(artifacts): publish artifacts from Machines`.

### Task 4: Remote folder listing and working copies

**Files:** `Packages/AlasCore/Sources/AlasFeatures/Artifacts/ArtifactFolderScan.swift` (or a new `RemoteArtifactFolderScan.swift`), `ArtifactLibrary.swift` (a listing source), AlasPlatform for the SSH command, tests.

- [ ] One SSH command lists regular, visible, non-symlink files under the folder with size and mtime, NUL-delimited, GNU and BSD compatible; the Swift side parses, sorts newest first, caps at 500 (unlisted kept as `unlisted`, as local).
- [ ] `ArtifactLibrary` gets a folder source (local or remote) used by `refreshFolder` and `workingCopyData` (remote: bounded contained read). Working-copy comparison hashes remote bytes only when size or mtime changed, as local.
- [ ] Tests: parser (paths with spaces/newlines, dot entries, symlinks excluded), the script on a temp folder through local `/bin/sh`.
- [ ] Commit `feat(artifacts): list a Machine's artifacts folder`.

### Task 5: Rail and tab for Machines

**Files:** `Alas/Sources/Artifacts/ArtifactFolderMonitor.swift`, `ArtifactsRailView.swift`, `ArtifactTabView.swift`, `Alas/Sources/Right/RightPaneView.swift` (tab availability).

- [ ] `ArtifactFolderOwner` admits Machine owners with a remote root; the monitor for a remote owner refreshes on retain and offers a Refresh button in the rail header; the library refreshes after a publish (already). Reveal in Finder hidden for Machines; Delete wording and behavior per the Global Constraints. The tab's Working copy reads remotely.
- [ ] Build the app; run the suites touched.
- [ ] Commit `feat(artifacts): show a Machine's artifacts in the rail`.

### Task 6: Docs and live check

- [ ] CHANGELOG, manual-test steps for a Machine, spec (Delete on a Machine, refresh rule).
- [ ] Live: a Machine reachable over SSH (the VM, or localhost SSH inside the VM): agent env, `alas artifact publish` from a Machine terminal, a card, the rail listing and refresh, a 600 KiB file refused.
- [ ] Commit `docs(artifacts): document artifacts on Machines`.
