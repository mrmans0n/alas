import AppKit
import SwiftUI

/// A peer file or diff opened from the peer right pane. It covers the
/// transcript until closed; the session stays subscribed underneath.
struct NativePeerDocumentView: View {
    let document: NativePeerWorkspace.Document
    let content: NativePeerWorkspace.Load<NativePeerWorkspace.DocumentContent>
    var codeFontFamily: String = ""
    var codeFontSize: CGFloat = 13
    /// Why a host file that could be edited shows read-only.
    var readOnlyNote: String?
    /// Stages, unstages or discards hunk `index` of the diff on the host,
    /// answering its refusal, nil once done. Nil where the host has none.
    var applyHunk: (@MainActor (HostHunkAction, Int, ParsedDiff.Hunk) async -> String?)?
    /// Nil hides the close button, as beside a file history, whose own button closes both.
    let onClose: (() -> Void)?
    /// The diff layout the local diff tab keeps in config; nil keeps it per view.
    var sharedLayoutMode: Binding<DiffLayoutMode>? = nil
    /// Opens the diffed file itself, as the local diff tab's "Open File". Nil hides it.
    var onOpenFile: (() -> Void)? = nil

    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale
    @State private var displayModel: DiffDisplayModel?
    @State private var localLayoutMode: DiffLayoutMode = .split
    @State private var lineTotals: (add: Int, del: Int) = (0, 0)
    @StateObject private var copyFeedback = CopyFeedbackState()
    @State private var wrapLines = false
    @State private var showWhitespace = false
    /// The `.image` content, decoded; nil before decoding or when it failed.
    @State private var decodedImage: ImagePreviewInfo?
    @State private var imageDecodeFailed = false
    /// The `.imageDiff` content, decoded.
    @State private var imageDiffPair: ImageDiffPair?
    /// The content the images above were decoded from. A reload answering the same bytes keeps them, so
    /// the image diff keeps its mode and zoom.
    @State private var decodedContent: NativePeerWorkspace.DocumentContent?
    @State private var hunkInFlight = false
    /// The host answered the change in flight; its reload has yet to land.
    @State private var hunkAnswered = false
    @State private var hunkError: String?
    @State private var confirmingDiscard: (index: Int, hunk: ParsedDiff.Hunk)?

