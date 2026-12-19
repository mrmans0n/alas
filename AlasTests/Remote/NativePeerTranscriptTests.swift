import Foundation
import Testing
@testable import Alas

@MainActor
struct NativePeerTranscriptTests {
    private func row(_ id: String, index: Int, text: String) -> RemoteWireMessage {
        RemoteWireMessage(stableId: id, kind: "agent", text: text, json: nil, index: index)
    }

    @Test func snapshotsAndContiguousDeltas() {
        var transcript = NativePeerTranscript(sessionId: "B:s")
        #expect(!transcript.canDrive)
        transcript.apply(.transcriptSnapshot(sessionId: "B:s", streamingState: "idle", canDrive: true,
                                              messages: [row("b", index: 2, text: "second"), row("a", index: 1, text: "first")],
                                              firstIndex: 1, totalCount: 2, epoch: 2, revision: 0))
        #expect(transcript.messages.map(\.stableId) == ["a", "b"])
        #expect(transcript.canDrive)
        transcript.apply(.transcriptDelta(sessionId: "B:s", streamingState: "streaming", canDrive: true,
                                           upserts: [row("b", index: 2, text: "updated")], epoch: 2, revision: 1))
        #expect(transcript.messages.count == 2)
        #expect(transcript.messages.last?.text == "updated")
        transcript.apply(.transcriptDelta(sessionId: "B:s", streamingState: "idle", canDrive: false,
                                           upserts: [row("c", index: 3, text: "duplicate")], epoch: 2, revision: 1))
        transcript.apply(.transcriptDelta(sessionId: "B:s", streamingState: "idle", canDrive: false,
                                           upserts: [row("c", index: 3, text: "skipped")], epoch: 2, revision: 3))
        #expect(transcript.messages.count == 2)
        #expect(transcript.needsResubscribe)
        #expect(!transcript.canDrive)
    }

    @Test func epochAndSessionIsolation() {
        var transcript = NativePeerTranscript(sessionId: "B:s")
        transcript.apply(.transcriptSnapshot(sessionId: "B:s", streamingState: "idle", canDrive: true,
                                              messages: [row("new", index: 10, text: "new")],
                                              firstIndex: 10, totalCount: 11, epoch: 3, revision: 0))
        transcript.apply(.transcriptPage(sessionId: "B:s", epoch: 2, firstIndex: 0,
                                          messages: [row("stale", index: 0, text: "stale")]))
        transcript.apply(.transcriptDelta(sessionId: "B:other", streamingState: "idle", canDrive: false,
                                           upserts: [row("wrong", index: 11, text: "wrong")], epoch: 3, revision: 1))
        #expect(transcript.messages.map(\.stableId) == ["new"])
        #expect(transcript.canDrive)
        transcript.apply(.transcriptPage(sessionId: "B:s", epoch: 3, firstIndex: 9,
                                          messages: [row("older", index: 9, text: "older")]))
        #expect(transcript.messages.map(\.stableId) == ["older", "new"])
        #expect(transcript.olderPageBeforeIndex == 9)
        transcript.apply(.transcriptSnapshot(sessionId: "B:s", streamingState: "idle", canDrive: false,
                                              messages: [row("replacement", index: 0, text: "replacement")],
                                              firstIndex: 0, totalCount: 1, epoch: 4, revision: 0))
        #expect(transcript.messages.map(\.stableId) == ["replacement"])
        #expect(!transcript.canDrive)
    }

    @Test func newSubscriptionTakesALowerEpochSnapshot() {
        var transcript = NativePeerTranscript(sessionId: "B:s")
        transcript.apply(.transcriptSnapshot(sessionId: "B:s", streamingState: "idle", canDrive: true,
                                              messages: [row("old", index: 0, text: "old")],
                                              firstIndex: 0, totalCount: 1, epoch: 5, revision: 0))
        // A reopened session's transcript counts from 0 again, without the lease.
        let reopened: RemoteServerMessageOf<HostServerMessage, HostClientMessage> = .transcriptSnapshot(
            sessionId: "B:s", streamingState: "idle", canDrive: false,
            messages: [row("new", index: 0, text: "new")], firstIndex: 0, totalCount: 1, epoch: 0, revision: 0)
        transcript.apply(reopened)
        #expect(transcript.canDrive)
        transcript.expectNewTranscript()
        transcript.apply(reopened)
        #expect(transcript.messages.map(\.stableId) == ["new"])
        #expect(!transcript.canDrive)
    }

