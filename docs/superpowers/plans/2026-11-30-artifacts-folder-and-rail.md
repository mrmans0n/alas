# Artifacts, slice 2: folder watcher, Working copy and the rail Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Every file in a local owner's Artifacts Folder shows up in a new right-rail Artifacts tab without any tool call, the artifact tab can show the file as it is on disk, and the user can publish or delete from the rail.

**Architecture:** A pure folder scan and a working-copy comparison live in AlasFeatures next to the slice 1 store. `ArtifactLibrary` gains the folder's entries and a refresh driven by a `WorktreeWatcher` on the owner root that the app starts while an artifact surface is visible. A pure `ArtifactRailModel` turns the library into Published and Unpublished rows; the SwiftUI rail and the tab only draw it.

**Tech Stack:** Swift 6 package (AlasCore), Swift 5.9 app, SwiftUI/AppKit, Swift Testing, xcodegen.

**Spec:** `docs/superpowers/specs/2026-11-30-artifacts-design.md`, slice 2 of its "Slices" section: "The folder watcher, Working copy in the tab, the right-rail list, and Publish and Delete from it." Slice 1 (`docs/superpowers/plans/2026-11-30-artifacts-local-store-and-tab.md`, PR #2847) must be merged first; this plan builds on its types.

## Global Constraints

- **Branch.** `nacho/artifacts-folder-rail`, from `main` after #2847 merged. Commit this plan there with `git add -f` (`docs/superpowers` is gitignored and tracked by force).
- **Scope.** Local owners only, as in slice 1: the rail tab is not offered for a Machine worktree, a peer worktree or a Machine Workspace Checkout. Not in this slice: Keep and the Kept section, deleting artifacts with their owner, export, Machines, phones.
- **Listing.** At most 500 files per folder, most recently modified first. The rail says when it is cut. Entries whose name or any parent folder name starts with `.` are skipped, and so are symlinks and anything that is not a regular file.
- **Working copy.** Read through `ArtifactPathPolicy.resolve` (same containment and symlink rules as publishing) and bounded by `ArtifactLimits().maxVersionBytes`. A published file is re-hashed only when its size or modification time changed since the last comparison.
- **Delete.** Asks first. Removes the Artifact's Versions from the store and moves its file to the Trash (`FileManager.trashItem`), so a mistaken delete is recoverable from Finder. For an Unpublished file it only moves the file.
- **User publish** is the same store call as the agent's with `sessionId: nil`. It adds no transcript card.
- **Package rules.** AlasCore must not import SwiftUI, AppKit or WebKit. Anything the app uses from the package is `public`. Hash with `WorktreeFileVersion.contentHash(of:)`.
- **Tests.** Swift Testing, pure logic and state only, no view tests. `@Test(arguments:)` for variants. Package tests extend `Packages/AlasCore/Tests/AlasCoreTests/ArtifactTests.swift`. App tests extend the suite of the type under test.
- **New app files** need `xcodegen`; commit `Alas.xcodeproj/project.pbxproj` with them. `xcodegen` reorders some copy phases between runs: before committing, `git diff main -- Alas.xcodeproj/project.pbxproj` must show only the new files; rerun `xcodegen` until it does.
- **Strings** in English. Conventional Commits. No agent attribution.
- **Local checks.**
  - Package: `swift test --package-path Packages/AlasCore --filter <Suite>`.
  - App: `xcodebuild -project Alas.xcodeproj -scheme Alas -destination 'platform=macOS' -skipPackagePluginValidation -skipMacroValidation -only-testing AlasTests/<Suite> test`.
  - Read the `Test run with N tests` line; a suite name that matches nothing reports success.

## Review Focus

1. **An agent rewrites a 10 MB file every few hundred milliseconds.** The debounced refresh must not hash it on every event, and must never read more than the version limit. Pinned in Task 2 (`unchangedStatsSkipTheHash`) and Task 2's bounded read.
2. **The folder does not exist yet, or is deleted while the rail is open.** The rail shows its empty state and picks the folder up when an agent creates it, without restarting anything. Pinned in Task 1 (`aMissingFolderScansEmpty`); the watcher watches the owner root, not the folder, so creation is seen (Task 4).
3. **A published artifact's file is deleted from disk.** It stays under Published with its Versions, without an "edited" mark and without a Working copy entry. Pinned in Task 3 (`railRows`, the missing-file case).
4. **A symlink or a hidden file appears in the folder.** Neither is listed, so the user cannot publish what the agent could not. Pinned in Task 1 (`skipsWhatCannotBePublished`).
5. **Delete while the artifact's tab is open.** The tab shows "Artifact unavailable" instead of stale content or a crash. Covered by the library emptying the entry (Task 2, `deleteRemovesVersionsAndUnusedBlobs`) and the tab's existing unavailable state; checked by hand in Task 7.

---

### Task 1: Folder scan (pure)

**Files:**
- Create: `Packages/AlasCore/Sources/AlasFeatures/Artifacts/ArtifactFolderScan.swift`
- Test: `Packages/AlasCore/Tests/AlasCoreTests/ArtifactTests.swift`, new suite `ArtifactFolderScanTests`

**Interfaces:**
- Consumes: `ArtifactKind.of(path:)` (slice 1).
- Produces:
  ```swift
  public struct ArtifactFolderEntry: Equatable, Sendable, Identifiable {
      public let path: String            // relative to the folder, as the volume spells it
      public let kind: ArtifactKind
      public let byteSize: Int
      public let modifiedAt: Date
      public var id: String { path }
      public init(path: String, kind: ArtifactKind, byteSize: Int, modifiedAt: Date)
  }

  public struct ArtifactFolderListing: Equatable, Sendable {
      public let entries: [ArtifactFolderEntry]   // newest first
      /// True when the folder held more than `limit` files.
      public let isTruncated: Bool
      public static let empty: ArtifactFolderListing
      public init(entries: [ArtifactFolderEntry], isTruncated: Bool)
  }

  public enum ArtifactFolderScan {
      public static let limit = 500
      /// Never throws: a missing or unreadable folder is an empty listing.
      public static func scan(folder: URL, limit: Int = limit, fileManager: FileManager = .default) -> ArtifactFolderListing
  }
  ```

- [ ] **Step 1: Write the failing tests** in `ArtifactFolderScanTests`, each on a fresh temp folder removed in a `defer`. Set modification times with `FileManager.setAttributes([.modificationDate: …], ofItemAtPath:)` so ordering is deterministic.
  - **`listsVisibleFilesNewestFirst`**: `a.html` (t=1), `reports/q3.md` (t=3), `img.png` (t=2) give paths `["reports/q3.md", "img.png", "a.html"]`, kinds `.markdown, .image, .html`, the right byte sizes, and `isTruncated == false`.
  - **`skipsWhatCannotBePublished`** (parameterized over a name to create): `.hidden.html`, `.cache/a.html`, `link.html` (symlink to `a.html` inside the folder), `dir-link` (symlink to a directory outside holding `x.html`), and an empty directory `empty/`. With `a.html` also present, each case lists only `a.html`.
  - **`cutsAtTheLimitAndSaysSo`**: with `limit: 2` and three files, the two newest are listed and `isTruncated == true`.
  - **`aMissingFolderScansEmpty`**: a folder URL that does not exist gives `.empty`.
- [ ] **Step 2:** Run `swift test --package-path Packages/AlasCore --filter ArtifactFolderScan`. Expected: it fails to compile.
- [ ] **Step 3: Implement.** Use `fileManager.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey], options: [.skipsHiddenFiles, .skipsPackageDescendants])`. `.skipsHiddenFiles` skips dot entries and does not descend into dot folders. The enumerator does not follow directory symlinks; skip any URL whose `isSymbolicLink` is true and anything whose `isRegularFile` is false. Build the relative path from `folder.resolvingSymlinksInPath().path` and the item's resolved path (the same spelling `ArtifactPathPolicy.resolve` returns). Sort by `modifiedAt` descending, then by path, and cut at `limit`.
- [ ] **Step 4:** Run the tests. Expected: they pass.
- [ ] **Step 5: Commit** as `feat(artifacts): list the files in an artifacts folder`.

### Task 2: Working copies, delete, and the library's folder state

**Files:**
- Create: `Packages/AlasCore/Sources/AlasFeatures/Artifacts/ArtifactWorkingCopies.swift`
- Modify: `Packages/AlasCore/Sources/AlasFeatures/Artifacts/ArtifactStore.swift` (add `delete(path:)`)
- Modify: `Packages/AlasCore/Sources/AlasFeatures/Artifacts/ArtifactLibrary.swift`
- Test: `ArtifactTests.swift`, suites `ArtifactWorkingCopiesTests` and `ArtifactStoreTests` (extend)

**Interfaces:**
- Consumes: `ArtifactFolderScan`, `ArtifactFolderListing` (Task 1); `ArtifactStore`, `Artifact`, `ArtifactPathPolicy`, `ArtifactLimits` (slice 1).
- Produces:
  ```swift
  public enum ArtifactWorkingCopyState: Equatable, Sendable {
      case missing        // no file in the folder
      case same           // the file's bytes are the latest Version's
      case edited         // the file differs from the latest Version
      case unreadable     // too large, or could not be read
  }

  /// Compares working copies with their latest Version, re-hashing a file
  /// only when its size or modification time changed.
  public struct ArtifactWorkingCopies: Sendable {
      public init(hash: @escaping @Sendable (URL, Int) -> String? = ArtifactWorkingCopies.boundedHash)
      /// Nil when the file is larger than `limit` or unreadable.
      public static func boundedHash(_ file: URL, limit: Int) -> String?
      public mutating func state(of artifact: Artifact, entry: ArtifactFolderEntry?, folder: URL,
                                 limit: Int) -> ArtifactWorkingCopyState
  }

  // ArtifactStore
  /// Removes the Artifact and every blob no other Version names. Throws `ArtifactPublishError.notFound` for an unknown path.
  public func delete(path: String) throws

  // ArtifactLibrary
  public private(set) var folder: ArtifactFolderListing          // `.empty` until the first refresh
  public private(set) var workingCopyStates: [String: ArtifactWorkingCopyState]   // by published path
  /// Goes up when a refresh finds the listing or a working copy changed; an open Working copy reloads on it.
  public private(set) var folderRevision: Int
  /// The owner's Artifacts Folder; nil until the app attaches one.
  public private(set) var folderURL: URL?
  public func attachFolder(_ folder: URL)                         // sets folderURL, then refreshes
  /// Scans the folder and compares working copies off the main actor, then publishes the result.
  public func refreshFolder() async
  public func delete(path: String) async throws                  // store delete, then reload artifacts
  /// The file as it is on disk, through `ArtifactPathPolicy` and bounded by the version limit.
  public func workingCopyData(path: String) async throws -> Data
  ```

- [ ] **Step 1: Write the failing tests.**
  - `ArtifactWorkingCopiesTests`:
    - **`workingCopyState`** (parameterized): with an Artifact whose latest Version hashes "one", a file holding "one" is `.same`; "two" is `.edited`; no entry is `.missing`; with `limit: 2` and "three" it is `.unreadable`.
    - **`unchangedStatsSkipTheHash`**: with a counting `hash` closure, two `state` calls for the same entry (same size and mtime) hash once; after rewriting the file and passing an entry with a new `modifiedAt`, it hashes again.
  - `ArtifactStoreTests`:
    - **`deleteRemovesVersionsAndUnusedBlobs`**: publish `a.html` twice and `b.html` once with `a.html`'s second content. `delete(path: "a.html")` leaves `artifacts()` with only `b.html`, keeps the blob `b.html` shares, removes `a.html`'s other blob, and a second `delete(path: "a.html")` throws code `not_found`.
  - Library (same file, suite `ArtifactLibraryTests`, `@MainActor`):
    - **`refreshListsTheFolderAndMarksEditedCopies`**: with a store on a temp directory and a folder holding `a.html`, publish `a.html` through the library, `attachFolder`, then rewrite `a.html` and `await refreshFolder()`. `folder.entries.map(\.path) == ["a.html"]` and `workingCopyStates["a.html"] == .edited`.
    - **`workingCopyDataRefusesWhatPublishingRefuses`**: `workingCopyData(path: "../x")` throws `outside_artifacts_folder`; a symlink throws `symlink`.
- [ ] **Step 2:** Run `swift test --package-path Packages/AlasCore --filter Artifact`. Expected: it fails to compile.
- [ ] **Step 3: Implement `ArtifactWorkingCopies`.** Keep `[String: (size: Int, modifiedAt: Date, hash: String?)]` keyed by path. `state`: no entry is `.missing`; an entry whose size is over `limit` is `.unreadable`; a cached record with the same size and date reuses its hash; otherwise call `hash(folder.appendingPathComponent(entry.path), limit)`. Nil is `.unreadable`; equal to `artifact.latest.sha256` is `.same`; else `.edited`. `boundedHash` reads with `FileHandle.read(upToCount: limit + 1)` and returns nil past the limit, like `ArtifactStore.readBounded`.
- [ ] **Step 4: Implement `ArtifactStore.delete`.** Load the index (same strict `loadIndex`), throw `.notFound("no artifact at <path>")` when absent, remove it, save, then `removeUnreferencedBlobs`. Wrap other errors as `.storeFailed`, like `artifacts()` does.
- [ ] **Step 5: Implement the library additions.** `refreshFolder` captures `folderURL`, the current `artifacts` and a copy of a private `workingCopies: ArtifactWorkingCopies`, runs the scan and the comparisons in `Task.detached`, then assigns `folder`, `workingCopyStates` and the updated `workingCopies` on the main actor. Concurrent refreshes coalesce: if one is running, set a `needsAnotherRefresh` flag and run once more when it ends, so a burst of events never stacks scans. After `publish` and `delete`, call `refreshFolder()` so the rows move between sections at once. `workingCopyData` resolves the path with `ArtifactPathPolicy.resolve(path, folder:)` and reads bounded, throwing `.tooLarge` past the limit.
- [ ] **Step 6:** Run the tests. Expected: they pass.
- [ ] **Step 7: Commit** as `feat(artifacts): follow the artifacts folder in the library`.

### Task 3: Rail rows (pure)

**Files:**
- Create: `Packages/AlasCore/Sources/AlasFeatures/Artifacts/ArtifactRailModel.swift`
- Test: `ArtifactTests.swift`, suite `ArtifactRailModelTests`

**Interfaces:**
- Consumes: `Artifact` (slice 1), `ArtifactFolderListing`, `ArtifactWorkingCopyState` (Tasks 1, 2).
- Produces:
  ```swift
  public struct ArtifactRailRow: Equatable, Sendable, Identifiable {
      public enum Status: Equatable, Sendable {
          case published(latest: Int, publishedAt: Date, edited: Bool, fileMissing: Bool)
          case unpublished(byteSize: Int, modifiedAt: Date)
      }
      public let path: String
      public let title: String          // the Artifact's title, or the file name when Unpublished
      public let kind: ArtifactKind
      public let status: Status
      public var id: String { path }
  }

  public struct ArtifactRailModel: Equatable, Sendable {
      public let published: [ArtifactRailRow]     // newest publish first
      public let unpublished: [ArtifactRailRow]   // newest modification first
      public let isTruncated: Bool
      public var isEmpty: Bool { get }
      public static func make(artifacts: [Artifact], folder: ArtifactFolderListing,
                              workingCopies: [String: ArtifactWorkingCopyState]) -> ArtifactRailModel
  }
  ```

- [ ] **Step 1: Write the failing test** **`railRows`** (parameterized), each case a set of artifacts, folder entries and states, and the expected rows:
  - a published `a.html` whose file is listed and `.same`: one Published row, `edited: false, fileMissing: false`, nothing Unpublished;
  - the same with `.edited`: `edited: true`;
  - a published `a.html` with no entry (`.missing`): `fileMissing: true, edited: false`;
  - an entry `notes.md` with no Artifact: one Unpublished row titled `notes.md` with its size and date;
  - both, plus `isTruncated` passed through.
- [ ] **Step 2:** Run `swift test --package-path Packages/AlasCore --filter ArtifactRailModel`. Expected: it fails to compile.
- [ ] **Step 3: Implement `make`.** Published rows come from `artifacts` in their order (the store already sorts newest publish first). Unpublished rows are the folder entries whose path has no Artifact, in listing order. A missing state counts as `.missing`.
- [ ] **Step 4:** Run the test. Expected: it passes.
- [ ] **Step 5: Commit** as `feat(artifacts): lay out the artifacts rail`.

### Task 4: Who owns the rail, and the folder monitor

**Files:**
- Create: `Alas/Sources/Artifacts/ArtifactFolderMonitor.swift`
- Create: `Alas/Sources/Artifacts/AppState+Artifacts.swift`
- Test: `AlasTests/ArtifactFolderOwnerTests.swift` (new type, new file)

**Interfaces:**
- Consumes: `ArtifactLibrary.attachFolder`, `refreshFolder` (Task 2); `ArtifactPathPolicy.folder(ownerRoot:)`, `host.artifacts.library(forOwnerKey:)` (slice 1); `WorktreeWatcher` (AlasPlatform).
- Produces:
  ```swift
  /// The Session Owner whose artifacts a worktree's right pane shows, and its root.
  struct ArtifactFolderOwner: Equatable {
      let owner: SessionOwnerID
      let root: URL
      var ownerKey: String { owner.storageKey }
      var folder: URL { ArtifactPathPolicy.folder(ownerRoot: root) }
      /// Nil for owners slice 2 does not serve: a worktree on a Machine, or a checkout that is not local.
      static func resolve(worktree: Worktree, projectHost: String?, checkout: WorkspaceCheckout?) -> ArtifactFolderOwner?
  }

  /// One watcher per owner, shared by every visible artifact surface.
  @MainActor final class ArtifactFolderMonitor {
      init(library: ArtifactLibrary, root: URL)
      func retain()     // first retain attaches the folder, refreshes, starts the watcher
      func release()    // last release stops the watcher
  }

  extension AppState {
      func artifactFolderOwner(for worktree: Worktree) -> ArtifactFolderOwner?
      func artifactFolderMonitor(for owner: ArtifactFolderOwner) -> ArtifactFolderMonitor
  }
  ```

- [ ] **Step 1: Write the failing test** **`resolvesTheOwnerTheTranscriptUses`** (parameterized) in the new suite:
  - a worktree with `projectHost: nil` and no checkout gives `.worktree(worktree.id)` with root `worktree.path`;
  - a worktree with `projectHost: "devbox"` gives nil;
  - a local checkout gives `.workspaceCheckout(checkout.id, .local)` with root `checkout.rootPath`, whatever member worktree is focused;
  - an SSH checkout gives nil.
  Build the `WorkspaceCheckout` the way the existing workspace tests do (search `AlasTests/Workspace` for a fixture helper and reuse it).
- [ ] **Step 2:** Run `-only-testing AlasTests/ArtifactFolderOwnerTests`. Expected: it fails to compile.
- [ ] **Step 3: Implement `resolve`.** A checkout wins over the worktree, because shared sessions of a checkout publish into the checkout's store: `ACPTabView` resolves `owner ?? .worktree(worktree.id)` the same way.
- [ ] **Step 4: Implement the monitor.** It owns `WorktreeWatcher(path: root, watchesGitDir: false)`. It watches the owner root rather than the folder, so it sees `.alas/artifacts` being created. Its `onChange` calls `Task { await library.refreshFolder() }`; the library coalesces bursts. `retain` counts up and on the first call runs `library.attachFolder(ArtifactPathPolicy.folder(ownerRoot: root))` and `watcher.start()`; `release` counts down and stops at zero.
- [ ] **Step 5: Implement the `AppState` extension.** `artifactFolderOwner(for:)` passes the worktree's project `host` (`projectsManager.projects.first { $0.id == worktree.projectId }?.host`) and `selectedWorkspaceCheckout` to `resolve`. Keep monitors in an `@ObservationIgnored` dictionary keyed by `ownerKey`, created on first use with `host.artifacts.library(forOwnerKey:)`.
- [ ] **Step 6:** Run `xcodegen`, then the test. Expected: it passes.
- [ ] **Step 7: Commit** as `feat(artifacts): watch an owner's artifacts folder while it is shown`.

### Task 5: Working copy in the artifact tab

**Files:**
- Modify: `Alas/Sources/Center/Tab.swift` (`ArtifactTabState`)
- Modify: `Alas/Sources/Center/TabsManager.swift` (`setArtifactVersion`)
- Modify: `Alas/Sources/Artifacts/ArtifactTabView.swift`
- Test: `AlasTests/TabsManagerTests.swift`

**Interfaces:**
- Consumes: `ArtifactLibrary.workingCopyData`, `folder`, `folderRevision` (Task 2); `artifactFolderMonitor(for:)` (Task 4).
- Produces:
  ```swift
  struct ArtifactTabState {
      // existing: id, ownerKey, path, title, version
      /// True while the tab shows the file on disk instead of a Version.
      var showsWorkingCopy: Bool          // decodes as false when absent
      init(ownerKey: String, path: String, title: String, version: Int?, showsWorkingCopy: Bool = false)
  }
  // TabsManager, replacing setArtifactVersion
  func setArtifactSelection(ownerKey: String, tabId: TabID, version: Int?, showsWorkingCopy: Bool)
  ```

- [ ] **Step 1: Write the failing tests** in `TabsManagerTests`:
  - **`anArtifactTabSavedBeforeWorkingCopiesStillDecodes`**: the JSON of an `.artifact` tab written without `showsWorkingCopy` decodes with it false and its `version` intact.
  - Extend `openingAnArtifactAgainFocusesItsTabAtTheRequestedVersion`: opening the same path with `showsWorkingCopy: true` replaces the stored state with it.
- [ ] **Step 2:** Run `-only-testing AlasTests/TabsManagerTests`. Expected: it fails.
- [ ] **Step 3: Extend the state.** Add the field with a custom `init(from:)` that uses `decodeIfPresent(…) ?? false` and keeps the synthesized keys for the rest. Rename `setArtifactVersion` to `setArtifactSelection` and update its one caller.
- [ ] **Step 4: Extend the tab.**
  - The tab retains the owner's monitor while it is visible (resolve `ArtifactFolderOwner` from the tab's `ownerKey` by matching `state.artifactFolderOwner(for:)` of the selected worktree; when it does not match, show the Versions without a Working copy entry).
  - The picker's tags become a private `enum Selection: Hashable { case workingCopy, latest, version(Int) }`. "Working copy" comes first and is offered only while the file exists: `library.workingCopyStates[path]` is not `.missing` for a published path (the library stats published files the listing cut off), or `library.folder` lists an unpublished one.
  - An Unpublished path (no Artifact in the library) shows only the working copy: the header title is the file name and the picker is hidden.
  - Working copy content loads with `library.workingCopyData(path:)` in a `.task` keyed on the path and `library.folderRevision`, with the same `Task.isCancelled` guards as the Version load. Kind comes from `ArtifactKind.of(path:)`. A load error shows its `message` in the unavailable view.
  - When the file disappears while Working copy is shown, fall back to Latest, or to "Artifact unavailable" when there is no Version.
