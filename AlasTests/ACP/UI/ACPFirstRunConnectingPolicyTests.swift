import Foundation
import Testing
@testable import Alas

@MainActor
@Suite("ACP first-run connecting policy")
struct ACPFirstRunConnectingPolicyTests {
    @Test("fresh hydrating empty sessions show checking setup")
    func freshHydratingEmptySessionShowsCheckingSetup() {
        let session = ACPSession(
            id: "s",
            agentId: "codex",
            worktreeId: "wt",
            title: "New session",
            hydrationState: .loading
        )

        #expect(ACPFirstRunConnectingPolicy.phase(for: session) == .checkingSetup)
        #expect(ACPFirstRunConnectingPolicy.isVisible(for: session))
    }

    @Test("fresh checking setup sessions show checking setup")
    func freshCheckingSetupSessionShowsCheckingSetup() {
        let session = ACPSession(id: "s", agentId: "codex", worktreeId: "wt", title: "New session")
        session.setupState = .checking
        session.agentState = .idle

        #expect(ACPFirstRunConnectingPolicy.phase(for: session) == .checkingSetup)
    }

    @Test("fresh spawning sessions show launching adapter")
    func freshSpawningSessionShowsLaunchingAdapter() {
        let session = ACPSession(id: "s", agentId: "codex", worktreeId: "wt", title: "New session")
        session.setupState = .ready
        session.agentState = .spawning

        #expect(ACPFirstRunConnectingPolicy.phase(for: session) == .launchingAdapter)
    }

    @Test("runtime phase wins while remote id is assigned before ready")
    func runtimePhaseWinsAfterRemoteIdArrivesBeforeReady() {
        let session = ACPSession(id: "s", agentId: "codex", worktreeId: "wt", title: "New session")
        session.setupState = .ready
        session.agentState = .spawning
        session.remoteSessionId = "remote-new"
        session.firstRunConnectingPhase = .creatingSession

        #expect(ACPFirstRunConnectingPolicy.phase(for: session) == .creatingSession)
    }

    @Test("fresh ready empty sessions use the normal empty state")
    func freshReadyEmptySessionDoesNotShowFirstRunConnecting() {
        let session = ACPSession(id: "s", agentId: "codex", worktreeId: "wt", title: "New session")
        session.setupState = .ready
        session.agentState = .ready

        #expect(ACPFirstRunConnectingPolicy.phase(for: session) == nil)
        #expect(!ACPFirstRunConnectingPolicy.isVisible(for: session))
        #expect(ACPNewChatEmptyStatePolicy.isVisible(for: session))
    }

    @Test("restored nonempty and failed sessions do not show first-run connecting")
    func blockedSessionsDoNotShowFirstRunConnecting() {
        let restored = ACPSession(
            id: "restored",
            agentId: "codex",
            worktreeId: "wt",
            title: "Restored",
            hydrationState: .loading,
            restoredFromPersistence: true
        )

        let messaged = ACPSession(id: "messaged", agentId: "codex", worktreeId: "wt", title: "Messaged")
        messaged.transcript.messages.append(.systemNotice(id: UUID(), text: "notice"))

        let setup = ACPSession(id: "setup", agentId: "codex", worktreeId: "wt", title: "Setup")
        setup.setupState = .needsSetup(reason: "Install Codex")

        let auth = ACPSession(id: "auth", agentId: "codex", worktreeId: "wt", title: "Auth")
        auth.setupState = .needsAuth(methods: [], reason: "Sign in")

        let failedHydration = ACPSession(
            id: "failed-hydration",
            agentId: "codex",
            worktreeId: "wt",
            title: "Failed hydration",
            hydrationState: .failed("boom")
        )

        let errored = ACPSession(id: "errored", agentId: "codex", worktreeId: "wt", title: "Errored")
        errored.lastError = "boom"

        let disconnected = ACPSession(id: "disconnected", agentId: "codex", worktreeId: "wt", title: "Disconnected")
        disconnected.setupState = .ready
        disconnected.agentState = .disconnected

        let failedAgent = ACPSession(id: "failed-agent", agentId: "codex", worktreeId: "wt", title: "Failed agent")
        failedAgent.setupState = .ready
        failedAgent.agentState = .failed("boom")

        for session in [restored, messaged, setup, auth, failedHydration, errored, disconnected, failedAgent] {
            #expect(ACPFirstRunConnectingPolicy.phase(for: session) == nil)
            #expect(!ACPFirstRunConnectingPolicy.isVisible(for: session))
        }
    }

