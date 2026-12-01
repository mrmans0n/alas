# Artifacts, slice 5: phones and paired Macs Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** An artifact card in a session transcript opens the artifact on iOS, in RemoteWeb and in a paired Mac's transcript, and an unstyled full HTML document reads in the theme's text color on every client.

**Architecture:** A session-scoped `readArtifact(sessionId, path, version)` request answered with `artifactContents` or `artifactUnavailable`, served by `RemoteSessionGateway` from the session owner's artifact library and advertised as `host.artifacts.v1`. `RemoteTranscriptRow` gains an `.artifact` case so native clients draw a card instead of the fallback notice. Each client opens the bytes in a viewer: HTML in its existing visual-aid sandbox, Markdown in its transcript renderer, images as an image, other kinds as title and size.

**Tech Stack:** Swift 6 package (AlasCore: AlasRemoteKit must build for iOS), Swift 5.9 macOS app, iOS app (`Mobile/`, xcodegen), RemoteWeb (plain JS in `Alas/Resources/RemoteWeb`), Swift Testing, node test runners under `scripts/tests/`.

**Spec:** `docs/superpowers/specs/2026-11-30-artifacts-design.md`, "Phone and paired Macs" and slice 5 of "Slices". Slices 1-3 are merged.

## Global Constraints

- **Branch.** `nacho/artifacts-remote-viewers` from `main`. Commit this plan with `git add -f`.
- **Protocol.**
  - Request: `RemoteClientMessage.readArtifact(sessionId: String, path: String, version: Int)`, JSON type `readArtifact`.
  - Answers: `RemoteServerMessage.artifactContents(sessionId:path:version:kind:data:)` and `.artifactUnavailable(sessionId:path:version:reason:byteSize:)` with `reason: RemoteArtifactUnavailableReason` = `notFound | tooLarge | unreadable` (JSON strings). `byteSize` is set for `tooLarge`.
  - `data` is JSON `Data` (base64), like `transcriptImage`.
  - Limit: `RemoteArtifactAccess.maxBytes = 4 * 1024 * 1024`, in AlasRemoteKit. Above it the host answers `tooLarge` with the size, and clients say to open the artifact on the Mac.
  - Capability: `HostProtocolCapability.artifacts = "host.artifacts.v1"` in the common `served` set, so the app and the headless host both advertise it.
  - Both messages are session-scoped: add them to `RemoteMessageSessionScope` so federated sessions route and are re-prefixed.
