# Artifacts, slice 3: Keep, deletion with the owner, checkout root cleanup and export Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** The user can Keep an artifact so it outlives its worktree or Workspace Checkout, deleting an owner deletes its other artifacts, a checkout's `.alas/artifacts` folder no longer counts as a leftover, and the artifact tab can save, open or copy what it shows.

**Architecture:** `Artifact` gains an `isKept` flag. Removing an owner is one synchronous, lock-holding store operation that moves the Kept artifacts into a kept area (one ordinary `ArtifactStore` directory per gone owner, under the owner's scope) and deletes the owner's own index, lock and blobs. The core calls it after a worktree is removed and after a checkout is forgotten. The rail gets a Kept section fed by a scope-wide listing from the host API. A Kept artifact of a gone owner opens in the existing tab through a kept library.

**Tech Stack:** Swift 6 package (AlasCore), Swift 5.9 app, SwiftUI/AppKit, Swift Testing, xcodegen.

**Spec:** `docs/superpowers/specs/2026-11-30-artifacts-design.md`, slice 3: "Keep, deleting Artifacts with their owner, the checkout root cleanup, and the export menu." Slices 1 (#2847) and 2 (#2850) are merged.

## Global Constraints

- **Branch.** `nacho/artifacts-keep-export` from `main`. Commit this plan with `git add -f` (`docs/superpowers` is gitignored).
- **Scope.** Local owners only. A Machine worktree or a Machine/SSH checkout gets no Keep and no kept area; its owner removal is a no-op. Phones and paired Macs are slice 5.
- **Scopes.** A worktree's scope is its Project, or the primary Project for a Linked Project: `project.linkedProjectId ?? project.id`. A checkout's scope is its Workspace (`workspaceID`). A checkout whose Workspace was deleted (a Former Workspace) no longer stores the Workspace id, so its scope is the checkout itself. Directory names: `project-<id>`, `workspace-<uuid lowercased>`, `checkout-<uuid lowercased>`.
- **Kept area layout.** `artifacts/kept/<scope dir>/<owner storage key>/` holds an ordinary store (`index.json`, `index.lock`, `blobs/`) plus `origin.json` (`ArtifactOrigin`: owner key, display name, removal time). Owner keys of worktrees are raw paths, so these directories nest exactly like `artifacts/owners/`. The owner key is read from `origin.json`, never from the directory path.
- **Never delete an owner directory recursively.** A worktree at `/repo/.worktrees/a` stores under `owners/repo/.worktrees/a`, inside the store of `/repo`. Removing an owner deletes only its `index.json`, `index.lock` and `blobs/`, then removes the directory and its ancestors while they are empty, stopping at `owners/`.
- **Merge rule.** When an owner whose key already has a kept store is removed again (a worktree recreated at the same path), a Kept artifact with the same path continues that history: its versions are appended with numbers after the existing latest, then trimmed to `keptVersions`. Its title follows the incoming artifact.
- **Locks.** The owner store's lock is taken first, then the kept store's. Nothing takes them in the other order.
- **Package rules.** AlasCore must not import SwiftUI, AppKit or WebKit. Anything the app uses from the package is `public`.
- **Tests.** Swift Testing, pure logic and state only, no view tests. `@Test(arguments:)` for variants. Package artifact tests extend `Packages/AlasCore/Tests/AlasCoreTests/ArtifactTests.swift`; checkout root tests extend the existing suite that covers `inspectRoot`. App tests extend the suite of the type under test.
- **New app files** need `xcodegen`; commit `Alas.xcodeproj/project.pbxproj` with them. Before committing, `git diff origin/main -- Alas.xcodeproj/project.pbxproj` must show only the new files; rerun `xcodegen` until it does.
- **Formatting.** CI runs `swiftformat Alas AlasTests Mobile Packages --lint`. Run it on the files you touched before committing; no `;`-joined statements.
- **Strings** in English. Conventional Commits. No agent attribution.
- **Local checks.** Package: `swift test --package-path Packages/AlasCore --filter <Suite>`. App: `xcodebuild -project Alas.xcodeproj -scheme Alas -destination 'platform=macOS' -skipPackagePluginValidation -skipMacroValidation -only-testing AlasTests/<Suite> test`. Read the `Test run with N tests` line.

## Review Focus

1. **A nested worktree's store survives its parent's removal.** Pinned in Task 1 (`removingAnOwnerLeavesNestedOwnersAlone`).
2. **A crash in the middle of an owner removal loses nothing Kept.** The kept store is saved (blobs first, then index) before the owner's files are deleted.
3. **The same worktree path is removed twice with a Kept artifact each time.** Both histories survive in one kept artifact. Pinned in Task 1 (`removingTheSameOwnerAgainContinuesItsKeptHistory`).
4. **A Former Workspace checkout.** Its kept artifacts go to `checkout-<id>`, not to a scope nobody can reach.
5. **A checkout root that holds only `.alas/artifacts`.** It is removed with the checkout and is never reported as a leftover; an `.alas` folder holding anything else still is. Pinned in Task 3.
6. **Opening a gone owner's Kept artifact when a live worktree now has the same key.** The tab reads the kept store, not the live owner's, and shows no working copy.

---

### Task 1: Keep flag and owner removal in the store

**Files:**
- Modify: `Packages/AlasCore/Sources/AlasFeatures/Artifacts/ArtifactStore.swift`
- Modify: `Packages/AlasCore/Sources/AlasModel/Persistence/Paths.swift`
- Test: `Packages/AlasCore/Tests/AlasCoreTests/ArtifactTests.swift` (extend `ArtifactStoreTests`)

**Interfaces:**
```swift
public struct Artifact {               // existing
    public var isKept: Bool            // decodes as false when absent; memberwise default false
}

public struct ArtifactOrigin: Codable, Equatable, Sendable {
    public let ownerKey: String
    public let displayName: String
    public let removedAt: Date
    public init(ownerKey: String, displayName: String, removedAt: Date)
}

extension ArtifactStore {
    /// Throws `ArtifactPublishError.notFound` for an unknown path.
    public func setKept(path: String, kept: Bool) throws
    /// Synchronous and lock-holding; call off the main actor. Moves the Kept artifacts of the
    /// store at `directory` into the store at `keptDirectory` (with `origin.json`), then deletes
    /// the owner's index, lock and blobs and prunes empty directories up to `ownersRoot`.
    /// With `keptDirectory == nil`, nothing is kept. A missing owner store is a no-op.
    public nonisolated static func removeOwner(directory: URL, ownersRoot: URL,
                                               keptDirectory: URL?, origin: ArtifactOrigin) throws
    /// The origin of a kept store, or nil for an owner store.
    public nonisolated static func origin(in directory: URL) -> ArtifactOrigin?
}

extension Paths {
    public static func artifactsOwnersRoot(root: URL = artifactsRoot) -> URL        // root/owners
    public static func artifactsKeptDir(scope: String, ownerKey: String, root: URL = artifactsRoot) -> URL
    public static func artifactsKeptScopeDir(scope: String, root: URL = artifactsRoot) -> URL
}
```

- [ ] **Step 1: Failing tests** in `ArtifactStoreTests`:
  - `anIndexWithoutKeepDecodesUnkept`: write an `index.json` in the slice 1 shape (no `isKept`) and read it through `artifacts()`.
  - `keepIsStoredAndUnknownPathsAreRefused`: `setKept` round-trips through a new `ArtifactStore` on the same directory; an unknown path throws `not_found`.
  - `removingAnOwnerKeepsOnlyKeptArtifacts`: two artifacts, one Kept; after `removeOwner`, the kept store lists the Kept one with all its versions readable through `data(path:version:)`, `origin(in:)` returns the origin, and the owner's `index.json`, `index.lock` and `blobs` are gone.
  - `removingAnOwnerLeavesNestedOwnersAlone`: owners at `owners/r` and `owners/r/.worktrees/a`; removing `r` leaves `a`'s store intact and listable; removing `a` afterwards prunes the empty directories up to `owners/`.
  - `removingTheSameOwnerAgainContinuesItsKeptHistory`: Keep `a.html` (v1, v2), remove the owner, publish `a.html` again in a fresh owner store with the same key (v1), Keep it, remove again: the kept artifact has versions 1, 2, 3 and v3 holds the newest bytes.
  - `removingWithoutAKeptAreaKeepsNothing`: `keptDirectory: nil` removes everything.
- [ ] **Step 2:** Run `swift test --package-path Packages/AlasCore --filter ArtifactStore`. Expected: fails to compile.
- [ ] **Step 3: Implement.**
  - Give `Artifact` a custom `init(from:)` that uses `decodeIfPresent(Bool.self, forKey: .isKept) ?? false`, and keep a memberwise-style initializer with `isKept: Bool = false` so existing callers compile.
  - Move the directory-based pieces of the actor (lock, load, save, blob collection) into an internal, non-actor `ArtifactStoreFiles` struct over a directory, so the actor and the static `removeOwner` share them. Keep `ArtifactStore.lockURL(in:)`.
  - `removeOwner`: under the owner's lock, load its index (missing store: return). If `keptDirectory` is set and some artifacts are Kept: under the kept store's lock, copy each needed blob into the kept `blobs/` (skip ones present), merge per the Global Constraints, save the kept index, write `origin.json` with `PersistenceStore`. Then delete the owner's `index.json`, `blobs/` and `index.lock`, and remove the owner directory and its ancestors while empty, stopping at `ownersRoot`.
  - `setKept`: under the lock, set the flag and save; unknown path throws `.notFound("no artifact at <path>")`.
- [ ] **Step 4:** Run the tests. Expected: pass. Run `swiftformat` lint on the touched files.
- [ ] **Step 5: Commit** as `feat(artifacts): keep artifacts and move them aside when their owner goes`.

### Task 2: Scopes, host API and the deletion hooks

**Files:**
- Create: `Packages/AlasCore/Sources/AlasFeatures/Artifacts/ArtifactScope.swift`
- Modify: `Packages/AlasCore/Sources/AlasFeatures/Artifacts/ArtifactLibrary.swift`
- Modify: `Packages/AlasCore/Sources/AlasHostCore/Core/AlasHost+Artifacts.swift`, `AlasCoreContext.swift`, `AlasCoreContext+WorktreeRemoval.swift`
- Modify: `Packages/AlasCore/Sources/AlasFeatures/Workspace/WorkspaceCheckoutCoordinator.swift` (a `checkoutForgotten` callback)
- Modify: `Alas/Sources/App/AppState.swift` (`cleanupDeletedWorkspaceMemberRuntime`)
- Test: `ArtifactTests.swift` (new suites `ArtifactScopeTests`, `ArtifactsAPIKeepTests`)

**Interfaces:**
```swift
public enum ArtifactScope: Hashable, Sendable {
    case project(String)      // primary Project id
    case workspace(UUID)
    case checkout(UUID)       // a checkout with no Workspace
    public var directoryName: String   // "project-<id>", "workspace-<uuid>", "checkout-<uuid>" (lowercased)
    public static func of(project: ProjectConfig) -> ArtifactScope        // linkedProjectId ?? id
    public static func of(checkout: WorkspaceCheckout) -> ArtifactScope   // workspaceID ?? checkout id
}

public struct ArtifactKeptItem: Equatable, Sendable, Identifiable {
    public enum Source: Equatable, Sendable {
        case owner(key: String, displayName: String)        // a live owner of the scope
        case removed(scope: String, origin: ArtifactOrigin) // the kept area
    }
    public let source: Source
    public let artifact: Artifact
    public var id: String     // "\(owner key)\u{0}\(path)", stable across both cases
}

extension ArtifactLibrary {
    public func setKept(path: String, kept: Bool) async throws   // store call, then reload
}

extension ArtifactsAPI {
    /// The scope of a local owner; nil for a Machine or unknown owner.
    public func scope(of owner: SessionOwnerID) -> ArtifactScope?
    /// The library of a gone owner's kept store; read-only by convention.
    public func keptLibrary(scope: String, ownerKey: String) -> ArtifactLibrary
    public func setKept(ownerKey: String, path: String, kept: Bool) async throws
    /// Deletes a kept artifact of a gone owner (Unkeep there means delete).
    public func deleteKept(scope: String, ownerKey: String, path: String) async throws
    /// Kept artifacts of every live local owner in the scope, except `excludingOwnerKey`,
    /// and of the scope's kept area. Newest publish first.
    public func keptArtifacts(in scope: ArtifactScope, excludingOwnerKey: String?) async -> [ArtifactKeptItem]
    /// Moves the owner's Kept artifacts to its scope's kept area and deletes the rest.
    /// Logs and swallows errors: the owner is already gone.
    public func removeOwner(_ owner: SessionOwnerID, scope: ArtifactScope?, displayName: String) async
}

extension AlasCoreContext {
    /// Bumped by setKept, deleteKept and removeOwner, so a visible Kept list refreshes.
    public internal(set) var artifactKeptRevision: Int   // observable
}
```

- [ ] **Step 1: Failing tests.**
  - `ArtifactScopeTests.scopes` (parameterized): a Project, a Linked Project (scope is its primary), a checkout with a Workspace, a checkout without one; plus `directoryName` values.
  - `ArtifactsAPIKeepTests.removedOwnersKeepWhatWasKept`: with `artifactsRoot` pointed at a scratch directory, publish two artifacts in owner A of scope S, Keep one, call `removeOwner(A, scope: S, displayName: "feature")`; `keptArtifacts(in: S, excludingOwnerKey: nil)` returns one item with source `.removed` and the origin's display name, and A's library lists nothing. Follow how existing AlasCore tests build an `AlasHost`/`AlasCoreContext` with a scratch environment; reuse their fixture helpers.
  - `ArtifactsAPIKeepTests.liveOwnersOfTheScopeShareTheirKeptArtifacts`: two live worktrees of one Project, one with a Kept artifact; `keptArtifacts` excluding the other owner returns it with source `.owner`; excluding its own owner returns nothing.
- [ ] **Step 2:** Run the suites. Expected: fail to compile.
- [ ] **Step 3: Implement.**
  - `ArtifactScope` in AlasFeatures (depends only on model types).
  - `keptLibrary` caches under a separate key space from owner libraries (`kept/<scope>/<owner key>`), with the store at `Paths.artifactsKeptDir`. `deleteKept` calls the kept library's `delete(path:)` and bumps the revision; when the kept store becomes empty, remove it with `ArtifactStore.removeOwner(directory:ownersRoot: <kept scope dir>, keptDirectory: nil, …)` so empty kept directories are pruned.
  - `keptArtifacts`: live owners are the local worktrees of every Project whose scope matches (`projects.projects`, `project.host == nil`) and the local checkouts whose scope matches. Read each owner's index with a one-off `ArtifactStore(directory:).artifacts()` off the main actor (no library, so no watcher per worktree). The kept area is every directory under `Paths.artifactsKeptScopeDir` that holds an `index.json` (enumerate without skipping hidden directories: worktree paths contain `.worktrees`), with its `origin.json`. Display names: the worktree's `name`, the checkout's display name.
  - `removeOwner`: resolve the directories, run `ArtifactStore.removeOwner` in `Task.detached`, then `reload()` a cached library for that key if any, and bump the revision. Machine or unknown owners and a nil scope: delete without keeping.
  - Hooks:
    - `removeWorktree` in `AlasCoreContext+WorktreeRemoval.swift`, after the removal succeeded (next to `discardRuns`): `await host-API removeOwner(.worktree(worktree.id), scope: <its project's scope>, displayName: worktree.name)`. This covers the app, the headless host and the CLI.
    - `WorkspaceCheckoutCoordinator` gains an optional `checkoutForgotten: (@Sendable (WorkspaceCheckout) async -> Void)?` init parameter, called after `forget` removed the record. `AlasCoreContext.workspaceCoordinator()` passes a closure that calls `removeOwner(.workspaceCheckout(id, location), scope: .of(checkout:), displayName: …)` for a local checkout.
    - The app's `cleanupDeletedWorkspaceMemberRuntime` calls `removeOwner(.worktree(member.id), …)` for the member worktree, in case a session ran in it directly.
- [ ] **Step 4:** Run the suites and `swiftformat` lint. Build the app (`xcodebuild … -quiet build`) because `AppState` changed.
- [ ] **Step 5: Commit** as `feat(artifacts): delete an owner's artifacts with it and keep the kept ones`.

### Task 3: The checkout root treats `.alas/artifacts` as Alas-managed

**Files:**
- Modify: `Packages/AlasCore/Sources/AlasFeatures/Workspace/WorkspaceCheckoutCoordinator.swift` (`inspectRoot`, `remoteInspectRoot`, `removeCheckoutRootArtifacts`)
- Test: the existing suite covering checkout root inspection and removal.

- [ ] **Step 1: Failing tests** (parameterized where they share setup): a root holding the manifest plus `.alas/artifacts/report.html` reports no leftovers and is removed by `removeCheckoutRootArtifacts`; `.alas/artifacts` plus `.alas/other` reports `.alas` as a leftover and keeps the root; a symlinked `.alas` is a leftover. A `.DS_Store` inside `.alas` is disposable, as at the top level.
- [ ] **Step 2:** Run. Expected: fail.
- [ ] **Step 3: Implement** one helper that classifies a top-level `.alas` entry: a real directory (not a symlink) whose entries, ignoring a regular `.DS_Store`, are exactly a real directory `artifacts`. `inspectRoot` treats it as managed. `remoteInspectRoot` gets the same rule in its shell script. `removeCheckoutRootArtifacts` deletes such an `.alas` (recursively; it is inside the checkout root, not the artifact store) before deciding whether the root is empty, and the remote removal path does the same.
- [ ] **Step 4:** Run the suite and `swiftformat` lint.
- [ ] **Step 5: Commit** as `fix(workspaces): remove a checkout's artifacts folder with the checkout`.

### Task 4: Keep and export in the artifact tab

**Files:**
- Modify: `Alas/Sources/Center/Tab.swift` (`ArtifactTabState.keptScope`)
- Modify: `Alas/Sources/Artifacts/ArtifactTabView.swift`
- Create: `Packages/AlasCore/Sources/AlasFeatures/Artifacts/ArtifactExportName.swift`
- Test: `AlasTests/TabsManagerTests.swift` (decode case), `ArtifactTests.swift` (`ArtifactExportNameTests`)

**Interfaces:**
```swift
struct ArtifactTabState {
    var keptScope: String?   // non-nil: a gone owner's kept store; decodes as nil when absent
    // id: "artifact:<owner key>:<path>", or "artifact:kept:<scope>:<owner key>:<path>"
    init(ownerKey: String, path: String, title: String, version: Int?, showsWorkingCopy: Bool = false, keptScope: String? = nil)
}

public enum ArtifactExportName {
    /// "status.html" for the working copy, "status-v3.html" for a Version; keeps a dotless name.
    public static func fileName(path: String, version: Int?) -> String
}
```

- [ ] **Step 1: Failing tests.** `ArtifactExportNameTests.fileNames` (parameterized: `status.html`/nil, `status.html`/3, `reports/q3.md`/1 gives `q3-v1.md`, `Makefile`/2 gives `Makefile-v2`). A `TabsManagerTests` case: a saved artifact tab without `keptScope` decodes with nil and keeps its old id, and a kept tab's id differs from a live tab's with the same owner key and path.
- [ ] **Step 2:** Run. Expected: fail.
- [ ] **Step 3: Implement.**
  - `ArtifactTabView` picks `host.artifacts.keptLibrary(scope:ownerKey:)` when `keptScope` is set. A kept tab never resolves a folder owner (no monitor, no working copy), even when a live owner has the same key.
  - Header, after the Source toggle:
    - **Keep** for a published artifact of a live owner: a toggle button (`pin`/`pin.fill` icon, label "Keep"/"Kept") calling `host.artifacts.setKept`. Errors show in an alert.
    - For a kept tab: a "Kept" button whose confirmation ("Remove <title> from Kept? Its versions are deleted.") calls `deleteKept`; the tab then shows its unavailable state.
    - **Export menu** (`square.and.arrow.up`), acting on the loaded bytes (`content`): "Save a Copy…" (`NSSavePanel`, name from `ArtifactExportName`, starting in the owner root for a live local owner, else Downloads, writing atomically), "Open in Browser" (write to `FileManager.default.temporaryDirectory/alas-artifacts/<uuid>/<name>` and `FileSystemOpen.open(url:)`), and "Copy Source" for HTML and Markdown (`Clipboard.copy`). Disabled while nothing is loaded.
- [ ] **Step 4:** Run `TabsManagerTests`, the package suite and `swiftformat` lint.
- [ ] **Step 5: Commit** as `feat(artifacts): keep, save, open and copy from the artifact tab`.

### Task 5: The rail's Keep action and Kept section

**Files:**
- Modify: `Packages/AlasCore/Sources/AlasFeatures/Artifacts/ArtifactRailModel.swift`
- Modify: `Alas/Sources/Artifacts/ArtifactsRailView.swift`
- Test: `ArtifactTests.swift` (`ArtifactRailModelTests`)

**Interfaces:**
```swift
public struct ArtifactRailRow { public let isKept: Bool }   // published rows only; false otherwise

public struct ArtifactRailModel {
    public let kept: [ArtifactKeptItem]   // as given; the current owner is already excluded
    public var isEmpty: Bool              // also counts kept
    public static func make(artifacts:folder:workingCopies:kept:) -> ArtifactRailModel
}
```

- [ ] **Step 1: Failing tests.** Extend `railRows` with a Kept published artifact (`isKept == true`) and a case where only `kept` is non-empty (`isEmpty == false`).
- [ ] **Step 2:** Run. Expected: fail.
- [ ] **Step 3: Implement.**
  - Published rows show a pin mark when Kept. Their menu gets "Keep"/"Remove from Kept" (calls `setKept`).
  - A **Kept** section after Unpublished, with a `RunScopeHeader` and rows showing title, kind, latest version, and the origin: the owner's display name, or "<name> · deleted" for a removed owner. Clicking opens the tab: a live owner as `ArtifactTabState(ownerKey: <that key>, …)` in the current owner's tabs, a removed owner with `keptScope`. The menu has "Remove from Kept": `setKept(false)` for a live owner, and for a removed owner a confirmation then `deleteKept`.
  - The Kept list loads with `.task(id:)` keyed on the scope, the current library's `artifacts` and `artifactKeptRevision`, calling `keptArtifacts(in:excludingOwnerKey: owner.ownerKey)`.
  - Row ids carry the section, as Published and Unpublished do.
- [ ] **Step 4:** Run the package suite and build the app; `swiftformat` lint.
- [ ] **Step 5: Commit** as `feat(artifacts): keep artifacts from the rail and list the kept ones`.

### Task 6: Docs

- [ ] **Step 1:**
  - `CHANGELOG.md` under `## [Unreleased]` `### ✨ Features`: one entry for Keep (rail and tab, outlives the worktree or checkout, Kept section of the Project or Workspace), deletion with the owner, and the export menu.
  - `docs/manual-test.md` Artifacts: steps for Keep, deleting a worktree with a Kept and an unkept artifact, opening the Kept one afterwards, removing it from Kept, forgetting a checkout whose root holds only `.alas/artifacts`, and the three export actions.
  - Spec: in Keep, the kept area layout and the merge rule; the Former Workspace scope falls back to the checkout; member worktrees deleted through a checkout are cleaned by the app only.
- [ ] **Step 2: Commit** as `docs(artifacts): document keep and export`.

### Task 7: Live check

- [ ] In the macOS VM with a Debug build, folder project `~/demo` plus a git repo with a linked worktree: Keep an artifact in the linked worktree, delete the worktree, confirm it is listed under Kept in the main worktree's rail and opens; remove it from Kept. Save a copy, Open in Browser and Copy Source from a tab.