    @Test("prior remote attach without runtime phase does not show first-run connecting")
    func priorRemoteAttachDoesNotShowFirstRunConnecting() {
        let session = ACPSession(id: "s", agentId: "codex", worktreeId: "wt", title: "Existing remote")
        session.setupState = .ready
        session.agentState = .spawning
        session.remoteSessionId = "remote-old"

        #expect(ACPFirstRunConnectingPolicy.phase(for: session) == nil)
    }

    @Test("composer placement is in flow during first-run connecting or new empty state")
    func composerPlacementPolicyKeepsIntroStatesInFlow() {
        #expect(ACPFirstRunConnectingPolicy.composerPlacement(
            firstRunConnecting: true,
            newEmptySession: false
        ) == .inFlow)
        #expect(ACPFirstRunConnectingPolicy.composerPlacement(
            firstRunConnecting: false,
            newEmptySession: true
        ) == .inFlow)
        #expect(ACPFirstRunConnectingPolicy.composerPlacement(
            firstRunConnecting: false,
            newEmptySession: false
        ) == .bottom)
    }

    @Test("first-run connecting suppresses chrome")
    func firstRunConnectingSuppressesChrome() {
        #expect(ACPFirstRunConnectingPolicy.showsChrome(firstRunConnecting: true) == false)
        #expect(ACPFirstRunConnectingPolicy.showsChrome(firstRunConnecting: false) == true)
    }
}

@Suite("ACP startup error presentation")
struct ACPStartupErrorPresentationTests {
    @Test("startup stderr is prominent and original protocol details are preserved")
    func startupDiagnostic() throws {
        let error = "ACP session attach failed: ACP error -32074: Process exited\nstderr: Bun runtime is unsupported.\nInstall a compatible runtime."
        let presentation = try #require(ACPStartupErrorPresentation(error: error, agentDisplayName: "OMP"))
        #expect(presentation.diagnostic == "Bun runtime is unsupported.\nInstall a compatible runtime.")
        #expect(presentation.details == error)
    }

    @Test("startup without usable stderr keeps a friendly title and technical details",
          arguments: [
              "ACP session attach failed: ACP error -32074",
              "ACP session attach failed: ACP error -32074\nstderr: \n\t",
          ])
    func startupWithoutDiagnostic(error: String) throws {
        let presentation = try #require(ACPStartupErrorPresentation(error: error, agentDisplayName: nil))
        #expect(presentation.diagnostic == nil)
        #expect(presentation.details == error)
    }

    @Test("only the exact startup prefix is reclassified",
          arguments: [
              "ACP error -32074: Process exited\nstderr: diagnostic",
              "Prompt failed: ACP session attach failed: transport closed",
              "ACP session attach failed",
              "Permission denied",
          ])
    func otherErrors(error: String) {
        #expect(ACPStartupErrorPresentation(error: error, agentDisplayName: "OMP") == nil)
    }

    @Test("a held session says it is open elsewhere and shows only the agent's account")
    func heldSession() throws {
        let error = "ACP session attach failed: In use by Claude Code. Close it there.\nstderr: noise"
        let held = try #require(ACPSessionHeld(error: JSONRPCError(
            code: -32600, message: "In use by Claude Code. Close it there.",
            data: AnyCodable(["reason": "thread_active_writer"]))))
        let presentation = try #require(ACPStartupErrorPresentation(error: error, agentDisplayName: "Claude", held: held))
        #expect(presentation.title == "Claude session is open elsewhere")
        #expect(presentation.diagnostic == "In use by Claude Code. Close it there.")
        let following = try #require(ACPStartupErrorPresentation(
            error: error, agentDisplayName: "Claude", held: held, following: true))
        #expect(following.diagnostic?.hasSuffix("Alas shows it read-only and keeps it up to date.") == true)
    }

    @Test("stderr parsing uses the first line delimiter and preserves later markers")
    func diagnosticBoundaries() throws {
        let error = "ACP session attach failed: message mentions stderr: inline\nstderr: \nfirst\nstderr: second\n"
        let presentation = try #require(ACPStartupErrorPresentation(error: error, agentDisplayName: " "))
        #expect(presentation.diagnostic == "first\nstderr: second")
        #expect(presentation.details == error)
    }
}
