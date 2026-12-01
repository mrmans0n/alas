import Foundation
#if canImport(UserNotifications)
import UserNotifications
#endif
import AlasFoundation
import AlasModel
import AlasPlatform
import AlasFeatures
import AlasCode

/// The AppKit pieces of notifications: the ping sound and agent logos.
/// `PlatformServices.install()` sets these once at launch, before any reads.
public struct NotificationPlatform: Sendable {
    public var playAwaitingPing: @Sendable () -> Void
    public var logoPNG: @Sendable (_ assetName: String) -> Data?

    public nonisolated(unsafe) static var shared = NotificationPlatform(playAwaitingPing: {}, logoPNG: { _ in nil })

    public init(playAwaitingPing: @escaping @Sendable () -> Void, logoPNG: @escaping @Sendable (_ assetName: String) -> Data?) {
        self.playAwaitingPing = playAwaitingPing
        self.logoPNG = logoPNG
    }
}

public final class NotificationService {
    public let delegate = NotificationDelegate()
    #if canImport(UserNotifications)
    /// Looked up when used: a process without an app bundle has no center.
    private var center: UNUserNotificationCenter { .current() }
    #endif
    private var enabled: Bool = true
    public var notificationAdder: (UNNotificationRequest) -> Void
    public var awaitingPingPlayer: () -> Void = { NotificationPlatform.shared.playAwaitingPing() }

    public init(notificationAdder: ((UNNotificationRequest) -> Void)? = nil) {
        if let notificationAdder {
            self.notificationAdder = notificationAdder
        } else {
            self.notificationAdder = { request in
                #if canImport(UserNotifications)
                UNUserNotificationCenter.current().add(request)
                #endif
            }
        }
    }

    // Both overloads write `NotificationDelegate`'s main-actor handlers, so
    // they are main-actor isolated too. The only caller is
    // `HarnessService.start`, which runs during `AppState.startHarness()`.
    @MainActor
    public func setup(onClick: @escaping (String, String, String) -> Void) {
        delegate.onClick = onClick
        #if canImport(UserNotifications)
        center.delegate = delegate
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        #endif
    }

    @MainActor
    public func setup(onContextClick: @escaping (NotificationClickContext) -> Void) {
        delegate.onContextClick = onContextClick
        #if canImport(UserNotifications)
        center.delegate = delegate
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        #endif
    }

    public func setEnabled(_ on: Bool) { enabled = on }

    public func playAwaitingPing() {
        awaitingPingPlayer()
    }

    public func notifyHarnessAwaiting(agent: AgentKind, body: String?,
                               projectId: String, worktreeId: String, sessionId: String,
                               owner: SessionOwnerID? = nil) {
        let content = buildContent(agent: agent, body: body ?? "Session is waiting for you.",
                                   title: "\(agent.displayName) needs input",
                                   projectId: projectId, worktreeId: worktreeId, sessionId: sessionId,
                                   owner: owner)
        let req = UNNotificationRequest(identifier: "\(sessionId)-awaiting", content: content, trigger: nil)
        notificationAdder(req)
    }

    public func notifyHarnessPermission(agent: AgentKind, body: String?,
                                 projectId: String, worktreeId: String, sessionId: String,
                                 owner: SessionOwnerID? = nil) {
        let content = buildContent(agent: agent, body: body ?? "Session is waiting for you.",
                                   title: "\(agent.displayName) needs permission",
                                   projectId: projectId, worktreeId: worktreeId, sessionId: sessionId,
                                   owner: owner)
        let req = UNNotificationRequest(identifier: "\(sessionId)-permission", content: content, trigger: nil)
        notificationAdder(req)
    }