    @Test(arguments: [false, true])
    func olderPagesPreserveNewerStableRows(hidden: Bool) {
        var transcript = NativePeerTranscript(sessionId: "B:s")
        let latest = RemoteWireMessage(stableId: "job", kind: "agent", text: "latest", json: nil,
                                       index: 10, isHidden: hidden)
        transcript.apply(.transcriptSnapshot(sessionId: "B:s", streamingState: "idle", canDrive: true,
                                              messages: [latest, row("tail", index: 11, text: "tail")],
                                              firstIndex: 10, totalCount: 12, epoch: 1, revision: 0))
        transcript.apply(.transcriptPage(sessionId: "B:s", epoch: 1, firstIndex: 8,
                                          messages: [row("older", index: 8, text: "older"), row("job", index: 9, text: "stale")]))
        #expect(transcript.messages.map(\.stableId) == (hidden ? ["older", "tail"] : ["older", "job", "tail"]))
        #expect(transcript.messages.first(where: { $0.stableId == "job" })?.text == (hidden ? nil : "latest"))
        #expect(transcript.olderPageBeforeIndex == 8)
        #expect(transcript.totalCount == 12)
    }

    @Test func pendingPermissionAndClosure() {
        var transcript = NativePeerTranscript(sessionId: "B:s")
        transcript.apply(.transcriptSnapshot(sessionId: "B:s", streamingState: "idle", canDrive: true,
                                              messages: [], firstIndex: 0, totalCount: 0, epoch: 1, revision: 0))
        let request = RemotePermissionPayload(requestId: 8, toolName: "Shell", options: [])
        transcript.apply(.permissionRequest(sessionId: "B:s", payload: request))
        #expect(transcript.pendingPermission?.requestId == 8)
        transcript.apply(.permissionResolved(sessionId: "B:s", requestId: 7))
        #expect(transcript.pendingPermission?.requestId == 8)
        transcript.apply(.permissionResolved(sessionId: "B:s", requestId: 8))
        #expect(transcript.pendingPermission == nil)
        transcript.apply(.sessionClosed(sessionId: "B:s"))
        #expect(transcript.isClosed)
        #expect(!transcript.canDrive)
    }

    @Test func pendingPlanSurvivesTranscriptEpochResnapshot() {
        var transcript = NativePeerTranscript(sessionId: "B:s")
        transcript.apply(.transcriptSnapshot(sessionId: "B:s", streamingState: "idle", canDrive: true,
                                              messages: [], firstIndex: 0, totalCount: 0, epoch: 1, revision: 0))
        let request = RemotePlanPayload(
            requestId: .string("plan-1"), toolCallId: "tool-1", name: "Plan", overview: "",
            plan: "", todos: [], isProject: false, phases: []
        )
        transcript.apply(.planRequest(sessionId: "B:s", payload: request))

        transcript.apply(.transcriptSnapshot(sessionId: "B:s", streamingState: "idle", canDrive: true,
                                              messages: [], firstIndex: 0, totalCount: 0, epoch: 2, revision: 0))

        #expect(transcript.pendingPlan == request)
    }

    @Test func pendingElicitationSurvivesTranscriptEpochResnapshot() {
        var transcript = NativePeerTranscript(sessionId: "B:s")
        transcript.apply(.transcriptSnapshot(sessionId: "B:s", streamingState: "idle", canDrive: true,
                                              messages: [], firstIndex: 0, totalCount: 0, epoch: 1, revision: 0))
        let request = RemoteElicitationPayload(
            requestId: "elicitation-1", title: "Credentials", message: "Enter credentials.",
            mode: "form", fields: [], elicitationId: nil, url: nil
        )
        transcript.apply(.elicitationRequest(sessionId: "B:s", payload: request))

        transcript.apply(.transcriptSnapshot(sessionId: "B:s", streamingState: "idle", canDrive: true,
                                              messages: [], firstIndex: 0, totalCount: 0, epoch: 2, revision: 0))

        #expect(transcript.pendingElicitation == request)
    }

