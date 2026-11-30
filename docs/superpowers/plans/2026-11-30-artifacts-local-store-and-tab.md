# Artifacts, slice 1: local store, publish and tab Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** An agent on this Mac writes a file into `.alas/artifacts/`, calls `artifact_publish`, and the user gets a transcript card and a restorable tab that shows any published Version.

**Architecture:** A UI-free `ArtifactStore` actor in AlasCore keeps an index and content-addressed blobs per Session Owner, behind an observable `ArtifactLibrary` the views read. `artifact_publish` travels the path `visual_show` uses (Rust MCP and CLI, `AlasCLIRequest`, `AlasCLICommandRouter`, a new `host.artifacts` API), then records an `ACPMessage.artifact` row that holds a reference and no content. The tab fetches a Version's bytes from the library and draws HTML in the existing `VisualAidWebPage` sandbox.

**Tech Stack:** Swift 6 package (AlasCore) and Swift 5.9 app, SwiftUI/AppKit, WebKit, Swift Testing, Rust (`AlasCLI`), xcodegen.

**Spec:** `docs/superpowers/specs/2026-11-30-artifacts-design.md`. This plan covers slice 1 of its "Slices" section. Slices 2 to 6 get their own plans once this one lands, because they build on its types.

## Global Constraints

- **Scope.** Local owners only: a worktree of a local Project, or a Workspace Checkout whose Execution Location is this Mac. A Machine owner is refused with `unreadable`. Not in this slice: the folder watcher, Working copy in the tab, the right-rail list, Keep, deletion, export, phone viewers, SSH relay, and `ALAS_ARTIFACTS_DIR` on a Machine (its ACP launch spec and the remote terminal script drop it until slice 4; those sessions get the remote preamble, which does not mention artifacts). Also not here: treating a checkout root's `.alas/artifacts` as Alas-managed on cleanup. Until slice 3, forgetting a checkout that used artifacts lists `.alas` as a leftover and asks, which is the safe side.
- **Folder.** `<owner root>/.alas/artifacts`. Exclude pattern `.alas/artifacts/`. Env var `ALAS_ARTIFACTS_DIR`.
- **Limits.** 16 MiB (`16 * 1024 * 1024`) per Version. Newest 20 Versions kept. Title at most 120 Unicode scalars. Note at most 500 Unicode scalars (Rust's `chars().count()`). Title derivation reads the first 64 KiB.
- **Error codes,** exactly: `outside_artifacts_folder`, `not_found`, `symlink`, `too_large`, `unreadable`, `store_failed`. A reply is `<code>: <message>`.
- **Storage.** `Paths.appSupportRoot/artifacts/owners/<owner.storageKey>/index.json` and `…/blobs/<sha256>`.
- **Package rules.** AlasCore must not import SwiftUI, AppKit or WebKit. `AlasRemoteKit` is Foundation, Crypto and Observation only. Anything the app uses from the package is `public`. Hash with `WorktreeFileVersion.contentHash(of:)`.
- **Tool inventory.** The order of tools in `all_tool_definitions` (Rust) and `ACPMCPPromptPreamble.builtInToolNames` (Swift) must match. `artifact_publish` goes right after `visual_show` in both.
- **Tests.** Swift Testing. Pure logic and state only, no view tests. Use `@Test(arguments:)` for variants. New package tests go in one file, `Packages/AlasCore/Tests/AlasCoreTests/ArtifactTests.swift`. App-target behavior extends the existing suite of the type under test.
- **New app files** need `xcodegen`; commit `Alas.xcodeproj/project.pbxproj` with them.
- **Strings** in English. Conventional Commits. No agent attribution anywhere.
- **Local checks.**
  - Package: `swift test --package-path Packages/AlasCore --filter <Suite>`.
  - App: `xcodebuild -project Alas.xcodeproj -scheme Alas -destination 'platform=macOS' -skipPackagePluginValidation -skipMacroValidation -only-testing AlasTests/<Suite> test`.
  - Rust: `cargo test` in `AlasCLI`.
  - Always read the `Test run with N tests` line. A suite name that matches nothing reports success.

## Review Focus

1. **A symlinked directory inside the folder that points outside it.** `ln -s ~/.ssh .alas/artifacts/keys` then publishing `keys/id_rsa` must fail with `outside_artifacts_folder`, or the file is copied into the store and later synced to a phone. Pinned in Task 1 (`refusesPathsThatLeaveTheFolder`).
2. **A damaged `index.json`.** `PersistenceStore.readIfExists` moves an unreadable file aside and returns nil, which would restart numbering at 1 over the old blobs. The store must fail with `store_failed` and leave the file where it is. Pinned in Task 2 (`aDamagedIndexFailsThePublish`).
3. **A file larger than the limit, or one that grows while it is read.** It must never be read whole into memory. Pinned in Task 2 (`oversizedFilesAreRefusedWithoutReadingThem`).
4. **Two sessions of one owner publishing the same path at once.** Versions come out numbered 1 and 2, never two 1s. Pinned in Task 2 (`concurrentPublishesNumberInOrder`).
5. **The session is a mirror, or loses its writer lease during the publish.** The Version is stored but the card is not. The agent gets `store_failed` naming the Version, and its retry (unchanged content) adds the card without a new Version. Pinned in Task 4 (`anUnchangedRepublishStillAddsTheCard`) and Task 5's error text.

---

### Task 1: Reference, kind, path policy and title (pure)

**Files:**
- Create: `Packages/AlasCore/Sources/AlasRemoteKit/Transcript/ACPArtifactReference.swift`
- Create: `Packages/AlasCore/Sources/AlasFeatures/Artifacts/ArtifactPathPolicy.swift`
- Create: `Packages/AlasCore/Sources/AlasFeatures/Artifacts/ArtifactTitle.swift`
- Test: `Packages/AlasCore/Tests/AlasCoreTests/ArtifactTests.swift` (create; `import Testing`, `import Foundation`, `@testable import AlasCore`)

**Interfaces:**
- Produces, in `AlasRemoteKit` (Foundation only):
  ```swift
  public enum ArtifactKind: String, Codable, Sendable, CaseIterable {
      case html, markdown, image, other
      /// A kind this build does not know reads back as `.other`.
      public init(from decoder: Decoder) throws
  }

  /// The transcript row for one published Version. It holds no content.
  public struct ACPArtifactReference: Codable, Equatable, Sendable, Identifiable {
      public let id: UUID
      public let path: String          // relative to the Artifacts Folder
      public let version: Int
      public let title: String
      public let kind: ArtifactKind
      public let byteSize: Int
      public let publishedAt: Date
      public let toolCallId: String?
      public init(id: UUID, path: String, version: Int, title: String, kind: ArtifactKind,
                  byteSize: Int, publishedAt: Date, toolCallId: String? = nil)
      public func withID(_ id: UUID) -> ACPArtifactReference
      /// One line for `session_read`/`session_search`: "artifact: <title> (v<N>, <path>)".
      public var transcriptSummary: String { get }
      /// What a client without the row kind shows: "Artifact: <title> (v<N>)".
      public var fallbackText: String { get }
  }
  ```
- Produces, in `AlasFeatures`:
  ```swift
  public enum ArtifactPublishError: Error, Equatable, Sendable {
      case outsideArtifactsFolder(String)        // the folder path
      case notFound(String)
      case symlink(String)
      case tooLarge(limit: Int, actual: Int)
      case unreadable(String)
      case storeFailed(String)
      public var code: String { get }            // the six spec codes
      public var message: String { get }
      public var reply: String { get }           // "<code>: <message>"
  }

  public enum ArtifactPathPolicy {
      public static func folder(ownerRoot: URL) -> URL      // ownerRoot/.alas/artifacts
      public struct Resolved: Equatable, Sendable { public let relativePath: String; public let file: URL }
      public static func resolve(_ path: String, folder: URL, fileManager: FileManager = .default)
          -> Result<Resolved, ArtifactPublishError>
  }

  extension ArtifactKind {
      public static func of(path: String) -> ArtifactKind
  }

  public enum ArtifactTitle {
      public static let maxScalars = 120
      public static let scanBytes = 64 * 1024
      public static func clamp(_ title: String) -> String
      public static func derive(from data: Data, kind: ArtifactKind, fileName: String) -> String
  }
  ```

- [ ] **Step 1: Write the failing tests** in three suites in `ArtifactTests.swift`. Each test builds its own folder under `FileManager.default.temporaryDirectory.appendingPathComponent("alas-artifacts-\(UUID().uuidString)")` and removes it in a `defer`.
  - **`ArtifactPathPolicyTests.resolvesPathsInsideTheFolder`** (parameterized): with `status.html` and `reports/q3.md` on disk, `"status.html"`, the absolute path of `status.html`, `"./status.html"` and `"reports/../status.html"` all give `relativePath == "status.html"`; `"reports/q3.md"` gives `"reports/q3.md"`.
  - **`refusesPathsThatLeaveTheFolder`** (parameterized), each is `.outsideArtifactsFolder`: `"../secret.txt"` (file exists next to the folder); the absolute path of that file; `"keys/id"` where `keys` is a symlink to a directory outside the folder that holds `id`.
  - **`refusesWhatIsNotAPlainVisibleFile`** (parameterized): a missing file is `.notFound`; a symlink `link.html` to a file inside the folder is `.symlink`; a directory is `.unreadable`; `.hidden.html` and `.cache/a.html` are `.notFound`; `""` and `"  "` are `.notFound`.
  - **`identityUsesTheSpellingOnDisk`**: skip unless the temp volume reports `volumeSupportsCaseSensitiveNamesKey == false`. With `status.html` on disk, resolving `"STATUS.html"` gives `relativePath == "status.html"`.
  - **`ArtifactKindTests.kindFromExtension`** (parameterized): `a.html`, `a.HTM` are `.html`; `a.md`, `a.markdown`, `a.mdx` are `.markdown`; `a.png`, `a.svg`, `a.HEIC` are `.image`; `a.pdf`, `a`, `a.json` are `.other`. Plus: decoding the JSON string `"slides"` as `ArtifactKind` gives `.other`.
  - **`ArtifactTitleTests.derivesATitle`** (parameterized), `(bytes, kind, fileName) -> title`:
    - `<html><head><TITLE>\n Migration &amp; status </TITLE>` as `.html` gives `Migration & status`.
    - HTML with no `<title>` gives the file name.
    - Markdown "```\n# not this\n```\n\n# Root cause\n" gives `Root cause`.
    - Markdown with only `## Sub` gives the file name.
    - A `<title>` that starts after byte 65,536 gives the file name.
    - A 300-scalar title is cut to 120 scalars.
    - `.image` and `.other` give the file name whatever the bytes are.
- [ ] **Step 2:** Run `swift test --package-path Packages/AlasCore --filter Artifact`. Expected: it fails to compile.
- [ ] **Step 3: Implement.**
  - `ArtifactKind.of(path:)`: lowercase extension; `html`, `htm` are `.html`; `md`, `markdown`, `mdx` are `.markdown`; `ImageFileType.isSupported(relativePath:)` is `.image`; else `.other`.
  - `ArtifactTitle`: decode `data.prefix(scanBytes)` with `String(decoding:as: UTF8.self)`. For HTML find `<title` with `range(of:options: .caseInsensitive)`, then the next `>`, then `</title` case-insensitively, and decode `&amp;`, `&lt;`, `&gt;`, `&quot;`, `&#39;` (`&amp;` last). For Markdown take the first line that starts with `# ` outside a fence opened by ``` or `~~~`. `clamp` collapses whitespace runs to one space and cuts to `maxScalars` scalars. An empty result falls back to `clamp(fileName)`.
  - `ArtifactPathPolicy.resolve`, in this order:
    ```swift
    public static func resolve(_ path: String, folder: URL, fileManager: FileManager = .default)
        -> Result<Resolved, ArtifactPublishError> {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.notFound("path is empty")) }
        let folderPath = folder.standardizedFileURL.path
        let candidate = (trimmed.hasPrefix("/")
            ? URL(fileURLWithPath: trimmed)
            : folder.appendingPathComponent(trimmed)).standardizedFileURL
        guard candidate.path.hasPrefix(folderPath + "/") else { return .failure(.outsideArtifactsFolder(folderPath)) }
        // `attributesOfItem` does not follow a symlink in the last component.
        guard let type = (try? fileManager.attributesOfItem(atPath: candidate.path))?[.type] as? FileAttributeType else {
            return .failure(.notFound(candidate.path))
        }
        if type == .typeSymbolicLink { return .failure(.symlink(candidate.path)) }
        guard type == .typeRegular else { return .failure(.unreadable("\(candidate.path) is not a regular file")) }
        // realpath resolves symlinked directories and returns the volume's spelling.
        guard let realFile = realPath(candidate.path), let realFolder = realPath(folderPath),
              realFile.hasPrefix(realFolder + "/")
        else { return .failure(.outsideArtifactsFolder(folderPath)) }
        let relative = String(realFile.dropFirst(realFolder.count + 1))
        guard !relative.split(separator: "/").contains(where: { $0.hasPrefix(".") }) else {
            return .failure(.notFound("\(relative): names starting with '.' are ignored"))
        }
        return .success(Resolved(relativePath: relative, file: URL(fileURLWithPath: realFile)))
    }

    private static func realPath(_ path: String) -> String? {
        guard let pointer = realpath(path, nil) else { return nil }
        defer { free(pointer) }
        return String(cString: pointer)
    }
    ```
    If `identityUsesTheSpellingOnDisk` fails because `realpath` keeps the caller's spelling, read the spelling from `URLResourceValues.canonicalPath` on Darwin instead and keep `realpath` for Linux.
  - `ArtifactPublishError.message` names the path or limit involved, for example `too_large`: "the file is 18874368 bytes; the limit is 16777216".
- [ ] **Step 4:** Run the tests. Expected: they pass, and the run line counts them.
- [ ] **Step 5: Commit** as `feat(artifacts): resolve an artifact's path, kind and title`.

