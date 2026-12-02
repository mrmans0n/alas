import Foundation
import JavaScriptCore
import Testing
import WebKit
@testable import Alas

struct RemoteWebAssetTests {
    private func asset(_ relativePath: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let url = root
            .appendingPathComponent("Alas")
            .appendingPathComponent("Resources")
            .appendingPathComponent("RemoteWeb")
            .appendingPathComponent(relativePath)
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func javascriptSource(_ name: String) throws -> String {
        let source = try asset("app.js")
        let start = try #require(source.range(of: "function \(name)("))
        let end = try #require(source.range(of: "\n}", range: start.upperBound..<source.endIndex))
        return String(source[start.lowerBound..<end.upperBound])
    }

    private func javascriptFunction(_ name: String) throws -> JSValue {
        let context = try #require(JSContext())
        context.evaluateScript(try javascriptSource(name))
        #expect(context.exception == nil)
        return try #require(context.objectForKeyedSubscript(name))
    }

    /// The bubble shows attached images instead of their `🖼` labels; mention
    /// lines and the prompt itself stay, even when it reads like a label.
    @Test(arguments: [
        ("see\n\n🖼 a.png\n\n📎 App.swift", [["name": "a.png"]], "see\n\n📎 App.swift"),
        ("🖼 Image", [[String: String]()], ""),
        ("🖼 a.png\n\n🖼 a.png\n\n🖼 b.png", [["name": "a.png"], ["name": "b.png"]], "🖼 a.png"),
        ("hi\n\n🖼 a.png", [["name": "gone.png"]], "hi\n\n🖼 a.png"),
        ("see\n\n🖼 a.png\n\n🖼 Image", [["name": "a.png"]], "see\n\n🖼 Image"),
    ])
    func browserUserBubbleDropsImageLabels(text: String, images: [[String: String]], expected: String) throws {
        let strip = try javascriptFunction("userTextWithoutImageLabels")
        #expect(strip.call(withArguments: [text, images])?.toString() == expected)
    }

    // WebKit image decoding and DOM access require the main thread.
    @MainActor
    @Test func browserRendersHostImageBytesInline() async throws {
        let webView = WKWebView(frame: .zero)
        webView.loadHTMLString("<html><body></body></html>", baseURL: nil)
        #expect(await awaitCondition { !webView.isLoading })
        _ = try await webView.evaluateJavaScript(try asset("marked.min.js"))
        _ = try await webView.evaluateJavaScript(try asset("purify.min.js"))
        _ = try await webView.evaluateJavaScript("function linkifyBareUrls(text) { return text; }")
        for name in ["createTranscriptImageLoader", "isLocalTranscriptImage", "transcriptImageMarkup", "applyTranscriptImage", "loadTranscriptImages", "md"] {
            _ = try await webView.evaluateJavaScript(try javascriptSource(name))
        }
        let result = try await webView.callAsyncJavaScript("""
            const sent = [];
            globalThis.transcriptImageLoader = createTranscriptImageLoader(x => sent.push(x), applyTranscriptImage);
            document.body.innerHTML = md('![screenshot](/tmp/shot.png)');
            const image = document.querySelector('img');
            if (!image || image.getAttribute('src')) return false;
            loadTranscriptImages(document.body, 'peer/session');
            if (sent.length !== 1 || sent[0].type !== 'readTranscriptImage') return false;
            const loaded = new Promise(resolve => {
              const deadline = setTimeout(() => resolve(false), 3000);
              image.addEventListener('load', () => { clearTimeout(deadline); resolve(image.naturalWidth === 1); }, {once:true});
              image.addEventListener('error', () => { clearTimeout(deadline); resolve(false); }, {once:true});
            });
            transcriptImageLoader.receive({type:'transcriptImage', sessionId:'peer/session', path:'/tmp/shot.png',
                data:'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVQIHWP4z8DwHwAFgAI/ScLbtAAAAABJRU5ErkJggg=='});
            return await loaded;
            """, contentWorld: .page) as? Bool
        #expect(result == true)
    }

    // Exercises gateway serialization and browser image decoding together.
    @MainActor
    @Test(arguments: [false, true]) func embeddedToolImagesReachBrowserFromGateway(dataURI: Bool) async throws {
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVQIHWP4z8DwHwAFgAI/ScLbtAAAAABJRU5ErkJggg=="
        let image = ACPMessage.ToolCallAsset.image(data: dataURI ? nil : png,
            uri: dataURI ? "data:image/png;base64," + png : nil, mimeType: "image/png")
        let call = ACPMessage.ToolCall(toolCallId: "image", title: "Screenshot", status: "completed", assets: [image])
        let json = try #require(RemoteSessionGateway.toWire(.toolCall(call), index: 0).json)
        let webView = WKWebView(frame: .zero)
        webView.loadHTMLString("<html><body><pre class='tool-body'></pre></body></html>", baseURL: nil)
        #expect(await awaitCondition { !webView.isLoading })
        for name in ["isLocalTranscriptImage", "applyTranscriptImage", "appendToolImages"] {
            _ = try await webView.evaluateJavaScript(try javascriptSource(name))
        }
        let result = try await webView.callAsyncJavaScript("""
            appendToolImages(document.body, JSON.parse(toolCallJSON).assets);
            const image = document.querySelector('img');
            if (!image) return false;
            return await new Promise(resolve => {
              const deadline = setTimeout(() => resolve(false), 3000);
              image.addEventListener('load', () => { clearTimeout(deadline); resolve(image.naturalWidth === 1); }, {once:true});
              image.addEventListener('error', () => { clearTimeout(deadline); resolve(false); }, {once:true});
            });
            """, arguments: ["toolCallJSON": json], contentWorld: .page) as? Bool
        #expect(result == true)
    }

    @Test func transcriptImageRepliesStayWithTheirSession() throws {
        let function = try javascriptFunction("createTranscriptImageLoader")
        let context = try #require(function.context)
        context.evaluateScript("""
            var sent = [], applied = [];
            var loader = createTranscriptImageLoader(x => sent.push(x), (node, data) => applied.push([node, data]));
            loader.track("first", "peer/a", "/tmp/shot.png");
            loader.track("second", "peer/a", "/tmp/shot.png");
            loader.receive({type:"transcriptImage", sessionId:"peer/b", path:"/tmp/shot.png", data:"wrong"});
            """)
        #expect(context.exception == nil)
        #expect(context.evaluateScript("sent.length").toInt32() == 1)
        #expect(context.evaluateScript("applied.length").toInt32() == 0)
        context.evaluateScript("loader.receive({type:'transcriptImage', sessionId:'peer/a', path:'/tmp/shot.png', data:'png'});")
        #expect(context.evaluateScript("JSON.stringify(applied)").toString() == "[[\"first\",\"png\"],[\"second\",\"png\"]]")
        context.evaluateScript("loader.reset(); loader.receive({type:'transcriptImage', sessionId:'peer/a', path:'/tmp/shot.png', data:'late'});")
        #expect(context.evaluateScript("applied.length").toInt32() == 2)
        context.evaluateScript("loader.track('retry', 'peer/a', '/tmp/shot.png');")
        #expect(context.evaluateScript("sent.length").toInt32() == 2)
    }

    @Test func browserReconnectRetriesInterruptedImages() throws {
        let function = try javascriptFunction("createTranscriptImageLoader")
        let context = try #require(function.context)
        context.evaluateScript("""
            var sent = [], currentSession = 'peer/session', everConnected = false, pendingFirstPairing = null;
            var createState = {open:false}, sideQuestion = null;
            function send(message) { sent.push(message); }
            function clearEscalation() {} function setStatus() {} function connectedLabel() { return 'online'; }
            function hideGate() {} function replayActiveDetailRequest() {} function replayActiveListRequest() {}
            function applyActiveCapabilities() {} function restartLatency() {} var terminals = { reconnected() {} };
            var transcriptImageLoader = createTranscriptImageLoader(send, () => {});
            transcriptImageLoader.track('before', currentSession, '/tmp/shot.png');
            """)
        context.evaluateScript(try javascriptSource("resubscribe"))
        context.evaluateScript(try javascriptSource("onActiveOpen"))
        context.evaluateScript("onActiveOpen(); transcriptImageLoader.track('after', currentSession, '/tmp/shot.png');")
        #expect(context.exception == nil)
        #expect(context.evaluateScript("sent.filter(x => x.type === 'readTranscriptImage').length").toInt32() == 2)
    }

    @Test func browserQueuesEveryImageWithBoundedConcurrency() throws {
        let function = try javascriptFunction("createTranscriptImageLoader")
        let context = try #require(function.context)
        context.evaluateScript("""
            var requests = [], applied = [];
            var loader = createTranscriptImageLoader(x => requests.push(x), (node, data) => applied.push(node));
            for (let i = 0; i < 40; i++) loader.track(i, "session", "/tmp/shot-" + i + ".png");
            """)
        #expect(context.evaluateScript("requests.length").toInt32() == 4)
        context.evaluateScript("""
            while (requests.length) {
              const request = requests.shift();
              loader.receive({type:"transcriptImage", sessionId:request.sessionId, path:request.path, data:"png"});
            }
            """)
        #expect(context.exception == nil)
        #expect(context.evaluateScript("applied.length").toInt32() == 40)
    }

    // Cache-busting versions (`/app.js?v=N`) are bumped routinely. Tests derive
    // them from the assets rather than pinning literals, so a bump only has to
    // touch index.html and sw.js — pinning them here meant every bump silently
    // rotted a dozen unrelated expectations.
    /// Every `"/path?v=N"` reference in `text`, keyed by path.
    private func versionedAssets(in text: String) -> [String: Int] {
        // Held locally rather than in a `static let`: `Regex` is not `Sendable`,
        // so a stored static trips strict concurrency checking.
        let versionedReference = #/"(/[^"?]+)\?v=(\d+)"/#
        var assets: [String: Int] = [:]
        for match in text.matches(of: versionedReference) {
            assets[String(match.1)] = Int(match.2)
        }
        return assets
    }

    /// Where `index.html` requests `path`, ignoring the version.
    private func referencePosition(
        of path: String,
        in html: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws -> String.Index {
        try #require(
            html.range(of: "\(path)?v="),
            "index.html does not reference \(path)",
            sourceLocation: sourceLocation
        ).lowerBound
    }

    /// Asserts `index.html` requests `path` and `sw.js` precaches the same version.
    private func expectReferencedAndPrecached(
        _ path: String,
        html: String,
        sw: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let requested = try #require(
            versionedAssets(in: html)[path],
            "index.html does not reference \(path)",
            sourceLocation: sourceLocation
        )
        let precached = try #require(
            versionedAssets(in: sw)[path],
            "sw.js does not precache \(path)",
            sourceLocation: sourceLocation
        )
        #expect(
            requested == precached,
            "index.html requests \(path)?v=\(requested) but sw.js precaches v=\(precached)",
            sourceLocation: sourceLocation
        )
    }

    /// Asserts `path` is requested before `/app.js`, which depends on it.
    private func expectLoadsBeforeApp(
        _ path: String,
        in html: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let dependency = try referencePosition(of: path, in: html, sourceLocation: sourceLocation)
        let app = try referencePosition(of: "/app.js", in: html, sourceLocation: sourceLocation)
        #expect(
            dependency < app,
            "\(path) must be loaded before /app.js",
            sourceLocation: sourceLocation
        )
    }

    @Test func remoteWebHTMLAndServiceWorkerAgreeOnAssetVersions() throws {
        let html = try asset("index.html")
        let sw = try asset("sw.js")

        // A version the page requests but the worker never precached (or vice
        // versa) leaves the shell fetching an asset that was warmed under a
        // stale URL, which is how a bumped asset reaches users late.
        // terminals.js requests xterm.js's files itself, the first time a terminal opens.
        let requested = try versionedAssets(in: html).merging(versionedAssets(in: asset("terminals.js"))) { page, _ in page }
        #expect(requested == versionedAssets(in: sw))
        #expect(!versionedAssets(in: html).isEmpty)
        #expect(sw.contains(#"const CACHE_NAME = "alas-remote-shell-v"#))
    }

    @Test func remoteHubUpdatesBustPreviouslyCachedPWAAssets() throws {
        let html = try asset("index.html")
        let sw = try asset("sw.js")
        let versions = versionedAssets(in: html)

        #expect((versions["/hub-registry.js"] ?? 0) > 1)
        #expect((versions["/hub-links.js"] ?? 0) > 1)
        #expect((versions["/app.js"] ?? 0) > 90)

        let cacheVersion = try #require(
            sw.matches(of: #/alas-remote-shell-v(\d+)/#).first.flatMap { Int($0.1) }
        )
        #expect(cacheVersion > 72)
    }

    @Test func toolCardsUseExplicitToggleInsteadOfNativeDetails() throws {
        let app = try asset("app.js")
        let css = try asset("style.css")

        #expect(app.contains(#"const d = el("div", "msg m-tool m-collapsible")"#))
        #expect(app.contains("setCardOpen"))
        #expect(app.contains(#"setAttribute("aria-expanded""#))
        #expect(app.contains("function toolBody"))
        #expect(app.contains(#""toolCallId""#))
        #expect(!app.contains(#"const d = el("details", "msg m-tool")"#))
        #expect(!css.contains(".m-tool > summary"))
    }

    @Test func toolCardsAlwaysExposeCollapsedMetadata() throws {
        let app = try asset("app.js")
        let css = try asset("style.css")

        #expect(app.contains("function toolCollapsedPreview"))
        #expect(app.contains("function toolDisplayName"))
        #expect(app.contains("function toolMetadataRows"))
        #expect(app.contains(#""toolCallId""#))
        #expect(app.contains(#""rawInput""#))
        #expect(app.contains(#""params""#))
        #expect(app.contains(#"toggle.append(el("span", "tool-verb", verb), el("span", "tool-cmd", name || preview));"#))
        #expect(app.contains(#"preview || toolCollapsedPreview(tc)"#))
        #expect(css.contains(".tool-verb"))
        #expect(css.contains(".tool-cmd"))
        #expect(css.contains(".tool-toggle"))
    }

    @Test func remoteSessionOrderingAssetsAreLoadedAndCached() throws {
        let html = try asset("index.html")
        let sw = try asset("sw.js")

        try expectLoadsBeforeApp("/session-ordering.js", in: html)
        try expectReferencedAndPrecached("/session-ordering.js", html: html, sw: sw)
        try expectReferencedAndPrecached("/app.js", html: html, sw: sw)
        try expectReferencedAndPrecached("/style.css", html: html, sw: sw)
    }

    @Test func remoteWebToolRowsAvoidNativeButtonRenderingOnMobileSafari() throws {
        let app = try asset("app.js")
        let html = try asset("index.html")
        let sw = try asset("sw.js")

        #expect(app.contains(#"const toggle = el("div", "tool-toggle")"#))
        #expect(app.contains(#"toggle.setAttribute("role", "button")"#))
        #expect(app.contains("toggle.tabIndex = 0"))
        #expect(app.contains("function handleCardToggleKeydown"))
        #expect(!app.contains(#"const button = el("button", "tool-toggle")"#))
        try expectReferencedAndPrecached("/app.js", html: html, sw: sw)
        try expectReferencedAndPrecached("/style.css", html: html, sw: sw)
    }

    @Test func remoteBareURLLinkifierPreservesIndentedCodeBlocks() throws {
        let app = try asset("app.js")

        #expect(app.contains("function markdownIndentedCodeBlockLine"))
        #expect(app.contains("function markdownBlankLine"))
        #expect(app.contains("function markdownAllowsIndentedCodeBlockAfterLine"))
        #expect(app.contains("function markdownThematicBreakLine"))
        #expect(app.contains("function rawHtmlBlockEndsAtBlankLine"))
        #expect(app.contains("function markdownReferenceDefinitionDestinationContent"))
        #expect(app.contains("isAngleBracketDestination"))
        #expect(app.contains("markdownThematicBreakLine(line)"))
        #expect(app.contains("markdownIndentedCodeBlockLine(line)"))
        #expect(app.components(separatedBy: "rawHtmlBlockEndsAtBlankLine(line, openingHtmlBlockTag)").count == 3)
        #expect(app.contains("if (canStartTitleQuote) return -1;"))
        #expect(app.contains("function markdownEmphasisDelimiterRunBeforeUrlStart"))
    }

    @Test func repoFilterModuleExposesPureHelpers() throws {
        let js = try asset("repo-filter.js")
        let html = try asset("index.html")
        let sw = try asset("sw.js")

        #expect(js.contains("function repoTileColor(name)"))
        #expect(js.contains("function repoInitials(name)"))
        #expect(js.contains("function worktreeIsPrimaryBranch(name)"))
        #expect(js.contains("function worktreeIsActive(worktree)"))
        #expect(js.contains("function worktreeIsDirty(worktree)"))
        #expect(js.contains("function relativeTimeShort(updatedAtMs, nowMs)"))
        #expect(js.contains("function diffBarSegments(added, deleted)"))
        #expect(js.contains("function sectionMatchesFilter(section, filter)"))
        #expect(js.contains("function sectionMatchesQuery(section, query)"))
        #expect(js.contains("function sectionCounts(sections)"))
        #expect(js.contains("globalThis.RemoteRepoFilter ="))
        // Pure module: no DOM access.
        #expect(!js.contains("document."))
        #expect(!js.contains("window."))

        try expectLoadsBeforeApp("/repo-filter.js", in: html)
        try expectReferencedAndPrecached("/repo-filter.js", html: html, sw: sw)
    }

    @Test(arguments: [
        ("transcript-markdown.js", "RemoteTranscriptMarkdown"),
        ("turn-changes.js", "RemoteTurnChanges"),
        ("artifacts.js", "RemoteArtifacts"),
    ])
    func transcriptModulesAreLoadedBeforeApp(file: String, global: String) throws {
        let js = try asset(file)
        let html = try asset("index.html")
        let sw = try asset("sw.js")

        #expect(js.contains("globalThis.\(global) ="))
        // Pure module: no DOM access.
        #expect(!js.contains("document."))
        #expect(!js.contains("window."))

        try expectLoadsBeforeApp("/\(file)", in: html)
        try expectReferencedAndPrecached("/\(file)", html: html, sw: sw)
    }

    @Test func repoHeadersAreCollapsibleWithColorTiles() throws {
        let js = try asset("app.js")
        let css = try asset("style.css")

        #expect(js.contains("let repoOverrides = new Map();"))
        #expect(js.contains("function defaultSectionExpanded(section)"))
        #expect(js.contains("function renderRepoHeader(section, expanded, forceExpanded)"))
        #expect(js.contains("RemoteRepoFilter.repoTileColor(section.title)"))
        #expect(js.contains("RemoteRepoFilter.repoInitials(section.title)"))
        #expect(js.contains("repoOverrides.has(section.id)"))
        #expect(js.contains("repoOverrides.set(section.id, !expanded);"))
        #expect(css.contains(".rh {"))
        #expect(css.contains(".chev {"))
        #expect(css.contains(".tile {"))
        #expect(css.contains(".cnt {"))
    }

    // Rename is reachable only from the session's own header now — the
    // repos list shows a worktree card's branch as its identity, not a
    // custom session title, so there is no per-row rename affordance to
    // preserve there (see sessionRenameUpdatesTheCachedListedSessionsEntry
    // for the cache-consistency half of the rename flow).
    @Test func remoteWebExposesSessionRenameControls() throws {
        let app = try asset("app.js")
        let css = try asset("style.css")
        let html = try asset("index.html")

        #expect(html.contains(#"id="detail-title""#))
        #expect(html.contains(#"id="detail-rename""#))
        #expect(html.contains(#"id="rename-sheet" class="sheet hidden" role="dialog""#))
        #expect(html.contains(#"aria-labelledby="rename-title""#))
        #expect(html.contains(#"id="rename-input""#))
        #expect(html.contains(#"aria-label="Session title""#))
        #expect(app.contains(#"type: "renameSession""#))
        #expect(app.contains("function showRenameSheet"))
        #expect(app.contains(#"case "sessionRenamed""#))
        #expect(app.contains(#"$("detail-rename").onclick = () => { if (currentSession) showRenameSheet(currentSession); };"#))
        #expect(css.contains(".iconbtn"))
        #expect(css.contains("#detail-title"))
        #expect(css.contains(".sheet-input"))
    }

    @Test func sessionNavBarShowsStreamingStateAndBranch() throws {
        let html = try asset("index.html")
        let js = try asset("app.js")
        let css = try asset("style.css")

        #expect(html.contains(#"id="detail-subtitle""#))
        #expect(js.contains("function setDetailSubtitle(sessionId)"))
        #expect(js.contains(#"lastStreamingState === "idle" ? "idle" : "streaming""#))
        #expect(js.contains("setDetailSubtitle(id)"))
        #expect(css.contains("#detail-subtitle"))
    }

    @Test func configSheetScrollsWhenModelListOverflows() throws {
        let html = try asset("index.html")
        let css = try asset("style.css")

        // The config sheet content lives in a dedicated scroll region so that a
        // long model list stays reachable instead of overflowing off the top of
        // the viewport (the sheet is anchored to the bottom via align-items: flex-end).
        #expect(html.contains(#"<div id="cfg-scroll">"#))
        #expect(css.contains("#cfg .sheet-card { max-height: min(85vh, 640px); display: flex; flex-direction: column; }"))
        #expect(css.contains("#cfg-scroll { min-height: 0; overflow-y: auto; -webkit-overflow-scrolling: touch; }"))
        #expect(css.contains("#cfg-close { flex: 0 0 auto; }"))
    }

    @Test func messageRowsDoNotShrinkInTranscriptFlexColumn() throws {
        let css = try asset("style.css")

        // #messages is a flex column; its children must not shrink or tool cards
        // (overflow: hidden → automatic min-size 0) collapse to ~1px lines once
        // the transcript fills the viewport.
        #expect(css.contains("#messages > * { flex-shrink: 0; }"))
    }

    @Test func remoteWebIncludesNewSessionControls() throws {
        let html = try asset("index.html")
        #expect(html.contains(#"id="fab-new-session""#))
        #expect(html.contains(#"id="new-session-sheet""#))
        #expect(html.contains(#"id="worktree-search""#))
    }

    @Test func bottomTabBarSwitchesRepoAndSettingsWithFAB() throws {
        let html = try asset("index.html")
        let js = try asset("app.js")
        let css = try asset("style.css")

        #expect(html.contains(#"id="bottom-tabbar""#))
        #expect(html.contains(#"id="tab-repos""#))
        #expect(html.contains(#"id="tab-settings""#))
        #expect(html.contains(#"id="fab-new-session""#))
        #expect(html.contains(#"<section id="settings" class="view hidden">"#))
        #expect(!html.contains(#"id="new-session" aria-label"#))

        #expect(js.contains(#"let topLevelTab = "repos";"#))
        #expect(js.contains("function showRepos()"))
        #expect(js.contains("function showSettings()"))
        #expect(js.contains(#"$("fab-new-session").onclick = showCreateSheet;"#))
        #expect(js.contains(#"$("tab-repos").addEventListener("click", showRepos);"#))
        #expect(js.contains(#"$("tab-settings").addEventListener("click", showSettings);"#))

        #expect(css.contains("#bottom-tabbar"))
        #expect(css.contains("#fab-new-session"))
    }

    @Test func remoteWebIncludesNewSessionMessageTypes() throws {
        let js = try asset("app.js")
        #expect(js.contains(#"type: "listWorktrees""#))
        #expect(js.contains(#"type: "listAgents""#))
        #expect(js.contains(#"type: "createSession""#))
        #expect(js.contains(#"case "worktreeList""#))
        #expect(js.contains(#"case "agentList""#))
        #expect(js.contains(#"case "sessionCreated""#))
        #expect(js.contains(#"case "createSessionFailed""#))
    }

    @Test func remoteWebIntegratesWorktreeCreationController() throws {
        let html = try asset("index.html")
        let js = try asset("app.js")
        let creation = try asset("worktree-creation.js")
        let sw = try asset("sw.js")

        try expectLoadsBeforeApp("/worktree-creation.js", in: html)
        #expect(js.contains("const worktreeCreation = RemoteWorktreeCreation.createFlow(send);"))
        #expect(js.contains(#"case "projectList":"#))
        #expect(js.contains(#"case "branchList":"#))
        #expect(js.contains(#"case "branchListFailed":"#))
        #expect(js.contains(#"case "worktreeSessionCreated":"#))
        #expect(js.contains(#"case "worktreeSessionCreationFailed":"#))
        #expect(js.contains("worktreeCreation.disconnect();"))
        #expect(js.contains(#"worktreeCreation.markRecoveryListLoaded("sessions");"#))
        #expect(js.contains(#"worktreeCreation.markRecoveryListLoaded("worktrees");"#))
        #expect(js.contains("function reloadNewWorktreeCatalog()"))
        #expect(js.contains("worktreeCreation.reloadCatalog();"))
        #expect(js.contains("reloadNewWorktreeCatalog();"))
        #expect(js.contains("worktreeCreation.reconcileAgents(createState.agents);"))
        #expect(!js.contains("`Worktree created. ${creationError.message}`"))
        #expect(creation.contains(#"type: "listProjects""#))
        #expect(creation.contains(#"type: "createWorktreeSession""#))
        #expect(creation.contains("function reloadCatalog()"))
        #expect(creation.contains("function reconcileAgents(agents)"))
        try expectReferencedAndPrecached("/worktree-creation.js", html: html, sw: sw)
    }

    @Test func remoteWebScopesBranchFailuresToTheBaseBranchControl() throws {
        let html = try asset("index.html")
        let js = try asset("app.js")

        #expect(html.contains(#"id="create-error" class="sheet-error hidden" role="alert" aria-live="assertive""#))
        #expect(html.contains(#"id="branch-status" class="form-guidance" role="status""#))
        #expect(html.contains(#"id="retry-branches""#))
        #expect(js.contains("creationState.error && creationState.error.stage !== \"branches\""))
        #expect(js.contains("worktreeCreation.canRetry()"))
    }

    @Test func remoteWebClearsSessionSheetsWhenOpeningSession() throws {
        let js = try asset("app.js")

        #expect(js.contains("function hideCreateSheet(force)"))
        #expect(js.contains("const forced = force === true;"))
        #expect(js.contains("function clearSessionSheetsForOpen()"))
        #expect(js.contains("hidePermission();"))
        #expect(js.contains("hideQuestion();"))
        #expect(js.contains("hideElicitation();"))
        #expect(js.contains("hideConfig();"))
        #expect(js.contains("hideRenameSheet();"))
        #expect(js.contains("hideCreateSheet(true);"))
        #expect(js.contains("clearSessionSheetsForOpen();"))
        #expect(js.contains("let deferredCreatePrompt = null;"))
        #expect(js.contains("function handlePromptRequest(kind, sessionId, payload)"))
        #expect(js.contains("deferredCreatePrompt = { kind, sessionId, payload };"))
        #expect(js.contains("function replayDeferredCreatePrompt()"))
        #expect(js.contains("deferredCreatePrompt = null;"))
        #expect(js.contains("function clearDeferredCreatePrompt(kind, sessionId)"))
        #expect(js.contains("function failCreateOnDisconnect()"))
        #expect(js.contains(#"createState.error = wasBusy ? "Connection lost. Reconnect and try again." : "Connection lost. Reconnecting...";"#))
        #expect(js.contains("function requestCreateLists()"))
        #expect(js.contains("if (createState.open) {"))
        #expect(js.contains("requestCreateLists();"))
        #expect(js.contains(#"case "permissionRequest": handlePromptRequest("permission", msg.sessionId, msg.payload);"#))
        #expect(js.contains(#"case "questionRequest": handlePromptRequest("question", msg.sessionId, msg.payload);"#))
        #expect(js.contains(#"case "elicitationRequest": handlePromptRequest("elicitation", msg.sessionId, msg.payload);"#))
        #expect(js.contains(#"clearDeferredCreatePrompt("permission", msg.sessionId);"#))
        #expect(js.contains(#"clearDeferredCreatePrompt("question", msg.sessionId);"#))
        #expect(js.contains(#"clearDeferredCreatePrompt("elicitation", msg.sessionId);"#))
    }

    @Test func remoteWebRefreshesCreateSelectionsFromServerLists() throws {
        let js = try asset("app.js")

        #expect(js.contains("createState.worktrees = msg.worktrees || [];"))
        #expect(js.contains("!createState.worktrees.some(w => w.id === createState.selectedWorktreeId)"))
        #expect(js.contains("createState.agents = msg.agents || [];"))
        #expect(js.contains("!!createState.selectedWorktreeId && !!createState.selectedAgentId"))
        #expect(js.contains("worktrees: [],"))
        #expect(js.contains("agents: [],"))
    }

    @Test func remoteElicitationSerializerPreservesRequiredAndOptionalSemantics() throws {
        let js = try asset("app.js")

        #expect(js.contains("const hasDefault = field.defaultValue !== null && field.defaultValue !== undefined;"))
        #expect(js.components(separatedBy: "if (!field.required && !state.touched) continue;").count == 3)
        #expect(js.contains("function elicitationRequiredValueIsMissing(field, value)"))
        #expect(js.contains(#"["date", "date-time", "email", "uri"].includes(field.format)"#))
        #expect(js.contains("if (field.minLength && field.minLength > 0) return true;"))
        #expect(js.contains("return !new RegExp(field.pattern).test(value);"))
        #expect(js.contains("return showElicitationError(`Enter a value for ${field.title}.`);"))
        #expect(js.contains(#"!field.required && (field.type === "number" || field.type === "integer") && input.value.trim() === """#))
        #expect(js.contains(#"!field.required && field.type === "string" && input.value === """#))
        #expect(js.contains("if (!Number.isInteger(value)) return showElicitationError(`Enter a whole number for ${field.title}.`);"))
        #expect(!js.contains("Number.parseInt(input.value, 10)"))
        #expect(js.contains(#"field.format === "email" ? "email""#))
        #expect(js.contains(#"field.format === "uri" ? "url""#))
        #expect(js.contains("function elicitationFormatIsValid(field, value)"))
        #expect(!js.contains("input.pattern = field.pattern;"))
        #expect(js.contains("if (!new RegExp(field.pattern).test(value)) return false;"))
        #expect(js.contains("function elicitationDateTimeLocalValue(raw)"))
        #expect(js.contains(#"if (field.format === "date-time") input.step = "0.001";"#))
        #expect(js.contains("date.getMilliseconds()"))
        #expect(js.contains(#"!["string", "number", "integer", "boolean", "array"].includes(field.type)"#))
        #expect(js.contains("elicitationInputs.set(field.key, { field, unsupported: true });"))
        #expect(js.contains("if (field.required) return showElicitationError(`Cannot submit the unsupported field ${field.title}.`);"))

        let formSend = try #require(js.range(of: #"send({ type: "elicitationResponse", sessionId, requestId: payload.requestId, action: "accept", content });"#))
        let validationHelper = try #require(js.range(of: "function elicitationRequiredValueIsMissing"))
        #expect(!js[formSend.upperBound..<validationHelper.lowerBound].contains("hideElicitation();"))

        let urlAccept = try #require(js.range(of: #"send({ type: "elicitationResponse", sessionId, requestId: payload.requestId, action: "accept" });"#))
        let urlNavigation = try #require(js.range(of: "opened.location.replace(payload.url);"))
        #expect(urlAccept.lowerBound < urlNavigation.lowerBound)
    }

    @Test func remoteWebCompactsHeaderOnNarrowScreens() throws {
        let css = try asset("style.css")

        #expect(css.contains("@media (max-width: 360px)"))
        #expect(css.contains("#status.chip { font-size: 0;"))
        #expect(css.contains("#status.chip::before"))
    }

    // Regression: the redesign's `#bar` layout keeps back/title/rename/status
    // pill on the list AND in a session, which is exactly what the narrow
    // compacting rule above protects — pin that it survives layout changes to
    // `#bar` (unlike `#detail-title`'s hide-on-narrow-screens rule, which the
    // design mock explicitly contradicts by showing the session title, and
    // was dropped rather than preserved).
    @Test func detailBarHidesTheOkStatusPillButKeepsBadOrConnectingVisible() throws {
        let css = try asset("style.css")

        #expect(css.contains(#"#bar.is-detail #status[data-state="ok"] { display: none; }"#))
        #expect(!css.contains(#"#bar.is-detail #status { display: none; }"#))
    }

    // Regression: syncing the fixed shell to visualViewport immediately during
    // page load can capture Safari's transient, shorter viewport before its
    // toolbar settles, leaving an unpainted strip above the browser controls.
    @Test func remoteWebDoesNotTrackVisualViewportUntilInputFocus() throws {
        let js = try asset("app.js")
        let viewportSetup = try #require(js.range(of: "const vp = window.visualViewport;").map { js[$0.lowerBound...] })

        #expect(viewportSetup.contains("const beginViewportTracking = () =>"))
        #expect(viewportSetup.contains(#"document.addEventListener("focusin", (event) => {"#))
        #expect(viewportSetup.contains(#"event.target.matches("input, textarea, select")"#))
        let trackingStart = try #require(viewportSetup.range(of: "const beginViewportTracking = () =>")?.lowerBound)
        #expect(!viewportSetup[..<trackingStart].contains(#"vp.addEventListener("resize", syncViewport);"#))
        #expect(!viewportSetup[..<trackingStart].contains(#"vp.addEventListener("scroll", syncViewport);"#))
        let trackingSetup = viewportSetup[trackingStart...]
        #expect(trackingSetup.contains(#"vp.addEventListener("resize", syncViewport);"#))
        #expect(trackingSetup.contains(#"vp.addEventListener("scroll", syncViewport);"#))
    }

    @Test func remoteWebSpeaksIncrementalTranscriptProtocol() throws {
        let js = try asset("app.js")
        #expect(js.contains(#"case "transcriptPage""#))
        #expect(js.contains(#"case "stopPending""#))
        #expect(js.contains(#"type: "fetchOlder""#))
        let fileEdit = try #require(js.range(of: #"m.kind === "fileEdit""#).map { js[$0.lowerBound...].prefix(140) })
        #expect(fileEdit.contains(#"m.text || legacyFileEditPath(m.json) || "file""#))
        #expect(!fileEdit.contains("jparse(m.json)"))
    }

    @Test func remoteWebStopDoesNotTakeOverFirst() throws {
        let js = try asset("app.js")
        let stopHandler = try #require(js.range(of: #"$("stop").onclick"#).map { js[$0.lowerBound...].prefix(220) })
        #expect(!stopHandler.contains("ensureWriter"))
    }

    // Regression (codex review, PR #775): applyPage used to clear the
    // shared (single-session) olderFetchInFlight/loading-row state BEFORE
    // checking whether the page belonged to the currently open session —
    // so a stale page for a session the user already left could clear the
    // CURRENT session's own in-flight backfill indicator and allow a
    // duplicate fetch while the real request was still pending.
    @Test func applyPageChecksSessionBeforeClearingSharedInFlightState() throws {
        let js = try asset("app.js")
        let body = try #require(js.range(of: "function applyPage(msg) {").map { js[$0.lowerBound...].prefix(400) })
        let sessionCheckIndex = try #require(body.range(of: "msg.sessionId !== currentSession")?.lowerBound)
        let clearInFlightIndex = try #require(body.range(of: "olderFetchInFlight = false")?.lowerBound)
        #expect(
            sessionCheckIndex < clearInFlightIndex,
            "the sessionId check must run before clearing shared in-flight state"
        )
    }

    @Test func serviceWorkerKeepsControlAndDiagnosticRoutesNetworkOnly() throws {
        let sw = try asset("sw.js")

        #expect(sw.contains(#"url.pathname === "/pair""#))
        #expect(sw.contains(#"url.pathname === "/ws""#))
        #expect(sw.contains(#"url.pathname === "/health""#))
        #expect(sw.contains(#"url.pathname === "/remote-info""#))
        #expect(sw.contains(#"url.pathname.startsWith("/api/")"#))
        #expect(!sw.contains(#""/health","#))
        #expect(!sw.contains(#""/remote-info","#))
    }

    @Test(arguments: [("idle", false, false, "hidden"), ("idle", false, true, "stop"), ("idle", true, true, "send"),
                      ("streaming", false, false, "stop"), ("sending", true, false, "queue"),
                      ("awaitingPermission", false, true, "stop"), ("awaitingInput", true, true, "queue")])
    func remoteWebDerivesComposerActionLikeNativePane(state: String, hasText: Bool, backgroundWork: Bool, expected: String) throws {
        let action = try javascriptFunction("composerAction")
        #expect(action.call(withArguments: [state, hasText, backgroundWork])?.toString() == expected)
    }

    @Test func remoteWebRendersQueueSplitCapsule() throws {
        let html = try asset("index.html")
        let css = try asset("style.css")

        #expect(html.contains(#"id="queue-capsule""#))
        #expect(html.contains(#"id="queue-primary""#))
        #expect(html.contains(#"id="queue-menu""#))
        #expect(html.contains(#"id="queue-badge""#))
        #expect(html.contains(#"id="steer-sheet""#))
        #expect(html.contains(#"id="steer-now""#))
        #expect(html.contains(#"id="steer-stop""#))
        #expect(css.contains("#queue-capsule"))
        #expect(css.contains("#queue-badge"))
    }

    @Test func remoteWebHandlesQueueStateMessage() throws {
        let js = try asset("app.js")

        #expect(js.contains(#"case "queueState""#))
        #expect(js.contains("function applyQueueState(msg)"))
        #expect(js.contains("let queueItems = [];"))
    }

    @Test func remoteWebRendersChipsFromSessionConfig() throws {
        let js = try asset("app.js")
        let html = try asset("index.html")

        #expect(js.contains(#"type: "setConfigOption""#))
        #expect(js.contains("function renderChipSections(chips)"))
        #expect(html.contains(#"id="cfg-chips""#))
    }

    @Test func remoteWebDisplaysScheduledQueueDeadlines() throws {
        let js = try asset("app.js")

        #expect(js.contains("function queuedStatus(item)"))
        #expect(js.contains("Scheduled for"))
    }

    // Regression (review, task 6): pendingAttachments feeds hasText in
    // composerAction, but the mutation sites (attach picker, chip removal,
    // restoreRejectedPrompt) only ever called renderChips(), never
    // renderDriveBar() — so attaching or removing an image-only message's
    // photo could leave Send/Queue stuck hidden until some unrelated event
    // happened to recompute the button. renderChips is the common funnel for
    // all three mutations, so the fix lives there.
    @Test func renderChipsRecomputesComposerActionOnAttachmentChanges() throws {
        let js = try asset("app.js")

        let body = try #require(js.range(of: "function renderChips() {").map { js[$0.lowerBound...].prefix(900) })
        let closingBrace = try #require(body.range(of: "\n}"))
        #expect(body[..<closingBrace.lowerBound].contains("renderDriveBar(lastStreamingState);"))
    }

    // Regression (review, task 6): the CSS fix for `#queue-badge` (Finding 2)
    // styles the badges purely by id, and renderQueueBadges selects by id
    // too — so the `queue-badge` class on the badge spans no longer has any
    // reader and must not linger as a dead attribute implying a styling
    // mechanism that doesn't exist.
    @Test func badgeSpansDoNotCarryTheVestigialQueueBadgeClass() throws {
        let html = try asset("index.html")

        #expect(!html.contains(#"class="queue-badge hidden""#))
        #expect(html.contains(#"id="send-badge" class="hidden""#))
        #expect(html.contains(#"id="queue-badge" class="hidden""#))
    }

    @Test func remoteWebRendersQueuedBubblesOutsideTheTranscriptScroller() throws {
        let html = try asset("index.html")
        let js = try asset("app.js")
        let css = try asset("style.css")

        #expect(html.contains(#"<div id="queued" class="hidden"></div>"#))
        #expect(js.contains("function renderQueue()"))
        #expect(js.contains(#"el("div", "queued-bubble")"#))
        #expect(js.contains("function setQueuedOpen(id)"))
        #expect(js.contains("function queueAction(type, itemId, extra)"))
        #expect(css.contains("#queued"))
        #expect(css.contains(".queued-bubble"))
        #expect(css.contains(".queued-actions"))
    }

    @Test func queuedBubblesDispatchEveryQueueVerb() throws {
        let js = try asset("app.js")

        #expect(js.contains(#""queueForceSend""#))
        #expect(js.contains(#""queueRemove""#))
        #expect(js.contains(#""queueRetry""#))
        #expect(js.contains(#""queueEdit""#))
        #expect(js.contains(#""queueClear""#))
        #expect(js.contains(#""queueMove""#))
        #expect(js.contains(#""queuePromote""#))
        #expect(js.contains(#"case "queueEditRestored""#))
    }

    /// Same queue and expectations as the native peer composer's test.
    @Test func queuedBubblesMoveByTheNativeRowRules() throws {
        let targets = try javascriptFunction("queueMoveTargets").call(withArguments: [[
            ["id": "head", "status": "sending"],
            ["id": "a", "status": "pending"],
            ["id": "b", "status": "pending"],
            ["id": "later", "status": "pending", "scheduledAt": 1_800_000_000_000],
        ]])
        func target(_ id: String, _ direction: String) -> String? {
            let value = targets?.objectForKeyedSubscript(id)?.objectForKeyedSubscript(direction)
            return value?.isString == true ? value?.toString() : nil
        }
        #expect(target("a", "up") == nil)
        #expect(target("a", "down") == "b")
        #expect(target("b", "up") == "a")
        #expect(target("b", "down") == nil)
        #expect(target("later", "up") == nil)
        #expect(targets?.objectForKeyedSubscript("head")?.isUndefined == true)
    }

    /// A folder session hides Changes and never sends `listChanges`; an older
    /// host's summary without the flag reads as a git worktree.
    @Test func folderSummaryIsRecognizedOnlyWhenFlagged() throws {
        let isFolder = try javascriptFunction("isFolderSummary")
        func check(_ summary: Any) -> Bool? { isFolder.call(withArguments: [summary])?.toBool() }
        #expect(check(["worktree": ["isFolder": true]]) == true)
        #expect(check(["worktree": ["branch": "main"]]) == false)
        #expect(check(NSNull()) == false)
        let source = try asset("app.js")
        #expect(source.contains("if (!currentSession || isFolderSummary(listedSessions.get(currentSession))) return;"))
    }

    @Test(arguments: [
        ("/rev", 4, 0, "rev"), ("fix it /$skill", 14, 7, "$skill"), ("abc/rev", 7, nil, nil), ("/rev iew", 8, nil, nil),
    ] as [(String, Int, Int?, String?)])
    func slashPickerOpensOnTheSameTokenAsTheNativeComposer(text: String, caret: Int, start: Int?, query: String?) throws {
        let token = try javascriptFunction("slashToken").call(withArguments: [text, caret])
        if let start, let query {
            #expect(token?.objectForKeyedSubscript("start")?.toInt32() == Int32(start))
            #expect(token?.objectForKeyedSubscript("query")?.toString() == query)
        } else {
            #expect(token?.isNull == true)
        }
    }

    @Test(arguments: [("@", 1), ("see @Alas/App.swift", 18), ("mail a@b", 8), ("@done next", 10), ("x\n@a#b", 6)])
    func mentionPickerOpensOnTheSameTokenAsTheNativeComposer(text: String, caret: Int) throws {
        let token = try javascriptFunction("mentionToken").call(withArguments: [text, caret])
        let native = RemoteComposerText.activeMentionToken(in: text as NSString, caret: caret)
        #expect(token?.isNull == (native == nil))
        #expect(native.map { token?.objectForKeyedSubscript("start")?.toInt32() == Int32($0.start) } ?? true)
        #expect(native.map { token?.objectForKeyedSubscript("query")?.toString() == $0.query } ?? true)
    }

    @Test(arguments: [
        ("fix @App now", ["a"], "App"), ("fix @Apple", [], "App"), ("see @App, then", ["a"], "App"),
        ("x@App", [], "App"), ("Review @App.", ["a"], "App"), ("open @App.swift", [], "App"),
        // Two picks share a name: one marker keeps the first only.
        ("@App and @App", ["a", "b"], "App"), ("@App alone", ["a"], "App"),
        // A marker counts once: the longer name claims it.
        ("@App.", ["b"], "App."), ("@App @App.", ["a", "b"], "App."),
    ] as [(String, [String], String)])
    func sendsOnlyMentionsWhoseWholeMarkerRemains(text: String, expected: [String], secondName: String) throws {
        let mentions = [("a", "App"), ("b", secondName)].map {
            RemoteMention(kind: RemoteMention.file, value: $0.0, name: $0.1)
        }
        #expect(RemoteComposerText.liveMentions(mentions, in: text).map(\.value) == expected)
        let live = try javascriptFunction("liveMentions")
        live.context.setObject(mentions.map { ["kind": $0.kind, "value": $0.value, "name": $0.name] },
                               forKeyedSubscript: "pendingMentions" as NSString)
        let values = (live.call(withArguments: [text])?.toArray() as? [[String: Any]])?.compactMap { $0["value"] as? String }
        #expect(values == expected)
    }

    @MainActor
    @Test func slashPickerRanksLikeTheNativePicker() throws {
        let commands = ["/review", "/init", "/init", "/compact", "/inspect"].map { ["command": $0] }
        let ranked = try javascriptFunction("filterSlashCommands").call(withArguments: [commands, "in"])
        let names = (ranked?.toArray() as? [[String: Any]])?.compactMap { $0["command"] as? String }
        let model = ACPSlashPickerModel(suggestions: commands.map { ACPPromptSuggestion(command: $0["command"]!, description: nil) })
        model.setQuery("in")
        #expect(names == model.filtered.map(\.command))
    }

    @Test(arguments: [(0, 0, nil, true), (0, 0, true, true), (0, 0, false, false),
                      (1, 0, nil, false), (0, 1, nil, false)] as [(Int, Int, Bool?, Bool)])
    func queueEditsPreserveProtectedPayloads(images: Int, resources: Int, canRemove: Bool?, expected: Bool) throws {
        let canEdit = try javascriptFunction("canEditQueuedPrompt")
        var item: [String: Any] = ["imageCount": images, "resourceCount": resources]
        if let canRemove { item["canRemove"] = canRemove }
        #expect(canEdit.call(withArguments: [item])?.toBool() == expected)
    }

    @Test(arguments: [("insertMessage", false), ("insertMessage", true), ("upsertMessage", false), ("upsertMessage", true)])
    func hiddenTranscriptMarkersRetirePreviouslyVisibleContent(function: String, previouslyVisible: Bool) throws {
        let apply = try javascriptFunction(function)
        let context = try #require(apply.context)
        context.evaluateScript("""
        const messages = new Map();
        const messageNodes = new Map();
        let removed = false;
        """)
        if previouslyVisible {
            context.evaluateScript("messageNodes.set('row', { dataset: {}, remove() { removed = true; } });")
        }
        let marker: [String: Any] = ["stableId": "row", "index": 11, "isHidden": true]
        apply.call(withArguments: [marker, NSNull()])
        #expect(context.exception == nil)
        #expect(context.evaluateScript("removed")?.toBool() == previouslyVisible)
        #expect(context.evaluateScript("messageNodes.has('row')")?.toBool() == false)
        #expect(context.evaluateScript("messages.get('row').index")?.toInt32() == 11)
        #expect(context.evaluateScript("messages.get('row').isHidden")?.toBool() == true)
    }

    // Regression (final branch review): native never renders a `.sending`
    // queue item (ACPTranscriptQueuePolicy.shouldRenderQueueBubble returns
    // false for it) — flushQueueIfIdle marks the head `.sending` while it's still in
    // session.queue, and sendNow records the same prompt into the
    // transcript, so a `.sending` bubble here would double-show that text
    // for the whole duration of the queued turn. renderQueue() must filter
    // `.sending` out before building any rows, not merely gate a row's
    // actions/status on it.
    @Test func sendingQueueItemsAreSkippedEntirely() throws {
        let js = try asset("app.js")
        let body = try #require(js.range(of: "function renderQueue() {").map { js[$0.lowerBound...].prefix(1250) })
        #expect(body.contains(#"const visible = queueItems.filter(i => i.status !== "sending");"#))
        #expect(body.contains("visible.forEach(item => box.appendChild(queuedRow(item)));"))
        #expect(!body.contains("queueItems.forEach(item => box.appendChild(queuedRow(item)));"))
        // queuedRow itself no longer branches on status — every row it builds
        // is implicitly `.pending` since renderQueue() filters upstream.
        #expect(!js.contains(#"item.status === "pending""#))
        #expect(!js.contains("is-sending"))
    }

    @Test func remoteWebShipsChangesAndFilesTabs() throws {
        let html = try asset("index.html")
        let sw = try asset("sw.js")

        #expect(html.contains(#"id="detail-tabs""#))
        #expect(html.contains(#"id="tab-chat""#))
        #expect(html.contains(#"id="tab-changes""#))
        #expect(html.contains(#"id="tab-files""#))
        #expect(html.contains(#"<section id="changes" class="view hidden">"#))
        #expect(html.contains(#"<section id="files" class="view hidden">"#))
        #expect(html.contains(#"id="changes-summary""#))
        #expect(html.contains(#"id="changes-refresh""#))
        #expect(html.contains(#"id="changes-list""#))
        #expect(html.contains(#"id="diff-rows""#))
        #expect(html.contains(#"id="file-list""#))
        #expect(html.contains(#"id="file-view-body""#))

        try expectLoadsBeforeApp("/changes-view.js", in: html)
        try expectLoadsBeforeApp("/file-browser.js", in: html)
        try expectReferencedAndPrecached("/changes-view.js", html: html, sw: sw)
        try expectReferencedAndPrecached("/file-browser.js", html: html, sw: sw)
    }

    @Test func remoteWebWiresTabSwitching() throws {
        let js = try asset("app.js")
        #expect(js.contains("function showTab(name, keepDocument = false)"))
        #expect(js.contains("const changesTree = RemoteFileBrowser.createTree();"))
        #expect(js.contains(#"type: "listChanges""#))
        #expect(js.contains(#"type: "listFiles""#))
    }

    @Test func remoteWebHandlesChangesAndFilesMessages() throws {
        let js = try asset("app.js")

        #expect(js.contains(#"case "changeList":"#))
        #expect(js.contains(#"case "changeListFailed":"#))
        #expect(js.contains(#"case "fileDiffResult":"#))
        #expect(js.contains(#"case "fileDiffFailed":"#))
        #expect(js.contains(#"case "fileTree":"#))
        #expect(js.contains(#"case "fileTreeFailed":"#))
        #expect(js.contains(#"case "fileContents":"#))
        #expect(js.contains(#"case "fileUnavailable":"#))
        #expect(js.contains("function renderChanges()"))
        #expect(js.contains("function renderDiff("))
        #expect(js.contains("function renderFileTree()"))
        #expect(js.contains("RemoteChangesView.diffRows("))
        #expect(js.contains("RemoteChangesView.formatSummary("))
    }

    @Test func remoteWebRefreshesChangesWhenATurnGoesIdle() throws {
        let js = try asset("app.js")
        #expect(js.contains("function noteStreamingStateForChanges(state)"))
        #expect(js.contains(#"activeTab !== "changes""#))
    }

    /// Regression: the Files tab had no way to invalidate a stale cached
    /// listing — once loaded, switching back to it (or an idle turn
    /// transition while it was open) never re-requested the tree, so an
    /// agent creating/deleting/renaming files left the tab showing the old
    /// tree for the rest of the session.
    @Test func remoteWebRefreshesFilesTreeOnReopenAndWhenATurnGoesIdle() throws {
        let js = try asset("app.js")
        #expect(js.contains("function refreshFileTree()"))
        // `showTab`'s files branch must unconditionally refresh on every
        // reopen, not just the first time (`needsChildren(null)`).
        let showTabBody = try #require(
            js.range(of: "function showTab(name, keepDocument = false) {").map { js[$0.lowerBound...].prefix(1200) })
        #expect(showTabBody.contains(#"if (name === "files") refreshFileTree();"#))
        // The old gate (only fetch the FIRST time this tab is opened) must
        // be gone from the live condition — a bare `needsChildren` check
        // isn't enough since the explanatory comment above mentions it too.
        #expect(!showTabBody.contains("changesTree.needsChildren"))
        // The idle-transition refresh (shared with Changes) must also cover
        // Files when that's the open tab.
        let idleBody = try #require(
            js.range(of: "function noteStreamingStateForChanges(state) {").map { js[$0.lowerBound...].prefix(500) })
        #expect(idleBody.contains(#"activeTab !== "files""#))
        let scheduleBody = try #require(
            js.range(of: "function scheduleListRefresh() {").map { js[$0.lowerBound...].prefix(700) })
        #expect(scheduleBody.contains("refreshFileTree()"))
    }

    /// Regression: `refreshFileTree()` used to send the root request AND
    /// every expanded descendant's request in the same synchronous burst,
    /// before the root response could prune a since-deleted/renamed
    /// directory from `expandedPaths()` — so a vanished nested directory's
    /// (now-invalid) request still went out, failing with `fileTreeFailed`
    /// and leaving a stale error banner over the freshly refreshed tree.
    /// Descendant requests must wait for the root response to be applied.
    @Test func remoteWebRequestsExpandedDescendantsOnlyAfterTheRootResponseIsApplied() throws {
        let js = try asset("app.js")
        #expect(js.contains("let pendingExpandedPathsRefresh = false;"))
        let refreshBody = try #require(
            js.range(of: "function refreshFileTree() {").map { js[$0.lowerBound...].prefix(300) })
        #expect(refreshBody.contains("pendingExpandedPathsRefresh = true;"))
        #expect(!refreshBody.contains("expandedPaths()"))
        let fileTreeBody = try #require(
            js.range(of: #"case "fileTree": {"#).map { js[$0.lowerBound...].prefix(3000) })
        let applyNodes = try #require(fileTreeBody.range(of: "changesTree.applyNodes("))
        let expandedPaths = try #require(fileTreeBody.range(of: "changesTree.expandedPaths()"))
        #expect(applyNodes.lowerBound < expandedPaths.lowerBound)
        let fileTreeFailedBody = try #require(
            js.range(of: #"case "fileTreeFailed":"#).map { js[$0.lowerBound...].prefix(300) })
        #expect(fileTreeFailedBody.contains("pendingExpandedPathsRefresh = false;"))
    }

    /// Regression: refreshing several expanded directories in one
    /// `refreshFileTree()` batch succeeds or fails per directory. The
    /// `fileTree` success handler used to unconditionally hide the shared
    /// error banner, so ONE sibling directory succeeding wiped out the
    /// error a DIFFERENT sibling's failure had just shown — leaving that
    /// failed directory's stale cached children on screen with no
    /// indication anything went wrong. The banner must only clear once
    /// every request in the batch has resolved AND none of them failed.
    @Test func remoteWebPreservesTheFileErrorBannerAcrossASiblingDirectorysSuccessInTheSameRefreshBatch() throws {
        let js = try asset("app.js")
        #expect(js.contains("let expandedPathsRefreshInFlight = 0;"))
        #expect(js.contains("let expandedPathsRefreshHadFailure = false;"))

        // The unconditional top-of-case hide (any successful `fileTree`
        // response, root or not, immediately clearing the banner) is gone.
        #expect(!js.contains("""
        $("file-error").classList.add("hidden");
              const treeKey = msg.path === undefined || msg.path === null ? "" : msg.path;
        """))

        let fileTreeBody = try #require(
            js.range(of: #"case "fileTree": {"#).map { js[$0.lowerBound...].prefix(3000) })
        // Replaced by a gate that gives up clearing unless every in-flight
        // sibling has resolved without a failure.
        #expect(fileTreeBody.contains("expandedPathsRefreshInFlight -= 1;"))
        #expect(fileTreeBody.contains("expandedPathsRefreshInFlight === 0 && !expandedPathsRefreshHadFailure"))
        #expect(fileTreeBody.contains("expandedPathsRefreshInFlight = expandedPaths.length;"))
        #expect(fileTreeBody.contains("expandedPathsRefreshHadFailure = false;"))

        let fileTreeFailedBody = try #require(
            js.range(of: #"case "fileTreeFailed":"#).map { js[$0.lowerBound...].prefix(500) })
        #expect(fileTreeFailedBody.contains("expandedPathsRefreshInFlight -= 1;"))
        #expect(fileTreeFailedBody.contains("expandedPathsRefreshHadFailure = true;"))
    }

    // Regression (final whole-branch review, finding 4): a `listChanges` per
    // idle DELTA (rather than per idle TRANSITION) can back up the gateway's
    // serialized per-connection message queue behind a burst of git
    // subprocess calls. The fix must edge-trigger on the transition into
    // idle AND debounce as defense in depth — either alone was flagged as
    // insufficient during the plan's self-review.
    @Test func remoteWebEdgeTriggersAndDebouncesTheIdleChangesRefresh() throws {
        let js = try asset("app.js")
        let body = try #require(
            js.range(of: "function noteStreamingStateForChanges(state) {")
                .map { js[$0.lowerBound...].prefix(800) }
        )
        #expect(body.contains("previousChangesStreamingState"))
        #expect(body.contains("wasIdle"))
        let scheduleBody = try #require(
            js.range(of: "function scheduleListRefresh() {")
                .map { js[$0.lowerBound...].prefix(400) }
        )
        #expect(scheduleBody.contains("setTimeout"))
        #expect(scheduleBody.contains("clearTimeout"))
        #expect(js.contains("let changesRefreshDebounceTimer = null;"))
    }

    /// Regression: an idle transition while a diff/file detail view is open
    /// used to be dropped entirely — `previousChangesStreamingState` was
    /// already updated to "idle" before the `detailStack` check, so no LATER
    /// edge would ever fire once the user closed the detail, leaving the
    /// list showing the pre-turn snapshot until a manual refresh or tab
    /// switch. The refresh must be deferred (not dropped) and delivered when
    /// the detail view closes.
    @Test func remoteWebDefersTheIdleRefreshUntilADetailViewCloses() throws {
        let js = try asset("app.js")
        #expect(js.contains("let pendingListRefresh = false;"))
        let idleBody = try #require(
            js.range(of: "function noteStreamingStateForChanges(state) {").map { js[$0.lowerBound...].prefix(500) })
        #expect(idleBody.contains("pendingListRefresh = true;"))
        let closeBody = try #require(
            js.range(of: "function closeDetailLevel() {").map { js[$0.lowerBound...].prefix(400) })
        #expect(closeBody.contains("pendingListRefresh"))
        #expect(closeBody.contains("scheduleListRefresh()"))
    }

    // Regression (sixth review pass, finding 4): the server's byte cap alone
    // does not bound the NUMBER of DOM rows `renderFileContents` creates — a
    // file near that cap made of many short lines can still produce enough
    // rows to freeze a phone browser. The client must cap rendered lines
    // separately and surface a distinct notice, since this can trip even
    // when the server reports `truncated: false`.
    @Test func remoteWebCapsTheNumberOfRenderedFileLines() throws {
        let js = try asset("app.js")
        let changesView = try asset("changes-view.js")

        #expect(js.contains("const MAX_RENDERED_FILE_LINES = 5000;"))
        #expect(js.contains("const linesTruncated = lines.length > MAX_RENDERED_FILE_LINES;"))
        #expect(js.contains(#"RemoteChangesView.truncationNotice(linesTruncated, "lines")"#))
        #expect(changesView.contains(#"if (kind === "lines") return "File truncated — too many lines to show.";"#))
    }

    @Test func detailTabsShowChangesCountBadge() throws {
        let html = try asset("index.html")
        let js = try asset("app.js")
        let css = try asset("style.css")

        #expect(html.contains(#"id="tab-changes-count""#))
        #expect(js.contains("function updateChangesTabBadge()"))
        #expect(js.contains(#"$("tab-changes-count")"#))
        #expect(css.contains(".tab-count"))
    }

    @Test func repoListHasSearchAndFilterChips() throws {
        let html = try asset("index.html")
        let js = try asset("app.js")
        let css = try asset("style.css")

        #expect(html.contains(#"id="repo-search""#))
        #expect(html.contains(#"id="repo-filters""#))
        #expect(html.contains(#"data-filter="all""#))
        #expect(html.contains(#"data-filter="running""#))
        #expect(html.contains(#"data-filter="dirty""#))

        #expect(js.contains(#"let repoSearchQuery = "";"#))
        #expect(js.contains(#"let repoActiveFilter = "all";"#))
        #expect(js.contains("function filterVisibleSections(sections)"))
        #expect(js.contains("RemoteRepoFilter.sectionMatchesFilter(section, repoActiveFilter)"))
        #expect(js.contains("RemoteRepoFilter.sectionMatchesQuery(section, repoSearchQuery)"))
        #expect(js.contains("function renderRepoFilterCounts(sections)"))
        #expect(js.contains("RemoteRepoFilter.sectionCounts(sections)"))
        #expect(js.contains(#"$("repo-search").addEventListener("input""#))

        #expect(css.contains("#repo-search"))
        #expect(css.contains("#repo-filters"))
        #expect(css.contains(".filter-chip"))
    }

    @Test func composerUsesModTokenAndRedesignedRadii() throws {
        let css = try asset("style.css")

        #expect(css.contains("--mod:"))
        #expect(css.contains("#composer-row { display: flex; gap: 8px; align-items: flex-end; }"))
        #expect(css.contains("#field { flex: 1; min-width: 0; min-height: 46px; border-radius: 14px;"))
    }

    // Regression (PR #1285 review): `session.updatedAt` is Unix
    // seconds on the wire (matches RemoteSessionSummary /
    // Date().timeIntervalSince1970 elsewhere in the app), but
    // RemoteRepoFilter.relativeTimeShort and Date.now() are milliseconds —
    // every session appeared ~53 years old until this converted units.
    @Test func sessionRecencyConvertsWireSecondsToMilliseconds() throws {
        let js = try asset("app.js")
        #expect(js.contains("return Number.isFinite(updatedAt) ? updatedAt * 1000 : Date.now();"))
    }

    // Regression (PR #1285 review): the primary-branch (home) icon
    // was keyed off `worktree.worktreeName` (a display name that can differ
    // from the actual checked-out branch) instead of `worktree.branch`.
    @Test func sessionCardIconChecksTheActualBranchField() throws {
        let js = try asset("app.js")
        #expect(js.contains("RemoteRepoFilter.worktreeIsPrimaryBranch(summary.branch)"))
        #expect(!js.contains("RemoteRepoFilter.worktreeIsPrimaryBranch(summary.worktreeName)"))
        #expect(!js.contains("RemoteRepoFilter.worktreeIsPrimaryBranch(worktree.worktreeName)"))
    }

    // Regression (PR #1285 review): the Changes tab badge was sourced
    // only from the session-list snapshot's `worktree.changedFileCount`,
    // which the gateway does not repush after an idle-turn edit — so the
    // badge could stay stale (including stuck hidden at zero) while the
    // Changes tab itself showed fresh files. It must prefer the loaded,
    // live `changesState` (kept current by every listChanges response) and
    // only fall back to the snapshot before that first load.
    @Test func changesTabBadgePrefersLiveChangeStateOverStaleSnapshot() throws {
        let js = try asset("app.js")
        let changesView = try asset("changes-view.js")

        #expect(js.contains("changesState.loaded && changesState.metricsAvailable"))
        #expect(js.contains("RemoteChangesView.changedFileCount(changesState)"))
        #expect(changesView.contains("function changedFileCount(state)"))
        #expect(changesView.contains("changedFileCount,"))
    }

    // Regression (PR #1285 review): a heavy add/delete imbalance
    // (e.g. 999 added, 1 deleted) rounded to 5 add-colored segments,
    // dropping the sole deleted line's segment entirely and contradicting
    // the function's own "each present side gets a segment" guarantee.
    @Test func diffBarSegmentsReservesASegmentForEachNonzeroSide() throws {
        let js = try asset("repo-filter.js")
        #expect(js.contains("const cap = deleted > 0 ? 4 : 5;"))
        #expect(js.contains("const addSegments = Math.min(cap, Math.max(added > 0 ? 1 : 0, Math.round((5 * added) / total)));"))
    }

    // Regression (PR #1285 review): the synthetic "Other" section
    // (sessions with no project/worktree) unconditionally bypassed search
    // and filter chips, so it stayed visible for any query and under the
    // Active/Dirty chips even when none of its sessions matched.
    @Test func otherSectionIsSubjectToSearchAndFilters() throws {
        let js = try asset("app.js")
        #expect(!js.contains("if (section.isOther) return true;"))
        let body = try #require(
            js.range(of: "function filterVisibleSections(sections) {").map { js[$0.lowerBound...].prefix(700) })
        #expect(body.contains("RemoteRepoFilter.sectionMatchesFilter(section, repoActiveFilter)"))
        #expect(body.contains("RemoteRepoFilter.sectionMatchesQuery(section, repoSearchQuery)"))
    }

    // Regression (PR #1285 review): the idle-transition list refresh only
    // ran while the Changes or Files tab was open, so the Changes badge
    // (visible on every tab) kept showing the stale pre-turn count whenever
    // an agent edited files while the default Chat tab was selected.
    @Test func idleRefreshAlsoCoversTheChatTabForTheBadge() throws {
        let js = try asset("app.js")

        let noteBody = try #require(
            js.range(of: "function noteStreamingStateForChanges(state) {").map { js[$0.lowerBound...].prefix(400) })
        #expect(noteBody.contains(#"activeTab !== "changes" && activeTab !== "files" && activeTab !== "chat""#))

        let scheduleBody = try #require(
            js.range(of: "function scheduleListRefresh() {").map { js[$0.lowerBound...].prefix(700) })
        #expect(scheduleBody.contains(#"activeTab === "changes" || activeTab === "chat""#))
    }

    // Regression (PR #1285 review): a truncated changesState (worktrees
    // over the server's changed-file cap) made the badge show the capped
    // array length as if it were the exact total. changedFileCount is the
    // server's untruncated unique-path count and must win once truncated.
    // Regression (PR #1285 review): the worktree summary (working-tree
    // status) and the change list (diff against the comparison ref) are
    // different git computations, so swapping in the summary's count when
    // changesState.truncated is set could show a number from an unrelated
    // scope — including zero on an otherwise clean branch with hundreds of
    // committed changes. A truncated live count must stay in its own scope,
    // marked "N+" rather than presented as exact or replaced outright.
    @Test func changesTabBadgeMarksATruncatedCountRatherThanSubstitutingAnUnrelatedTotal() throws {
        let js = try asset("app.js")
        let body = try #require(
            js.range(of: "function updateChangesTabBadge() {").map { js[$0.lowerBound...].prefix(1450) })
        #expect(body.contains("count = RemoteChangesView.changedFileCount(changesState);"))
        #expect(body.contains(#"suffix = changesState.truncated ? "+" : "";"#))
        #expect(body.contains("badge.textContent = String(count) + suffix;"))
    }

    // Regression (PR #1285 review): reconnecting while Chat was the active
    // tab left changesState at its stale pre-disconnect value — the reconnect
    // replay only requested changes for the Changes tab, so edits made
    // during the outage never reached the badge until another turn or a
    // manual tab switch.
    @Test func reconnectReplayAlsoCoversTheChatTab() throws {
        let js = try asset("app.js")
        let body = try #require(
            js.range(of: "function replayActiveListRequest() {").map { js[$0.lowerBound...].prefix(500) })
        #expect(body.contains(#"activeTab === "changes" || activeTab === "chat""#))
    }

    // Regression (PR #1285 review): an acknowledged rename only updated
    // sessionTitles and the live DOM, leaving the cached listedSessions
    // entry (renderSessions()'s only source of truth) on the old title —
    // any full rerender before the gateway's own sessionList refresh
    // landed would visibly revert the rename.
    @Test func sessionRenameUpdatesTheCachedListedSessionsEntry() throws {
        let js = try asset("app.js")
        let body = try #require(
            js.range(of: "function applySessionRenamed(sessionId, title) {").map { js[$0.lowerBound...].prefix(700) })
        #expect(body.contains("const cached = listedSessions.get(sessionId);"))
        #expect(body.contains("if (cached) cached.title = title;"))
    }

    // Regression (PR #1285 review): opening a session straight to the
    // default Chat tab never requested the change list, so the badge
    // stayed sourced from the session summary's working-tree-only count
    // (a different scope from what the Changes tab itself shows) until
    // some other trigger — a turn, a reconnect, a tab switch — refreshed it.
    @Test func openingASessionRequestsChangesForTheBadgesScope() throws {
        let js = try asset("app.js")
        let body = try #require(
            js.range(of: "function openSession(id) {").map { js[$0.lowerBound...].prefix(4000) })
        #expect(body.contains("if (summary && summary.worktree) requestChanges();"))
    }

    // Regression: opening the session already open (its row again, or the
    // command palette) redraws its Files and dropped an unsaved file edit
    // without asking, because only a switch to another session asked.
    @Test func openingAnySessionAsksBeforeDroppingAFileEdit() throws {
        let js = try asset("app.js")
        let body = try #require(
            js.range(of: "function openSession(id) {").map { js[$0.upperBound...].prefix(200) })
        #expect(body.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("if (!leaveFileEdit()) return;"))
    }

    // Regression (PR #1285 review): a failed listChanges request set
    // changesState.loaded = true (correctly, to stop showing "Loading
    // changes…") while leaving files/staged/unstaged at their initialized
    // empty arrays — the badge then read that as a genuine zero and
    // replaced a valid worktree-summary count with a hidden badge. Track
    // failure separately so the badge keeps using the summary fallback.
    @Test func changesTabBadgeKeepsTheSummaryFallbackAfterAFailedLoad() throws {
        let js = try asset("app.js")

        let failedBody = try #require(
            js.range(of: #"case "changeListFailed":"#).map { js[$0.lowerBound...].prefix(250) })
        #expect(failedBody.contains("changesState.failed = true;"))

        let badgeBody = try #require(
            js.range(of: "function updateChangesTabBadge() {").map { js[$0.lowerBound...].prefix(1200) })
        #expect(badgeBody.contains("changesState.loaded && changesState.metricsAvailable && !changesState.failed"))
    }

    @Test func remoteWebLoadsAndPrecachesTheHubModules() throws {
        let html = try asset("index.html")
        let sw = try asset("sw.js")
        let registry = try asset("hub-registry.js")
        let links = try asset("hub-links.js")

        try expectLoadsBeforeApp("/hub-registry.js", in: html)
        try expectLoadsBeforeApp("/hub-links.js", in: html)
        try expectReferencedAndPrecached("/hub-registry.js", html: html, sw: sw)
        try expectReferencedAndPrecached("/hub-links.js", html: html, sw: sw)
        // hub-links derives counts through the registry, so it must load second.
        let registryAt = try referencePosition(of: "/hub-registry.js", in: html)
        let linksAt = try referencePosition(of: "/hub-links.js", in: html)
        #expect(registryAt < linksAt)
        #expect(registry.contains("globalThis.RemoteHubRegistry ="))
        #expect(links.contains("globalThis.RemoteHubLinks ="))
        // Pure modules: no DOM access.
        #expect(!registry.contains("document."))
        #expect(!links.contains("document."))
    }

    @Test func remoteWebLoadsAndPrecachesPeerIconsBeforeTheRegistry() throws {
        let html = try asset("index.html")
        let sw = try asset("sw.js")
        let icons = try asset("peer-icons.js")

        try expectLoadsBeforeApp("/peer-icons.js", in: html)
        try expectReferencedAndPrecached("/peer-icons.js", html: html, sw: sw)
        // applyHello validates icon ids through RemotePeerIcons.
        let iconsAt = try referencePosition(of: "/peer-icons.js", in: html)
        let registryAt = try referencePosition(of: "/hub-registry.js", in: html)
        #expect(iconsAt < registryAt)
        #expect(icons.contains("globalThis.RemotePeerIcons ="))
        #expect(!icons.contains("document."))
    }

    @Test func serviceWorkerIgnoresCrossOriginRequests() throws {
        let sw = try asset("sw.js")
        let fetchHandler = try #require(sw.range(of: #"self.addEventListener("fetch""#).map { sw[$0.lowerBound...].prefix(600) })
        #expect(fetchHandler.contains("if (url.origin !== self.location.origin) return;"))
    }

    @Test func appDrivesTheActiveLinkThroughTheHubModules() throws {
        let js = try asset("app.js")

        #expect(js.contains("const hub = RemoteHubRegistry.load(localStorage, location.origin, location.hostname, Date.now());"))
        #expect(js.contains("const links = RemoteHubLinks.createLinks({"))
        #expect(js.contains("function send(obj) { links.sendActive(obj); }"))
        #expect(js.contains("function handleLinkStateChange(link)"))
        #expect(js.contains("function handleLinkHello(link, hello)"))
        #expect(js.contains("function onActiveOpen()"))
        #expect(js.contains("function onActiveClose()"))
        #expect(js.contains("function pairAndAdd(input, options)"))
        #expect(js.contains("function resetServerScopedState()"))
        #expect(js.contains("function switchServer(id)"))
        #expect(js.contains("links.connectAll();"))
        #expect(js.contains(#"document.addEventListener("visibilitychange""#))
        // The single-socket client is gone: the only WebSocket construction
        // is the factory handed to the link manager; no token key, no
        // page-level reconnect timer.
        #expect(js.components(separatedBy: "new WebSocket(").count == 2)
        #expect(js.contains("createSocket: (url, protocols) => new WebSocket(url, protocols),"))
        #expect(!js.contains(#"const tokenKey = "alas.remote.token";"#))
        #expect(!js.contains("function scheduleReconnect()"))
        #expect(!js.contains("async function ensureToken()"))
        #expect(!js.contains(#"fetch("/pair""#))
    }

    // The old ?code= flow must survive: a scanned QR (re)pairs and strips the
    // code from the URL before anything else happens.
    @Test func bootStillHonoursAPairingCodeInTheURL() throws {
        let js = try asset("app.js")
        let boot = try #require(js.range(of: "function boot() {").map { js[$0.lowerBound...].prefix(1200) })
        #expect(boot.contains("RemoteHubRegistry.parsePairingLink(location.href)"))
        #expect(boot.contains(#"history.replaceState({}, "", "/");"#))
        #expect(boot.contains("attemptFirstPairing(fromLink);"))
    }

    @Test func settingsTabRendersTheHubServerList() throws {
        let html = try asset("index.html")
        let js = try asset("app.js")
        let css = try asset("style.css")

        #expect(html.contains(#"<div id="hub-section">"#))
        #expect(html.contains(#"id="server-list""#))
        #expect(html.contains(#"id="add-server""#))
        #expect(!html.contains("settings-placeholder"))
        #expect(html.contains(#"id="tab-settings-badge" class="tab-count hidden""#))
        #expect(html.contains(#"id="add-server-sheet" class="sheet hidden" role="dialog""#))
        #expect(html.contains(#"id="add-server-link""#))
        #expect(html.contains(#"id="add-server-address""#))
        #expect(html.contains(#"id="add-server-code""#))
        #expect(html.contains(#"id="add-server-error" class="sheet-error hidden""#))
        #expect(html.contains(#"id="server-actions-sheet" class="sheet hidden" role="dialog""#))
        #expect(html.contains(#"id="server-repair""#))
        #expect(html.contains(#"id="server-forget""#))
        #expect(html.contains(#"id="gate-pair" class="hidden""#))

        #expect(js.contains("function renderServerList()"))
        #expect(js.contains("function renderSettingsBadge()"))
        #expect(js.contains("function showAddServerSheet(targetId)"))
        #expect(js.contains("async function submitAddServer()"))
        #expect(js.contains("function forgetServer(id)"))
        #expect(js.contains("RemoteHubRegistry.serverBadgeCounts(s, (links.get(s.id) || {}).counts, active, gatewayCounts)"))
        #expect(js.contains("RemoteHubRegistry.otherAttentionTotal(effective, hub.activeId)"))
        #expect(html.contains(#"id="tab-settings" class="bt-tab" aria-label="Settings">"#))
        #expect(js.contains(#"$("status").onclick = () => { if (!currentSession || wideLayout.matches) showSettings(); };"#))

        #expect(css.contains(".server-row {"))
        #expect(css.contains(".server-row.is-active"))
        #expect(css.contains("#tab-settings-badge"))
        #expect(css.contains(".dot.off"))
        #expect(css.contains(".dot.warn"))
    }

    // Regression: a disallowed cross-origin /pair
    // request answered with a bare 403 — no Access-Control-Allow-Origin —
    // so the browser surfaced an opaque CORS network error instead of a
    // readable 403, and hub-links.js's pair() could never distinguish
    // "this origin isn't allowed" from "unreachable."
    @Test func originRejectionIsCORSReadableSoPairCanDistinguishItFromUnreachable() throws {
        // The server-side fix lives in RemoteConnection.swift, outside this
        // web-asset bundle; RemoteConnectionOriginRejectionTests covers it
        // directly. This test only pins the client-side contract the fix
        // exists to satisfy: `pair()` must branch on `res.status === 403`.
        let js = try asset("hub-links.js")
        #expect(js.contains(#"res.status === 403"#))
    }

    // Regression: adopt() promoted a fallback
    // origin only in memory — the registry's own lastOrigin was never
    // updated, so a page reload retried the dead remembered origin first
    // again and paid its full handshake timeout before falling through.
    @Test func adoptingAFallbackOriginPersistsItToTheRegistry() throws {
        let js = try asset("hub-links.js")
        #expect(js.contains("onOriginChange(link, origin)"))
        let adopt = try #require(js.range(of: "function adopt(link, socket, origin) {").map { js[$0.lowerBound...].prefix(700) })
        #expect(adopt.contains("if (link.lastOrigin !== origin && h.onOriginChange) h.onOriginChange(link, origin);"))
        let appJS = try asset("app.js")
        #expect(appJS.contains("onOriginChange: (link, origin) => {"))
        #expect(appJS.contains("RemoteHubRegistry.setLastOrigin(hub, link.id, origin);"))
    }

    // Regression: every pairing link advertises
    // "localhost" alongside a server's real addresses, so two different Macs
    // used to collide on that shared origin and pairing the second silently
    // overwrote the first's registry entry. See hub-registry.js's
    // upsertPaired / isLoopbackOrigin and the matching node-executed
    // coverage in scripts/tests/remote-web-hub/test-hub-registry.js.
    @Test func pairingDedupIgnoresTheSharedLocalhostOrigin() throws {
        let js = try asset("hub-registry.js")
        #expect(js.contains("function isLoopbackOrigin(origin)"))
        let body = try #require(js.range(of: "function upsertPaired(doc, { origins, token, now, targetId }) {").map { js[$0.lowerBound...].prefix(500) })
        #expect(body.contains("const matchable = normalized.filter((o) => !isLoopbackOrigin(o));"))
    }

    // Regression: a non-loopback origin can also be
    // reused (a DHCP-reassigned LAN address, a shared custom hostname), so
    // origin overlap must stop being trusted once an entry has confirmed its
    // identity via hello. See test-hub-registry.js for the node-executed
    // reconciliation coverage.
    @Test func pairingDedupOnlyMatchesServersNotYetIdentifiedByHello() throws {
        let js = try asset("hub-registry.js")
        let body = try #require(js.range(of: "function upsertPaired(doc, { origins, token, now, targetId }) {").map { js[$0.lowerBound...].prefix(500) })
        #expect(body.contains("doc.servers.find((s) => !s.serverId && s.origins.some((o) => !isLoopbackOrigin(o) && matchable.includes(o)))"))
    }

    // Regression: probe() collapsed every non-2xx
    // /health response — including a 403 origin rejection — into
    // "unreachable," so a Mac that was online but rejecting this address
    // looked identical to an offline one and retried forever instead of
    // surfacing the allowlist remediation.
    @Test func originRejectionDuringHealthProbeSurfacesAsBlockedNotOffline() throws {
        let links = try asset("hub-links.js")
        #expect(links.contains(#"state: "idle"|"connecting"|"online"|"offline"|"unauthorized"|"blocked""#))
        #expect(links.contains("blocked: results.some((r) => r && r.status === 403),"))
        let onAllFailed = try #require(links.range(of: "function onAllOriginsFailed(link, order, attempt) {").map { links[$0.lowerBound...].prefix(400) })
        #expect(onAllFailed.contains(#"if (blocked) { setState(link, "blocked"); return; }"#))

        let app = try asset("app.js")
        #expect(app.contains("function showOriginBlockedGate(link) {"))
        let stateChange = try #require(app.range(of: "function handleLinkStateChange(link) {").map { app[$0.lowerBound...].prefix(900) })
        #expect(stateChange.contains(#"case "blocked":"#))
        #expect(stateChange.contains("showOriginBlockedGate(link);"))
        let switchServer = try #require(app.range(of: "function switchServer(id) {").map { app[$0.lowerBound...].prefix(900) })
        #expect(switchServer.contains(#"if (link.state === "blocked") { showOriginBlockedGate(link); return; }"#))
    }

    // Regression: every server advertises
    // "localhost" alongside its real addresses, so the revocation-detection
    // health probe could reach a coincidental, unrelated Alas instance on
    // the browser's own machine instead of the actual paired Mac — falsely
    // reporting a genuinely offline remote Mac as "unauthorized" (which
    // permanently stops reconnecting). See the node-executed "health probe
    // ignores a coincidental local Alas instance" coverage in
    // test-hub-links.js.
    @Test func healthProbePrefersRealAddressesOverTheSharedLocalhostOrigin() throws {
        let registry = try asset("hub-registry.js")
        #expect(registry.contains("isLoopbackOrigin,"), "isLoopbackOrigin must be exported for hub-links.js to use")

        let links = try asset("hub-links.js")
        let probeAny = try #require(links.range(of: "function probeAny(origins, expectedServerId) {").map { links[$0.lowerBound...].prefix(900) })
        #expect(probeAny.contains("const isLoopback = globalThis.RemoteHubRegistry.isLoopbackOrigin;"))
        #expect(probeAny.contains("const candidates = origins.filter((o) => !isLoopback(o));"))
        #expect(probeAny.contains("const toProbe = candidates.length ? candidates : origins;"))
    }

    // Regression: even a non-loopback origin can be
    // reused (DHCP, a reassigned reverse proxy) and answer for a completely
    // different Mac, so a bare 2xx isn't proof of talking to the paired
    // server. /health now includes the server's own serverId (see
    // RemoteHTTPResponderTests.swift's healthIncludesServerIdWhenKnown), and
    // the probe verifies it once the link knows one. See the node-executed
    // "health probe verifies identity once it's known" coverage in
    // test-hub-links.js.
    @Test func healthProbeVerifiesServerIdWhenBothSidesKnowIt() throws {
        let links = try asset("hub-links.js")
        #expect(links.contains("serverId: server.serverId || null,"), "links must track the server's identity once known")
        #expect(links.contains("function rememberServerId(link, msg) {"))
        let probeAny = try #require(links.range(of: "function probeAny(origins, expectedServerId) {").map { links[$0.lowerBound...].prefix(2100) })
        #expect(probeAny.contains("const confirmsIdentity = (r) => !expectedServerId || r.serverId === expectedServerId;"))
        let probe = try #require(links.range(of: "function probe(origin) {").map { links[$0.lowerBound...].prefix(1300) })
        #expect(probe.contains("res.json().then("))
        #expect(probe.contains(#"typeof res.json !== "function""#))
    }

    // Regression: an identity-free 2xx (no serverId at all in
    // the response body) used to still count as proof once a link already
    // knew its expected identity, even though that response could be from a
    // different — possibly older — Alas instance sitting at a reused
    // address. Only an explicit serverId match may now make a probe result
    // terminal once identity is known. See test-hub-links.js's "health
    // probe verifies identity once it's known" coverage for the runtime
    // behavior.
    @Test func identityFreeResponsesCannotConfirmAKnownExpectedServer() throws {
        let links = try asset("hub-links.js")
        let probeAny = try #require(links.range(of: "function probeAny(origins, expectedServerId) {").map { links[$0.lowerBound...].prefix(2100) })
        #expect(!probeAny.contains("return true;"), "reachable must not have an unconditional identity-free fallback")
    }

    // Regression: a probe whose fetch never resolved left the
    // underlying request running after the timeout gave up on it —
    // outstanding requests against a blackholed address accumulated every
    // retry cycle. probe() now aborts it, the same way pair() already does.
    @Test func probeAbortsItsFetchOnTimeout() throws {
        let links = try asset("hub-links.js")
        let probe = try #require(links.range(of: "function probe(origin) {").map { links[$0.lowerBound...].prefix(1300) })
        #expect(probe.contains("const controller = new AbortController();"))
        #expect(probe.contains("controller.abort(); finish(null);"))
        #expect(probe.contains("signal: controller.signal"))
    }

    // Regression: opening the "Re-pair" sheet for a specific
    // unauthorized/blocked server whose address had changed entirely used
    // to create a second registry row instead of updating the one the user
    // selected, since the fresh origins no longer overlapped the stale
    // ones. addServerTarget is now threaded through to upsertPaired so an
    // explicit re-pair always updates that exact entry.
    @Test func rePairingASelectedServerAlwaysUpdatesThatExactEntry() throws {
        let registry = try asset("hub-registry.js")
        #expect(registry.contains("function upsertPaired(doc, { origins, token, now, targetId }) {"))
        let upsertPaired = try #require(registry.range(of: "function upsertPaired(doc, { origins, token, now, targetId }) {").map { registry[$0.lowerBound...].prefix(700) })
        #expect(upsertPaired.contains("const target = targetId ? doc.servers.find((s) => s.id === targetId) : null;"))
        #expect(upsertPaired.contains("const existing = target ||"))

        let app = try asset("app.js")
        #expect(app.contains("targetId: options && options.targetId"))
        #expect(app.contains("targetId: addServerTarget"))
    }

    // Regression: every pairing link includes "localhost"
    // alongside the target Mac's real addresses. A 401 from a completely
    // unrelated local Alas instance that has never heard of this pairing
    // code used to abandon the whole attempt before the real target's own
    // address was even tried.
    @Test func pairingContinuesPastAnUnrelatedOriginsError() throws {
        let js = try asset("hub-links.js")
        let pair = try #require(js.range(of: "function pair(origins, code, deviceName, originKinds, replaces) {").map { js[$0.lowerBound...].prefix(4800) })
        #expect(pair.contains("const tryAt = (index, bestError) => {"))
        #expect(pair.contains("if (isAuthoritative(origin)) { err.confirmed = true; return Promise.reject(err); }"))
        #expect(pair.contains("return tryAt(index + 1, err);"))
        #expect(pair.contains("return tryAt(0, null);"))
    }

    // Regression: a normal pairing link advertises the
    // same Mac's LAN, tailnet, and .local addresses alongside localhost —
    // the non-loopback ones all come from that one Mac's own
    // advertisedAddresses(), so continuing to post the same expired or
    // mistyped code to every one of them on a 401/403 recursively charges
    // RemotePairingService's 5-failures-per-60s redemption budget once per
    // advertised address, and can exhaust it in a single submission. Only
    // a loopback origin (genuinely ambiguous identity) still gets the
    // benefit of the doubt; the first non-loopback 401/403 is now
    // terminal. See the node-executed coverage in test-hub-links.js for
    // the call-count verification.
    @Test func pairingDoesNotChargeTheSameTargetsRateLimitOncePerAddress() throws {
        let js = try asset("hub-links.js")
        #expect(js.contains("const isLoopback = globalThis.RemoteHubRegistry.isLoopbackOrigin;"))
        let pair = try #require(js.range(of: "function pair(origins, code, deviceName, originKinds, replaces) {").map { js[$0.lowerBound...].prefix(4800) })
        #expect(pair.contains("const err = bestError || pairError(\"expired\");"))
        #expect(pair.contains("const err = bestError || pairError(\"origin\");"))
    }

    // Regression (#1341): a "custom" origin — a configured
    // reverse-proxy host, or the Mac's own .local Bonjour name — is
    // static and can go stale after the pairing link was generated, unlike
    // a LAN/tailnet address derived live from current interfaces. A stale
    // custom host sitting earlier in address order than the real LAN/
    // tailnet ones used to make its 401 look authoritative and abandon a
    // fresh code before the real target was ever tried. Only "lan" and
    // "tailnet" kinds now stop the search; a legacy link with no kind info
    // at all keeps the original loopback-only check.
    @Test func onlyLanAndTailnetOriginKindsAreTreatedAsAuthoritative() throws {
        let js = try asset("hub-links.js")
        let pair = try #require(js.range(of: "function pair(origins, code, deviceName, originKinds, replaces) {").map { js[$0.lowerBound...].prefix(4800) })
        #expect(pair.contains("const isAuthoritative = (origin) => {"))
        #expect(pair.contains("if (kind) return kind === \"lan\" || kind === \"tailnet\";"))
        #expect(pair.contains("return !isLoopback(origin);"))
    }

    // Regression (#1341, Codex finding on PR #1396): a
    // non-authoritative origin's 401/403 can still become the `bestError`
    // eventually reported (if every LATER origin — authoritative or not —
    // also fails for some other reason, e.g. a network timeout), but that
    // is never a CONFIRMED answer: no authoritative lan/tailnet origin
    // ever actually agreed. Only the immediate rejection at an
    // authoritative origin sets `err.confirmed`, so a caller (see
    // attemptFirstPairing's fallback) can tell a genuinely terminal
    // answer apart from an inconclusive one that leaked through.
    @Test func onlyAnAuthoritativeOriginsRejectionIsMarkedConfirmed() throws {
        let js = try asset("hub-links.js")
        let pair = try #require(js.range(of: "function pair(origins, code, deviceName, originKinds, replaces) {").map { js[$0.lowerBound...].prefix(4800) })
        #expect(pair.contains("if (isAuthoritative(origin)) { err.confirmed = true; return Promise.reject(err); }"))
        #expect(!pair.contains("bestError.confirmed"), "confirmation must not be forced onto an inherited bestError from a non-authoritative origin")
    }

    // Regression: a 2xx from an unrelated responder (a
    // captive portal, a reverse proxy's own error page) may not even be
    // JSON, and even valid JSON might carry no usable token. Either used
    // to abort the whole pairing attempt (an uncaught res.json() rejection)
    // or accept a garbage, tokenless registry entry as success.
    @Test func pairFallsThroughAfterAnInvalidOrTokenlessResponse() throws {
        let js = try asset("hub-links.js")
        let pair = try #require(js.range(of: "function pair(origins, code, deviceName, originKinds, replaces) {").map { js[$0.lowerBound...].prefix(4800) })
        #expect(pair.contains("if (!body || typeof body.token !== \"string\" || !body.token) return tryAt(index + 1, bestError);"))
        #expect(pair.contains("return Promise.resolve(res.json()).then("))
    }

    // Regression: falling through to tryAt(index + 1) from
    // the tokenless-body branch used to still sit inside a .then().catch()
    // on the outer chain, so once every remaining origin also failed, that
    // eventual rejection bubbled back up and got retried a second time —
    // doubling (or, with more tokenless responders, multiplying) requests
    // against origins that were never going to succeed. Using the two-
    // argument then(onFulfilled, onRejected) form instead means the
    // rejection handler only ever catches res.json() itself failing to
    // parse, never a later tryAt() call's own rejection.
    @Test func pairDoesNotDoubleRetryRemainingOriginsAfterATokenlessResponse() throws {
        let js = try asset("hub-links.js")
        let pair = try #require(js.range(of: "function pair(origins, code, deviceName, originKinds, replaces) {").map { js[$0.lowerBound...].prefix(4800) })
        #expect(!pair.contains(".catch(() => tryAt(index + 1, bestError));"), "must not use .then().catch() around the recursive call")
        #expect(pair.contains("return Promise.resolve(res.json()).then("))
    }

    // Regression: a first-time scan whose pairing request fails
    // transiently (a "net" error) showed a "Try again" button wired to
    // retryConnection(), which only acted when hub.activeId already
    // existed — but no server is ever added until pairing succeeds, and
    // the scanned link's own copy in the URL was already stripped. The
    // button showed a spinner that could never resolve. The scanned input
    // is now retained so retryConnection() can repeat the same pairing
    // attempt.
    @Test func retryAfterAFailedFirstTimeScanRepeatsTheSamePairingAttempt() throws {
        let js = try asset("app.js")
        #expect(js.contains("let pendingFirstPairing = null;"))
        let attempt = try #require(js.range(of: "function attemptFirstPairing(input) {").map { js[$0.lowerBound...].prefix(600) })
        #expect(attempt.contains("pendingFirstPairing = input;"))
        #expect(attempt.contains("pairAndAdd(input, { activate: true })"))
        let retry = try #require(js.range(of: "function retryConnection() {").map { js[$0.lowerBound...].prefix(700) })
        #expect(retry.contains("if (pendingFirstPairing) { attemptFirstPairing(pendingFirstPairing); return; }"))
        #expect(js.contains("attemptFirstPairing(fromLink);"))
    }

    // Regression: an already-paired device (adding a second
    // Mac, or re-scanning a code) that opens a scanned link whose pairing
    // then fails used to be stranded on that scan's own failure gate —
    // network failures kept retrying the unusable scan forever, and an
    // expired/rejected code showed no button at all — even though the
    // existing, working session was still right there. The fallback must
    // run before the "net" branch, since a purely transient failure
    // shouldn't matter when there's already a session to fall back to.
    @Test func failedScannedPairingFallsBackToTheExistingSessionWhenOneExists() throws {
        let js = try asset("app.js")
        let attempt = try #require(js.range(of: "function attemptFirstPairing(input) {").map { js[$0.lowerBound...].prefix(2200) })
        #expect(attempt.contains("if (hub.activeId) {"))
        #expect(attempt.contains("switchServer(hub.activeId);"))
        let activeIdIndex = try #require(attempt.range(of: "if (hub.activeId) {"))
        let netIndex = try #require(attempt.range(of: #"err.reason === "net""#))
        #expect(activeIdIndex.lowerBound < netIndex.lowerBound, "the existing-session fallback must be checked before the net-error gate")
    }

    // Regression (#1341): falling back to switchServer(hub.activeId)
    // used to unconditionally preserve pendingFirstPairing through the
    // fallback, even for a TERMINAL scan failure (expired/origin) that can
    // never become valid by retrying. A later outage on the fallback Mac
    // then retried the definitely-invalid original scan forever instead of
    // ever retrying the fallback itself. The scan is now preserved into
    // the fallback for a transient ("net") failure.
    @Test func fallbackToExistingSessionPreservesThePendingScanForATransientFailure() throws {
        let js = try asset("app.js")
        let attempt = try #require(js.range(of: "function attemptFirstPairing(input) {").map { js[$0.lowerBound...].prefix(2200) })
        let activeIdBlock = try #require(attempt.range(of: "if (hub.activeId) {").map { attempt[$0.lowerBound...].prefix(1200) })
        #expect(activeIdBlock.contains(#"if (err && err.reason !== "net" && err.confirmed) pendingFirstPairing = null;"#))
        let clearIndex = try #require(activeIdBlock.range(of: "pendingFirstPairing = null;"))
        let switchIndex = try #require(activeIdBlock.range(of: "switchServer(hub.activeId);"))
        #expect(clearIndex.lowerBound < switchIndex.lowerBound, "a confirmed terminal failure must clear the pending scan before falling back, not after")
        let onOpen = try #require(js.range(of: "function onActiveOpen() {").map { js[$0.lowerBound...].prefix(120) })
        #expect(onOpen.contains("pendingFirstPairing = null;"))
    }

    // Regression (#1341, Codex finding on PR #1396): a stale
    // "custom" origin's 401 can still become the reported "expired"/
    // "origin" reason (pair()'s bestError-carries-forward semantics) even
    // when NO authoritative lan/tailnet origin ever actually confirmed
    // it — e.g. every authoritative address then failed for an unrelated
    // reason (network, timeout). Such an unconfirmed "expired"/"origin"
    // result is no more trustworthy than a plain "net" failure, so it
    // must NOT clear the pending scan either — only pair()'s `confirmed`
    // flag, set exclusively when an authoritative origin itself rejects,
    // may do that.
    @Test func fallbackToExistingSessionAlsoPreservesAnUnconfirmedTerminalFailure() throws {
        let js = try asset("app.js")
        let attempt = try #require(js.range(of: "function attemptFirstPairing(input) {").map { js[$0.lowerBound...].prefix(2200) })
        let activeIdBlock = try #require(attempt.range(of: "if (hub.activeId) {").map { attempt[$0.lowerBound...].prefix(1200) })
        #expect(activeIdBlock.contains("err.confirmed"), "the clearing decision must require pair()'s confirmed flag, not err.reason alone")
    }

    // Regression: switching between servers reset session
    // and worktree-creation state, but not an unsent composer draft.
    // Typing a message meant for server A, then switching to server B,
    // left A's draft visible in B's composer, where it could be sent to
    // the wrong Mac by mistake.
    @Test func switchingServersClearsAnUnsentComposerDraft() throws {
        let js = try asset("app.js")
        let reset = try #require(js.range(of: "function resetServerScopedState() {").map { js[$0.lowerBound...].prefix(1000) })
        #expect(reset.contains(#"$("prompt").value = "";"#))
        #expect(reset.contains("clearAttachments();"))
        #expect(reset.contains("lastSentText = null;"))
        #expect(reset.contains("lastSentAttachments = [];"))
    }

    // Regression: a server row's keydown handler fired on
    // any Enter/Space that bubbled up to it, including from the trailing
    // "⋯" menu button. That both switched the server by mistake and, via
    // preventDefault(), suppressed the button's own synthesized click —
    // making the Re-pair/Forget menu unreachable from the keyboard.
    @Test func serverRowKeydownIgnoresBubbledEventsFromTheMenuButton() throws {
        let js = try asset("app.js")
        let list = try #require(js.range(of: "function renderServerList() {").map { js[$0.lowerBound...].prefix(2000) })
        #expect(list.contains(#"row.onkeydown = (e) => { if (e.target === row && (e.key === "Enter" || e.key === " ")) { e.preventDefault(); activate(); } };"#))
    }

    // Regression: switching servers cleared the composer
    // synchronously, but onFilesPicked() reads a picked image via an
    // awaited FileReader — a read still in flight from the server just
    // left could resolve afterward and append the old session's image
    // into whichever server's composer is open now.
    @Test func filesPickedFromABeforeSwitchingToBAreDiscarded() throws {
        let js = try asset("app.js")
        #expect(js.contains("let composerGeneration = 0;"))
        let reset = try #require(js.range(of: "function resetServerScopedState() {").map { js[$0.lowerBound...].prefix(1200) })
        #expect(reset.contains("composerGeneration++;"))
        let picked = try #require(js.range(of: "async function onFilesPicked(files) {").map { js[$0.lowerBound...].prefix(700) })
        #expect(picked.contains("const generation = composerGeneration;"))
        #expect(picked.contains("if (generation !== composerGeneration) return;"))
    }

    // Regression (Codex review, PR #1470): a peer section's own inner
    // "Other" bucket (orphan sessions the gateway forwards with no
    // project/worktree info) sits inside a section whose isOther is false —
    // only the top-level local "Other" section has that flag set. Gating
    // worktreeRow1's summary-free rendering path on section.isOther alone
    // sent that bucket through the branch-reading path instead, which reads
    // summary.branch off a worktree that never has a summary and throws,
    // aborting the entire session-list render.
    @Test func worktreeRow1SkipsBranchRenderingForAnySummaryFreeWorktree() throws {
        let js = try asset("app.js")
        let body = try #require(js.range(of: "function worktreeRow1(section, worktree, singleSession, expanded) {").map { js[$0.lowerBound...].prefix(900) })
        #expect(body.contains("if (section.isOther || !worktree.summary) {"))
        #expect(!body.contains("if (section.isOther) {"))
    }

    // Regression (Codex review, PR #1470): gatewayCounts is only fresh while
    // the active link is online and pushing sessionList updates. Without
    // clearing it on disconnect, a peer's Servers badge stayed frozen at its
    // last gateway-pushed value instead of falling back to that peer's own
    // live idle-polled counts once the gateway dropped.
    @Test func gatewayCountsAreClearedWhenTheActiveLinkLeavesOnline() throws {
        let js = try asset("app.js")
        let body = try #require(js.range(of: "function handleLinkStateChange(link) {").map { js[$0.lowerBound...].prefix(500) })
        #expect(body.contains(#"if (link.role === "active" && link.state !== "online") gatewayCounts = new Map();"#))
        let clearedAt = try #require(body.range(of: "gatewayCounts = new Map();")?.lowerBound)
        let refreshedAt = try #require(body.range(of: "refreshHubViews();")?.lowerBound)
        #expect(clearedAt < refreshedAt, "must clear before refreshing views, not after")
    }

    @Test func visualAidScriptLoadsBeforeAppAndIsPrecached() throws {
        let html = try asset("index.html")
        let sw = try asset("sw.js")
        try expectLoadsBeforeApp("/visual-aid.js", in: html)
        try expectReferencedAndPrecached("/visual-aid.js", html: html, sw: sw)
    }

    @Test func visualAidIframeNeverAllowsSameOrigin() throws {
        let module = try asset("visual-aid.js")
        let app = try asset("app.js")
        #expect(module.contains(#"const SANDBOX = "allow-scripts";"#))
        #expect(app.contains(#"setAttribute("sandbox", RemoteVisualAid.SANDBOX)"#))
        // The token lives in localStorage and /ws is same-origin: a frame with allow-same-origin could read both.
        for name in ["app.js", "index.html", "hub-links.js"] {
            let text = try asset(name)
            #expect(!text.contains("allow-same-origin"), "\(name) must not mention allow-same-origin")
        }
        #expect(module.components(separatedBy: "allow-same-origin").count == 2, "only the explanatory comment mentions it")
    }

    @Test func visualAidQuestionFramesAreInert() throws {
        let app = try asset("app.js")
        #expect(app.contains(#"frame.setAttribute("inert", "")"#))
        #expect(app.contains("card.visual.question"))
    }

    @Test func visualAidCSPMatchesTheDesktopPolicy() throws {
        let module = try asset("visual-aid.js")
        // The phone module builds the string from fragments, so compare by evaluating it.
        let context = try #require(JSContext())
        context.evaluateScript(module)
        #expect(context.exception == nil)
        let csp = context.evaluateScript("globalThis.RemoteVisualAid.CSP")?.toString()
        #expect(csp == RemoteVisualAidWebPolicy.contentSecurityPolicy)
    }

    @Test func visualAidFrameCopyHasEveryDesktopClass() throws {
        let desktop = try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("Alas/Resources/VisualAid/frame.html"),
            encoding: .utf8)
        let phone = try asset("visual-aid.js")
        let classes = Set(desktop.matches(of: #/\.([a-zA-Z][a-zA-Z0-9-]*)\s*[{,]/#).map { String($0.1) })
        #expect(!classes.isEmpty)
        for name in classes {
            #expect(phone.contains(".\(name)"), "the phone frame is missing .\(name)")
        }
    }

    @Test func visualAidComponentsScriptMatchesTheDesktopFrame() throws {
        let desktop = try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("Alas/Resources/VisualAid/frame.html"),
            encoding: .utf8)
        let phone = try asset("visual-aid.js")
        func components(_ source: String) -> Substring? {
            guard let start = source.range(of: "/* alas-components:begin */"),
                  let end = source.range(of: "/* alas-components:end */", range: start.upperBound..<source.endIndex)
            else { return nil }
            return source[start.lowerBound..<end.upperBound]
        }
        let desktopScript = try #require(components(desktop))
        #expect(components(phone) == desktopScript)
    }

    @Test func visualAidAnswerOnlyChangesTheCardWithoutReplacingItsFrame() throws {
        let source = try asset("app.js")
        let start = try #require(source.range(of: "function upsertMessage("))
        let end = try #require(source.range(of: "\n}", range: start.upperBound..<source.endIndex))
        let context = try #require(JSContext())
        context.evaluateScript("""
        var replaced = 0, updated = 0;
        var messages = new Map(), transcriptMeta = null;
        var node = { dataset: { kind: "visualAid", sid: "m1", index: "1" }, classList: { contains() { return false; } },
                     replaceWith() { replaced += 1; }, remove() {} };
        var messageNodes = new Map([["m1", node]]);
        function updateVisualAid(n, m) { updated += 1; return true; }
        function renderMessage() { return node; }
        function insertMessage() {}
        \(source[start.lowerBound..<end.upperBound])
        upsertMessage({ stableId: "m1", index: 1, kind: "visualAid", json: "{}" });
        """)
        #expect(context.exception == nil)
        #expect(context.evaluateScript("replaced")?.toInt32() == 0)
        #expect(context.evaluateScript("updated")?.toInt32() == 1)
    }

    @MainActor
    @Test func visualAidDocumentBuilderRunsOnARealDOMParser() async throws {
        let module = try asset("visual-aid.js")
        let webView = WKWebView(frame: .zero)
        webView.loadHTMLString("<html></html>", baseURL: nil)
        let loaded = await awaitCondition { !webView.isLoading }
        #expect(loaded)
        _ = try await webView.evaluateJavaScript(module)
        let id = "6F0C2D4E-8B1A-4C3D-9E5F-1A2B3C4D5E6F"
        let script = """
        const parse = (s) => new DOMParser().parseFromString(s, "text/html");
        const build = (html) => {
          const doc = parse(RemoteVisualAid.buildDocument(html, "\(id)", parse));
          return { first: doc.head.firstElementChild && doc.head.firstElementChild.outerHTML,
                   scripts: doc.head.querySelectorAll("script").length,
                   body: doc.body.innerHTML, doctype: !!doc.doctype, htmlAttr: doc.documentElement.getAttribute("data-note") };
        };
        return JSON.stringify({
          fragment: build("<p>hi</p>"),
          full: build("<!DOCTYPE html><html><head><title>t</title></head><body><b>x</b></body></html>"),
          noHead: build("<html><body>y</body></html>"),
          tricky: build('<!DOCTYPE html><html data-note="<head>"><body><script>var s = "<head>";</script>z</body></html>')
        });
        """
        let raw = try await webView.callAsyncJavaScript(script, contentWorld: .page) as? String
        let result = try #require(raw.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: [String: Any]] })
        for key in ["fragment", "full", "noHead", "tricky"] {
            let entry = try #require(result[key])
            let first = try #require(entry["first"] as? String)
            #expect(first.contains("Content-Security-Policy"), "\(key): the CSP meta must be first in <head>")
            #expect((entry["scripts"] as? Int) ?? 0 >= 2, "\(key): lockdown and bridge scripts")
        }
        #expect((result["full"]?["doctype"] as? Bool) == true)
        #expect((result["tricky"]?["htmlAttr"] as? String) == "<head>", "an attribute containing <head> is untouched")
        #expect((result["tricky"]?["body"] as? String)?.contains(#"var s = "<head>";"#) == true)
    }

    @MainActor
    @Test func visualAidFrameSwallowsSameDocumentAnchorClicks() async throws {
        let module = try asset("visual-aid.js")
        let host = WKWebView(frame: .zero)
        host.loadHTMLString("<html></html>", baseURL: nil)
        #expect(await awaitCondition { !host.isLoading })
        _ = try await host.evaluateJavaScript(module)
        let built = try await host.callAsyncJavaScript(
            #"""
            const parse = (s) => new DOMParser().parseFromString(s, "text/html");
            return RemoteVisualAid.buildDocument('<a id="a" href="#x">go</a><area id="r" href="#x"><p id="x">t</p>', "6F0C2D4E-8B1A-4C3D-9E5F-1A2B3C4D5E6F", parse);
            """#, contentWorld: .page) as? String
        let document = try #require(built)
        let page = WKWebView(frame: .zero)
        page.loadHTMLString(document, baseURL: URL(string: "https://visual.invalid/"))
        #expect(await awaitCondition { !page.isLoading })
        let hash = try await page.evaluateJavaScript(
            #"document.getElementById("a").click(); document.getElementById("r").click(); location.hash"#) as? String
        #expect(hash == "", "a visual link click must not navigate to an anchor")
    }

    /// Mounts a sandboxed srcdoc frame built by the real module, reporting page events through a script message
    /// handler so the Swift side can poll without sleeping. With `guarded`, the real `guardFrameNavigation` (the
    /// load counter) is attached too; without it only the bridge's own `navigating` message can report a move.
    @MainActor
    private func mountVisual(html: String, guarded: Bool, until stop: (FrameProbe) -> Bool) async throws -> FrameProbe {
        let module = try asset("visual-aid.js")
        let probe = FrameProbe()
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.add(probe, name: "probe")
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.loadHTMLString("<html><body></body></html>", baseURL: nil)
        #expect(await awaitCondition { !webView.isLoading })
        _ = try await webView.evaluateJavaScript(module)
        _ = try await webView.callAsyncJavaScript(
            #"""
            const post = (m) => webkit.messageHandlers.probe.postMessage(m);
            addEventListener("message", (e) => {
              if (!e.data || !e.data.alasVisual) return;
              post(e.data.navigating === true ? "navigating" : "heard");
            });
            const parse = (s) => new DOMParser().parseFromString(s, "text/html");
            const frame = document.createElement("iframe");
            frame.setAttribute("sandbox", RemoteVisualAid.SANDBOX);
            frame.addEventListener("load", () => post("load"));
            if (guarded) RemoteVisualAid.guardFrameNavigation(frame, () => post("navigated"));
            frame.srcdoc = RemoteVisualAid.buildDocument(html, "6F0C2D4E-8B1A-4C3D-9E5F-1A2B3C4D5E6F", parse);
            document.body.appendChild(frame);
            """#, arguments: ["html": html, "guarded": guarded], contentWorld: .page)
        #expect(await awaitCondition { stop(probe) }, "events: \(probe.events)")
        configuration.userContentController.removeScriptMessageHandler(forName: "probe")
        return probe
    }

    @MainActor
    @Test func visualAidGuardCatchesAFrameThatNavigatesItself() async throws {
        let probe = try await mountVisual(
            html: "<p>x</p><script>setTimeout(function () { location.href = 'about:blank#moved'; }, 0);</script>",
            guarded: true,
            until: { $0.events.contains("navigated") })
        #expect(probe.events.filter { $0 == "navigated" }.count == 1)
    }

    @MainActor
    @Test func visualAidGuardLeavesAFrameThatStaysPutAlone() async throws {
        let probe = try await mountVisual(html: "<p>stays</p>", guarded: true, until: { $0.events.contains("heard") })
        #expect(probe.events.filter { $0 == "load" }.count == 1)
        #expect(!probe.events.contains("navigated"))
        #expect(!probe.events.contains("navigating"), "a document that stays put never reports unloading")
    }

    /// The load-count guard is not attached, so only the bridge's pagehide message can report the move: the
    /// detection does not depend on a second `load` ever firing.
    @MainActor
    @Test func visualAidBridgeReportsASelfNavigationWithoutAnyLoadGuard() async throws {
        let probe = try await mountVisual(
            html: "<p>x</p><script>setTimeout(function () { location.href = 'about:blank#moved'; }, 0);</script>",
            guarded: false,
            until: { $0.events.contains("navigating") })
        #expect(probe.events.filter { $0 == "navigating" }.count == 1)
        #expect(!probe.events.contains("navigated"))
    }

    /// The shipped phone page's own `frame-src` policy, read out of index.html so the test pins the real file.
    private func shippedFramePolicyMeta() throws -> String {
        let html = try asset("index.html")
        let meta = try #require(html.firstMatch(of: #/<meta http-equiv="Content-Security-Policy"[^>]*>/#), "index.html carries a CSP meta")
        let head = try #require(html.range(of: "<head>"))
        let firstResource = try #require(html.range(of: #"<link"#))
        #expect(head.upperBound <= meta.range.lowerBound && meta.range.upperBound <= firstResource.lowerBound,
                "the policy precedes every link and script")
        #expect(!html[html.startIndex..<meta.range.lowerBound].contains("<script"))
        return String(meta.output)
    }

    /// A parent page (with or without the shipped policy) holding a sandboxed srcdoc frame built by the real module.
    /// The frame's own script reports `parent.postMessage("ran")`; messages from any document in the frame reach
    /// the probe as plain strings, and a `securitypolicyviolation` on the parent reports as "violation".
    @MainActor
    private func mountParentFrame(
        meta: String?, html: String, until stop: (FrameProbe) -> Bool
    ) async throws -> (probe: FrameProbe, webView: WKWebView) {
        let module = try asset("visual-aid.js")
        let probe = FrameProbe()
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.add(probe, name: "probe")
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.loadHTMLString("<!doctype html><html><head>\(meta ?? "")</head><body></body></html>", baseURL: nil)
        #expect(await awaitCondition { !webView.isLoading })
        _ = try await webView.evaluateJavaScript(module)
        _ = try await webView.callAsyncJavaScript(
            #"""
            const post = (m) => webkit.messageHandlers.probe.postMessage(m);
            addEventListener("message", (e) => { if (typeof e.data === "string") post(e.data); });
            document.addEventListener("securitypolicyviolation", () => post("violation"));
            const parse = (s) => new DOMParser().parseFromString(s, "text/html");
            const frame = document.createElement("iframe");
            frame.id = "visual";
            frame.setAttribute("sandbox", RemoteVisualAid.SANDBOX);
            frame.srcdoc = RemoteVisualAid.buildDocument(html, "6F0C2D4E-8B1A-4C3D-9E5F-1A2B3C4D5E6F", parse);
            document.body.appendChild(frame);
            """#, arguments: ["html": html], contentWorld: .page)
        #expect(await awaitCondition { stop(probe) }, "events: \(probe.events)")
        return (probe, webView)
    }

    /// Erases the frame's own listeners with `document.open()`, installs a replacement document that answers a
    /// ping, then navigates the frame to a destination that reports when it runs.
    private static let rewriteThenNavigate = """
    <p>x</p><script>
    document.open();
    document.write('<script>addEventListener("message", function (e) { if (e.data === "ping") parent.postMessage("pong", "*"); }); parent.postMessage("rewritten", "*");<\\/script>');
    document.close();
    setTimeout(function () { location.href = "data:text/html,%3Cscript%3Eparent.postMessage('destination ran','*')%3C/script%3E"; }, 0);
    </script>
    """

    /// Without the page policy a frame that erased its own listeners walks away to a destination that runs code.
    /// This is the control for the test below: it fails to prove anything if the destination cannot run here.
    @MainActor
    @Test func visualAidFrameThatRewritesItselfReachesADestinationWithoutTheParentPolicy() async throws {
        let (probe, webView) = try await mountParentFrame(
            meta: nil, html: Self.rewriteThenNavigate, until: { $0.events.contains("destination ran") })
        defer { webView.configuration.userContentController.removeScriptMessageHandler(forName: "probe") }
        #expect(probe.events.contains("rewritten"))
    }

    @MainActor
    @Test func visualAidParentPolicyBlocksAFrameThatRewritesItselfThenNavigates() async throws {
        let meta = try shippedFramePolicyMeta()
        let (probe, webView) = try await mountParentFrame(
            meta: meta, html: Self.rewriteThenNavigate, until: { $0.events.contains("violation") })
        defer { webView.configuration.userContentController.removeScriptMessageHandler(forName: "probe") }
        // Still the rewritten document, not the destination: it answers a ping from the parent.
        _ = try await webView.evaluateJavaScript(#"document.getElementById("visual").contentWindow.postMessage("ping", "*")"#)
        #expect(await awaitCondition { probe.events.contains("pong") }, "events: \(probe.events)")
        #expect(probe.events.contains("rewritten"))
        #expect(!probe.events.contains("destination ran"), "events: \(probe.events)")
    }

    @MainActor
    @Test func visualAidParentPolicyStillRendersAndRunsASrcdocVisual() async throws {
        let meta = try shippedFramePolicyMeta()
        let (probe, webView) = try await mountParentFrame(
            meta: meta, html: #"<p>hi</p><script>parent.postMessage("ran", "*");</script>"#,
            until: { $0.events.contains("ran") })
        defer { webView.configuration.userContentController.removeScriptMessageHandler(forName: "probe") }
        #expect(!probe.events.contains("violation"), "the srcdoc load itself is not a frame-src violation")
    }

    @Test func visualAidLeavingASessionTearsDownItsFrames() throws {
        let app = try asset("app.js")
        let start = try #require(app.range(of: "function showSessions(")).lowerBound
        let end = try #require(app.range(of: "\n}", range: start..<app.endIndex)).upperBound
        let body = app[start..<end]
        let reset = try #require(body.range(of: "resetVisualCards(false)"), "Back drops the cards without stashing drafts")
        #expect(body.contains("visualDrafts.clear()"), "leaving counts as a different session")
        #expect(body.contains("visualSubmitted.clear()"), "leaving also forgets which cards this phone answered")
        #expect(body.contains(#"$("messages").innerHTML = """#), "the mounted iframes leave the DOM")
        let hide = try #require(body.range(of: #"$("transcript").classList.add("hidden")"#))
        #expect(reset.lowerBound < hide.lowerBound)
        // Every way out of a session goes through showSessions: it is the only place the open session is cleared,
        // and the close and server-switch paths call it.
        #expect(app.components(separatedBy: "currentSession = null;").count == 2, "only showSessions leaves a session")
        #expect(app.contains("case \"sessionClosed\": if (msg.sessionId === currentSession) showSessions();"))
        let switching = try #require(app.range(of: "function resetServerScopedState(")).lowerBound
        #expect(app[switching...].prefix(200).contains("if (currentSession) showSessions();"))
        // A socket reconnect re-opens the same session and keeps today's stash-and-restore.
        #expect(app.contains("resetVisualCards(sameSession)"))
    }

    @Test func visualAidSnapshotStashesDraftsBeforeDroppingCards() throws {
        let app = try asset("app.js")
        let snapshot = try #require(app.range(of: "function applySnapshot(")).lowerBound
        let body = app[snapshot...].prefix(1500)
        #expect(body.contains("resetVisualCards(true)"), "a snapshot keeps drafts")
        let reset = try #require(app.range(of: "function resetVisualCards(")).lowerBound
        let resetBody = app[reset...].prefix(900)
        let stash = try #require(resetBody.range(of: "RemoteVisualAid.stashDraft(card)")).lowerBound
        let clear = try #require(resetBody.range(of: "visualCards.clear()")).lowerBound
        #expect(stash < clear, "stash before the cards are cleared")
        #expect(app.contains("if (!sameSession) { visualDrafts.clear(); visualSubmitted.clear(); }"), "a different session starts with no drafts or answered flags")
    }

    @Test func visualAidSnapshotKeepsSubmitProvenanceForRebuiltCards() throws {
        let app = try asset("app.js")
        let reset = try #require(app.range(of: "function resetVisualCards(")).lowerBound
        let resetBody = app[reset...].prefix(900)
        let stash = try #require(resetBody.range(of: "if (card.submitted === true) visualSubmitted.add(key)")).lowerBound
        let clear = try #require(resetBody.range(of: "visualCards.clear()")).lowerBound
        #expect(stash < clear, "an answered card is recorded before the cards are cleared, with or without a draft")
        let render = try #require(app.range(of: "function renderVisualAid(")).lowerBound
        let renderBody = app[render...].prefix(1800)
        #expect(renderBody.contains("card.submitted = RemoteVisualAid.restoreSubmitted(visual, visualSubmitted.has(draftKey))"))
        let snapshot = try #require(app.range(of: "function applySnapshot(")).lowerBound
        let snapshotBody = app[snapshot...].prefix(1500)
        let rebuilt = try #require(snapshotBody.range(of: "msg.messages.forEach(m => insertMessage(m, open))")).lowerBound
        let prune = try #require(snapshotBody.range(of: "visualSubmitted.clear()")).lowerBound
        #expect(rebuilt < prune, "entries whose card the snapshot did not recreate are dropped after the rebuild")
    }

    @Test func visualAidAppDelegatesStateDecisionsToTheTestedModule() throws {
        let app = try asset("app.js")
        // The observer must go through shouldMount, the update through nextCardState, and a rejection
        // must go through applyRejection; the module tests pin the decisions themselves.
        #expect(app.contains("RemoteVisualAid.shouldMount(card, entry.isIntersecting)"))
        #expect(app.contains("RemoteVisualAid.nextCardState(card, visual)"))
        let reject = try #require(app.range(of: "function rejectVisual(")).upperBound
        #expect(app[reject...].prefix(300).contains("RemoteVisualAid.applyRejection(card, reason, requestId)"))
        #expect(app.contains("other.paused = true"))
    }
}

@MainActor
private final class FrameProbe: NSObject, WKScriptMessageHandler {
    var events: [String] = []

    func userContentController(_: WKUserContentController, didReceive message: WKScriptMessage) {
        if let name = message.body as? String { events.append(name) }
    }
}