- [ ] **Step 5:** Run the tests and the app build. Expected: they pass.
- [ ] **Step 6: Commit** as `feat(artifacts): show an artifact's working copy in its tab`.

### Task 6: The Artifacts rail tab

**Files:**
- Modify: `Alas/Sources/Right/RightPaneState.swift` (`RightPaneTab`)
- Modify: `Alas/Sources/Right/RightPaneView.swift` (`tabContent` and the `tabs` it passes to the rail)
- Modify: `Alas/Sources/Right/RightPaneRail.swift`, `RightPaneRailModel.swift`, `RightPaneToolbarModel.swift`, `RightPaneLoadingSkeletonView.swift`
- Create: `Alas/Sources/Artifacts/ArtifactsRailView.swift`
- Test: `AlasTests/RightPaneTabTests.swift`

**Interfaces:**
- Consumes: `ArtifactRailModel` (Task 3); `ArtifactFolderOwner`, `artifactFolderMonitor(for:)` (Task 4); `ArtifactTabState(…, showsWorkingCopy:)` (Task 5); `ArtifactLibrary.publish`, `delete` (slice 1, Task 2); `TabsManager.openOrFocusArtifact` (slice 1); `RunScopeHeader`, `.rightPaneCardChrome(accent:isHovering:)`, `.toolbarControlSurface(isLit:)`, `FileSystemOpen.reveal(url:)`.
- Produces:
  ```swift
  enum RightPaneTab: String { case changes, files, artifacts, agent, run, schedules, device }
  static func available(isFolder: Bool = false, devices: Bool = false, artifacts: Bool = false) -> [RightPaneTab]
  struct ArtifactsRailView: View { let state: AppState; let worktree: Worktree }
  ```