### Task 2: Store, library and paths

**Files:**
- Create: `Packages/AlasCore/Sources/AlasFeatures/Artifacts/ArtifactStore.swift`
- Create: `Packages/AlasCore/Sources/AlasFeatures/Artifacts/ArtifactLibrary.swift`
- Modify: `Packages/AlasCore/Sources/AlasModel/Persistence/Paths.swift` (new extension next to `acpAttachmentsRoot`)
- Modify: `Packages/AlasCore/Sources/AlasHostCore/Core/AlasCoreContext.swift`
- Test: `ArtifactTests.swift`, new suite `ArtifactStoreTests`

**Interfaces:**
- Consumes: `ArtifactKind.of(path:)`, `ArtifactTitle`, `ArtifactPublishError` (Task 1); `PersistenceStore`; `WorktreeFileVersion.contentHash(of:)`.
- Produces:
  ```swift
  extension Paths {
      public static var artifactsRoot: URL { get }                       // appSupportRoot/artifacts
      public static func artifactsDir(forOwnerKey key: String, root: URL = artifactsRoot) -> URL   // root/owners/<key>
  }

  public struct ArtifactLimits: Equatable, Sendable {
      public var maxVersionBytes = 16 * 1024 * 1024
      public var keptVersions = 20
      public static let maxNoteCharacters = 500
      public init(maxVersionBytes: Int = 16 * 1024 * 1024, keptVersions: Int = 20)
  }

  public struct ArtifactVersion: Codable, Equatable, Sendable, Identifiable {
      public let number: Int
      public let sha256: String
      public let byteSize: Int
      public let publishedAt: Date
      public let sessionId: String?
      public let note: String?
      public var id: Int { number }
  }

  public struct Artifact: Codable, Equatable, Sendable, Identifiable {
      public let path: String
      public var title: String
      /// True once a publish named the title; a derived title follows the content.
      public var titleIsExplicit: Bool
      public let kind: ArtifactKind
      public var versions: [ArtifactVersion]      // oldest first, never empty
      public var id: String { path }
      public var latest: ArtifactVersion { get }
      public func version(_ number: Int) -> ArtifactVersion?
  }

  public struct ArtifactPublication: Equatable, Sendable {
      public let artifact: Artifact
      public let version: ArtifactVersion
      public let unchanged: Bool
  }

  public actor ArtifactStore {
      public init(directory: URL, limits: ArtifactLimits = ArtifactLimits())
      /// Throws `ArtifactPublishError`.
      public func publish(relativePath: String, file: URL, title: String?, note: String?,
                          sessionId: String?, at date: Date) throws -> ArtifactPublication
      public func artifacts() throws -> [Artifact]            // newest publish first
      public func data(path: String, version: Int) throws -> Data
  }

  @MainActor @Observable
  public final class ArtifactLibrary {
      public let ownerKey: String
      public private(set) var artifacts: [Artifact]
      public private(set) var isLoaded: Bool
      public init(ownerKey: String, store: ArtifactStore)
      public func load() async                                 // reads the index once
      public func publish(relativePath: String, file: URL, title: String?, note: String?,
                          sessionId: String?) async throws -> ArtifactPublication
      public func data(path: String, version: Int) async throws -> Data
      public func artifact(path: String) -> Artifact?
  }

  extension AlasCoreContext {
      /// Where artifact stores live. Tests point it at a scratch directory.
      public var artifactsRoot: URL { get set }                // default Paths.artifactsRoot
      public func artifactLibrary(forOwnerKey key: String) -> ArtifactLibrary   // one per key, created on first use
  }
  ```

