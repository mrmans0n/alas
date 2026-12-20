import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Alas

struct ChangesPreparationModelTests {
    @MainActor
    @Test func spinnerUsesCoreAnimation() throws {
        let view = SpinnerAnimationView(
            lineWidth: 1.4,
            duration: 0.8,
            color: .systemBlue
        )

        let animation = try #require(
            view.spinnerLayer.animation(forKey: SpinnerAnimationView.rotationAnimationKey)
                as? CABasicAnimation
        )
        #expect(animation.duration == 0.8)
        #expect(animation.repeatCount == .infinity)
    }

    @MainActor
    @Test func spinnerKeepsCompactCircularGeometryInLargeOrRectangularContainers() throws {
        let host = NSHostingView(rootView: Spinner().frame(maxWidth: .infinity, maxHeight: .infinity))
        host.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        host.layoutSubtreeIfNeeded()
        let hostedSpinner = try #require(findSpinner(in: host))
        #expect(hostedSpinner.bounds.width <= 32)
        #expect(hostedSpinner.bounds.height <= 32)

        for side in [CGFloat(12), 32] {
            let sizedHost = NSHostingView(rootView: Spinner().frame(width: side, height: side))
            sizedHost.frame = NSRect(x: 0, y: 0, width: side, height: side)
            sizedHost.layoutSubtreeIfNeeded()
            let sizedSpinner = try #require(findSpinner(in: sizedHost))
            #expect(sizedSpinner.bounds.size == NSSize(width: side, height: side))
        }

        let view = SpinnerAnimationView(lineWidth: 2, duration: 0.8, color: .systemBlue)
        #expect(view.intrinsicContentSize == NSSize(width: 16, height: 16))

        view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        view.layoutSubtreeIfNeeded()
        let path = try #require(view.spinnerLayer.path)
        #expect(path.boundingBox.width == path.boundingBox.height)
        #expect(path.boundingBox.midX == view.bounds.midX)
        #expect(path.boundingBox.midY == view.bounds.midY)
    }

    @MainActor
    private func findSpinner(in view: NSView) -> SpinnerAnimationView? {
        if let spinner = view as? SpinnerAnimationView { return spinner }
        return view.subviews.lazy.compactMap { findSpinner(in: $0) }.first
    }

    private static let stagedFile = ChangedFile(path: "a.swift", status: "M", stage: .staged, add: 1, del: 0, renameFrom: nil)
    private static let unstagedFile = ChangedFile(path: "a.swift", status: "M", stage: .unstaged, add: 2, del: 0, renameFrom: nil)
    private static let untrackedFile = ChangedFile(path: "b.swift", status: "A", stage: .unstaged, add: 3, del: 0, renameFrom: nil)

    @Test(arguments: [
        // Commits plus a partially staged tree: every scope, staged counted per path.
        ([stagedFile, unstagedFile, untrackedFile], 2, "origin/main" as String?, [
            ChangesReviewScopeOption.branchCommits(comparisonRef: "origin/main", commitCount: 2),
            .branchWithLocalChanges(comparisonRef: "origin/main", commitCount: 2),
            .stagedOnly(fileCount: 1),
        ]),
        // Clean tree: only the commits.
        ([], 2, "origin/main", [.branchCommits(comparisonRef: "origin/main", commitCount: 2)]),
        // Everything staged: staged-only would repeat the primary button.
        ([stagedFile], 0, "origin/main", []),
        // No comparison ref: no branch scopes even with commits.
        ([stagedFile, untrackedFile], 3, nil, [.stagedOnly(fileCount: 1)]),
    ])
    func reviewScopeOptionsOfferOnlyScopesThatDifferFromThePrimaryButton(
        changes: [ChangedFile],
        commitCount: Int,
        comparisonRef: String?,
        expected: [ChangesReviewScopeOption]
    ) {
        #expect(ChangesReviewScopeOption.options(
            changes: changes,
            commitCount: commitCount,
            comparisonRef: comparisonRef
        ) == expected)
    }

    @Test func stackHostedReviewsListOpenRequestsAndNeedARemote() throws {
        let remote = CodeHostRemote(
            kind: .gitlab, host: "gitlab.com", owner: "team", repository: "app",
            remoteName: "origin", webURL: try #require(URL(string: "https://gitlab.com/team/app"))
        )
        let stack = GGStack(name: "theming", base: "main", totalCommits: 4, syncedCommits: 4, currentPosition: 4, behindBase: 0, entries: [
            GGStackEntry(position: 1, sha: "a", title: "Landed", prNumber: 1, prState: .merged),
            GGStackEntry(position: 2, sha: "b", title: "Store theme", prNumber: 2, prState: .open),
            GGStackEntry(position: 3, sha: "c", title: "Unpushed"),
            GGStackEntry(position: 4, sha: "d", title: "Override", prNumber: 4, prState: .draft),
        ])

        let reviews = ChangesReviewScopeOption.hostedReviews(stack: stack, stackRemote: remote, branchRequest: nil)

        #expect(reviews.map(\.number) == [2, 4])
        #expect(ChangesReviewScopeOption.hostedReview(reviews[0]).title() == "Review !2 · Store theme")
        #expect(ChangesReviewScopeOption.hostedReviews(stack: stack, stackRemote: nil, branchRequest: nil).isEmpty)
    }

    enum PeerStackState: CaseIterable { case unsynced, behind, current, paused, otherRunning }

    /// A peer's card recommends Sync, then Rebase, from the stack the host read.
    @Test(arguments: PeerStackState.allCases)
    func peerCardRecommendsSyncOrRebase(_ state: PeerStackState) {
        let pushed = [GGStackEntry(position: 1, sha: "a", title: "One", prNumber: 1, prState: .open)]
        let stack = GGStack(
            name: "theming", base: "main", totalCommits: 1, syncedCommits: state == .unsynced ? 0 : 1,
            currentPosition: 1, behindBase: state == .behind ? 3 : 0, entries: pushed
        )
        let action = NativePeerGGPreparation.reconciliationAction(
            read: HostGGStackRead(stack: stack, problem: nil, isPaused: state == .paused),
            running: state == .otherRunning ? .action(.amendCurrent) : nil
        )
        switch state {
        case .unsynced: #expect(action?.kind == .sync && action?.emphasis == .primary)
        case .behind: #expect(action?.kind == .rebase && action?.title == "Rebase onto main")
        case .current: #expect(action?.kind == .sync && action?.emphasis == .normal && action?.isEnabled == true)
        case .paused: #expect(action == nil)
        case .otherRunning: #expect(action?.isEnabled == false && action?.detail == NativePeerGGPreparation.busyReason)
        }
    }

    /// A failed sync stays on the card only until another operation starts.
    @Test func peerSyncFailureShowsUntilAnotherOperationRuns() {
        #expect(NativePeerGGPreparation.syncProgress(running: .action(.sync), failure: nil)?.steps.first?.state == .current)
        #expect(NativePeerGGPreparation.syncProgress(running: nil, failure: "rejected")?.steps.first?.state == .failed)
        #expect(NativePeerGGPreparation.syncProgress(running: .action(.rebase), failure: "rejected") == nil)
        #expect(NativePeerGGPreparation.syncProgress(running: nil, failure: nil) == nil)
    }

    private typealias Action = ReviewReadinessModel.Action
    private let stagedOnlyCapabilities = GGCapabilities(
        structuredSplit: false,
        keepCurrentUnstack: false,
        stagedOnlyAmend: true
    )

    private func makeModel(actions: [Action], aheadCommitCount: Int = 1) -> ChangesPreparationModel {
        ChangesPreparationModel(
            changes: [],
            hasDraft: false,
            draftNonEmpty: false,
            aheadCommitCount: aheadCommitCount,
            local: nil,
            readinessActions: actions
        )
    }

    @Test(arguments: ["PR", "MR"])
    func unpushedBranchOffersPushAndDraftReviewRequest(_ label: String) {
        let model = ChangesPreparationModel(
            changes: [], hasDraft: false, draftNonEmpty: false,
            aheadCommitCount: 1,
            readinessActions: [Action(kind: .pushBranch, title: "Push", isEnabled: true)],
            pushAndCreateReviewRequestLabel: label
        )

        #expect(model.reviewRequestActions.map(\.kind) == [.pushBranch, .pushAndCreateReviewRequest])
        #expect(model.reviewRequestActions.map(\.title) == ["Push", "Push & create \(label)"])
    }

    @Test func pushAndCreateReviewRequestNeedsAUsefulPushAction() {
        let model = ChangesPreparationModel(
            changes: [], hasDraft: false, draftNonEmpty: false,
            aheadCommitCount: 0,
            readinessActions: [Action(kind: .pushBranch, title: "Push", isEnabled: true)],
            pushAndCreateReviewRequestLabel: "PR"
        )

        #expect(model.reviewRequestActions.isEmpty)
    }

    @Test func pushAndCreateReviewRequestRemainsVisibleWhileRunning() {
        let model = ChangesPreparationModel(
            changes: [], hasDraft: false, draftNonEmpty: false,
            aheadCommitCount: 1,
            readinessActions: [Action(kind: .pushBranch, title: "Push", isEnabled: false)],
            pushAndCreateReviewRequestLabel: "PR",
            pushAndCreateReviewRequestInFlight: true
        )

        #expect(model.reviewRequestActions.map(\.kind) == [.pushAndCreateReviewRequest])
        #expect(model.reviewRequestActions.first?.isInFlight == true)
        #expect(model.reviewRequestActions.first?.isEnabled == false)
    }

    @Test func greenMergePairsMergeAndReviewDiff() {
        let model = makeModel(actions: [
            Action(kind: .merge, title: "Merge PR", isEnabled: true),
            Action(kind: .openReviewRequest, title: "Open PR", isEnabled: true),
            Action(kind: .inspectReviewEvidence, title: "Review diff", isEnabled: true, emphasis: .normal),
        ])

        #expect(model.reviewRequestActions.map(\.kind) == [.merge, .inspectReviewEvidence])
        #expect(model.reviewRequestActions.first?.title == "Merge PR")
        #expect(model.reviewRequestActions.first?.emphasis == .primary)
        #expect(model.reviewRequestActions.last?.title == "Review diff")
        #expect(!model.reviewRequestActions.map(\.kind).contains(.openReviewRequest))
        #expect(model.isVisible)
    }

    @Test func nonGreenCollapsesToSingleAction() {
        let model = makeModel(actions: [
            Action(kind: .openReviewRequest, title: "Open PR", isEnabled: true),
            Action(kind: .inspectReviewEvidence, title: "Inspect", isEnabled: true),
        ])

        #expect(model.reviewRequestActions.map(\.kind) == [.inspectReviewEvidence])
    }

    @Test func refreshOnlyHiddenWhenNothingAhead() {
        let model = makeModel(
            actions: [Action(kind: .refresh, title: "Refresh", isEnabled: true)],
            aheadCommitCount: 0
        )
        #expect(model.reviewRequestActions.isEmpty)
        #expect(!model.isVisible)
    }

    @Test func nonGGPreparationKeepsExistingActions() {
        let model = ChangesPreparationModel(
            changes: [changedFile("Sources/App.swift", stage: .staged, add: 3, del: 1)],
            hasDraft: false,
            draftNonEmpty: false,
            readinessActions: []
        )

        #expect(model.reviewAction?.title == "Review changes")
        #expect(model.draftAction?.title == "Draft commit")
        #expect(model.ggActions.isEmpty)
    }

    @Test func ggPreparationShowsReviewAndFourDestinations() {
        let model = ChangesPreparationModel.makeGG(
            staged: .init(files: 2, insertions: 8, deletions: 3),
            hasDraft: false,
            capabilities: stagedOnlyCapabilities
        )

        #expect(model.primaryAction?.title == "Review changes")
        #expect(model.ggActions.map(\.kind) == [.newStackCommit, .commitAndSync, .amendCurrent, .absorbIntoStack])
        #expect(model.ggActions.map(\.title) == ["New stack commit", "Commit & sync", "Amend current", "Absorb into stack"])
        #expect(model.ggActions.allSatisfy { $0.isEnabled })
    }

    @Test func activeLandingReplacesPrepareActionsWithCompactStatus() {
        let status = ChangesPreparationModel.GGLandingStatus(
            completed: 1,
            total: 3,
            reviewNumber: 42,
            detail: "CI running"
        )
        let model = ChangesPreparationModel.makeGG(
            staged: .zero,
            hasDraft: false,
            capabilities: .init(structuredSplit: false, keepCurrentUnstack: false),
            landingStatus: status
        )

        #expect(model.landingStatus == status)
        #expect(model.isVisible)
        #expect(model.reviewAction == nil)
        #expect(model.reconciliationAction == nil)
        #expect(model.ggActions.isEmpty)
        #expect(model.syncProgress == nil)
    }

    @Test func landingCardCopyIncludesProgressReviewAndOpenAction() {
        let status = ChangesPreparationModel.GGLandingStatus(
            completed: 1,
            total: 3,
            reviewNumber: 42,
            detail: "CI running"
        )

        #expect(ChangesPreparationCardText.landingTitle(status) == "Landing 1 of 3")
        #expect(ChangesPreparationCardText.landingDetail(status) == "#42 · CI running")
        #expect(ChangesPreparationCardText.openLandingTitle == "Open landing")
    }

    @MainActor
    @Test func landingCardRendersOpenLandingControl() async throws {
        final class RenderedIdentifiers {
            var values: Set<String> = []
        }
        let rendered = RenderedIdentifiers()
        let model = ChangesPreparationModel.makeGG(
            staged: .zero,
            hasDraft: false,
            capabilities: stagedOnlyCapabilities,
            landingStatus: .init(completed: 1, total: 3, reviewNumber: 42, detail: "CI running")
        )
        let card = ChangesPreparationCard(
            model: model,
            onReviewChanges: {},
            onChooseReviewScope: {},
            reviewScopeOptions: [],
            onReviewScopeOption: { _ in },
            reviewScopeShortcut: nil,
            onDraftCommit: {},
            onPublishCommit: {},
            onGGAction: { _ in },
            onGGStackAction: { _ in },
            onReviewRequestAction: { _ in },
            onDismissSyncFailure: {},
            onOpenGGLanding: {}
        )
        .environment(\.theme, try! ThemeStore().current)
        .onPreferenceChange(ChangesPreparationCardAccessibilityIdentifierPreferenceKey.self) {
            rendered.values = $0
        }

        let controller = NSHostingController(rootView: card)
        controller.view.frame = NSRect(x: 0, y: 0, width: 320, height: 220)
        let window = NSWindow(contentRect: controller.view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = controller.view
        window.orderFront(nil)
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }

        for _ in 0..<20 where !hasRenderedLandingControls(in: rendered.values) {
            controller.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(rendered.values.contains("changes-preparation-gg-landing"))
        #expect(rendered.values.contains("changes-preparation-open-gg-landing"))
    }

    @Test func ggRewriteDestinationsRequireStagedChanges() {
        let model = ChangesPreparationModel.makeGG(
            staged: .zero,
            hasDraft: true,
            capabilities: stagedOnlyCapabilities
        )

        #expect(model.ggAction(.newStackCommit)?.isEnabled == true)
        #expect(model.ggAction(.commitAndSync)?.isEnabled == true)
        #expect(model.ggAction(.amendCurrent)?.disabledReason == "Stage changes first")
        #expect(model.ggAction(.absorbIntoStack)?.disabledReason == "Stage changes first")
    }

    @Test func ggRewriteDestinationsShowStagedStatistics() {
        let model = ChangesPreparationModel.makeGG(
            staged: .init(files: 2, insertions: 8, deletions: 3),
            hasDraft: false,
            capabilities: stagedOnlyCapabilities
        )

        #expect(model.ggAction(.amendCurrent)?.stats == .init(files: 2, insertions: 8, deletions: 3))
        #expect(model.ggAction(.absorbIntoStack)?.stats == .init(files: 2, insertions: 8, deletions: 3))
    }

    @Test func ggPreparationCarriesMutationError() {
        let model = ChangesPreparationModel.makeGG(
            staged: .zero,
            hasDraft: false,
            capabilities: stagedOnlyCapabilities,
            mutationError: "Unstaged changes detected."
        )

        #expect(model.mutationError == "Unstaged changes detected.")
        #expect(model.isVisible)
    }

    @Test func syncProgressKeepsEmptyGGPreparationVisible() {
        let model = ChangesPreparationModel.makeGG(
            staged: .zero,
            hasDraft: false,
            capabilities: stagedOnlyCapabilities,
            syncProgress: GGSyncProgressPresentation(
                liveStatus: "Refreshing Changes…",
                showsSpinner: true,
                steps: [],
                rows: []
            )
        )

        #expect(model.isVisible)
    }

    @Test(arguments: [(false, false), (true, false), (false, true)])
    func ggCommitControlsRequireLocalChangesOrDraft(staged: Bool, draft: Bool) {
        let model = ChangesPreparationModel.makeGG(
            staged: staged ? .init(files: 1, insertions: 2, deletions: 1) : .zero,
            hasDraft: draft,
            capabilities: stagedOnlyCapabilities
        )
        #expect(model.showsGGCommitActions == (staged || draft))
    }

    @Test func amendingKeepsPreparationVisible() {
        let model = ChangesPreparationModel.makeGG(
            staged: .zero,
            hasDraft: false,
            capabilities: stagedOnlyCapabilities,
            mutationDisabledReason: "Another GG operation is running.",
            inFlightAction: .amendCurrent
        )

        #expect(model.isVisible)
        #expect(model.ggAction(.amendCurrent)?.isInFlight == true)
    }

    @Test func ggReconciliationMakesEmptyPreparationVisible() {
        let reconciliationAction = GGStackReadinessModel.Action(
            kind: .sync,
            title: "Sync stack",
            detail: nil,
            isEnabled: true,
            isInFlight: false,
            emphasis: .primary
        )
        let model = ChangesPreparationModel.makeGG(
            staged: .zero,
            hasDraft: false,
            capabilities: stagedOnlyCapabilities,
            reconciliationAction: reconciliationAction
        )

        #expect(model.reconciliationAction == reconciliationAction)
        #expect(model.isVisible)
    }

    @Test func ggReconciliationPreservesReadinessPresentation() {
        let reconciliationAction = GGStackReadinessModel.Action(
            kind: .sync,
            title: "Sync stack",
            detail: "Includes rebase onto main",
            isEnabled: false,
            isInFlight: true,
            emphasis: .primary
        )
        let model = ChangesPreparationModel.makeGG(
            staged: .zero,
            hasDraft: false,
            capabilities: stagedOnlyCapabilities,
            reconciliationAction: reconciliationAction
        )

        #expect(model.reconciliationAction == reconciliationAction)
    }

    @Test func primaryInFlightReconciliationUsesContrastingProgressPresentation() {
        let action = GGStackReadinessModel.Action(
            kind: .sync,
            title: "Sync stack",
            detail: nil,
            isEnabled: false,
            isInFlight: true,
            emphasis: .primary
        )

        let presentation = ChangesPreparationReconciliationPresentation.make(for: action)

        #expect(presentation.spinnerColorToken == "bg-0")
        #expect(presentation.accessibilityValue == "In progress")
    }

    @Test func normalIdleReconciliationKeepsDefaultProgressPresentation() {
        let action = GGStackReadinessModel.Action(
            kind: .rebase,
            title: "Rebase onto main",
            detail: nil,
            isEnabled: true,
            isInFlight: false,
            emphasis: .normal
        )

        let presentation = ChangesPreparationReconciliationPresentation.make(for: action)

        #expect(presentation.spinnerColorToken == nil)
        #expect(presentation.accessibilityValue == nil)
    }

    @Test func oldGGDisablesOnlyUnsafeAmendWithUpdateReason() {
        let model = ChangesPreparationModel.makeGG(
            staged: .init(files: 1, insertions: 2, deletions: 1),
            hasDraft: false,
            capabilities: GGCapabilities(structuredSplit: false, keepCurrentUnstack: false)
        )

        #expect(model.ggAction(.newStackCommit)?.isEnabled == true)
        #expect(model.ggAction(.absorbIntoStack)?.isEnabled == true)
        #expect(model.ggAction(.amendCurrent)?.disabledReason == "Update GG to amend staged changes safely")
    }

    @Test func pausedGGOperationDisablesEveryMutationDestination() {
        let model = ChangesPreparationModel.makeGG(
            staged: .init(files: 1, insertions: 2, deletions: 1),
            hasDraft: true,
            capabilities: stagedOnlyCapabilities,
            mutationDisabledReason: "Continue or abort the paused GG operation first."
        )

        #expect(model.ggActions.allSatisfy { !$0.isEnabled })
        #expect(model.ggActions.allSatisfy {
            $0.disabledReason == "Continue or abort the paused GG operation first."
        })
    }

    @Test func sharedReasonCollapsesDestinationsIntoOneNotice() {
        let failed = ChangesPreparationModel.makeGG(
            staged: .init(files: 1, insertions: 2, deletions: 1),
            hasDraft: false,
            capabilities: stagedOnlyCapabilities,
            mutationDisabledReason: "Retry loading the GG stack.",
            newCommitDisabledReason: "Retry loading the GG stack.",
            stackStatus: .failed
        )
        #expect(failed.ggBlockedNotice == .init(text: "The GG stack didn't load.", offersRetry: true))

        let paused = ChangesPreparationModel.makeGG(
            staged: .init(files: 1, insertions: 2, deletions: 1),
            hasDraft: true,
            capabilities: stagedOnlyCapabilities,
            mutationDisabledReason: "Continue or abort the paused GG operation first."
        )
        #expect(paused.ggBlockedNotice == .init(
            text: "Continue or abort the paused GG operation first.", offersRetry: false
        ))

        let partlyBlocked = ChangesPreparationModel.makeGG(
            staged: .init(files: 1, insertions: 2, deletions: 1),
            hasDraft: true,
            capabilities: stagedOnlyCapabilities,
            newCommitDisabledReason: "Checkout the stack head to create a new stack commit."
        )
        #expect(partlyBlocked.ggBlockedNotice == nil)
    }

    @Test func nonHeadCheckoutDisablesOnlyNewStackCommit() {
        let model = ChangesPreparationModel.makeGG(
            staged: .init(files: 1, insertions: 2, deletions: 1),
            hasDraft: true,
            capabilities: stagedOnlyCapabilities,
            newCommitDisabledReason: "Checkout the stack head to create a new stack commit."
        )

        #expect(model.ggAction(.newStackCommit)?.disabledReason ==
            "Checkout the stack head to create a new stack commit.")
        #expect(model.ggAction(.commitAndSync)?.disabledReason ==
            "Checkout the stack head to create a new stack commit.")
        #expect(model.ggAction(.amendCurrent)?.isEnabled == true)
        #expect(model.ggAction(.absorbIntoStack)?.isEnabled == true)
    }

    @Test func globalMutationGateTakesPriorityOverNewCommitGate() {
        let model = ChangesPreparationModel.makeGG(
            staged: .init(files: 1, insertions: 2, deletions: 1),
            hasDraft: true,
            capabilities: stagedOnlyCapabilities,
            mutationDisabledReason: "Another GG operation is running.",
            newCommitDisabledReason: "Checkout the stack head to create a new stack commit."
        )

        #expect(model.ggActions.allSatisfy {
            $0.disabledReason == "Another GG operation is running."
        })
    }

    @Test func publishDestinationSuppressesOnlyRedundantCompactActions() {
        let publish = CommitPublishAvailability(label: "Commit & PR", detail: "Publish branch", disabledReason: nil, showsDraftToggle: true)
        for kind in [ReviewReadinessActionKind.pushBranch, .createReviewRequest, .inspectReviewEvidence] {
            let model = ChangesPreparationModel(
                changes: [changedFile("App.swift", stage: .staged, add: 1, del: 0)],
                hasDraft: false, draftNonEmpty: false,
                readinessActions: [Action(kind: kind, title: "Action", isEnabled: true)],
                publishAvailability: publish
            )
            #expect(model.draftAction != nil)
            #expect(model.publishAction == publish)
            #expect(model.reviewRequestActions.map(\.kind) == (kind == .inspectReviewEvidence ? [kind] : []))
        }
    }

    @Test func publishDestinationNeedsStagedChangesOrDraft() {
        let model = ChangesPreparationModel(changes: [], hasDraft: false, draftNonEmpty: false,
            readinessActions: [], publishAvailability: .init(label: "Commit & PR", detail: "Publish branch", disabledReason: nil, showsDraftToggle: true))
        #expect(model.publishAction == nil)
    }

    @Test func publishDestinationKeepsUnrelatedActionBesideRedundantPush() {
        let model = ChangesPreparationModel(
            changes: [], hasDraft: true, draftNonEmpty: true,
            readinessActions: [
                Action(kind: .pushBranch, title: "Push", isEnabled: true),
                Action(kind: .inspectReviewEvidence, title: "Inspect", isEnabled: true),
            ],
            publishAvailability: .init(label: "Commit & push", detail: "Publish branch", disabledReason: "Published Amend", showsDraftToggle: false)
        )
        #expect(model.draftAction != nil)
        #expect(model.publishAction?.isEnabled == false)
        #expect(model.reviewRequestActions.map(\.kind) == [.inspectReviewEvidence])
    }
}

private func changedFile(
    _ path: String,
    stage: ChangeStage,
    add: Int,
    del: Int
) -> ChangedFile {
    ChangedFile(
        path: path,
        status: "M",
        stage: stage,
        add: add,
        del: del,
        renameFrom: nil,
        conflict: nil
    )
}

@MainActor
private func subview(withAccessibilityIdentifier identifier: String, in view: NSView) -> NSView? {
    if view.accessibilityIdentifier() == identifier {
        return view
    }
    return view.subviews.lazy.compactMap { subview(withAccessibilityIdentifier: identifier, in: $0) }.first
}

@MainActor
private func hasRenderedLandingControls(in identifiers: Set<String>) -> Bool {
    identifiers.contains("changes-preparation-gg-landing")
        && identifiers.contains("changes-preparation-open-gg-landing")
}