    var body: some View {
        VStack(spacing: 0) {
            header
            documentBody
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(theme.color("bg-1"))
        .copyFeedbackOverlay(message: copyFeedback.message)
        .task(id: content) {
            switch content {
            case .idle, .loading: break
            default:
                // The change's own reload keeps its refusal; any other new content clears it.
                if hunkAnswered {
                    hunkAnswered = false
                    hunkInFlight = false
                } else if !hunkInFlight {
                    hunkError = nil
                }
            }
            decodeImages()
            await buildDisplayModel()
        }
        .alert(
            "Discard this hunk in \u{201C}\((document.path as NSString).lastPathComponent)\u{201D}?",
            isPresented: Binding(get: { confirmingDiscard != nil }, set: { if !$0 { confirmingDiscard = nil } }),
            actions: {
                Button("Discard", role: .destructive) {
                    if let pending = confirmingDiscard {
                        confirmingDiscard = nil
                        runHunk(.discard, pending.index, pending.hunk)
                    }
                }
                Button("Cancel", role: .cancel) { confirmingDiscard = nil }
            },
            message: {
                Text("This permanently removes the selected hunk from the host's working copy. This cannot be undone.")
            }
        )
    }

    /// The header buttons for `hunk`, its position in `diff` naming it to the host.
    private func hunkActions(_ hunk: ParsedDiff.Hunk, in diff: ParsedDiff, truncated: Bool) -> DiffPaneHunkActions {
        guard applyHunk != nil, let index = diff.hunks.firstIndex(of: hunk) else { return DiffPaneHunkActions() }
        var actions = DiffPaneHunkActions()
        for action in document.hunkActions(for: hunk, index: index, of: diff.hunks.count, truncated: truncated) {
            switch action {
            case .stage: actions.stage = { runHunk(.stage, index, hunk) }
            case .unstage: actions.unstage = { runHunk(.unstage, index, hunk) }
            case .discard: actions.discard = { if !hunkInFlight { confirmingDiscard = (index, hunk) } }
            }
        }
        return actions
    }

    /// One change at a time: the diff is blocked from the click until the
    /// reload `applyHunk` starts lands.
    private func runHunk(_ action: HostHunkAction, _ index: Int, _ hunk: ParsedDiff.Hunk) {
        guard let applyHunk, !hunkInFlight else { return }
        hunkInFlight = true
        hunkError = nil
        Task { @MainActor in
            hunkError = await applyHunk(action, index, hunk)
            hunkAnswered = true
        }
    }

    /// The local diff tab marks only a staged diff; the other kinds name
    /// what the diff is against.
    private var badge: (text: String, token: String)? {
        switch document {
        case .diff(_, .staged): ("STAGED", "info")
        case .diff(_, .unstaged): nil
        case .diff(_, nil): ("BRANCH", "accent")
        case .commitDiff(_, let sha): (String(sha.prefix(7)), "accent")
        case .file: ("PEER", "accent")
        case .stashDiff: ("STASH", "accent")
        case .checkpointDiff: ("CHECKPOINT", "accent")
        case .skill: ("SKILL", "accent")
        }
    }

    /// `DiffTabView.header`: the name copies its path, then the line
    /// totals and the file's own actions.
    private var header: some View {
        HStack(spacing: scale.space[3]) {
            Button {
                copyFeedback.copy(document.path)
            } label: {
                HStack(spacing: scale.space[3]) {
                    Text((document.path as NSString).lastPathComponent)
                        .font(CenterTypography.codeFont(family: codeFontFamily, size: codeFontSize))
                        .foregroundColor(theme.color("fg"))
                    if let badge {
                        Text(badge.text)
                            .font(scale.caption.font(weight: .semibold))
                            .padding(.horizontal, scale.space[1])
                            .padding(.vertical, scale.space[0])
                            .background(theme.color(badge.token).opacity(0.16))
                            .foregroundColor(theme.color(badge.token))
                            .clipShape(RoundedRectangle(cornerRadius: scale.radius.small))
                    }
                    let directory = (document.path as NSString).deletingLastPathComponent
                    if !directory.isEmpty {
                        Text("·").foregroundColor(theme.color("fg-faint"))
                        Text(directory)
                            .font(.system(size: codeFontSize - 1.5))
                            .foregroundColor(theme.color("fg-dim"))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }
            .buttonStyle(.plain)
            .pointingHandCursor()
            .help("Copy path")
            .accessibilityLabel("Copy \(document.path)")
            Spacer()
            if shouldShowChangeSummary(additions: lineTotals.add, deletions: lineTotals.del) {
                HStack(spacing: scale.space[3]) {
                    Text("+\(lineTotals.add)").foregroundColor(theme.color("add"))
                    Text("−\(lineTotals.del)").foregroundColor(theme.color("del"))
                }
                .font(CenterTypography.codeFont(family: codeFontFamily, size: codeFontSize - 1.5))
            }
            if let onOpenFile {
                AlasButton(title: "Open File", style: .subtle, action: onOpenFile)
            }
            if let onClose {
                ToolbarBtn(icon: "x", tooltip: "Back to session", action: onClose)
            }
        }
        .padding(.horizontal, scale.space[4])
        .padding(.vertical, scale.space[3])
        .background(theme.color("bg-2"))
        .overlay(Divider().opacity(0.5), alignment: .bottom)
    }

    /// While a reload is in flight, or after it lands, the decoded images stay on screen in the same
    /// place, so the image diff's state survives.
    @ViewBuilder
    private var documentBody: some View {
        if keepsDecodedImages, let pair = imageDiffPair {
            ImageDiffView(pair: pair, relativePath: document.path, onOpenFile: nil)
        } else if keepsDecodedImages, let info = decodedImage {
            // A host file has no local URL, so no Open with System or Reveal.
            ImagePreviewBody(info: info, name: (document.path as NSString).lastPathComponent)
        } else {
            contentBody
        }
    }

    private var keepsDecodedImages: Bool {
        switch content {
        case .idle, .loading, .loaded(.image), .loaded(.imageDiff): true
        default: false
        }
    }

    @ViewBuilder
    private var contentBody: some View {
        switch content {
        case .idle, .loading:
            Spinner()
                .frame(width: 16, height: 16)
                .padding()
        case .failed(let message):
            note(message, color: "del")
        case .loaded(.text(let text, let truncated)):
            if truncated { note("Showing the start of this file; the peer cut off the rest.") }
            if let readOnlyNote { note(readOnlyNote) }
            ReadonlyTextView(
                text: text,
                font: CenterTypography.resolveCodeFont(family: codeFontFamily, size: codeFontSize),
                textColor: NSColor(theme.color("fg")),
                backgroundColor: .clear
            )
        case .loaded(.image):
            if imageDecodeFailed {
                FilePreviewMessage.decodeFailed()
            } else {
                Spinner()
                    .frame(width: 16, height: 16)
                    .padding()
            }
        case .loaded(.binary(let byteSize, let tooLarge)):
            FilePreviewMessage(
                title: (document.path as NSString).lastPathComponent,
                detail: Self.binaryDetail(byteSize: byteSize, tooLarge: tooLarge),
                icon: "doc.fill"
            )
        case .loaded(.imageDiff):
            Spinner()
                .frame(width: 16, height: 16)
                .padding()
        case .loaded(.diff(let diff, let truncated)):
            if truncated { note("The peer cut off this diff.") }
            if let hunkError { note(hunkError, color: "del") }
            if diff.hunks.isEmpty {
                note(diff.metadataSummary ?? "No changes for \(document.path)")
            } else if let displayModel {
                DiffPaneView(
                    model: displayModel,
                    fileExtension: LanguageRegistry.highlighterExtension(forPath: document.path),
                    layoutMode: sharedLayoutMode ?? $localLayoutMode,
                    wrapLines: $wrapLines,
                    showWhitespace: $showWhitespace,
                    codeFontFamily: codeFontFamily,
                    codeFontSize: codeFontSize,
                    allowsReviewLineSelection: false,
                    hunkActions: { hunkActions($0, in: diff, truncated: truncated) }
                )
                .opacity(hunkInFlight ? 0.5 : 1)
                .allowsHitTesting(!hunkInFlight)
            } else {
                Spinner()
                    .frame(width: 16, height: 16)
                    .padding()
            }
        }
    }

    /// The card's kind, then the size when the host sent it.
    private static func binaryDetail(byteSize: Int?, tooLarge: Bool) -> String {
        let kind = tooLarge ? "Too large to preview" : "Binary file"
        guard let byteSize else { return kind }
        return "\(kind) | \(ByteCountFormatter.string(fromByteCount: Int64(byteSize), countStyle: .file))"
    }

    /// Decodes new image content; a reload in flight, or one answering the same bytes, keeps the images.
    private func decodeImages() {
        switch content {
        case .idle, .loading: return
        case .loaded(let loaded) where loaded == decodedContent: return
        case .loaded(let loaded): decodedContent = loaded
        case .failed: decodedContent = nil
        }
        decodeImage()
        decodeImageDiff()
    }

    private func decodeImageDiff() {
        guard case .loaded(.imageDiff(let before, let after, let kind, let oldPath)) = content else {
            imageDiffPair = nil
            return
        }
        imageDiffPair = ImageDiffPair(
            before: Self.decodedSide(before), after: Self.decodedSide(after), oldPath: oldPath, kind: kind)
    }

    /// Decodes in memory: a host's LFS store is out of reach, so a pointer fails as local's does.
    static func decodedSide(_ side: NativePeerWorkspace.ImageSide) -> ImageDiffSide {
        switch side {
        case .data(let data):
            NSImage(data: data).map(GitService.imageSide(forDecodedImage:))
                ?? .failed(GitService.isLFSPointer(data) ? .lfsPointer : .undecodable)
        case .missing: .missing
        case .failed(let message): .failed(ImageDiffLoadFailure(message: message))
        }
    }

    private func decodeImage() {
        guard case .loaded(.image(let data)) = content else {
            decodedImage = nil
            imageDecodeFailed = false
            return
        }
        decodedImage = ImagePreviewInfo(data: data)
        imageDecodeFailed = decodedImage == nil
    }

    private func note(_ text: String, color: String = "fg-dim") -> some View {
        Text(text)
            .font(CenterTypography.codeFont(family: codeFontFamily, size: codeFontSize - 2))
            .foregroundColor(theme.color(color))
            .padding(.horizontal, scale.space[4])
            .padding(.vertical, scale.space[2])
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.color("bg-2"))
    }

    private func buildDisplayModel() async {
        guard case .loaded(.diff(let diff, _)) = content, !diff.hunks.isEmpty else {
            displayModel = nil
            lineTotals = (0, 0)
            return
        }
        let path = document.path
        let (model, totals) = await Task.detached(priority: .userInitiated) {
            var add = 0
            var del = 0
            for line in diff.hunks.lazy.flatMap(\.lines) {
                switch line.kind {
                case .add: add += 1
                case .delete: del += 1
                case .context: break
                }
            }
            return (DiffDisplayModelBuilder.build(diff: diff, filePath: path), (add: add, del: del))
        }.value
        guard !Task.isCancelled else { return }
        displayModel = model
        lineTotals = totals
    }
}

/// A host file's history over the peer center pane: its commits beside the selected one's diff of the file,
/// which is the workspace's open document.
struct NativePeerFileHistoryView: View {
    let history: NativePeerFileHistory
    let document: NativePeerWorkspace.Document?
    let content: NativePeerWorkspace.Load<NativePeerWorkspace.DocumentContent>
    var codeFontFamily: String = ""
    var codeFontSize: CGFloat = 13
    let onSelect: (HostFileHistoryEntry) -> Void
    let onRetry: () -> Void
    let onClose: () -> Void

    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale

    var body: some View {
        VStack(spacing: 0) {
            FileHistoryHeader(relativePath: history.path, onClose: onClose)
            HStack(spacing: 0) {
                commitList
                    .frame(width: 320)
                    .frame(maxHeight: .infinity, alignment: .top)
                Divider()
                selectedDiff
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(theme.color("bg-1"))
    }

    @ViewBuilder
    private var commitList: some View {
        switch history.listing {
        case .idle, .loading:
            Spinner()
                .frame(width: 20, height: 20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            VStack(spacing: 8) {
                Text("Could not load file history")
                    .font(scale.titleFont)
                    .foregroundColor(theme.color("del"))
                Text(message)
                    .font(scale.metaFont)
                    .foregroundColor(theme.color("fg-dim"))
                    .multilineTextAlignment(.center)
                    .lineLimit(4)
                AlasButton(title: "Retry", style: .subtle, action: onRetry)
            }
            .padding(scale.space[5])
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loaded(let listing) where listing.entries.isEmpty:
            Text("No history for \(history.path)")
                .font(scale.bodyFont)
                .foregroundColor(theme.color("fg-dim"))
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        case .loaded(let listing):
            commitRows(listing)
        }
    }

    private func commitRows(_ listing: NativePeerFileHistory.Listing) -> some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(Array(listing.entries.enumerated()), id: \.element.commit.sha) { index, entry in
                    CommitRow(
                        commit: entry.commit,
                        isLast: index == listing.entries.count - 1,
                        onSelect: { onSelect(entry) },
                        onCopySHA: { Clipboard.copy(entry.commit.sha) }
                    )
                    .background(rowBackground(entry))
                    .accessibilityAddTraits(entry.commit.sha == history.selectedSha ? .isSelected : [])
                }
                if listing.truncated {
                    Text("Showing the latest \(RemoteWorktreeFileAccess.maxHistoryEntries)")
                        .font(scale.metaFont)
                        .foregroundColor(theme.color("fg-dim"))
                        .padding(scale.space[3])
                }
            }
            .padding(.top, scale.space[2])
        }
    }

    private func rowBackground(_ entry: HostFileHistoryEntry) -> Color {
        entry.commit.sha == history.selectedSha ? theme.color("accent").opacity(0.12) : Color.clear
    }

    /// The selected row's diff, once it is the open document.
    @ViewBuilder
    private var selectedDiff: some View {
        if let selected = history.selectedDocument, selected == document {
            NativePeerDocumentView(
                document: selected,
                content: content,
                codeFontFamily: codeFontFamily,
                codeFontSize: codeFontSize,
                onClose: nil
            )
            .id(selected)
        } else {
            Color.clear
        }
    }
}

/// A host commit's tab, in the local commit tab's layout: its header over its
/// changed files, the selected one's diff beside them.
struct NativePeerCommitView: View {
    let commit: NativePeerCommit
    /// The commit's row in the Changes rail, which heads the tab until (or
    /// unless) the host sends the commit's details.
    let listed: RemoteCommit?
    let files: NativePeerWorkspace.Load<NativePeerWorkspace.CommitFiles>
    let document: NativePeerWorkspace.Document?
    let content: NativePeerWorkspace.Load<NativePeerWorkspace.DocumentContent>
    var codeFontFamily: String = ""
    var codeFontSize: CGFloat = 13
    /// Reads the commit's message, author and parents; nil where the host serves none.
    let loadDetails: (() async -> CommitDetails?)?
    let onSelectFile: (String) -> Void
    let onRetry: () -> Void

    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale
    @State private var details: CommitDetails?
    @State private var headerExpanded = false
    @State private var shaHovering = false

    var body: some View {
        VStack(spacing: 0) {
            if let details, details.info.sha == commit.sha {
                CommitHeaderView(details: details, expanded: $headerExpanded)
            } else {
                listedHeader
            }
            HStack(spacing: 0) {
                fileList
                    .frame(width: 320)
                    .frame(maxHeight: .infinity, alignment: .top)
                Divider()
                selectedDiff
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(theme.color("bg-1"))
        .task(id: commit.sha) {
            guard let loadDetails else { return }
            let loaded = await loadDetails()
            guard !Task.isCancelled else { return }
            details = loaded
        }
    }

    /// The rail row's subject, author and totals, as the local header's compact row.
    private var listedHeader: some View {
        HStack(spacing: scale.space[2]) {
            Text(listed?.subject ?? "Commit")
                .font(scale.titleFont)
                .foregroundColor(theme.color("fg"))
                .lineLimit(1)
            Text(String(commit.sha.prefix(7)))
                .font(scale.meta.font(design: .monospaced))
                .foregroundColor(shaHovering ? theme.color("accent") : theme.color("fg-faint"))
                .onTapGesture { Clipboard.copy(commit.sha) }
                .onHover { shaHovering = $0 }
                .pointingHandCursor()
                .help("Click to copy SHA")
            if let listed {
                Text("·").foregroundColor(theme.color("fg-faint"))
                Text(listed.author)
                    .font(scale.metaFont)
                    .foregroundColor(theme.color("fg-dim"))
            }
            Spacer()
            if let listed, shouldShowChangeSummary(additions: listed.add, deletions: listed.del) {
                Group {
                    Text("+\(listed.add)").foregroundColor(theme.color("add"))
                    Text("−\(listed.del)").foregroundColor(theme.color("del"))
                }
                .font(scale.caption.font(weight: .regular, design: .monospaced))
            }
        }
        .padding(.horizontal, scale.space[4]).padding(.vertical, scale.space[3])
        .background(theme.color("bg-2"))
        .overlay(Divider().opacity(0.5), alignment: .bottom)
    }

    @ViewBuilder
    private var fileList: some View {
        switch files {
        case .idle, .loading:
            Spinner()
                .frame(width: 20, height: 20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            VStack(spacing: 8) {
                Text("Could not load commit \(String(commit.sha.prefix(7)))")
                    .font(scale.titleFont)
                    .foregroundColor(theme.color("del"))
                Text(message)
                    .font(scale.metaFont)
                    .foregroundColor(theme.color("fg-dim"))
                    .multilineTextAlignment(.center)
                    .lineLimit(4)
                AlasButton(title: "Retry", style: .subtle, action: onRetry)
            }
            .padding(scale.space[5])
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loaded(let loaded) where loaded.files.isEmpty:
            Text("No files changed in this commit")
                .font(scale.bodyFont)
                .foregroundColor(theme.color("fg-dim"))
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        case .loaded(let loaded):
            VStack(spacing: 0) {
                CommitFilesListView(
                    files: loaded.files.map {
                        CommitChangedFile(path: $0.path, originalPath: $0.renameFrom, status: $0.status, add: $0.add, del: $0.del)
                    },
                    selectedPath: Binding(get: { commit.selectedPath }, set: { $0.map(onSelectFile) })
                )
                if loaded.truncated {
                    Text("The peer shortened this commit's file list.")
                        .font(scale.metaFont)
                        .foregroundColor(theme.color("fg-dim"))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, scale.space[3])
                        .padding(.vertical, scale.space[2])
                        .background(theme.color("bg-1"))
                }
            }
        }
    }

    /// The selected file's diff, once it is the open document.
    @ViewBuilder
    private var selectedDiff: some View {
        if let selected = commit.selectedDocument, selected == document {
            NativePeerDocumentView(
                document: selected,
                content: content,
                codeFontFamily: codeFontFamily,
                codeFontSize: codeFontSize,
                onClose: nil
            )
            .id(selected)
        } else {
            Color.clear
        }
    }
}

/// A host worktree's text file, edited in the editor and saved to the host. It
/// covers the peer center pane until closed.
struct NativePeerHostFileView: View {
    let file: NativePeerHostFile
    let client: NativePeerSessions
    let state: AppState

    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale
    @State private var buffer: EditorBuffer?

    var body: some View {
        VStack(spacing: 0) {
            header
            if buffer != nil { editor }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(theme.color("bg-1"))
        .onAppear {
            guard let opened = client.hostFileBuffer(for: file) else { return }
            state.tabs.adoptBuffer(opened, tabId: file.tabID)
            buffer = opened
        }
        .onDisappear {
            state.tabs.releaseAdoptedBuffer(tabId: file.tabID)
            client.releaseHostFileBuffer(file)
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text((file.path as NSString).lastPathComponent)
                .font(CenterTypography.codeFont(family: state.config.code.fontFamily, size: CGFloat(state.config.code.fontSize)))
                .foregroundColor(theme.color("fg"))
            Text("host")
                .font(scale.caption.font(weight: .semibold))
                .padding(.horizontal, scale.space[1])
                .padding(.vertical, scale.space[0])
                .background(theme.color("accent").opacity(0.16))
                .foregroundColor(theme.color("accent"))
                .clipShape(RoundedRectangle(cornerRadius: scale.radius.small))
            Spacer()
            // Its tab closes it.
            if !client.documentTabs.contains(.file(path: file.path)) {
                ToolbarBtn(icon: "x", tooltip: "Back to session", action: { client.closeDocument() })
            }
        }
        .padding(.horizontal, scale.space[4])
        .padding(.vertical, scale.space[2])
        .background(theme.color("bg-2"))
        .overlay(Divider().opacity(0.5), alignment: .bottom)
    }

    private var editor: some View {
        let worktree = file.worktree.snapshot.worktree
        let reveal = client.hostFileReveal.flatMap { $0.path == file.path ? $0 : nil }
        return EditorTabView(
            worktree: worktree,
            worktreePath: URL(fileURLWithPath: worktree.path.path),
            relativePath: file.path,
            worktreeId: file.editorWorktreeID,
            tabId: file.tabID,
            revealLine: reveal?.line,
            revealCharacter: reveal?.character,
            revealRevision: reveal?.revision,
            appState: state,
            externalAbsolutePath: nil,
            peerHostFile: true,
            originatingRelativePath: nil,
            onRevealInFiles: { _ in }
        )
    }
}

/// A host worktree's draft review, read and commented on over the host
/// channel. It covers the peer center pane until closed.
struct NativePeerReviewView: View {
    let hosts: NativePeerHosts
    let selection: NativePeerReviewSelection
    var codeFontFamily: String = ""
    var codeFontSize: CGFloat = 13
    /// The client's review openings while this review is on screen, nil while
    /// it is hidden behind another tab: each change reads the host again.
    var openings: Int?
    let onClose: () -> Void

    private enum DiffLoad {
        case loading
        case loaded(ReviewSessionLoadedContext, truncated: Bool)
        case failed(String)
    }

    private struct FailedMutation {
        let mutation: HostReviewMutation
        let message: String
    }

    private struct ReadKey: Equatable {
        let revision: Int?
        let subscription: Int?
        let generation: Int
    }

    private struct DiffLoadKey: Equatable {
        let target: ReviewSessionTarget?
        let generation: Int
    }

    @Environment(\.theme) private var theme
    @Environment(\.designScale) private var scale
    @State private var review: HostReview?
    @State private var readFailed = false
    @State private var diff = DiffLoad.loading
    /// Bumped by Reload: reads the review and its diff again.
    @State private var reloadGeneration = 0
    /// Why a reload failed; the diff loaded before stays shown.
    @State private var reloadError: String?
    /// The last change the host refused or never answered, kept so its text
    /// isn't lost: the surface clears its composer when it saves.
    @State private var failedMutation: FailedMutation?
    @State private var selectedFileID: DiffReviewFileID?
    @State private var railCollapsed = false
    @State private var reviewSummaryCollapsed = false
    @State private var layoutMode: DiffLayoutMode = .split
    @State private var wrapLines = false
    @State private var showWhitespace = false
    /// A pull or merge request review's threads, capabilities and account,
    /// as the host's provider shows them; its diff is kept only for the load.
    @State private var providerReview: HostProviderReview?
    @State private var providerConfirmation: ProviderReviewPublishConfirmationState?
    @State private var providerDecision = ProviderReviewDecision.comment
    @State private var providerSummaryBody = ""
    @State private var isProviderPublishing = false
    /// Thread and publish failures, shown as a note and in the confirmation.
    @State private var providerError: String?
    /// What a thread change or publish that went through could not finish,
    /// such as one draft that failed to post: a note, not a failure.
    @State private var providerWarning: String?
    /// Threads with a reply or (un)resolve on its way to the host: a second
    /// click on one is ignored until the first returns.
    @State private var threadsInFlight: Set<String> = []
    /// Set when re-reading the provider's threads failed: the ones read
    /// before stay shown, with a note that they may be stale.
    @State private var providerRefreshFailed = false

    var body: some View {
        VStack(spacing: 0) {
            header
            if let failedMutation { failedMutationNote(failedMutation) }
            if let providerError, providerConfirmation == nil { note(providerError, color: "del") }
            if let providerWarning, providerConfirmation == nil { note(providerWarning, color: "warn") }
            if readFailed { note(readFailedMessage, color: "del") }
            if providerRefreshFailed {
                note("Couldn't refresh this \(providerReview?.remote.kind == .gitlab ? "merge" : "pull") request's threads from the host.")
            }
            if let reloadError { note(reloadError, color: "del") }
            if case .loaded(_, truncated: true) = diff {
                note("The host cut off part of this review; some files or lines are not shown.")
            }
            reviewBody
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(theme.color("bg-1"))
        .overlay(providerConfirmationOverlay)
        .task(id: ReadKey(
            revision: hosts.reviewRevisions[selection.serverId]?[selection.worktree.snapshot.worktree.id],
            subscription: hosts.subscriptions[selection.serverId],
            generation: reloadGeneration
        )) {
            await readReview()
        }
        // ponytail: local changes don't live-refresh from the Mac; add a host
        // diff event if that bites. Until then the refresh button reloads.
        .task(id: DiffLoadKey(target: review?.summary.record.target, generation: reloadGeneration)) {
            await loadDiff()
        }
        // Kept mounted behind other tabs, a review reads the host again when
        // it returns, as Reload does, so the composer keeps its text.
        .onChange(of: openings) { _, openings in
            if openings != nil { reloadGeneration += 1 }
        }
    }

    private var readFailedMessage: String { "The host could not read this review." }

    private var header: some View {
        HStack(spacing: 10) {
            Text(review?.summary.record.target.title ?? "Review")
                .font(CenterTypography.codeFont(family: codeFontFamily, size: codeFontSize))
                .foregroundColor(theme.color("fg"))
                .lineLimit(1)
                .truncationMode(.middle)
            if let verdict = review?.summary.record.verdict?.verdict {
                Text(verdict.displayLabel)
                    .font(scale.caption.font(weight: .semibold))
                    .padding(.horizontal, scale.space[1])
                    .padding(.vertical, scale.space[0])
                    .background(theme.color("accent").opacity(0.16))
                    .foregroundColor(theme.color("accent"))
                    .clipShape(RoundedRectangle(cornerRadius: scale.radius.small))
            }
            Spacer()
            ToolbarBtn(icon: "arrow.clockwise", tooltip: "Reload from host") { reloadGeneration += 1 }
            ToolbarBtn(icon: "x", tooltip: "Back to session", action: onClose)
        }
        .padding(.horizontal, scale.space[4])
        .padding(.vertical, scale.space[2])
        .background(theme.color("bg-2"))
        .overlay(Divider().opacity(0.5), alignment: .bottom)
    }

    @ViewBuilder
    private var reviewBody: some View {
        if review == nil {
            if !readFailed {
                Spinner()
                    .frame(width: 16, height: 16)
                    .padding()
            }
        } else {
            switch diff {
            case .loading:
                Spinner()
                    .frame(width: 16, height: 16)
                    .padding()
            case .failed(let message):
                note(message, color: "del")
            case .loaded(let loaded, _):
                DiffReviewSurface(
                    session: loaded.session,
                    selectedFileID: $selectedFileID,
                    railCollapsed: $railCollapsed,
                    reviewSummaryCollapsed: $reviewSummaryCollapsed,
                    layoutMode: $layoutMode,
                    wrapLines: $wrapLines,
                    showWhitespace: $showWhitespace,
                    codeFontFamily: codeFontFamily,
                    codeFontSize: codeFontSize,
                    showsRailDisplayControls: true,
                    // Lets a review with no drafts still approve or request changes.
                    showsDraftSummaryRail: review?.summary.record.target.kind == .reviewRequest && providerReview != nil,
                    inlineFeedbackByFileID: providerReview.map { pr in
                        ReviewSessionTabView.inlineFeedbackByFileID(
                            threads: pr.request.threads,
                            files: loaded.session.summary.files,
                            providerName: pr.remote.kind.displayName
                        )
                    } ?? [:],
                    inlineFeedbackActions: inlineFeedbackActions,
                    reviewFeedbackTarget: loaded.feedbackTarget,
                    draftCommentsByFileID: ReviewDraftCommentGrouping.commentsByFileID(review?.comments ?? []),
                    draftCommentActions: commentActions,
                    // The host files file and line comments only. Image
                    // comments can't start here: the peer client lists no
                    // image files.
                    onSaveDraftComment: { fileID, path, originalPath, anchor, body in
                        mutate(.add(fileID: fileID, path: path, originalPath: originalPath, anchor: anchor, body: body))
                    }
                )
            }
        }
    }

    /// As `ReviewDraftWorkspaceActions`, less what only this Mac's agents and
    /// providers could do.
    private var commentActions: ReviewDraftCommentActions {
        let publishes = review?.summary.record.target.kind == .reviewRequest ? providerReview : nil
        return ReviewDraftCommentActions(
            availability: { comment in
                ReviewDraftCommentActionAvailability(
                    canEdit: comment.isActive,
                    canDelete: true,
                    canResolve: comment.isActive,
                    canDismiss: comment.isActive,
                    canCopyPrompt: false,
                    canShowSendToAgent: false,
                    canSendToAgent: false,
                    canPublishProvider: publishes != nil && !ProviderReviewPublishPlanner.publishableDrafts([comment]).isEmpty
                )
            },
            canPublishReview: {
                publishes.map { $0.capabilities.canComment || $0.capabilities.canSubmitReview } ?? false
            },
            edit: { comment, body in mutate(.edit(commentID: comment.id, body: body)) },
            delete: { mutate(.delete(commentID: $0.id)) },
            resolve: { mutate(.resolve(commentID: $0.id)) },
            dismiss: { mutate(.dismiss(commentID: $0.id)) },
            publishProvider: { openProviderConfirmation(commentID: $0.id) },
            publishReview: { openProviderConfirmation(commentID: nil) }
        )
    }

    /// As the local review's, over the host's capabilities.
    private var inlineFeedbackActions: DiffReviewInlineFeedbackActions {
        var actions = DiffReviewInlineFeedbackActions()
        guard let capabilities = providerReview?.capabilities else { return actions }
        let threadsInFlight = threadsInFlight
        actions.availability = { item, _ in
            let idle = !threadsInFlight.contains(item.id)
            return DiffReviewInlineFeedbackActionAvailability(
                canOpenProvider: item.providerURL != nil,
                canCopyContext: true,
                canSendToAgent: false,
                canReplyProvider: idle && item.status == .actionable && capabilities.canReply,
                canResolveProvider: idle && item.status == .actionable && capabilities.canResolve,
                canUnresolveProvider: idle && item.status == .resolved && capabilities.canResolve
            )
        }
        actions.replyProvider = { item, _, body in mutateThread(item, kind: .reply, body: body) }
        actions.resolveProvider = { item, _ in mutateThread(item, kind: .resolve, body: nil) }
        actions.unresolveProvider = { item, _ in mutateThread(item, kind: .unresolve, body: nil) }
        actions.openProvider = { item, _ in
            guard let url = item.providerURL else { return }
            NSWorkspace.shared.open(url)
        }
        actions.copyContext = { item, file in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(
                DiffReviewInlineFeedbackContextFormatter.format(item: item, file: file),
                forType: .string
            )
        }
        return actions
    }

    private func mutateThread(_ item: DiffReviewInlineFeedback, kind: ProviderThreadMutationKind, body: String?) {
        guard threadsInFlight.insert(item.id).inserted else { return }
        Task { @MainActor in
            defer { threadsInFlight.remove(item.id) }
            let result = await hosts.mutateReviewThread(
                item.id, kind: kind, body: body, sessionID: selection.sessionID,
                in: selection.worktree, serverId: selection.serverId
            )
            switch result {
            case .success(let mutated):
                providerReview?.request = mutated.refreshedRequest
                providerError = nil
                providerWarning = mutated.warnings.isEmpty ? nil : mutated.warnings.joined(separator: "\n")
            case .failure(let error):
                providerError = error.message
                providerWarning = nil
            }
        }
    }

    /// As `ReviewSessionTabView.openProviderPublishConfirmation`, over the
    /// host's drafts and capabilities.
    private func openProviderConfirmation(commentID: String?) {
        guard let pr = providerReview else { return }
        let all = review?.comments ?? []
        let filtered = commentID.map { id in all.filter { $0.id == id } } ?? all
        let comments = ProviderReviewPublishPlanner.publishableDrafts(filtered)
        let unpublishableMessages = ProviderReviewPublishPlanner.unpublishableMessages(filtered)
        guard commentID == nil || !comments.isEmpty || !unpublishableMessages.isEmpty else { return }
        guard !comments.isEmpty || !unpublishableMessages.isEmpty || pr.capabilities.canSubmitReview else { return }
        let allowedDecisions = ReviewSessionTabView.allowedProviderDecisions(
            commentCount: comments.count, capabilities: pr.capabilities
        )
        guard !allowedDecisions.isEmpty else { return }
        providerDecision = ReviewSessionTabView.defaultProviderDecision(allowedDecisions: allowedDecisions, verdict: nil)
        providerSummaryBody = ""
        providerError = nil
        providerConfirmation = ProviderReviewPublishConfirmationState(
            commentID: commentID,
            providerName: pr.remote.kind.displayName,
            reviewIdentity: pr.request.displayIdentity,
            commentCount: comments.count,
            unpublishableMessages: unpublishableMessages,
            allowedDecisions: allowedDecisions
        )
    }

    @ViewBuilder
    private var providerConfirmationOverlay: some View {
        if let providerConfirmation {
            ZStack {
                theme.color("bg-0").opacity(0.45)
                    .ignoresSafeArea()
                ProviderReviewPublishConfirmationView(
                    providerName: providerConfirmation.providerName,
                    reviewIdentity: providerConfirmation.reviewIdentity,
                    commentCount: providerConfirmation.commentCount,
                    unpublishableMessages: providerConfirmation.unpublishableMessages,
                    allowedDecisions: providerConfirmation.allowedDecisions,
                    selectedDecision: $providerDecision,
                    summaryBody: $providerSummaryBody,
                    isPublishing: isProviderPublishing,
                    errorMessage: providerError,
                    onCancel: {
                        self.providerConfirmation = nil
                        providerError = nil
                    },
                    onConfirm: { Task { @MainActor in await confirmProviderPublish() } },
                    account: providerReview?.account
                )
            }
        }
    }

    /// Per-draft results arrive with the comments the host's
    /// `reviewsChanged` reads again.
    private func confirmProviderPublish() async {
        guard !isProviderPublishing, let confirmation = providerConfirmation, providerReview != nil,
              case .loaded(let loaded, _) = diff else { return }
        if let refusal = ReviewSessionTabView.publishRefusal(
            decision: providerDecision, allowed: confirmation.allowedDecisions, summaryBody: providerSummaryBody
        ) {
            providerError = refusal
            return
        }
        isProviderPublishing = true
        providerError = nil
        defer { isProviderPublishing = false }
        let publish = HostReviewPublish(
            decision: providerDecision,
            body: providerSummaryBody.trimmingCharacters(in: .whitespacesAndNewlines),
            draftIDs: confirmation.commentID.map { [$0] },
            // The head the diff showed: thread re-reads replace
            // `providerReview`, only a reload replaces the diff.
            headSHA: loaded.providerContext?.reviewRequest.headSHA
        )
        switch await hosts.publishReview(
            publish, sessionID: selection.sessionID, in: selection.worktree, serverId: selection.serverId
        ) {
        case .success(let result):
            providerReview?.request = result.refreshedRequest
            providerConfirmation = nil
            providerError = nil
            providerWarning = result.warnings.isEmpty ? nil : result.warnings.joined(separator: "\n")
        case .failure(let error):
            providerError = error.message
            providerWarning = nil
        }
    }

    /// The host's `reviewsChanged` then reads the comments again.
    private func mutate(_ mutation: HostReviewMutation) {
        failedMutation = nil
        Task { @MainActor in
            let error = await hosts.mutateReview(
                mutation, sessionID: selection.sessionID, in: selection.worktree, serverId: selection.serverId
            )
            failedMutation = error.map { FailedMutation(mutation: mutation, message: $0) }
        }
    }

    /// The refusal, with the comment text an add or edit carried, to send
    /// again or copy. ponytail: the surface has no way to seed its composer;
    /// restore the text there if one is added.
    private func failedMutationNote(_ failed: FailedMutation) -> some View {
        let text: String? = switch failed.mutation {
        case .add(_, _, _, _, let body), .edit(_, let body): body
        case .delete, .resolve, .dismiss: nil
        }
        return VStack(alignment: .leading, spacing: 4) {
            Text(failed.message).foregroundColor(theme.color("del"))
            if let text {
                Text(text)
                    .foregroundColor(theme.color("fg-dim"))
                    .lineLimit(4)
                    .textSelection(.enabled)
            }
            HStack(spacing: 10) {
                Button("Retry") { mutate(failed.mutation) }
                if let text {
                    Button("Copy text") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                    }
                }
                Button("Dismiss") { failedMutation = nil }
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
        }
        .font(CenterTypography.codeFont(family: codeFontFamily, size: codeFontSize - 2))
        .padding(.horizontal, scale.space[4])
        .padding(.vertical, scale.space[2])
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.color("bg-2"))
    }

    private func readReview() async {
        let read = await hosts.review(selection.sessionID, in: selection.worktree, serverId: selection.serverId)
        guard !Task.isCancelled else { return }
        // A failed re-read keeps the comments last read.
        readFailed = read == nil
        if let read { review = read }
        // ponytail: one provider read per `reviewsChanged`; cache on the host
        // if gh latency bites.
        guard providerReview != nil, review?.summary.record.target.kind == .reviewRequest else { return }
        let refreshed = await hosts.providerReview(
            selection.sessionID, in: selection.worktree, serverId: selection.serverId, withDiff: false
        )
        guard !Task.isCancelled else { return }
        if case .success(let pr) = refreshed {
            providerReview = pr
            providerRefreshFailed = false
        } else {
            providerRefreshFailed = true
        }
    }

    private func loadDiff() async {
        guard let target = review?.summary.record.target else { return }
        // A reload keeps the loaded surface, with its unsaved comment and scroll.
        if case .loaded = diff {} else { diff = .loading }
        // One client per load: its notes are never reset.
        let hosts = hosts
        let selection = selection
        var git = NativePeerReviewGitClient(read: { read in
            await hosts.read(read, in: selection.worktree, serverId: selection.serverId)
        })
        git.readsImages = hosts.servesFileBytes(serverId: selection.serverId)
        git.readsRangeImages = hosts.servesImageRevisions(serverId: selection.serverId)
        git.readsProviderReviewImages = hosts.servesProviderReviewImages(serverId: selection.serverId)
        let message: String
        do {
            // Without the host's provider reviews, the loader refuses the target.
            var pr: HostProviderReview?
            if target.kind == .reviewRequest, hosts.servesProviderReviews(serverId: selection.serverId) {
                pr = try await hosts.providerReview(
                    selection.sessionID, in: selection.worktree, serverId: selection.serverId, withDiff: true
                ).get()
            }
            let loaded = try await ReviewSessionLoader.peer(git: git, providerReview: pr).load(target: target)
            guard !Task.isCancelled else { return }
            diff = .loaded(loaded, truncated: git.notes.truncated || pr?.diffTruncated == true)
            pr?.diff = nil
            providerReview = pr
            reloadError = nil
            providerError = nil
            providerWarning = nil
            providerRefreshFailed = false
            return
        } catch ReviewSessionLoaderError.unsupportedTarget {
            message = "Not available from this Mac yet."
        } catch {
            message = error.localizedDescription
        }
        guard !Task.isCancelled else { return }
        if case .loaded = diff { reloadError = message } else { diff = .failed(message) }
    }

    private func note(_ text: String, color: String = "fg-dim") -> some View {
        Text(text)
            .font(CenterTypography.codeFont(family: codeFontFamily, size: codeFontSize - 2))
            .foregroundColor(theme.color(color))
            .padding(.horizontal, scale.space[4])
            .padding(.vertical, scale.space[2])
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.color("bg-2"))
    }
}