- [ ] **Step 1: Write the failing tests** in `ArtifactStoreTests`. A helper `makeStore(limits:)` returns a store on a fresh temp directory plus a `write(_ name: String, _ text: String) -> URL` closure that writes a source file in a second temp directory.
  - **`publishingNumbersVersionsAndKeepsTheirBytes`**: publish `status.html` with "one", then "two". Versions are 1 and 2, `unchanged` is false both times, `data(path:version:)` returns each text, `artifacts()` has one Artifact with two Versions, `kind == .html`.
  - **`unchangedContentAddsNoVersion`**: publish "one" twice. The second call returns Version 1 with `unchanged == true` and `artifacts()` still shows one Version. A third call with `title: "Renamed"` keeps one Version and stores the title.
  - **`aDerivedTitleFollowsTheContentAndAnExplicitOneStays`**: publish `<title>A</title>` with no title, then `<title>B</title>`: title is `B`. Publish with `title: "Mine"`, then `<title>C</title>` with no title: title stays `Mine`.
  - **`retentionKeepsTheNewestAndNumberingGoesOn`**: with `keptVersions: 3`, publish five different contents. Versions are `[3, 4, 5]`, `data(version: 1)` throws `.notFound`, the `blobs` directory holds three files, and a sixth publish is Version 6.
  - **`equalContentIsStoredOnce`**: publish the same bytes as `a.html` and `b.html`. `blobs` holds one file.
  - **`oversizedFilesAreRefusedWithoutReadingThem`**: with `maxVersionBytes: 8`, a 9-byte file throws `.tooLarge(limit: 8, actual: 9)`, nothing is written under the store directory, and an 8-byte file publishes.
  - **`aDamagedIndexFailsThePublish`**: publish once, overwrite `index.json` with `{`, publish again. It throws `.storeFailed`, `index.json` still reads `{`, and no `index.json.broken-*` file exists.
  - **`concurrentPublishesNumberInOrder`**: two `Task`s publish different contents for the same path on one store. The Versions are `[1, 2]`.
  - **`aLongNoteIsCut`**: a 600-character note is stored as its first 500 characters.
- [ ] **Step 2:** Run `swift test --package-path Packages/AlasCore --filter ArtifactStore`. Expected: it fails to compile.
- [ ] **Step 3: Implement `ArtifactStore`.**
  - Layout: `<directory>/index.json` holding `{ "schema": 1, "artifacts": [Artifact] }`, and `<directory>/blobs/<sha256>`.
  - Reading the index: when `index.json` does not exist, start empty. When it exists, decode it with `PersistenceStore().read(_:from:)`; a failure throws `.storeFailed("the artifact index at <path> is unreadable")`. Never call `readIfExists`.
  - `publish`:
    1. Load the index.
    2. Open `file` with `FileHandle(forReadingFrom:)` and read `limits.maxVersionBytes + 1` bytes at most. More than the limit throws `.tooLarge(limit:actual:)`, with `actual` taken from the file's size attribute, or the bytes read when that is unavailable. A read error throws `.unreadable`.
    3. Hash the bytes. If the Artifact exists and `latest.sha256` equals the hash, store a given `title` (clamped, `titleIsExplicit = true`) when it differs, save, and return `unchanged: true` with `latest`.
    4. Otherwise write the blob when it is missing (`Data.write(to:options: .atomic)` after creating `blobs`), then append `ArtifactVersion(number: (latest?.number ?? 0) + 1, …)` with the note cut to 500 characters.
    5. Title: a given title is clamped and explicit. With none, an explicit title stays; otherwise it is `ArtifactTitle.derive(from:kind:fileName:)` with the path's last component.
    6. Drop all but the newest `keptVersions` Versions, save the index with `PersistenceStore().write(_:to:)`, then delete every blob no Version of any Artifact in this index names. Saving before deleting means a crash leaves an extra blob, never a missing one.
  - Any `Error` that is not an `ArtifactPublishError` becomes `.storeFailed(error.localizedDescription)`.
  - `artifacts()` sorts by `latest.publishedAt`, newest first.
  - `data(path:version:)` throws `.notFound` for an unknown path or Version, or a missing blob.
- [ ] **Step 4: Implement `ArtifactLibrary` and the registry.** `publish` calls the store with `at: Date()`, then replaces `artifacts` from `store.artifacts()`. `load()` does the same read once and sets `isLoaded`; a failed read leaves `artifacts` empty and still sets `isLoaded`. In `AlasCoreContext` add `@ObservationIgnored` storage for `artifactsRoot` and a `[String: ArtifactLibrary]` dictionary; `artifactLibrary(forOwnerKey:)` creates `ArtifactLibrary(ownerKey: key, store: ArtifactStore(directory: Paths.artifactsDir(forOwnerKey: key, root: artifactsRoot)))` on first use and starts `Task { await library.load() }`.
- [ ] **Step 5:** Run the tests. Expected: they pass.
- [ ] **Step 6: Commit** as `feat(artifacts): store published versions per session owner`.

### Task 3: The transcript row and its card

**Files:**
- Modify: `Packages/AlasCore/Sources/AlasSessions/ACP/Session/ACPMessage.swift`
- Modify: `Packages/AlasCore/Sources/AlasSessions/ACP/Session/ACPMessageWire.swift`
- Modify: `Packages/AlasCore/Sources/AlasSessions/ACP/Session/ACPSession.swift` (next to `appendVisualAid`)
- Modify: `Packages/AlasCore/Sources/AlasSessions/ACP/Orchestration/ACPSessionTranscriptReader.swift`
- Modify: `Packages/AlasCore/Sources/AlasSessions/ACP/Session/ACPSessionByteAccounting.swift`
- Modify: `Packages/AlasCore/Sources/AlasHostCore/Remote/Gateway/RemoteSessionGateway.swift` (`toWireRow`)
- Create: `Alas/Sources/ACP/UI/ACPArtifactCard.swift`
- Modify: `Alas/Sources/ACP/UI/ACPTranscriptRowContent.swift`, `ACPMessageList.swift`, `Scroller/ACPTranscriptScroller.swift`, `ACPSubagentRowView.swift`
- Test: `AlasTests/ACP/Session/ACPMessageTests.swift`