- [ ] **Step 1: Extend the failing test.** In `availableTabsFollowFolderAndDevices`, add the `artifacts` argument: with `artifacts: true`, `.artifacts` sits right after `.files` (`[.changes, .files, .artifacts, .agent, .run, .schedules]`, and `[.files, .artifacts, .agent, .run, .schedules]` for a folder); with `false` the lists stay as they are. `peerAvailable` is unchanged and its test stays.
- [ ] **Step 2:** Run `-only-testing AlasTests/RightPaneTabTests`. Expected: it fails to compile.
- [ ] **Step 3: Add the case.** The compiler lists the seven exhaustive switches:
  - `RightPaneRail.label`: "Artifacts"; `icon`: `"doc.richtext"` (`Icon` falls back to the SF Symbol name).
  - `RightPaneRailModel.badge`: `.none`.
  - `RightPaneToolbarModel.leading`: "Artifacts"; `trailing`: `.none`.
  - `RightPaneLoadingSkeletonView`: `RunSkeletonView().accessibilityLabel("Loading artifacts")`.
  - `RightPaneView.tabContent`: `case .artifacts: ArtifactsRailView(state: state, worktree: worktree)`. Add `.artifacts` to the condition that skips the snapshot wait (`rps.activeTab == .agent || … == .device`), since the rail does not read git state.
  - Where `RightPaneView` builds its `tabs`, pass `artifacts: state.artifactFolderOwner(for: worktree) != nil`.