    @Test func transcriptValueChangesWhenAPendingRequestArrives() {
        var transcript = NativePeerTranscript(sessionId: "B:s")
        let beforeRequest = transcript
        let request = RemotePlanPayload(
            requestId: .string("plan-1"), toolCallId: "tool-1", name: "Plan", overview: "",
            plan: "", todos: [], isProject: false, phases: []
        )

        transcript.apply(.planRequest(sessionId: "B:s", payload: request))

        #expect(beforeRequest != transcript)
    }

    @Test func requestGenerationAdvancesForNewRequestsButNotIdenticalReplays() {
        var transcript = NativePeerTranscript(sessionId: "B:s")
        func question(_ prompt: String) -> RemoteQuestionPayload {
            .init(requestId: 1, title: nil, questions: [
                .init(id: "q", prompt: prompt, options: [.init(id: "a", label: "A")], allowMultiple: false),
            ])
        }

        transcript.apply(.questionRequest(sessionId: "B:s", payload: question("Which?")))
        let first = transcript.requestGeneration(for: .question)
        // A resubscribe replays the still-pending request verbatim; the
        // prompt must keep whatever the user has already selected.
        transcript.apply(.questionRequest(sessionId: "B:s", payload: question("Which?")))
        #expect(transcript.requestGeneration(for: .question) == first)

        // An unrelated request arriving alongside must not disturb the
        // question the user is filling in.
        transcript.apply(.permissionRequest(sessionId: "B:s", payload: .init(
            requestId: 9, toolName: "bash", options: []
        )))
        #expect(transcript.requestGeneration(for: .question) == first)

        // Same wire id, different question: a new request.
        transcript.apply(.questionRequest(sessionId: "B:s", payload: question("Which one?")))
        let second = transcript.requestGeneration(for: .question)
        #expect(second != first)

        // Same wire id and content again, but after the previous one resolved.
        transcript.apply(.questionResolved(sessionId: "B:s", requestId: 1))
        transcript.apply(.questionRequest(sessionId: "B:s", payload: question("Which one?")))
        #expect(transcript.requestGeneration(for: .question) != second)
    }

    @Test(arguments: [ACPVisualAid.Presentation.card, .embedded])
    func visualRowsPreserveHTMLAndPresentation(presentation: ACPVisualAid.Presentation) throws {
        let visual = ACPVisualAid(id: UUID(), title: "Diagram", html: "<p>Hello</p>",
                                  question: nil, presentation: presentation, createdAt: .distantPast)
        let wire = RemoteSessionGateway.toWire(.visualAid(visual), index: 2)
        let cache = NativePeerRowCache()
        guard case .visualAid(let decoded) = cache.row(for: wire) else {
            Issue.record("Expected a visual instead of a title-only notice")
            return
        }
        #expect(decoded.id == visual.id)
        #expect(decoded.html == "<p>Hello</p>")
        #expect(decoded.presentation == presentation)
    }

    @Test(arguments: ["answered", "dismissed", "pending"])
    func visualRowsPreserveQuestionsAndAnswers(kind: String) throws {
        let answer: ACPVisualAid.Answer? = switch kind {
        case "answered": .answered(selectedOptionIds: ["b"], note: "Yes", at: .distantPast)
        case "dismissed": .dismissed(at: .distantPast)
        default: nil
        }
        let visual = ACPVisualAid(
            id: UUID(), title: "Choice", html: "<p>Pick</p>",
            question: .init(prompt: "Which?", options: [.init(id: "a", label: "A"), .init(id: "b", label: "B")],
                            allowMultiple: true), answer: answer, createdAt: .distantPast)
        let wire = RemoteSessionGateway.toWire(.visualAid(visual), index: 0)
        guard case .visualAid(let decoded) = NativePeerRowCache().row(for: wire) else {
            Issue.record("Expected a visual question")
            return
        }
        #expect(decoded.question == visual.question)
        #expect(decoded.answer == answer)
    }