**Interfaces:**
- Consumes: `ACPArtifactReference` (Task 1).
- Produces:
  ```swift
  // ACPMessage
  case artifact(ACPArtifactReference)            // kind "artifact"
  // ACPMessage.StableIdentityKey
  case artifact(UUID)
  // ACPMessageWire
  case artifact(ACPArtifactReference)
  // ACPSession
  public func appendArtifact(_ reference: ACPArtifactReference)

  // App
  struct ACPArtifactCard: View {
      let reference: ACPArtifactReference
      /// Nil hides Open (a child or a peer transcript).
      var onOpen: (() -> Void)? = nil
  }
  ```
  `ACPMessageList`, `ACPTranscriptScroller` and `ACPTranscriptRowContent` each gain `var openArtifact: ((ACPArtifactReference) -> Void)? = nil`, declared and forwarded exactly where `visualAidActions` is.

- [ ] **Step 1: Write the failing test** `artifactRowRoundTripsUnderItsOwnKind` in `ACPMessageTests`: encode `.artifact(reference)` with `ACPMessageCodec.encode`, check `kind == "artifact"`, decode with `ACPMessageCodec.decode(kind:payload:)`, and expect the same reference including its `id`. Then decode the same payload through `ACPMessageCodec.decode(kind:payload:identity: .artifact(reference.id))` and expect it not to throw.
- [ ] **Step 2:** Run `-only-testing AlasTests/ACPMessageTests`. Expected: it fails to compile.
- [ ] **Step 3: Add the case in core.** The compiler lists every exhaustive switch; these are the ones and what each returns:
  - `stableIdentityKey`: `.artifact(reference.id)`. `stableId(for:)`: add `.artifact(let id)` to the group that returns `id.uuidString`.
  - `isAgentSideProgress`: true, in `ACPMessage` and in `ACPMessageWire`.
  - `contentUTF8Length` and `ACPSessionByteAccounting.transcriptByteEstimate`: `title.utf8.count + path.utf8.count`.
  - `kind`: `"artifact"`.
  - `ACPMessageCodec.encode`: `try encoder.encode(reference)`. `decode(kind:payload:)`: `case "artifact": return .artifact(try JSONDecoder().decode(ACPArtifactReference.self, from: payload))`.
  - `ACPMessageWire.decode(kind:payload:decoder:)` and its conversion to `ACPMessage`: the same shape as the `visualAid` case beside them.
  - `ACPSessionTranscriptReader.entries`: `append("tool", reference.transcriptSummary)`.
  - `RemoteSessionGateway.toWireRow`: `.init(stableId: sid, kind: "artifact", text: reference.fallbackText, json: Self.encodeJSON(reference), index: index)`. Today's phone and web clients show `text` for a kind they do not know.
  - `ACPSession.appendArtifact`: the body of `appendVisualAid` with `.artifact(reference)`.
- [ ] **Step 4: Add the card.** `ACPArtifactCard` is one row in the style of `ACPPlanDocumentCard`: `theme.color("bg-2").opacity(0.5)` background, `scale.radius.medium` corners, `scale.space[3]` padding. Left to right:
  - an icon by kind: `doc.richtext` (html), `doc.text` (markdown), `photo` (image), `doc` (other), in `theme.color("accent")`;
  - the title in `scale.meta.font(weight: .semibold)`, one line;
  - under it, in `theme.color("fg-muted")`: the kind's name ("HTML", "Markdown", "Image", "File"), `v<N>`, and the size from `ByteCountFormatter.string(fromByteCount:countStyle: .file)`, joined by " · ";
  - a spacer and `Button("Open", action: onOpen)` with `.controlSize(.small)` when `onOpen` is not nil.
- [ ] **Step 5: Render the row.** In `ACPTranscriptRowContent.body`: `case .artifact(let reference): ACPArtifactCard(reference: reference, onOpen: openArtifact.map { open in { open(reference) } })`. In `ACPSubagentRowView`: identity `reference.id`, and content `Label(reference.title, systemImage: "doc.richtext")` styled like the visual-aid label next to it.
- [ ] **Step 6:** Run `xcodegen`, then the test from Step 2. Expected: it passes.
- [ ] **Step 7: Commit** as `feat(artifacts): add the artifact transcript row and its card`.

### Task 4: Recording the row

**Files:**
- Create: `Packages/AlasCore/Sources/AlasSessions/ACP/Session/ACPArtifactCardPlacement.swift`
- Modify: `Packages/AlasCore/Sources/AlasSessions/ACP/Session/ACPSessionRunner.swift` (after `replaceAndPersistVisualAidAwaitingResult`)
- Modify: `Packages/AlasCore/Sources/AlasAgents/ACP/Session/ACPSessionManager.swift` (after `showVisualAid`)
- Modify: `Packages/AlasCore/Sources/AlasSessions/ACP/Session/ACPToolCallPresentation+Messages.swift`
- Modify: the callers of `hiddenVisualShowToolCallIds`: `Alas/Sources/ACP/UI/ACPTranscriptVisibleRow.swift`, `ACPToolCallGrouping.swift`, `Scroller/ACPTranscriptScroller.swift` (two places)
- Test: `ArtifactTests.swift` (placement), `AlasTests/ACP/UI/ACPToolCallPresentationTests.swift` (hidden chips) and `AlasTests/ACP/Session/ACPSessionManagerTests.swift`

**Interfaces:**
- Consumes: `ACPMessage.artifact`, `ACPSession.appendArtifact` (Task 3).
- Produces:
  ```swift
  public enum ACPArtifactCardPlacement: Equatable, Sendable {
      case append
      case replace(index: Int, id: UUID)
      /// Replace the card this path already has after the latest user message, else append.
      public static func of(path: String, in messages: [ACPMessage]) -> ACPArtifactCardPlacement
  }

  // ACPSessionRunner
  public func recordArtifactAwaitingResult(_ reference: ACPArtifactReference) async -> Bool
  // ACPSessionManager
  public func recordArtifact(_ reference: ACPArtifactReference, in sessionId: ACPSession.ID) async -> Bool

  extension ACPToolCallPresentation {
      /// Completed `artifact_publish` calls whose card names them.
      public static func hiddenArtifactPublishToolCallIds(in messages: some BidirectionalCollection<ACPMessage>) -> Set<String>
      /// Every tool call a row stands in for: embedded visuals and artifact cards.
      public static func hiddenToolCallIds(in messages: some BidirectionalCollection<ACPMessage>) -> Set<String>
  }
  ```