- [ ] **Step 4: Build `ArtifactsRailView`.**
  - Resolve `state.artifactFolderOwner(for: worktree)`; the library is `state.host.artifacts.library(forOwnerKey: owner.ownerKey)`. `.onAppear` retains the owner's monitor and `.onDisappear` releases it. Key the view with `.id(owner.ownerKey)` so a focus change between worktrees swaps monitors.
  - Content is `ArtifactRailModel.make(artifacts: library.artifacts, folder: library.folder, workingCopies: library.workingCopyStates)` in a `ScrollView`, with one `RunScopeHeader(title:count:)` per non-empty section, "Published" then "Unpublished".
  - **Published row:** the kind's icon (as `ACPArtifactCard` picks it), the title, and under it in `fg-muted`: kind name, `v<N>`, and `publishedAt` as `Text(date, style: .relative)`. An edited copy adds "· Edited" in the theme's `warn` colour; a missing file adds "· File deleted" in `fg-faint`. Tapping the row opens the tab on Latest: `openOrFocusArtifact(owner:state: ArtifactTabState(ownerKey:path:title:version: nil))`.
  - **Unpublished row:** the file name, its size (`ByteCountFormatter`, `.file`) and modification time, and a `Publish` button. Tapping the row opens the tab on its working copy (`showsWorkingCopy: true`, Task 5). Publish calls `library.publish(relativePath:file: owner.folder.appendingPathComponent(path), title: nil, note: nil, sessionId: nil)`.
  - **Row menu** (the `…` menu of `RunRowView`): "Reveal in Finder" (`FileSystemOpen.reveal`, hidden when the file is missing) and "Delete…", destructive. Delete asks with `.confirmationDialog` as `SchedulesTabView` does. Published: title "Delete <title>?", message "Its <N> versions are removed from Alas and the file goes to the Trash.", which runs `library.delete(path:)` then `FileManager.default.trashItem` on the file when it exists. Unpublished: "Move <name> to the Trash?" and only the trash call.
  - A failed publish or delete shows an `.alert` with the error's `message` (`ArtifactPublishError`) or `localizedDescription`.
  - `isTruncated` adds a footnote under Unpublished: "Showing the 500 most recently changed files."
  - Empty state (`model.isEmpty`): `ContentUnavailableView("No artifacts yet", systemImage: "doc.richtext", description: Text("Files an agent writes to .alas/artifacts show up here."))`.