    @Test(arguments: ["{", #"{"id":"bad","title":"T","html":"<p>x</p>"}"#])
    func malformedVisualRowsRemainNotices(json: String) {
        let wire = RemoteWireMessage(stableId: "v", kind: "visualAid", text: "T", json: json, index: 0)
        guard case .systemNotice = NativePeerRow(message: wire) else {
            Issue.record("Malformed visual should have a safe fallback")
            return
        }
    }

    @Test(arguments: [ACPVisualAid.Presentation.card, .embedded])
    func idleVisualRowsReleaseTheirHostingGraph(presentation: ACPVisualAid.Presentation) throws {
        let visual = ACPVisualAid(id: UUID(), title: "Diagram", html: "<p>Hello</p>",
                                  question: nil, presentation: presentation, createdAt: .distantPast)
        let visualRow = RemoteSessionGateway.toWire(.visualAid(visual), index: 0)
        var transcript = NativePeerTranscript(sessionId: "B:s")
        transcript.apply(.transcriptSnapshot(sessionId: "B:s", streamingState: "idle", canDrive: true,
                                              messages: [visualRow, row("text", index: 1, text: "Answer")],
                                              firstIndex: 0, totalCount: 2, epoch: 1, revision: 0))
        let host = NativePeerTranscriptScroller(
            transcript: transcript, contentMaxWidth: 800, typography: .default,
            collapsesFinishedToolCalls: false, canFetchOlder: false, isFetchingOlder: false,
            leadingRows: [], trailingRows: [], fetchOlder: {})
        let specs = NativePeerTranscriptScroller.Coordinator().specs(host: host)
        #expect(try #require(specs.first { $0.id == visualRow.stableId }).parksWhenReleased == false)
        #expect(try #require(specs.first { $0.id == "text" }).parksWhenReleased == true)
    }

    @Test func planDocumentRows() {
        let wire = RemoteSessionGateway.toWire(.planDocument(id: UUID(), .markdownFixture), index: 2)
        #expect(NativePeerRow(message: wire) == .planDocument(.markdownFixture))

        let unknown = RemoteWireMessage(stableId: wire.stableId, kind: "planDocumentV9", text: wire.text, json: wire.json, index: 2)
        #expect(NativePeerRow(message: unknown) == .systemNotice("# Plan"))

        let malformed = RemoteWireMessage(stableId: wire.stableId, kind: "planDocument", text: nil, json: "{", index: 2)
        #expect(NativePeerRow(message: malformed) == .systemNotice("Plan details are unavailable."))
    }

    @Test func artifactRowsDecodeEveryReferenceField() {
        let reference = ACPArtifactReference(
            id: UUID(), path: "notes/plan.md", version: 3, title: "Plan", kind: .markdown, byteSize: 120,
            publishedAt: Date(timeIntervalSince1970: 1_800_000_000), toolCallId: "call-1")
        let wire = RemoteSessionGateway.toWire(.artifact(reference), index: 4)
        guard case .artifact(let decoded) = NativePeerRow(message: wire) else {
            Issue.record("Expected an artifact row")
            return
        }
        #expect(decoded.id == reference.id)
        #expect(decoded.path == "notes/plan.md")
        #expect(decoded.version == 3)
        #expect(decoded.title == "Plan")
        #expect(decoded.kind == .markdown)
        #expect(decoded.byteSize == 120)
        #expect(decoded.publishedAt == reference.publishedAt)
        #expect(decoded.toolCallId == "call-1")

        let malformed = RemoteWireMessage(stableId: wire.stableId, kind: "artifact", text: wire.text, json: "{", index: 4)
        #expect(NativePeerRow(message: malformed) == .systemNotice("Artifact: Plan (v3)"))
    }

    @Test func artifactAnswersSettleOnlyTheirReadAndSayWhyThereAreNoBytes() {
        func answer(_ message: RemoteServerMessage) -> NativePeerArtifactRead? {
            NativePeerArtifactRead(message, sessionId: "B:s", path: "a.html", version: 2, peerName: "Mac B")
        }
        let bytes = Data("<p>hi</p>".utf8)
        #expect(answer(.artifactContents(sessionId: "B:s", path: "a.html", version: 2, kind: .html, data: bytes))
            == .contents(ArtifactContent(kind: .html, data: bytes)))
        #expect(answer(.artifactContents(sessionId: "B:t", path: "a.html", version: 2, kind: .html, data: bytes)) == nil)
        #expect(answer(.artifactContents(sessionId: "B:s", path: "b.html", version: 2, kind: .html, data: bytes)) == nil)
        #expect(answer(.artifactUnavailable(sessionId: "B:s", path: "a.html", version: 1, reason: .notFound, byteSize: nil))
            == nil)
        #expect(answer(.transcriptImage(sessionId: "B:s", path: "a.html", data: bytes)) == nil)

        #expect(answer(.artifactUnavailable(sessionId: "B:s", path: "a.html", version: 2, reason: .notFound, byteSize: nil))
            == .unavailable("This artifact is no longer available."))
        let size = 10 * 1024 * 1024
        let shown = ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
        #expect(answer(.artifactUnavailable(sessionId: "B:s", path: "a.html", version: 2, reason: .tooLarge, byteSize: size))
            == .unavailable("This artifact is too large to show here (\(shown)). Open it on Mac B."))
        #expect(answer(.artifactUnavailable(sessionId: "B:s", path: "a.html", version: 2, reason: .unreadable, byteSize: nil))
            == .unavailable("Mac B couldn't read this artifact."))
    }

    @Test func userRowsShowImagesAndMentionsInsteadOfTheirLabels() {
        let wire = RemoteSessionGateway.toWire(.user(id: UUID(), text: "see @App.swift", attachments: [
            .init(uri: "file:///w/App.swift", name: "App.swift", mimeType: nil),
            .init(uri: "file:///tmp/shot.png", name: "shot.png", mimeType: "image/png"),
            .init(uri: "data:image/png;base64,iVBORw0KGgo=", name: nil, mimeType: "image/png"),
        ]), index: 0)
        #expect(NativePeerRow(message: wire) == .user(
            "see @App.swift\n\n🖼 Image", checkpointID: nil,
            images: [.init(uri: "file:///tmp/shot.png", name: "shot.png")],
            mentions: [RemoteUserMention(kind: RemoteMention.file, name: "App.swift")]))
    }

    /// A file-edit card opens its file's diff on the host only for a path in the session's worktree.
    @Test(arguments: [
        ("/host/repo/Sources/App.swift", "/host/repo", "Sources/App.swift"),
        ("/host/repo/Sources/App.swift", "/host/repo/", "Sources/App.swift"),
        ("Sources/App.swift", nil, "Sources/App.swift"),
        ("/host/repository/App.swift", "/host/repo", nil),
        ("/host/repo/../secrets.txt", "/host/repo", nil),
        ("/host/repo/App.swift", nil, nil),
    ] as [(String, String?, String?)])
    func fileEditsOpenOnlyTheirWorktreesFiles(path: String, root: String?, relative: String?) {
        #expect(NativePeerTranscriptScroller.worktreeRelativePath(path, root: root) == relative)
    }

    /// The card shows the side session's own rows, from `answerStart` on:
    /// the latest turn expanded, earlier questions as lines.
    @Test func sideAnswerShowsOnlyTheSideSessionsOwnLatestTurn() {
        func row(_ index: Int, _ kind: String, _ text: String) -> RemoteWireMessage {
            RemoteWireMessage(stableId: "\(index)", kind: kind, text: text, json: nil, index: index)
        }
        let messages = [
            row(0, "user", "parent prompt"), row(1, "agent", "parent answer"),
            row(2, "user", "why?"), row(3, "agent", "Because."),
            row(4, "user", "and?"), row(5, "thought", "hm"), row(6, "agent", "That's all."),
        ]
        let answer = NativePeerSideAnswer(messages: messages, answerStart: 2)
        #expect(answer.earlierQuestions == ["why?"])
        #expect(answer.latestTurn.map(\.stableId) == ["4", "6"])
        #expect(answer.answer == "That's all.")

        let asked = NativePeerSideAnswer(messages: Array(messages.prefix(3)), answerStart: 2)
        #expect(asked.hasPrompt && !asked.hasOutput && asked.answer == nil)
    }

    /// A side session that closed, even before its first snapshot, says why.
    @Test(arguments: [
        (false, true, nil),
        (true, true, "The side session closed. Close and ask again."),
        (true, false, "Mac B disconnected."),
    ] as [(Bool, Bool, String?)])
    func aClosedSideAnswerSaysWhy(isClosed: Bool, hostOnline: Bool, error: String?) {
        #expect(NativePeerSideAnswer.closureError(isClosed: isClosed, hostName: "Mac B", hostOnline: hostOnline) == error)
    }
}