    public func notifyACPQuestion(agent: AgentKind, body: String?,
                           projectId: String, worktreeId: String, sessionId: String,
                           requestId: String,
                           owner: SessionOwnerID? = nil) {
        let content = buildContent(agent: agent, body: questionBody(body),
                                   title: "\(agent.displayName) has a question",
                                   projectId: projectId, worktreeId: worktreeId, sessionId: sessionId,
                                   owner: owner)
        let req = UNNotificationRequest(
            identifier: "\(sessionId)-question-\(requestId)",
            content: content,
            trigger: nil
        )
        notificationAdder(req)
    }

    public func notifyHarnessFinished(agent: AgentKind, body: String?,
                               projectId: String, worktreeId: String, sessionId: String,
                               owner: SessionOwnerID? = nil) {
        guard enabled else { return }
        let content = buildContent(agent: agent, body: body ?? "Session is done.",
                                   title: "\(agent.displayName) finished",
                                   projectId: projectId, worktreeId: worktreeId, sessionId: sessionId,
                                   owner: owner)
        let req = UNNotificationRequest(identifier: sessionId, content: content, trigger: nil)
        notificationAdder(req)
    }

    public func notifyRunScriptFinished(scriptName: String, exitCode: Int32,
                                 projectId: String, worktreeId: String, sessionId: String,
                                 runID: String) {
        let content = UNMutableNotificationContent()
        content.title = "\(scriptName) finished"
        content.body = exitCode == 0 ? "Succeeded" : "Failed with exit code \(exitCode)"
        content.sound = .default
        content.userInfo = [
            "projectId": projectId,
            "worktreeId": worktreeId,
            "sessionId": sessionId,
        ]
        notificationAdder(UNNotificationRequest(identifier: "run-script-\(runID)", content: content, trigger: nil))
    }

    /// A scheduled run that could not start, or could not finish composing
    /// its worktree and agent. Scheduled work happens unattended, so a
    /// failure that is only drawn inside the app can go unseen for hours.
    public func notifyScheduleFailed(scheduleName: String, reason: String,
                              projectId: String, worktreeId: String,
                              scheduleID: String) {
        let content = UNMutableNotificationContent()
        content.title = "\(scheduleName) did not run"
        content.body = reason
        content.sound = .default
        content.userInfo = [
            "projectId": projectId,
            "worktreeId": worktreeId,
        ]
        notificationAdder(UNNotificationRequest(
            identifier: "run-schedule-\(scheduleID)-\(UUID().uuidString)",
            content: content,
            trigger: nil
        ))
    }

    /// Outcome of a sidebar-initiated upstream pull on a worktree that is not
    /// selected. Posted only while a native peer session/document — which
    /// mounts no in-app banner surface — is on screen; clicking focuses the
    /// pulled worktree.
    public func notifyWorktreePull(body: String, projectId: String, worktreeId: String) {
        let content = UNMutableNotificationContent()
        content.title = "Pull"
        content.body = body
        content.sound = .default
        content.userInfo = [
            "projectId": projectId,
            "worktreeId": worktreeId,
            // The delegate requires a sessionId to route a click; reusing
            // the worktree id makes `activateHarnessSession` select the
            // worktree and match no tab, which lands the user on it.
            "sessionId": worktreeId,
        ]
        notificationAdder(UNNotificationRequest(
            identifier: "worktree-pull-\(worktreeId)-\(UUID().uuidString)",
            content: content,
            trigger: nil
        ))
    }

    /// A worktree VM is waiting for the person to sign in. Clicking selects the worktree, as for
    /// `notifyWorktreePull`.
    public func notifyVMSignIn(title: String, body: String, projectId: String, worktreeId: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = ["projectId": projectId, "worktreeId": worktreeId, "sessionId": worktreeId]
        notificationAdder(UNNotificationRequest(
            identifier: "vm-sign-in-\(worktreeId)-\(UUID().uuidString)", content: content, trigger: nil))
    }