- [ ] **Step 5:** Run `xcodegen`, the test, and the app build. Expected: they pass.
- [ ] **Step 6: Commit** as `feat(artifacts): list an owner's artifacts in the right rail`.

### Task 7: Docs and a live check

**Files:**
- Modify: `CHANGELOG.md` (extend the Artifacts line under `## [Unreleased]`, or add one if #2847's release already shipped)
- Modify: `docs/manual-test.md` (Artifacts section)
- Modify: `docs/superpowers/specs/2026-11-30-artifacts-design.md` (Right rail section: Delete moves the file to the Trash; the rail tab is local-only until slice 4)

- [ ] **Step 1: Docs.** Changelog: the Artifacts rail lists published and unpublished files, and can publish, reveal and delete them; the artifact tab can show the working copy. Manual test: the checks of Step 2.
- [ ] **Step 2: Check in a running Debug build** in the worktree's macOS VM, using the scripted agent from slice 1 (`.build/live-check/fake-acp.pl` in the slice 1 worktree; copy it over) registered under `agents.registry` in `app.json`, on a plain-folder project:
  1. Open the Artifacts rail on a project with no `.alas` folder. It shows the empty state. Ask the agent to publish: the row appears under Published without reopening the rail.
  2. `echo '# Draft' > .alas/artifacts/draft.md` in a terminal tab. Within about two seconds it appears under Unpublished. Click it: the tab shows the working copy. Edit the file: the tab follows.
  3. Click Publish on the row: it moves to Published as v1, and no transcript card appears.
  4. Edit the published `status.html` on disk: its row says "Edited", and the tab's picker offers Working copy.
  5. Delete the published artifact from the row menu, with its tab open: the tab shows "Artifact unavailable" and the file is in the Trash.
  6. A Machine worktree (if one is set up) has no Artifacts tab.
- [ ] **Step 3: Commit** as `docs(artifacts): document the artifacts rail`.
