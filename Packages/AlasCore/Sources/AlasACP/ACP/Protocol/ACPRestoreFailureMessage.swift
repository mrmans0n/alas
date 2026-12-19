import Foundation
import AlasFoundation
import AlasModel
import AlasPlatform
import AlasFeatures
import AlasCode

/// The agent's own message for a `session/load`, `session/resume` or
/// `session/fork` it refused, when that message says what is wrong. It beats
/// the generic "could not be restored" text:
/// - `-32602` (Invalid params): the request no longer matches the session's
///   stored state, most commonly a `cwd` that differs from where the session
///   was created (OpenCode v2).
/// - `-32600` (Invalid request) with a `data.reason`: codex-acp 2.14 refuses a
///   chat tied to another model provider and says how to continue it.
public enum ACPRestoreFailureMessage: Sendable {
    public static func message(from error: any Error) -> String? {
        let rpc: JSONRPCError
        switch error {
        case let error as JSONRPCError: rpc = error
        case ACPClientError.jsonrpc(let error): rpc = error
        default: return nil
        }
        switch rpc.code {
        case -32602: return rpc.message
        case -32600 where AnyCodable.object(rpc.data)?["reason"] is String: return rpc.message
        default: return nil
        }
    }
}

/// claude-agent-acp 0.114 refuses to start a session on a settings file
/// Claude Code skipped, since its permission rules, sandbox and hooks would
/// not apply: `-32603` with `data.settingsErrors`, on session/new, load,
/// resume, fork and options alike. No fresh session can help, so the attach
/// fails with the agent's message instead of falling back.
public struct ACPAgentSettingsFailure: Equatable, Sendable {
    /// Names the files and what is wrong with them.
    public let message: String
    /// The skipped settings files, for revealing them.
    public let files: [String]

    public init?(error: any Error) {
        let rpc: JSONRPCError
        switch error {
        case let error as JSONRPCError: rpc = error
        case ACPClientError.jsonrpc(let error): rpc = error
        default: return nil
        }
        guard rpc.code == -32603,
              let entries = AnyCodable.object(rpc.data)?["settingsErrors"] as? [Any], !entries.isEmpty
        else { return nil }
        let prefix = "Internal error: "
        message = rpc.message.hasPrefix(prefix) ? String(rpc.message.dropFirst(prefix.count)) : rpc.message
        var files: [String] = []
        for entry in entries {
            if let file = AnyCodable.object(entry)?["file"] as? String, !files.contains(file) { files.append(file) }
        }
        self.files = files
    }
}

/// Another live process holds the session: the Codex app, the CLI or an IDE
/// for codex-acp, a terminal's Claude Code for claude-agent-acp. Both refuse
/// `session/load`, `session/resume` and `session/prompt` with `-32600` and
/// `data.reason: "thread_active_writer"`. Neither a resume nor a fresh
/// session helps: the first fails the same way, and the second forks the
/// conversation away from the process the user is working in.
public struct ACPSessionHeld: Equatable, Sendable {
    /// The agent's account, which says where to close the session.
    public let message: String

    public init?(error: any Error) {
        let code: Int?, text: String?, reason: String?
        switch error {
        case let error as JSONRPCError:
            (code, text, reason) = (error.code, error.message, AnyCodable.object(error.data)?["reason"] as? String)
        case ACPClientError.jsonrpc(let error):
            (code, text, reason) = (error.code, error.message, AnyCodable.object(error.data)?["reason"] as? String)
        // An ACP v2 raw response's projected error drops `data.reason`; it
        // is read from the adapter's frame the error retains.
        case let error as ACPBrokerRawRPCError where error.rpcError != nil:
            (code, text, reason) = Self.fields(fromFrame: error.frame.bytes)
        case let error as ACPRawRPCError where error.rpcError != nil:
            (code, text, reason) = Self.fields(fromFrame: error.delivery.frame)
        // A broker that relayed the refusal but failed the replay after it
        // keeps the refusal as the durable outcome.
        case let error as ACPBrokerDurableCompletionReplayError:
            guard let rpc = error.outcome.error else { return nil }
            if let frame = error.outcome.rawFrame.map({ Self.fields(fromFrame: $0.bytes) }), frame.0 != nil {
                (code, text, reason) = frame
            } else {
                (code, text, reason) = (rpc.code, rpc.message, AnyCodable.object(rpc.data)?["reason"] as? String)
            }
        default: return nil
        }
        guard code == -32600, reason == "thread_active_writer", let text else { return nil }
        let prefix = "Invalid request: "
        message = text.hasPrefix(prefix) ? String(text.dropFirst(prefix.count)) : text
    }

    private static func fields(fromFrame frame: Data) -> (Int?, String?, String?) {
        guard case .object(let response)? = try? LSPJSONValue.decode(from: frame),
              case .object(let error)? = response["error"]
        else { return (nil, nil, nil) }
        let code = error["code"].flatMap { ACPWireInteger.decode($0, as: Int.self) }
        let message: String? = if case .string(let message)? = error["message"] { message } else { nil }
        guard case .object(let data)? = error["data"], case .string(let reason)? = data["reason"] else {
            return (code, message, nil)
        }
        return (code, message, reason)
    }
}