    public func notifyAlas(body: String, title: String?, agent: AgentKind,
                    projectId: String, worktreeId: String, sessionId: String,
                    owner: SessionOwnerID? = nil) {
        let content = buildContent(
            agent: agent,
            body: body,
            title: title ?? "Alas",
            projectId: projectId,
            worktreeId: worktreeId,
            sessionId: sessionId,
            owner: owner
        )
        let req = UNNotificationRequest(
            identifier: "\(sessionId)-notify-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        notificationAdder(req)
    }

    public func notifyAlas(body: String, title: String?, agent: AgentKind,
                    sessionId: String, owner: SessionOwnerID) {
        let content = buildContent(
            agent: agent,
            body: body,
            title: title ?? "Alas",
            projectId: nil,
            worktreeId: nil,
            sessionId: sessionId,
            owner: owner
        )
        let req = UNNotificationRequest(
            identifier: "\(sessionId)-notify-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        notificationAdder(req)
    }

    /// A notice a paired host's agent sent. The host's owner ids mean
    /// nothing on this Mac, so the click routes by peer instead. With
    /// `peerWorktreeId`, the click selects that host worktree; with
    /// `peerReviewSessionId` too, it opens that review.
    public func notifyPeerNotice(body: String, title: String?, agent: AgentKind,
                                 serverId: String, sessionId: String, peerWorktreeId: String? = nil,
                                 peerReviewSessionId: String? = nil) {
        let content = buildContent(
            agent: agent,
            body: body,
            title: title ?? "Alas",
            projectId: nil,
            worktreeId: nil,
            sessionId: sessionId
        )
        content.userInfo["peerServerId"] = serverId
        if let peerWorktreeId { content.userInfo["peerWorktreeId"] = peerWorktreeId }
        if let peerReviewSessionId { content.userInfo["peerReviewSessionId"] = peerReviewSessionId }
        notificationAdder(UNNotificationRequest(
            identifier: "\(serverId)-\(sessionId)-notify-\(UUID().uuidString)",
            content: content,
            trigger: nil
        ))
    }

    // MARK: - Private helpers

    private func questionBody(_ body: String?) -> String {
        let trimmed = body?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "Session is waiting for an answer." : trimmed
    }

    private func buildContent(agent: AgentKind, body: String, title: String,
                              projectId: String?, worktreeId: String?, sessionId: String,
                              owner: SessionOwnerID? = nil) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        var userInfo: [String: Any] = [
            "sessionId": sessionId
        ]
        if let projectId {
            userInfo["projectId"] = projectId
        }
        if let worktreeId {
            userInfo["worktreeId"] = worktreeId
        }
        if let owner {
            switch owner {
            case .worktree(let id):
                userInfo["sessionOwnerKind"] = "worktree"
                userInfo["sessionOwnerWorktreeId"] = id
            case .workspaceCheckout(let id, let location):
                userInfo["sessionOwnerKind"] = "workspaceCheckout"
                userInfo["sessionOwnerCheckoutId"] = id.uuidString
                switch location.normalized {
                case .local:
                    userInfo["sessionOwnerLocationKind"] = "local"
                case .ssh(let destination):
                    userInfo["sessionOwnerLocationKind"] = "ssh"
                    userInfo["sessionOwnerLocationDestination"] = destination
                }
            }
        }
        content.userInfo = userInfo
        if let attachment = makeLogoAttachment(for: agent) {
            content.attachments = [attachment]
        }
        return content
    }

    private func makeLogoAttachment(for agent: AgentKind) -> UNNotificationAttachment? {
        // macOS requires attachments to be plain files on disk.
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("alas-notification-\(agent.rawValue).png", isDirectory: false)

        // Avoid re-writing the same temp file on every notification.
        if FileManager.default.fileExists(atPath: tmp.path) {
            return try? UNNotificationAttachment(identifier: "logo", url: tmp, options: nil)
        }

        guard let pngData = NotificationPlatform.shared.logoPNG(agent.logoAssetName) else { return nil }

        do {
            try pngData.write(to: tmp)
            return try UNNotificationAttachment(identifier: "logo", url: tmp, options: nil)
        } catch {
            return nil
        }
    }
}