- [ ] **Step 1: Write the failing tests.**
  - In `ArtifactTests.swift`, suite `ACPArtifactCardPlacementTests`, **`placement`** (parameterized over message lists built from `.user(id:text:attachments:)`, `.systemNotice`, and `.artifact`):
    - empty transcript: `.append`;
    - `[user, artifact(a.html)]` for `a.html`: `.replace(index: 1, id:)` with that row's id;
    - `[user, artifact(a.html)]` for `b.html`: `.append`;
    - `[user, artifact(a.html), user]` for `a.html`: `.append`;
    - `[user, artifact(a.html), notice, artifact(b.html)]` for `a.html`: `.replace(index: 1, …)`.
  - In `ACPToolCallPresentationTests`, **`anArtifactCardHidesItsCompletedToolCall`** (parameterized on the call's status): `.toolCall(.init(toolCallId: "t1", title: "mcp__alas__artifact_publish", status: status, name: "mcp__alas__artifact_publish"))` followed by `.artifact` with `toolCallId: "t1"` gives `["t1"]` from `hiddenArtifactPublishToolCallIds` when the status is `completed`, and `[]` for `in_progress` and `failed`. An artifact with `toolCallId: nil` gives `[]`. One more test, **`hiddenToolCallIdsJoinsVisualsAndArtifacts`**: the `completed` sequence followed by a completed `visual_show` call `a` and an embedded visual gives `["t1", "a"]` from `hiddenToolCallIds`.
  - In `ACPSessionManagerTests`, with the `attachedVisualAidManager()` fixture and a helper `storedArtifacts(_:sessionId:)` shaped like `storedVisualAids`:
    - **`recordArtifactAppendsThenReplacesWithinTheTurn`**: record `status.html` v1, then v2. The transcript holds one `.artifact` row, its Version is 2, its `id` is the first row's, and the store holds exactly that row. `recordArtifact` for session `"unknown"` is false.
    - **`anUnchangedRepublishStillAddsTheCard`**: record v1, append a user message with `session.transcript.appendMessage(.user(id: UUID(), text: "next", attachments: []))`, record v1 again. The transcript now has two `.artifact` rows, both Version 1, with different ids.
- [ ] **Step 2:** Run both test targets. Expected: they fail to compile.
- [ ] **Step 3: Implement `ACPArtifactCardPlacement.of`:**
  ```swift
  public static func of(path: String, in messages: [ACPMessage]) -> ACPArtifactCardPlacement {
      for index in messages.indices.reversed() {
          switch messages[index] {
          case .user:
              return .append
          case .artifact(let existing) where existing.path == path:
              return .replace(index: index, id: existing.id)
          default:
              continue
          }
      }
      return .append
  }
  ```
- [ ] **Step 4: Implement the runner method.**
  - Guard `holdsLeaseForWrite()`.
  - `.replace(index, id)`: build `reference.withID(id)`. If the row already equals it, return true without writing. Otherwise `session.transcript.replaceMessage(at: index, with: .artifact(…))` and return `await awaitingWrite(ofRowAt: index) { persistIndices([index]) }`.
  - `.append`: remember `before = session.transcript.messages.count`, call `session.appendArtifact(reference)`, and await the write of the last row with `persistFromIndex(before)`.
  - A failed append is handled the way `appendAndPersistVisualAidAwaitingResult` handles a failed visual: when the card is still the last row, remove it and lower `persistedMessageCount` and `lastPersistedPayloads` to its index; when rows were appended behind it, write its single row once more with `persistIndices([index])`. Move that tail into one private helper that takes the row's index and a `remove` closure, and call it from both methods.
- [ ] **Step 5: Implement the manager method.** `showVisualAid` runs a guard sequence before it calls the runner: `legacyRuntimeAllowed`, not merging forks, `awaitBackfill`, writer check, `confirmedWriterLease`, and the identity re-checks. Move that sequence into `private func confirmedWriterRunner(for sessionId: ACPSession.ID) async -> ACPSessionRunner?`, call it from `showVisualAid`, and write `recordArtifact` as `guard let runner = await confirmedWriterRunner(for: sessionId) else { return false }; return await runner.recordArtifactAwaitingResult(reference)`.
- [ ] **Step 6: Hide the chip.** `hiddenArtifactPublishToolCallIds` collects the `toolCallId` of every `.artifact` row, then keeps those whose latest `.toolCall` snapshot in `messages` has status `completed`. `hiddenToolCallIds` is the union with `hiddenVisualShowToolCallIds`. Switch the four callers to `hiddenToolCallIds`.
- [ ] **Step 7:** Run the tests. Expected: they pass.
- [ ] **Step 8: Commit** as `feat(artifacts): record a published version in the transcript`.

### Task 5: The publish command

**Files:**
- Modify: `Packages/AlasCore/Sources/AlasAgentKit/Harness/AlasCLIRequest.swift`
- Create: `Packages/AlasCore/Sources/AlasHostCore/Core/AlasHost+Artifacts.swift`
- Modify: `Packages/AlasCore/Sources/AlasHostCore/Core/AlasCLICommandRouter.swift` (next to the `.visualShow` branch and `visualShowReply`)
- Test: `AlasTests/AlasCLIRequestTests.swift`, `AlasTests/AlasCLICommandRouterTests.swift`

**Interfaces:**
- Consumes: `ArtifactPathPolicy`, `ArtifactPublishError` (Task 1); `ArtifactLibrary`, `artifactLibrary(forOwnerKey:)` (Task 2); `ACPSessionManager.recordArtifact` (Task 4).
- Produces:
  ```swift
  // AlasCLIRequest.Command
  case artifactPublish(path: String, title: String?, note: String?, toolCallId: String? = nil)

  // AlasHost
  public var artifacts: ArtifactsAPI { ArtifactsAPI(core: core) }

  @MainActor
  public struct ArtifactsAPI {
      let core: AlasCoreContext
      public func library(forOwnerKey key: String) -> ArtifactLibrary
      /// Throws `ArtifactPublishError`.
      public func publish(path: String, title: String?, note: String?, toolCallId: String?,
                          sessionID: String, caller: HostCaller) async throws -> ArtifactPublication
  }

  // AlasCLICommandRouter
  /// One JSON line: {"bytes":…,"kind":"…","path":"…","title":"…","unchanged":…,"version":…}
  public static func artifactPublishReply(_ publication: ArtifactPublication) -> String
  ```
  Wire request: `{"command":"artifact_publish","params":{"path":"…","title":"…","note":"…","tool_call_id":"…"}}`; `title`, `note` and `tool_call_id` are optional.

- [ ] **Step 1: Write the failing tests.**
  - `AlasCLIRequestTests`:
    - **`decodeArtifactPublishRequest`**: `params` `{"path":" status.html ","title":" Migration ","note":"skips","tool_call_id":"t1"}` decodes to `.artifactPublish(path: "status.html", title: "Migration", note: "skips", toolCallId: "t1")`; with only `path`, the other three are nil.
    - **`artifactPublishOutsideTheContractIsMalformed`** (parameterized): no `path`; a blank `path`; a 121-scalar title; a 501-character note. Each throws `AlasCLIRequestError.malformed`. A `tool_call_id` longer than 256 bytes is dropped, not an error.
  - `AlasCLICommandRouterTests`, using `AlasHost.routerFixture` as `visualShowRequiresAnACPSession` does, with a real temp directory as the worktree path and `host.coreContext.artifactsRoot` set to a second temp directory:
    - **`aTerminalSessionPublishesWithoutATranscriptRow`**: write `<worktree>/.alas/artifacts/status.html`, send `.artifactPublish(path: "status.html", …)` from session `terminal-1`. The reply is `.text` with one line that parses to `version == 1`, `unchanged == false`, `path == "status.html"`, `kind == "html"`. Sending it again gives `unchanged == true`.
    - **`artifactPublishReportsItsErrorCode`** (parameterized): a missing file answers `.error` starting `not_found: `; `"../x"` answers `outside_artifacts_folder: `; a request with `sessionId: nil` answers `.error("artifact_publish needs an Alas session")`.
- [ ] **Step 2:** Run `-only-testing AlasTests/AlasCLIRequestTests -only-testing AlasTests/AlasCLICommandRouterTests`. Expected: it fails to compile.
- [ ] **Step 3: Decode the request.** Add `private struct ArtifactPublishParams: Decodable { var path: String; var title: String?; var note: String?; var tool_call_id: String? }` and a `case "artifact_publish":` branch that trims `path`, `title` and `note`, turns an empty `title` or `note` into nil, and throws `.malformed` for an empty `path`, a title over `ArtifactTitle.maxScalars` scalars, or a note over `ArtifactLimits.maxNoteCharacters` characters. The tool call id is filtered as `visual_show` filters its own.
- [ ] **Step 4: Implement `ArtifactsAPI.publish`.**
  1. `caller.log("artifacts.publish", sessionID)`.
  2. Owner: `CallersAPI(core: core).owner(ofSession: sessionID)`; nil throws `.unreadable("Unknown Alas session.")`.
  3. Owner root:
     - `.worktree(id)`: `core.projectAndWorktree(withWorktreeId: id)`. A project with a non-nil `host` throws `.unreadable("Artifacts on a Machine are not supported yet.")`. The root is the worktree's `path`.
     - `.workspaceCheckout(id, location)`: `core.environment.workspaceCheckout(id: id)`. A location other than `.local` throws the same Machine error. The root is `URL(fileURLWithPath: checkout.rootPath)`.
     - Anything unresolved throws `.unreadable("Unknown Alas session.")`.
  4. `ArtifactPathPolicy.resolve(path, folder: ArtifactPathPolicy.folder(ownerRoot: root))`; rethrow its failure.
  5. `library(forOwnerKey: owner.storageKey).publish(relativePath:file:title:note:sessionId: sessionID)`.
  6. When `core.acpSessionLocation(sessionID)` is not nil, build `ACPArtifactReference(id: UUID(), path:, version:, title:, kind:, byteSize:, publishedAt:, toolCallId:)` from the publication and call `location.manager.recordArtifact(reference, in: sessionID)`. False throws `.storeFailed("Version <N> is stored, but its transcript card could not be written. Publish again to add the card.")`.
  7. Return the publication.
- [ ] **Step 5: Route it.** In `AlasCLICommandRouter.handle`, in the switch that holds `.visualShow`:
  ```swift
  case .artifactPublish(let path, let title, let note, let toolCallId):
      guard let sessionId = request.sessionId else { return .error("artifact_publish needs an Alas session") }
      do {
          let publication = try await host.artifacts.publish(
              path: path, title: title, note: note, toolCallId: toolCallId, sessionID: sessionId, caller: caller)
          return .text([Self.artifactPublishReply(publication)])
      } catch let error as ArtifactPublishError {
          return .error(error.reply)
      } catch {
          return .error(ArtifactPublishError.storeFailed(error.localizedDescription).reply)
      }
  ```
  `artifactPublishReply` encodes a private `Encodable` struct with keys `path`, `version`, `title`, `kind`, `bytes`, `unchanged` through a `JSONEncoder` with `.sortedKeys`. `artifact_publish` is not screen-bound and stays available to a peer child, so `isScreenBound` and `peerChildRemovedTool` do not list it.
- [ ] **Step 6:** Run the tests. Expected: they pass.
- [ ] **Step 7: Commit** as `feat(artifacts): publish an artifact from a session`.

### Task 6: The tool, the CLI command and the preamble

**Files:**
- Modify: `AlasCLI/crates/alas-client/src/lib.rs`
- Modify: `AlasCLI/crates/alas/src/mcp.rs`
- Modify: `AlasCLI/crates/alas/src/parse.rs`
- Modify: `Packages/AlasCore/Sources/AlasACP/ACP/Session/ACPMCPPromptPreamble.swift`
- Test: the `tests` modules of the three Rust files; `AlasTests/ACP/Session/ACPMCPPromptPreambleTests.swift`

**Interfaces:**
- Consumes: the wire request of Task 5.
- Produces:
  ```rust
  // alas-client
  Command::ArtifactPublish { path: String, title: Option<String>, note: Option<String>, tool_call_id: Option<String> }
  ```
  MCP tool `artifact_publish` with `{ path: string (required), title: string ≤120, note: string ≤500 }`. CLI: `alas artifact publish <path> [--title <text>] [--note <text>]`.

- [ ] **Step 1: Write the failing Rust tests.**
  - `alas-client`, **`artifact_publish_request_carries_its_arguments_in_params`**: `build_request` of the command with all fields gives `command == "artifact_publish"` and `params == {"path": "/wt/.alas/artifacts/a.html", "title": "T", "note": "n", "tool_call_id": "t1"}`; with only `path`, `params == {"path": …}`.
  - `mcp.rs`:
    - **`artifact_publish_maps_arguments`**: `command_for_tool("artifact_publish", {"path":" status.html ","title":" T "}, "/wt")` gives `ArtifactPublish { path: "status.html", title: Some("T"), note: None, tool_call_id: None }`. The path is not joined to `/wt`: Alas resolves a relative path against the owner's folder. A missing or blank `path`, a 121-character title and a 501-character note are errors.
    - Extend `a_visual_names_the_tool_call_that_showed_it` with an `artifact_publish` call, so `_meta` fills its `tool_call_id` too.
    - Extend `tools_list_returns_all_tools`: `artifact_publish` follows `visual_show`.
    - Extend `relay_modes_list_and_accept_only_their_tools`: neither relay mode lists it.
    - Extend `workspace_mode_allows_fork_reads_and_keeps_project_tools_blocked`: a Workspace Checkout server lists and accepts `artifact_publish`.
  - `parse.rs`, **`artifact_publish_absolutizes_its_path`**: `parse(["artifact","publish","out/a.html","--title","T"], base "/wt")` gives `ArtifactPublish { path: "/wt/out/a.html", title: Some("T"), .. }`; `["artifact"]`, `["artifact","publish"]` and an unknown flag return the usage text.
- [ ] **Step 2:** Run `cargo test` in `AlasCLI`. Expected: it fails to compile.
- [ ] **Step 3: Implement the Rust side.**
  - `alas-client`: the enum case, and in `build_request` a `Request::new("artifact_publish")` whose `params` holds `path` and each optional field that is present.
  - `mcp.rs`:
    - the definition in `all_tool_definitions`, right after `visual_show`, with this description: "Publish a file from this session's artifacts folder ($ALAS_ARTIFACTS_DIR, the .alas/artifacts folder of the worktree) as an artifact: something the user comes back to, or that you update while work goes on, such as a report, a status page or a prototype. Write or edit the file first, then publish it. Publishing the same path again adds a version to the same artifact, and the user sees a card that opens it. One artifact is one self-contained file: HTML renders under the same rules as visual_show (scripts and https CDN resources load; fetch, XHR and WebSockets are blocked), Markdown and images render natively, anything else is listed. `path` is absolute or relative to the artifacts folder. For a shape inside your answer, use a visual instead.";
    - `"artifact_publish" => artifact_publish_command(args)` in `command_for_tool`, using `required_string` for `path` and `optional_string` for the others, with the two length checks;
    - `with_tool_call_id` also fills `Command::ArtifactPublish`;
    - `is_workspace_tool` matches `"artifact_publish"`.
    - Nothing in `tool_result`: the default prints the app's JSON line.
  - `parse.rs`: `Some("artifact") => parse_artifact(&rest, base)`. It accepts only `publish <path>` followed by `--title` and `--note` (`tool_arguments` with `Arg::Text`), replaces `path` with `alas_client::absolutize(base, path)`, and builds the command through `crate::mcp::command_for_tool("artifact_publish", …, "/")`. Usage: `usage: alas artifact publish <path> [--title <text>] [--note <text>]`. Add the line to the top-level usage text where `alas visual show` is listed.
- [ ] **Step 4:** Run `cargo test`. Expected: it passes.
- [ ] **Step 5: Update the Swift inventory and preamble.**
  - `builtInToolNames`: `"open", "notify", "visual_show", "artifact_publish",`. Update `toolNameInventory` in `ACPMCPPromptPreambleTests` to match.
  - In the `.full` tool sentence, after the `visual_show (…)` item, add: `"artifact_publish (publish a file from $ALAS_ARTIFACTS_DIR as an artifact the user can reopen; publishing the same path again adds a version), "`.
  - Add `private static func artifactPolicy() -> String` returning: "A visual is a shape inside an answer. An artifact is something the user comes back to or that changes while work goes on: a report, a status page, a prototype. Write it as one self-contained file under $ALAS_ARTIFACTS_DIR (create the folder with mkdir -p), then call artifact_publish with its path; edit the file and publish again to add a version instead of rewriting it in a message." Append it right after `visualPolicy(tool:)` in the `.full` branch, under the same `!isDelegated` condition.
  - In the CLI sentence, add `` `alas artifact publish` `` after `` `alas visual show` `` in both variants.
  - Tests that pin whole preamble strings will fail on the new text. Update the ones that assert the tool sentence or the CLI sentence; delete any that only repeat the wording.
- [ ] **Step 6:** Run `-only-testing AlasTests/ACPMCPPromptPreambleTests`. Expected: it passes.
- [ ] **Step 7: Commit** as `feat(artifacts): add the artifact_publish tool and CLI command`.

### Task 7: The folder contract

**Files:**
- Modify: `Packages/AlasCore/Sources/AlasACP/ACP/Session/AlasCLIEnvInjection.swift`
- Modify: `Alas/Sources/Terminal/EnvBuilder.swift`
- Modify: `Alas/Sources/Terminal/TerminalService.swift` (`checkoutLaunchContext`, `openSession`)
- Create: `Packages/AlasCore/Sources/AlasFeatures/Artifacts/ArtifactFolderGitExclusion.swift`
- Modify: `Alas/Sources/App/AppState.swift` (the two `alasCLIEnvProvider` closures)
- Modify: `Packages/AlasCore/Sources/AlasHostCore/Core/HeadlessAlasTools.swift` (`environment(worktreePath:sessionId:)`)
- Test: `AlasTests/ACP/Session/AlasCLIEnvInjectionTests.swift`, `AlasTests/EnvBuilderTests.swift`, `AlasTests/GitIgnoreServiceTests.swift`

**Interfaces:**
- Consumes: `ArtifactPathPolicy.folder(ownerRoot:)` (Task 1).
- Produces:
  ```swift
  public actor ArtifactFolderGitExclusion {
      public static let shared: ArtifactFolderGitExclusion
      public static let entryPath = ".alas/artifacts"
      /// Adds `.alas/artifacts/` to the worktree's info/exclude, once per path per launch. Failures are ignored.
      public func ensure(worktreeURL: URL) async
  }
  ```
  `ALAS_ARTIFACTS_DIR` in three environments: ACP agents, worktree terminals, a Workspace Checkout's shared terminal.

- [ ] **Step 1: Extend the existing tests.**
  - `AlasCLIEnvInjectionTests`: in the test that checks the injected keys, expect `ALAS_ARTIFACTS_DIR == "<worktreePath>/.alas/artifacts"`.
  - `EnvBuilderTests`: in the first test, which builds the environment for a worktree, expect `ALAS_ARTIFACTS_DIR` to be the worktree's path plus `/.alas/artifacts`.
  - `GitIgnoreServiceTests`, **`anArtifactsFolderEntryIgnoresTheFolderOnly`**: in the suite's temp repository fixture, `appendIgnore(entryPath: ArtifactFolderGitExclusion.entryPath, isDirectory: true, destination: .infoExclude, …)` writes one line, a second call adds none, and `git check-ignore` reports `.alas/artifacts/a.html` ignored and `.alas/config.json` not ignored.
- [ ] **Step 2:** Run the three suites. Expected: they fail.
- [ ] **Step 3: Set the variable.**
  - `AlasCLIEnvInjection.environment`: `"ALAS_ARTIFACTS_DIR": ArtifactPathPolicy.folder(ownerRoot: URL(fileURLWithPath: worktreePath)).path`. A checkout manager passes its root as `worktreePath`, so its sessions get the checkout's folder.
  - `EnvBuilder.build`: `env["ALAS_ARTIFACTS_DIR"] = ArtifactPathPolicy.folder(ownerRoot: worktree.path).path`.
  - `TerminalService.checkoutLaunchContext`: add the key from `context.rootPath`.
- [ ] **Step 4: Exclude the folder.** `ArtifactFolderGitExclusion.ensure` keeps a `Set<String>` of paths it has handled. For a new path it runs `Process.git(["rev-parse", "--git-path", "info/exclude"], cwd: worktreeURL)`, resolves a relative answer against `worktreeURL`, and calls `GitIgnoreService.appendIgnore(entryPath: Self.entryPath, isDirectory: true, destination: .infoExclude, repoURL: worktreeURL, infoExcludeURL:)`. Any error is swallowed: a folder project has no git and a failure only leaves the folder untracked. Call it:
  - in the worktree manager's `alasCLIEnvProvider` closure in `AppState` (`await ArtifactFolderGitExclusion.shared.ensure(worktreeURL: URL(fileURLWithPath: worktreePath))`), skipped when the manager has a `remoteHost`;
  - in `HeadlessAlasTools.environment(worktreePath:sessionId:)`;
  - in `TerminalService.openSession`, as `Task { await … }` when `project.host == nil`.
  The checkout manager's closure does not call it: a checkout root is not a repository.
- [ ] **Step 5:** Run the suites. Expected: they pass.
- [ ] **Step 6: Commit** as `feat(artifacts): give sessions an artifacts folder git ignores`.

### Task 8: The artifact tab

**Files:**
- Modify: `Alas/Sources/Center/Tab.swift`
- Modify: `Alas/Sources/Center/TabsManager.swift` (after `openOrFocusVisualAid`)
- Modify: `Alas/Sources/Center/CenterPaneView.swift`
- Create: `Alas/Sources/Artifacts/ArtifactTabView.swift`
- Create: `Alas/Sources/Artifacts/ArtifactHTMLView.swift`
- Modify: `Alas/Sources/ACP/UI/ACPTabView.swift` (where `visualAidActions:` is passed)
- Test: `AlasTests/TabsManagerTests.swift`

**Interfaces:**
- Consumes: `ArtifactLibrary`, `host.artifacts.library(forOwnerKey:)` (Tasks 2, 5); `openArtifact` (Task 3); `VisualAidWebPage`, `VisualAidWebSurface`, `VisualAidPageBudget`, `VisualAidWebPolicy.layoutVariables(fontFamily:fontSize:)`.
- Produces:
  ```swift
  struct ArtifactTabState: Codable, Equatable, Identifiable {
      let id: TabID                 // "artifact:<ownerKey>:<path>"
      let ownerKey: String
      let path: String
      var title: String
      /// Nil follows the latest Version.
      var version: Int?
      init(ownerKey: String, path: String, title: String, version: Int?)
  }
  // Tab
  case artifact(ArtifactTabState)   // restorable; icon "doc.richtext"
  // TabsManager
  @discardableResult func openOrFocusArtifact(owner: SessionOwnerID, state: ArtifactTabState) -> Tab
  func setArtifactVersion(ownerKey: String, tabId: TabID, version: Int?)
  ```

- [ ] **Step 1: Write the failing tests** in `TabsManagerTests`, with the manager fixture the neighbouring tests use:
  - **`artifactTabRoundTripsWithItsOwnerScopedIdentity`**: `Tab.artifact(ArtifactTabState(ownerKey: "owner-a", path: "reports/q3.md", title: "Q3", version: 2))` survives `JSONEncoder`/`JSONDecoder`, has id `artifact:owner-a:reports/q3.md`, title `Q3`, and `isRestorable == true`.
  - **`openingAnArtifactAgainFocusesItsTabAtTheRequestedVersion`**: open `a.html` at Version 1, open `b.html`, open `a.html` at Version 3. There are two tabs, the active one is `a.html`'s, and its state has `version == 3`.
- [ ] **Step 2:** Run `-only-testing AlasTests/TabsManagerTests`. Expected: it fails to compile.
- [ ] **Step 3: Add the tab kind.**
  - `Tab`: the case, `id` and `title` from the state, `iconName` `"doc.richtext"`. It stays restorable, so `isRestorable` needs no change.
  - `CenterPaneView`: add `.artifact` to `isSharedSessionTab`, so a Workspace Checkout keeps the tab when Repository Focus changes; and the render branch `case .artifact(let s): ArtifactTabView(state: state, tab: s).id(s.id).onAppear { completeStartupRecoveryIfActive(s.id) }`.
  - `TabsManager`:
    ```swift
    @discardableResult
    func openOrFocusArtifact(owner: SessionOwnerID, state: ArtifactTabState) -> Tab {
        let key = owner.storageKey
        let tab = Tab.artifact(state)
        if var file = byWorktree[key], let index = file.tabs.firstIndex(where: { $0.id == state.id }) {
            // The card that was clicked decides the Version, not the one the tab last showed.
            file.tabs[index] = tab
            byWorktree[key] = file
            activate(worktreeId: key, tabId: state.id)
            return tab
        }
        append(tab, to: key)
        return tab
    }

    func setArtifactVersion(ownerKey: String, tabId: TabID, version: Int?) {
        guard var file = byWorktree[ownerKey], let index = file.tabs.firstIndex(where: { $0.id == tabId }),
              case .artifact(var state) = file.tabs[index], state.version != version
        else { return }
        state.version = version
        file.tabs[index] = .artifact(state)
        byWorktree[ownerKey] = file
        persist(ownerKey)
    }
    ```
- [ ] **Step 4: Build `ArtifactTabView`.** `let state: AppState`, `let tab: ArtifactTabState`. It reads `state.host.artifacts.library(forOwnerKey: tab.ownerKey)` and `library.artifact(path: tab.path)`.
  - **States.** Library not loaded: a small `ProgressView`. No such Artifact: `ContentUnavailableView("Artifact unavailable", systemImage: "doc.richtext", description: Text("This artifact is no longer in the store."))`. Selected Version not in `versions`: `ContentUnavailableView("Version no longer kept", …, description: Text("Alas keeps the newest 20 versions of an artifact."))` with a `Button("Show latest")` that calls `setArtifactVersion(…, version: nil)`.
  - **Header,** one row with `scale.space[3]` horizontal padding and a `Divider` under it:
    - the Artifact's title, semibold, one line;
    - a `Picker` bound to `tab.version` through `state.tabs.setArtifactVersion`, with `Text("Latest (v\(latest.number))").tag(Int?.none)` and one `Text("v\(n) · \(date)")` per Version, newest first, tagged `Int?.some(n)`; the date uses `Date.FormatStyle(date: .abbreviated, time: .shortened)`;
    - for `.html` and `.markdown`, a `Toggle("Source", isOn: $showsSource)` in `.toggleStyle(.button)`; `showsSource` is `@State`, false at first.
  - **Content.** `@State private var content: Data?` and `@State private var loadFailed = false`, loaded in `.task(id: ContentKey(path: tab.path, version: shownVersion.number))` with `try await library.data(path:version:)`. `ContentKey` is a private `Hashable` struct of those two values. `shownVersion` is the picked Version or `latest`. While loading: a `ProgressView`. On failure: the "Artifact unavailable" view.
  - **By kind,** with `text = String(decoding: content, as: UTF8.self)`:
    - Source on: `ScrollView { ACPSyntaxHighlightedText(text: text, sourcePath: tab.path).padding(scale.space[4]) }`.
    - `.html`: `ArtifactHTMLView(html: text).id(shownVersion.sha256)`.
    - `.markdown`: `ScrollView { ACPMarkdownText(raw: text, typography: typography).padding(scale.space[4]) }`, with `typography` built from `state.config.agents.chatFontFamily` and `chatFontSize` as `VisualAidTabView` builds it.
    - `.image`: `NSImage(data: content)` shown with `Image(nsImage:).resizable().scaledToFit()` inside a `ScrollView([.horizontal, .vertical])`, never larger than its pixel size; a nil image shows "This image can't be shown."
    - `.other`: `ContentUnavailableView("No preview", systemImage: "doc", description: Text("\(tab.path) · \(size)"))`.
- [ ] **Step 5: Build `ArtifactHTMLView`.** `let html: String`, `var typography: ACPChatTypography = .default`. It owns `@State private var page: VisualAidWebPage?`, `@State private var slot = UUID()`, `@State private var evicted = false`, and reads `@Environment(\.theme)`.
  - `open()` creates `VisualAidWebPage(visualID: UUID(), html: html, theme: theme, layoutVariables: VisualAidWebPolicy.layoutVariables(fontFamily: typography.fontFamily, fontSize: typography.fontSize), locksNetworkAfterLoad: false, presentation: .card)`, then `VisualAidPageBudget.shared.admit(slot) { page?.close(); page = nil; evicted = true }`.
  - `close()` closes the page, sets it to nil and calls `VisualAidPageBudget.shared.release(slot)`.
  - `.onAppear(perform: open)`, `.onDisappear(perform: close)`, and `.onChange(of: theme)` calls `page?.applyTheme(theme, layoutVariables: …)`.
  - Body: for `.loading` and `.ready`, `VisualAidWebSurface(webView: page.webView)` filling the tab. For `.sandboxFailed`: "Couldn't set up the page's sandbox". For `.stopped(canReload)`: "Page stopped" with a Reload button when `canReload`. With no page: "Page paused to save memory" and a `Button("Show page", action: open)`.
- [ ] **Step 6: Wire Open.** In `ACPTabView`, next to `visualAidActions:`, pass:
  ```swift
  openArtifact: { reference in
      let resolvedOwner = owner ?? .worktree(worktree.id)
      state.tabs.openOrFocusArtifact(
          owner: resolvedOwner,
          state: ArtifactTabState(
              ownerKey: resolvedOwner.storageKey, path: reference.path,
              title: reference.title, version: reference.version)
      )
  },
  ```
  Transcripts that only display (children, peers) keep the default nil, so their cards show no Open button.
- [ ] **Step 7:** Run `xcodegen`, then the tests. Expected: they pass. Then build: `xcodebuild -project Alas.xcodeproj -scheme Alas -destination 'platform=macOS' -skipPackagePluginValidation -skipMacroValidation -quiet build`.
- [ ] **Step 8: Commit** as `feat(artifacts): open a published artifact in a tab`.

### Task 9: Terms, the dialog, docs and a live check

**Files:**
- Modify: `CONTEXT.md`
- Modify: `Packages/AlasCore/Sources/AlasIntegrations/Workspace/UI/WorkspaceCheckoutDetailModel.swift`
- Modify: `Packages/AlasCore/Sources/AlasFeatures/Workspace/WorkspaceCheckoutCoordinator.swift` (the `.cleanupIncomplete` message)
- Modify: `CHANGELOG.md`, `docs/manual-test.md`

- [ ] **Step 1: Terms.** Add Artifacts Folder, Artifact, Published, Unpublished and Version to `CONTEXT.md`, in its format, with the spec's definitions. Kept waits for its slice. `_Avoid_` for Artifact: "Deliverable, attachment, leftover file".
- [ ] **Step 2: Reword the checkout dialog.** The title becomes "Forget Workspace Checkout and Keep Leftover Files?" and the cleanup message "Cleanup left files behind that need to be acknowledged." No test asserts either string. Identifiers such as `confirmedPreserveArtifacts` stay.
- [ ] **Step 3: Docs.** One line under `## [Unreleased]` in `CHANGELOG.md`, in the style of the entries below it: agents can publish a file as an artifact with versions, shown as a card and a tab. A new `## Artifacts` section in `docs/manual-test.md` with the checks of Step 4 as its items.
- [ ] **Step 4: Check in a running Debug build,** in a local worktree with an ACP session:
  1. Ask the agent to write a small HTML status page as an artifact. A card appears with the title, "HTML", `v1` and a size; the `artifact_publish` tool chip is gone; `git status` does not list `.alas/artifacts/`.
  2. Open the card. The tab renders the page; Source shows its HTML.
  3. Ask for a change in the same turn. The same card now says `v2`, and the tab on Latest shows the new page.
  4. Send a new message and ask for another change. A second card says `v3`; the first still opens `v2`.
  5. Pick `v1` in the picker, quit and relaunch. The tab comes back on `v1`.
  6. In a terminal tab of the worktree: `echo '# Notes' > "$ALAS_ARTIFACTS_DIR/notes.md" && alas artifact publish "$ALAS_ARTIFACTS_DIR/notes.md"` prints a JSON line with `"version":1`, and no card appears.
  7. `alas artifact publish /etc/hosts` prints `outside_artifacts_folder: …` and exits non-zero.
  8. On a worktree of a Machine, the agent's publish fails with `unreadable: Artifacts on a Machine are not supported yet.`
- [ ] **Step 5: Commit** as `docs(artifacts): name the terms and reword the checkout dialog`.