- **Authorization.** The session id is resolved through the host's known sessions (`CallersAPI.owner(ofSession:)`); an unknown session is `notFound`. The path and version address the owner's store only; nothing reads the filesystem by path. Delegation-scope tokens already cannot send ordinary Remote requests.
- **Which bytes.** The Version the card names, from the owner's library (`library(forOwnerKey:).data(path:version:)`, which reads under the store lock). A Version no longer kept, an artifact deleted, or an owner removed is `notFound`. Kept artifacts of removed owners are not reachable from cards (spec: the card says it is no longer available).
- **Without the capability** a card shows its title and Version and does not open.
- **HTML viewer policy.** The non-question visual-aid policy on each client: scripts run, HTTPS static resources load, `connect-src 'none'`, no top navigation. Full documents are served as written plus the client's CSP/lockdown injection, as visual aids are today.
- **Unstyled full documents.** Wherever a client draws a full HTML document over the theme background, it adds one zero-specificity rule, `:where(html) { color: var(--alas-text); }` (plus the client's existing theme variables), so a document without styles reads in the theme's text color and any rule of its own wins. Fragments are unchanged (`frame.html` already styles them).
- **Package rules.** AlasRemoteKit stays Foundation/CryptoKit/Observation only. AlasCore must not import SwiftUI/AppKit/WebKit.
- **Tests.** Swift Testing; pure logic and codecs, no view tests. Extend existing suites (`RemoteProtocolTests`, `RemoteSessionGatewayTests`, `NativePeerTranscriptTests`, `RemoteWireCompatibilityTests`, the scope-mapping tests, the RemoteWeb node runners). iOS has no test target: build it.
- **Formatting.** `swiftformat <touched Swift files> --lint` clean before committing.
- **Builds.**
  - App suites: `xcodebuild -project Alas.xcodeproj -scheme Alas -destination 'platform=macOS' -skipPackagePluginValidation -skipMacroValidation -only-testing AlasTests/<Suite> test`.
  - Package: `swift test --package-path Packages/AlasCore --filter <Suite>`.
  - iOS: `cd Mobile && xcodegen && xcodebuild -project AlasMobile.xcodeproj -scheme AlasMobile -destination 'generic/platform=iOS Simulator' ARCHS=arm64 CODE_SIGNING_ALLOWED=NO -skipPackagePluginValidation -skipMacroValidation -quiet build`. Commit the regenerated project only if it changed for new files; `git diff` must show only them.
  - RemoteWeb: `bash scripts/tests/remote-web-wire/run.sh`, `bash scripts/tests/remote-web-visual-aid/run.sh`, `bash scripts/tests/remote-web-transcript-markdown/run.sh`.
  - Only one xcodebuild at a time on this machine: wait until `pgrep -x xcodebuild` is empty.

## Review Focus

1. **A session of another owner, or a made-up session id, never reads anyone's artifact.** Pinned in Task 1 (`readArtifactAnswersOnlyForTheSessionsOwner`).
2. **A 10 MiB artifact** is never base64-encoded into a frame: `tooLarge` with its size. Pinned in Task 1.
3. **An old client** (no `.artifact` row case, no new server messages) keeps showing the fallback text and ignores the answers. Covered by the unchanged `text` field and the unknown-kind fallbacks; pinned in Task 1's compatibility test.
4. **A federated (paired-host) session** routes `readArtifact` to the owning host and gets the answer back with its prefixed id. Pinned in Task 1's scope-mapping test.
5. **A full HTML document with its own dark-on-light styles** keeps them; only an unstyled one changes. Pinned in Task 3's visual-aid runner case.

---

### Task 1: Protocol, capability, gateway and the row case

**Files:**
- Modify: `Packages/AlasCore/Sources/AlasRemoteKit/Protocol/RemoteProtocol.swift` (cases, coding, capability constant)
- Create: `Packages/AlasCore/Sources/AlasRemoteKit/Protocol/RemoteArtifactAccess.swift` (`maxBytes`, `RemoteArtifactUnavailableReason`)
- Modify: `Packages/AlasCore/Sources/AlasRemoteKit/Transcript/RemoteTranscriptRow.swift` (`.artifact(ACPArtifactReference)`)
- Modify: `Packages/AlasCore/Sources/AlasHostCore/Remote/Protocol/RemoteProtocol+Host.swift` (advertise)
- Modify: `Packages/AlasCore/Sources/AlasHostCore/Remote/Gateway/RemoteSessionGateway.swift` (handler)
- Modify: `Packages/AlasCore/Sources/AlasHostCore/Remote/Federation/RemoteMessageSessionScope.swift`
- Modify: every exhaustive switch the new cases break, with the minimum that compiles and keeps today's behavior (iOS `TranscriptSession`/row views, paired-Mac row views, RemoteWeb untouched). A native `.artifact` row draws as its fallback text until Tasks 2 and 4.
- Tests: `AlasTests/Remote/RemoteProtocolTests.swift`, `AlasTests/Remote/RemoteSessionGatewayTests.swift`, `AlasTests/Remote/NativePeerTranscriptTests.swift` (row decode), the existing scope-mapping test suite, and a compatibility case where the shared wire tests live.

- [ ] **Step 1: Failing tests.**
  - `RemoteProtocolTests`: `readArtifact`, `artifactContents` (with bytes) and `artifactUnavailable` (each reason) round-trip, and their JSON `type` values.
  - `RemoteSessionGatewayTests.readArtifactAnswersOnlyForTheSessionsOwner` (or the closest name in the suite's style): a session of owner A with a published artifact gets `artifactContents` with the right bytes and kind; an unknown session id, an unknown path and a version no longer kept each get `notFound`; an artifact over `maxBytes` (use a store with a raised version limit or an injected small `maxBytes`) gets `tooLarge` with its size.
  - Row decode: a wire `artifact` row decodes to `.artifact` with every reference field; malformed `json` falls back to the notice as other kinds do.
  - Scope mapping: both new messages extract and replace their session id.
- [ ] **Step 2:** Run them. Expected: fail to compile.
- [ ] **Step 3: Implement** per the Global Constraints. In the gateway, resolve the owner and read off the main actor where the existing handlers do; check the size before building the answer.
- [ ] **Step 4:** Run the suites, the package tests touched, and the iOS build (the new row case and messages must compile there). `swiftformat` lint.
- [ ] **Step 5: Commit** as `feat(artifacts): serve artifact versions to remote clients`.

### Task 2: Paired Mac card and viewer, and unstyled documents on the Mac

**Files:**
- Modify: `Alas/Sources/Remote/Native/NativePeerTranscriptScroller.swift` (and the row/presentation files it uses) for the `.artifact` row.
- Create: `Alas/Sources/Artifacts/ArtifactContentRenderer.swift` (shared by the tab and the sheet), moving the per-kind drawing out of `ArtifactTabView` without changing the tab.
- Modify: `Alas/Sources/ACP/VisualAid/VisualAidWebPage.swift` (full-document default rule in the theme push).
- Tests: `AlasTests/Remote/NativePeerTranscriptTests.swift` if a decision is extracted (for example "can open" from capability and reference); no view tests.

- [ ] **Step 1:** The row draws `ACPArtifactCard`'s look (title, kind, Version). With `host.artifacts.v1` on the peer, clicking sends `readArtifact` through the peer session channel the paired-Mac transcript already uses for Remote requests (find how it sends `RemoteClientMessage`s and awaits answers; if it only has the host channel, add the request there the same way `transcriptImage` is), then shows a sheet like `showsVisualPreview` with `ArtifactContentRenderer` (HTML via `ArtifactHTMLView`, Markdown via `ACPMarkdownText`, image via the tab's image path, other kinds title and size). `tooLarge` says to open it on that Mac; `notFound` says it is no longer available.
- [ ] **Step 2:** `VisualAidWebPage` adds the zero-specificity default rule when it pushes the theme into a full document. Check that visual aids that are full documents still look as before when they set their own colors.
- [ ] **Step 3:** Build the app; run `NativePeerTranscriptTests` and `TabsManagerTests`. `swiftformat` lint. xcodegen if a file was added; pbxproj diff only shows it.
- [ ] **Step 4: Commit** as `feat(artifacts): open artifact cards from a paired Mac's transcript`.

### Task 3: RemoteWeb card and viewer, and unstyled documents in the browser

**Files:**
- Modify: `Alas/Resources/RemoteWeb/app.js` (render `artifact` rows, request, overlay viewer, answers), `Alas/Resources/RemoteWeb/visual-aid.js` (full-document default rule), CSS where the app's styles live.
- Tests: the node runners under `scripts/tests/remote-web-*` (extend the closest one; add a case to `remote-web-visual-aid` for the default rule on an unstyled vs a styled full document), `AlasTests/Remote/RemoteWebAssetTests.swift` only if it pins asset contents that change.

- [ ] **Step 1:** `renderMessage` draws an artifact card (title, kind, `v<N>`). With `host.artifacts.v1` in `activeCapabilities()`, clicking sends `{type: "readArtifact", sessionId, path, version}` and opens a full-screen overlay: HTML in a `sandbox="allow-scripts"` `srcdoc` iframe built by `visual-aid.js`'s `buildDocument` (CSP and lockdown as for visuals), Markdown through `md()`, images through a blob URL (as transcript images), other kinds title and size. `artifactUnavailable` shows its reason; `tooLarge` says to open it on the Mac. Close with a button and Escape. Without the capability the card does not open.
- [ ] **Step 2:** `buildDocument` adds the default rule for full documents drawn over the dark frame.
- [ ] **Step 3:** Run the RemoteWeb runners and `RemoteWebAssetTests`.
- [ ] **Step 4: Commit** as `feat(artifacts): open artifact cards in the web client`.

### Task 4: iOS card and viewer, and unstyled documents on iOS

**Files:**
- Modify: `Mobile/Sources/Transcript/TranscriptRowView.swift`, `Mobile/Sources/Transcript/TranscriptSession.swift` (send and receive), `Mobile/Sources/Transcript/VisualAidWebView.swift` (default rule).
- Create: `Mobile/Sources/Transcript/ArtifactViewer.swift` (full-screen cover).

- [ ] **Step 1:** The `.artifact` row draws a card (title, kind, `v<N>`); with `host.artifacts.v1` (`HostHub.supports`), tapping requests the bytes through `TranscriptSession` (like `transcriptImage`) and presents a `fullScreenCover` (the `TranscriptImageViewer` pattern): HTML in `VisualAidWebView`, Markdown in the transcript's Markdown renderer, images with `UIImage`, other kinds title and size, with a Close button. Loading, `notFound` and `tooLarge` ("Open it on the Mac") states.
- [ ] **Step 2:** `VisualAidWebView` adds the default rule for full documents.
- [ ] **Step 3:** `cd Mobile && xcodegen`, build for the simulator. Commit the project only for the new file.
- [ ] **Step 4: Commit** as `feat(artifacts): open artifact cards on iPhone`.

### Task 5: Docs and live check

- [ ] `CHANGELOG.md` `[Unreleased]` entry; `docs/manual-test.md` steps for iPhone, the web client and a paired Mac; spec: the 4 MiB limit, the reasons, and the default rule for unstyled documents.
- [ ] Live: the iOS simulator against this Mac's Debug build (pair, open a session with an artifact card, open HTML, Markdown and an oversized one); RemoteWeb in a preview tab; a paired Mac if a second instance is available.
- [ ] Commit as `docs(artifacts): document artifacts on phones and paired Macs`.
