import Foundation
import AlasFoundation
import AlasModel
import AlasPlatform
import AlasFeatures

public actor LSPClient {
    public enum State: Sendable { case starting, initializing, ready, dead }
    public enum TextDocumentSyncKind: Int, Sendable { case none = 0, full = 1, incremental = 2 }

    private struct InitializeParams: Encodable, Sendable {
        let processId: Int
        let rootUri: String

        public init(processId: Int, rootUri: String) {
            self.processId = processId
            self.rootUri = rootUri
        }
    }
    private static let shutdownTimeoutNanoseconds: UInt64 = 2_000_000_000

    public struct ProgressTask: Sendable, Equatable {
        public let token: String
        public let title: String
        public var message: String?
        public var percentage: Int?

        public init(token: String, title: String, message: String? = nil, percentage: Int? = nil) {
            self.token = token
            self.title = title
            self.message = message
            self.percentage = percentage
        }
    }

    public struct ExitDetail: Sendable, Equatable {
        /// `nil` when the transport closed without reporting how the process ended.
        public let termination: SpawnedProcess.Termination?
        public let uptime: Duration?
        public let outputTail: [String]

        public init(termination: SpawnedProcess.Termination?, uptime: Duration?, outputTail: [String]) {
            self.termination = termination
            self.uptime = uptime
            self.outputTail = outputTail
        }
    }

    public enum LifecycleEvent: Sendable, Equatable {
        case progress([ProgressTask])
        case exited(ExitDetail)
    }

    /// Lifecycle events for `WorkspaceLSPManager`, its only consumer. Created in
    /// `init` so events raised before the manager starts iterating are buffered.
    public nonisolated let lifecycleEvents: AsyncStream<LifecycleEvent>
    private let lifecycleContinuation: AsyncStream<LifecycleEvent>.Continuation
    private let progressCoalescing: Duration
    private var progressTasks: [String: ProgressTask] = [:]
    private var progressOrder: [String] = []
    private var progressFlushPending = false
    private var hasExited = false
    private var outputTail = LSPOutputTail()
    private var isShuttingDown = false
    private var startedAt: ContinuousClock.Instant?

    nonisolated public let language: String
    nonisolated public let rootURI: String
    private let transport: LSPTransporting
    public private(set) var state: State = .starting
    private var nextId: Int = 0
    private var pending: [LSPID: CheckedContinuation<Data?, Error>] = [:]
    private var serverRequests = LSPServerRequests()
    public struct InboundRequest: Sendable {
        public let generation: UUID
        public let method: String
        public let commandSession: UUID?
        public let task: Task<Void, Never>

        public init(generation: UUID, method: String, commandSession: UUID?, task: Task<Void, Never>) {
            self.generation = generation
            self.method = method
            self.commandSession = commandSession
            self.task = task
        }
    }
    public private(set) var inbound: [LSPID: InboundRequest] = [:]
    private var commandSession: UUID?
    private var commandEditFailure: String?
    public private(set) var supportsCodeActionResolve = false
    public private(set) var supportsInlayHintResolve = false
    private var inlaySubscribers: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var textDocumentSyncKind: TextDocumentSyncKind = .full
    public private(set) var capabilities: LSPCapabilities = .empty
    public private(set) var supportsDocumentFormatting: Bool = false
    public private(set) var supportsPrepareRename = false
    public private(set) var supportsPullDiagnostics: Bool = false
    public private(set) var completionTriggerCharacters: [String] = []
    public private(set) var supportsCompletionResolve = false
    public private(set) var signatureHelpTriggerCharacters: [String] = []
    public private(set) var signatureHelpRetriggerCharacters: [String] = []
    // `AsyncStream` is single-consumer — values are delivered to whichever
    // iterator races to read first, not broadcast. Multiple coordinators
    // sharing one client (two tabs in the same worktree/language) used to
    // start their own `for await diagnosticsStream` loops and steal each
    // other's batches, leaving one tab without squiggles. We now keep a
    // dictionary of active subscribers and yield each batch to all of them.
    private var diagnosticsSubscribers: [Int: AsyncStream<LSPPublishDiagnosticsParams>.Continuation] = [:]
    private var nextDiagnosticsSubscriberId: Int = 0

    public var isReady: Bool { state == .ready }

    private struct SemanticRequest {
        let id: UUID
        let method: String
        let params: LSPJSONValue
        let continuation: CheckedContinuation<[Int], Error>

        public init(id: UUID, method: String, params: LSPJSONValue, continuation: CheckedContinuation<[Int], Error>) {
            self.id = id
            self.method = method
            self.params = params
            self.continuation = continuation
        }
    }
    private var semanticActive: [String: (request: SemanticRequest, task: Task<Void, Never>)] = [:]
    private var semanticPending: [String: SemanticRequest] = [:]
    private var semanticSubscribers: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var semanticStopped = false

    /// Coalesce across all mounted editors of this document, including two tabs
    /// sharing a client. Superseded pending callers finish without a wire request.
    public func semanticTokens(uri: String, range: LSPRange?) async throws -> [Int] {
        guard !semanticStopped, let provider = capabilities.semanticTokens else { return [] }
        let useRange = range != nil && provider.supportsRange
        guard useRange || provider.supportsFull else { return [] }
        var params: [String: LSPJSONValue] = ["textDocument": .object(["uri": .string(uri)])]
        if useRange, let range { params["range"] = try LSPJSONValue.decode(from: JSONEncoder().encode(range)) }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(throwing: CancellationError())
                return }
                let request = SemanticRequest(id: id, method: useRange ? "textDocument/semanticTokens/range" : "textDocument/semanticTokens/full",
                                              params: .object(params), continuation: continuation)
                if semanticActive[uri] != nil {
                    semanticPending.removeValue(forKey: uri)?.continuation.resume(throwing: CancellationError())
                    semanticPending[uri] = request
                } else { startSemanticRequest(request, uri: uri) }
            }
        } onCancel: {
            Task { await self.cancelSemanticRequest(uri: uri, id: id) }
        }
    }

    private func startSemanticRequest(_ request: SemanticRequest, uri: String) {
        let task = Task {
            let result: Result<[Int], Error>
            do {
                let raw = try await self.sendRequest(method: request.method, params: request.params, timeoutNanoseconds: 10_000_000_000)
                result = .success(try Self.decodeSemanticResponse(raw))
            } catch { result = .failure(error) }
            guard self.semanticActive[uri]?.request.id == request.id else { return }
            self.semanticActive.removeValue(forKey: uri)
            request.continuation.resume(with: result)
            if let next = self.semanticPending.removeValue(forKey: uri) { self.startSemanticRequest(next, uri: uri) }
        }
        semanticActive[uri] = (request, task)
    }

    private func cancelSemanticRequest(uri: String, id: UUID) {
        if semanticPending[uri]?.id == id {
            semanticPending.removeValue(forKey: uri)?.continuation.resume(throwing: CancellationError())
        } else if semanticActive[uri]?.request.id == id { semanticActive[uri]?.task.cancel() }
    }

    public nonisolated static func decodeSemanticResponse(_ raw: Data?) throws -> [Int] {
        guard let raw, raw != Data("null".utf8) else { return [] }
        guard raw.count <= JSONRPCFramer.maximumBodyBytes else { throw LSPError.invalidPayload }
        let value = try LSPJSONValue.decode(from: raw)
        guard case .array(let items) = value["data"], items.count <= SemanticTokensFeature.maximumIntegers else { throw LSPError.invalidPayload }
        return try items.map { item in
            guard case .number(let spelling) = item, let integer = Int(spelling), integer >= 0, integer <= 0x7FFF_FFFF else { throw LSPError.invalidPayload }
            return integer
        }
    }

    public func subscribeSemanticRefreshes() -> AsyncStream<Void> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            guard !semanticStopped else { continuation.finish()
            return }
            semanticSubscribers[id] = continuation
            continuation.onTermination = { [weak self] _ in Task { await self?.removeSemanticSubscriber(id) } }
        }
    }

    private func removeSemanticSubscriber(_ id: UUID) { semanticSubscribers.removeValue(forKey: id) }

    private func stopSemanticRequests() {
        for subscriber in inlaySubscribers.values { subscriber.finish() }
        inlaySubscribers.removeAll()
        semanticStopped = true
        for request in semanticPending.values { request.continuation.resume(throwing: CancellationError()) }
        semanticPending.removeAll()
        for active in semanticActive.values { active.task.cancel() }
        for subscriber in semanticSubscribers.values { subscriber.finish() }
        semanticSubscribers.removeAll()
    }

    public init(transport: LSPTransporting, language: String, rootURI: String, progressCoalescing: Duration = .milliseconds(100)) {
        self.transport = transport
        self.language = language
        self.rootURI = rootURI
        self.progressCoalescing = progressCoalescing
        let (events, continuation) = AsyncStream.makeStream(of: LifecycleEvent.self)
        self.lifecycleEvents = events
        self.lifecycleContinuation = continuation
        Task { await self.consume() }
    }

    /// Returns a fresh `AsyncStream` that receives every diagnostics batch
    /// the server publishes. Each subscriber gets its own iterator;
    /// terminate by breaking out of the `for await` (or cancelling the
    /// enclosing Task) and the subscription is reaped automatically.
    public func subscribeDiagnostics() -> AsyncStream<LSPPublishDiagnosticsParams> {
        let id = nextDiagnosticsSubscriberId
        nextDiagnosticsSubscriberId += 1
        return AsyncStream { cont in
            self.diagnosticsSubscribers[id] = cont
            cont.onTermination = { [weak self] _ in
                guard let self else { return }
                Task { await self.removeDiagnosticsSubscriber(id: id) }
            }
        }
    }

    private func removeDiagnosticsSubscriber(id: Int) {
        diagnosticsSubscribers.removeValue(forKey: id)
    }

    public func initialize() async throws {
        try transport.start()
        startedAt = .now
        state = .initializing
        let params = InitializeParams(
            processId: Int(ProcessInfo.processInfo.processIdentifier),
            rootUri: rootURI
        )
        let rawResult = try await sendRequest(method: "initialize", params: params)
        let caps = Self.decodeCapabilities(from: rawResult)
        guard caps.positionEncoding == nil || caps.positionEncoding?.lowercased() == "utf-16" else {
            throw LSPError.unsupportedPositionEncoding(caps.positionEncoding ?? "unknown")
        }
        textDocumentSyncKind = caps.syncKind
        capabilities = LSPCapabilities.fromInitializeResult(rawResult)
        if let rawResult, let value = try? LSPJSONValue.decode(from: rawResult) {
            supportsCodeActionResolve = value["capabilities"]?["codeActionProvider"]?["resolveProvider"] == .bool(true)
            supportsInlayHintResolve = value["capabilities"]?["inlayHintProvider"]?["resolveProvider"] == .bool(true)
        }
        supportsDocumentFormatting = capabilities.supports(.formatDocument)
        if let rawResult,
           let result = try? JSONSerialization.jsonObject(with: rawResult) as? [String: Any],
           let providers = result["capabilities"] as? [String: Any],
           let rename = providers["renameProvider"] as? [String: Any] {
            supportsPrepareRename = rename["prepareProvider"] as? Bool == true
        }
        supportsPullDiagnostics = caps.supportsPullDiagnostics
        completionTriggerCharacters = caps.completionTriggerCharacters
        if let rawResult,
           let result = try? LSPJSONValue.decode(from: rawResult) {
            supportsCompletionResolve = result["capabilities"]?["completionProvider"]?["resolveProvider"] == .bool(true)
        }
        signatureHelpTriggerCharacters = caps.signatureHelpTriggerCharacters
        signatureHelpRetriggerCharacters = caps.signatureHelpRetriggerCharacters
        try sendNotification(method: "initialized", params: [String: Any]())
        state = .ready
    }

    public func didOpen(uri: String, languageId: String, version: Int, text: String) throws {
        try sendNotification(method: "textDocument/didOpen", params: [
            "textDocument": [
                "uri": uri, "languageId": languageId, "version": version, "text": text
            ]
        ])
    }

    public func didClose(uri: String) throws {
        try sendNotification(method: "textDocument/didClose", params: [
            "textDocument": ["uri": uri]
        ])
    }

    public func didChangeConfiguration() throws {
        try sendNotification(method: "workspace/didChangeConfiguration", params: ["settings": [String: Any]()])
    }

    public func didSave(uri: String) throws {
        try sendNotification(method: "textDocument/didSave", params: [
            "textDocument": ["uri": uri]
        ])
    }

    /// Sends content sync using server capabilities. Incremental servers get
    /// the concrete AppKit edit ranges when available; otherwise we fall
    /// back to a single ranged full-document replacement.
    /// Caller is responsible for monotonic version numbers per URI.
    public func didChange(uri: String, version: Int, text: String, previousText: String?, edits: [EditorTextEdit]? = nil) throws {
        guard textDocumentSyncKind != .none else { return }
        let changes: [[String: Any]]
        if textDocumentSyncKind == .incremental, let previousText {
            changes = Self.incrementalChanges(edits: edits, previousText: previousText, nextText: text) ?? [[
                "range": Self.fullRange(for: previousText).json,
                "rangeLength": (previousText as NSString).length,
                "text": text
            ]]
        } else {
            changes = [["text": text]]
        }
        try sendNotification(method: "textDocument/didChange", params: [
            "textDocument": ["uri": uri, "version": version],
            "contentChanges": changes
        ])
    }

    public func hover(uri: String, position: LSPPosition) async throws -> LSPHoverResult? {
        let raw = try await sendRequest(method: "textDocument/hover", params: [
            "textDocument": ["uri": uri],
            "position": ["line": position.line, "character": position.character]
        ])
        guard let raw, raw.count > 4 else { return nil }
        return try? JSONDecoder().decode(LSPHoverResult.self, from: raw)
    }

    public func definition(uri: String, position: LSPPosition) async throws -> [LSPLocation] {
        try await locations(method: "textDocument/definition", uri: uri, position: position)
    }

    public func typeDefinition(uri: String, position: LSPPosition) async throws -> [LSPLocation] {
        try await locations(method: "textDocument/typeDefinition", uri: uri, position: position)
    }

    public func implementation(uri: String, position: LSPPosition) async throws -> [LSPLocation] {
        try await locations(method: "textDocument/implementation", uri: uri, position: position)
    }

    public func references(uri: String, position: LSPPosition, includeDeclaration: Bool) async throws -> [LSPLocation] {
        let raw = try await sendRequest(method: "textDocument/references", params: [
            "textDocument": ["uri": uri],
            "position": ["line": position.line, "character": position.character],
            "context": ["includeDeclaration": includeDeclaration]
        ])
        return Self.decodeLocations(raw)
    }

    private func locations(method: String, uri: String, position: LSPPosition) async throws -> [LSPLocation] {
        let raw = try await sendRequest(method: method, params: [
            "textDocument": ["uri": uri],
            "position": ["line": position.line, "character": position.character]
        ])
        return Self.decodeLocations(raw)
    }

    private static func decodeLocations(_ raw: Data?) -> [LSPLocation] {
        guard let raw, raw.count > 4 else { return [] }
        if let single = try? JSONDecoder().decode(LSPLocation.self, from: raw) { return [single] }
        if let many = try? JSONDecoder().decode([LSPLocation].self, from: raw) { return many }
        if let links = try? JSONDecoder().decode([LSPLocationLink].self, from: raw) {
            return links.map { LSPLocation(uri: $0.targetUri, range: $0.targetSelectionRange) }
        }
        return []
    }

    public func documentSymbol(uri: String) async throws -> [LSPDocumentSymbol] {
        let raw = try await sendRequest(method: "textDocument/documentSymbol", params: [
            "textDocument": ["uri": uri]
        ])
        guard let raw, raw.count > 4 else { return [] }
        return (try? JSONDecoder().decode([LSPDocumentSymbol].self, from: raw)) ?? []
    }

    public func completion(uri: String, position: LSPPosition, context: LSPCompletionContext?) async throws -> LSPCompletionResult {
        let params = LSPCompletionParams(
            textDocument: LSPTextDocumentIdentifier(uri: uri),
            position: position,
            context: context
        )
        let raw = try await sendRequest(method: "textDocument/completion", params: params)
        guard let raw, raw.count > 4 else {
            return LSPCompletionResult(isIncomplete: false, items: [])
        }
        return try LSPCompletionResult(wireValue: LSPJSONValue.decode(from: raw))
    }

    public func resolveCompletion(_ item: LSPCompletionItem) async throws -> LSPCompletionItem {
        guard let raw = try await sendRequest(method: "completionItem/resolve", params: item.wireValue, timeoutNanoseconds: 2_000_000_000) else { throw LSPError.invalidPayload }
        return try item.mergingResolved(LSPCompletionItem(wireValue: LSPJSONValue.decode(from: raw)))
    }

    public func signatureHelp(uri: String, position: LSPPosition, context: LSPSignatureHelpContext?) async throws -> LSPSignatureHelp? {
        let params = LSPSignatureHelpParams(
            textDocument: LSPTextDocumentIdentifier(uri: uri),
            position: position,
            context: context
        )
        let raw = try await sendRequest(method: "textDocument/signatureHelp", params: params)
        guard let raw, raw != Data("null".utf8) else { return nil }
        return try JSONDecoder().decode(LSPSignatureHelp.self, from: raw)
    }

    public func formatting(uri: String, options: LSPFormattingOptions) async throws -> [LSPTextEdit] {
        guard supportsDocumentFormatting else { return [] }
        let params = LSPDocumentFormattingParams(
            textDocument: LSPTextDocumentIdentifier(uri: uri),
            options: options
        )
        let raw = try await sendRequest(method: "textDocument/formatting", params: params)
        guard let raw, raw.count > 4 else { return [] }
        return (try? JSONDecoder().decode([LSPTextEdit].self, from: raw)) ?? []
    }

    public func prepareRename(uri: String, position: LSPPosition) async throws -> LSPPrepareRenameResult? {
        let raw = try await sendRequest(method: "textDocument/prepareRename", params: [
            "textDocument": ["uri": uri], "position": ["line": position.line, "character": position.character]
        ])
        guard let raw, raw != Data("null".utf8) else { return nil }
        return try JSONDecoder().decode(LSPPrepareRenameResult.self, from: raw)
    }

    public func rename(uri: String, position: LSPPosition, newName: String) async throws -> LSPWorkspaceEdit? {
        let raw = try await sendRequest(method: "textDocument/rename", params: [
            "textDocument": ["uri": uri], "position": ["line": position.line, "character": position.character],
            "newName": newName
        ])
        guard let raw, raw != Data("null".utf8) else { return nil }
        return try JSONDecoder().decode(LSPWorkspaceEdit.self, from: raw)
    }

    public func codeActions(uri: String, range: LSPRange, diagnostics: [LSPDiagnostic], only: [String]? = nil) async throws -> [LSPCodeAction] {
        var context: [String: LSPJSONValue] = ["diagnostics": .array(try diagnostics.map {
            if let original = $0.wireValue { return original }
            return try LSPJSONValue.decode(from: JSONEncoder().encode($0))
        }), "triggerKind": .number("1")]
        if let only { context["only"] = .array(only.map(LSPJSONValue.string)) }
        let params = LSPJSONValue.object([
            "textDocument": .object(["uri": .string(uri)]),
            "range": try LSPJSONValue.decode(from: JSONEncoder().encode(range)), "context": .object(context)
        ])
        return try await LSPCodeAction.decodeList(sendRequest(method: "textDocument/codeAction", params: params))
    }

    public func resolveCodeAction(_ action: LSPCodeAction) async throws -> LSPCodeAction {
        guard !action.isCommand else { return action }
        guard let raw = try await sendRequest(method: "codeAction/resolve", params: action.wireValue) else { throw LSPError.invalidPayload }
        return try LSPCodeAction(wireValue: LSPJSONValue.decode(from: raw))
    }

    public func executeCommand(_ command: LSPCommand) async throws {
        var params: [String: LSPJSONValue] = ["command": .string(command.command)]
        if let arguments = command.arguments { params["arguments"] = .array(arguments) }
        _ = try await sendRequest(method: "workspace/executeCommand", params: LSPJSONValue.object(params), timeoutNanoseconds: 60_000_000_000)
    }

    public func inlayHints(uri: String, range: LSPRange) async throws -> [LSPInlayHint] {
        guard capabilities.supports(.toggleInlayHints), state == .ready else { return [] }
        let params: LSPJSONValue = .object(["textDocument": .object(["uri": .string(uri)]), "range": try LSPJSONValue.decode(from: JSONEncoder().encode(range))])
        return try LSPInlayHint.decodeList(await sendRequest(method: "textDocument/inlayHint", params: params, timeoutNanoseconds: 10_000_000_000))
    }

    public func resolveInlayHint(_ hint: LSPInlayHint) async throws -> LSPInlayHint {
        guard supportsInlayHintResolve else { return hint }
        guard let data = try await sendRequest(method: "inlayHint/resolve", params: hint.wireValue, timeoutNanoseconds: 2_000_000_000) else { throw LSPError.invalidPayload }
        return try hint.mergingResolved(LSPInlayHint(wireValue: LSPJSONValue.decode(from: data)))
    }

    public func subscribeInlayRefreshes() -> AsyncStream<Void> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            guard state != .dead else { continuation.finish()
            return }
            inlaySubscribers[id] = continuation
            continuation.onTermination = { [weak self] _ in Task { await self?.removeInlaySubscriber(id) } }
        }
    }

    private func removeInlaySubscriber(_ id: UUID) { inlaySubscribers.removeValue(forKey: id) }

    public func setConfigurationHandler(_ handler: @escaping LSPServerRequests.Configuration) {
        serverRequests.configuration = handler
    }

    public func beginCommandSession(applyEdit: @escaping LSPServerRequests.EditHandler) throws -> UUID {
        guard commandSession == nil else { throw LSPError.commandAlreadyRunning }
        let id = UUID()
        commandSession = id
        commandEditFailure = nil
        serverRequests.applyEdit = applyEdit
        return id
    }

    public func endCommandSession(_ id: UUID) {
        guard commandSession == id else { return }
        commandSession = nil
        serverRequests.applyEdit = nil
        for (requestID, request) in inbound where request.commandSession == id {
            cancelInboundRequest(requestID)
        }
    }

    public func finishCommandSession(_ id: UUID) async throws {
        guard commandSession == id else { return }
        serverRequests.applyEdit = nil
        let edits = inbound.values.filter { $0.commandSession == id }.map(\.task)
        await withTaskCancellationHandler {
            for task in edits { await task.value }
        } onCancel: {
            Task { await self.endCommandSession(id) }
        }
        guard commandSession == id else { return }
        let failure = commandEditFailure
        endCommandSession(id)
        if let failure { throw LSPError.responseError(.init(code: -32800, message: failure)) }
    }

    public func rangeFormatting(uri: String, range: LSPRange, options: LSPFormattingOptions) async throws -> [LSPTextEdit] {
        struct Params: Encodable {
            let textDocument: LSPTextDocumentIdentifier
            let range: LSPRange
            let options: LSPFormattingOptions
        }
        let raw = try await sendRequest(method: "textDocument/rangeFormatting", params: Params(
            textDocument: .init(uri: uri), range: range, options: options
        ))
        guard let raw, raw != Data("null".utf8) else { return [] }
        return try JSONDecoder().decode([LSPTextEdit].self, from: raw)
    }

    /// Sends `textDocument/diagnostic` (LSP 3.17 pull diagnostics).
    /// Returns diagnostics on a full report, `nil` on unchanged (caller
    /// reuses cached diagnostics), or throws on error.
    public func requestDiagnostics(uri: String, previousResultId: String?) async throws -> [LSPDiagnostic]? {
        guard supportsPullDiagnostics else { return nil }
        var params: [String: Any] = [
            "textDocument": ["uri": uri]
        ]
        if let previousResultId {
            params["previousResultId"] = previousResultId
        }
        let raw = try await sendRequest(method: "textDocument/diagnostic", params: params)
        guard let raw, raw.count > 4 else { return nil }
        let value = try LSPJSONValue.decode(from: raw)
        if value["kind"] == .string("unchanged") { return nil }
        if case .array(let items) = value["items"] { return try LSPDiagnostic.decodeWire(items) }
        if case .array(let items) = value { return try LSPDiagnostic.decodeWire(items) }
        return nil
    }

    public func shutdown() async {
        isShuttingDown = true
        stopSemanticRequests()
        cancelInboundRequests()
        // Send the polite handshake only if we ever reached `.ready`. For
        // clients that died during `initialize()` (or never started), the
        // request would be pointless or hang — but we still need to kill
        // the transport so the LSP server process doesn't leak.
        defer {
            transport.terminate()
            state = .dead
        }
        guard state == .ready else { return }
        do {
            _ = try await sendRequest(
                method: "shutdown",
                params: nil,
                timeoutNanoseconds: Self.shutdownTimeoutNanoseconds
            )
            try? sendNotification(method: "exit", params: nil)
        } catch LSPError.requestTimedOut {
            try? sendNotification(method: "exit", params: nil)
        } catch {
            return
        }
    }

    // MARK: - Plumbing

    private func sendRequest(method: String, params: Any?, timeoutNanoseconds: UInt64? = nil) async throws -> Data? {
        nextId += 1
        let id = LSPID.int(nextId)
        let req = LSPRequest(
            id: id,
            method: method,
            params: params.map { AnyEncodable($0) }
        )
        let data: Data
        if method == "initialize", let initializeParams = params as? InitializeParams {
            data = try Self.encodeInitializeRequest(id: id, params: initializeParams)
        } else if let params = params as? LSPJSONValue {
            data = try LSPJSONValue.object([
                "jsonrpc": .string("2.0"), "id": .number(String(nextId)), "method": .string(method), "params": params
            ]).encodedData()
        } else {
            data = try Self.outgoingJSONEncoder().encode(req)
        }
        let timeoutTask = timeoutNanoseconds.map { timeoutNanoseconds in
            Task {
                do {
                    try await Task.sleep(nanoseconds: timeoutNanoseconds)
                    self.failPendingRequest(id: id, error: LSPError.requestTimedOut)
                } catch {}
            }
        }
        return try await withTaskCancellationHandler {
            defer { timeoutTask?.cancel() }
            return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data?, Error>) in
                guard !Task.isCancelled else { cont.resume(throwing: CancellationError())
                return }
                pending[id] = cont
                do {
                    try send(data)
                } catch {
                    pending.removeValue(forKey: id)
                    cont.resume(throwing: error)
                }
            }
        } onCancel: {
            Task { await self.failPendingRequest(id: id, error: CancellationError()) }
        }
    }

    private func failPendingRequest(id: LSPID, error: Error) {
        if let cont = pending.removeValue(forKey: id) {
            try? sendNotification(method: "$/cancelRequest", params: ["id": AnyEncodable(id)])
            cont.resume(throwing: error)
        }
    }

    private static func decodeCapabilities(from data: Data?) -> (
        syncKind: TextDocumentSyncKind,
        supportsFormatting: Bool,
        supportsPullDiagnostics: Bool,
        completionTriggerCharacters: [String],
        signatureHelpTriggerCharacters: [String],
        signatureHelpRetriggerCharacters: [String],
        positionEncoding: String?
    ) {
        guard let data else { return (.full, false, false, [], [], [], nil) }
        struct InitializeResult: Decodable {
            let capabilities: ServerCapabilities
        }
        struct ServerCapabilities: Decodable {
            let textDocumentSync: TextDocumentSync?
            let documentFormattingProvider: DocumentFormattingProvider?
            let diagnosticProvider: DiagnosticProvider?
            let completionProvider: CompletionProvider?
            let signatureHelpProvider: SignatureHelpProvider?
            let positionEncoding: String?
        }
        struct DiagnosticProvider: Decodable {
            let identifier: String?
            let interFileDependencies: Bool?
            let workspaceDiagnostics: Bool?
        }
        struct CompletionProvider: Decodable {
            let triggerCharacters: [String]?
        }
        struct SignatureHelpProvider: Decodable {
            let triggerCharacters: [String]?
            let retriggerCharacters: [String]?
        }
        enum DocumentFormattingProvider: Decodable {
            case unsupported
            case supported

            var isSupported: Bool {
                switch self {
                case .unsupported: return false
                case .supported: return true
                }
            }

            init(from decoder: Decoder) throws {
                let single = try decoder.singleValueContainer()
                if let value = try? single.decode(Bool.self) {
                    self = value ? .supported : .unsupported
                    return
                }
                _ = try decoder.container(keyedBy: EmptyCodingKeys.self)
                self = .supported
            }

            enum EmptyCodingKeys: CodingKey {}
        }
        enum TextDocumentSync: Decodable {
            case kind(TextDocumentSyncKind)

            init(from decoder: Decoder) throws {
                let single = try decoder.singleValueContainer()
                if let raw = try? single.decode(Int.self) {
                    self = .kind(TextDocumentSyncKind(rawValue: raw) ?? .full)
                    return
                }
                let object = try decoder.container(keyedBy: CodingKeys.self)
                let raw = try object.decodeIfPresent(Int.self, forKey: .change) ?? TextDocumentSyncKind.full.rawValue
                self = .kind(TextDocumentSyncKind(rawValue: raw) ?? .full)
            }

            enum CodingKeys: String, CodingKey { case change }
        }

        guard let result = try? JSONDecoder().decode(InitializeResult.self, from: data) else {
            return (.full, false, false, [], [], [], nil)
        }
        let syncKind: TextDocumentSyncKind = {
            guard let sync = result.capabilities.textDocumentSync else { return .full }
            switch sync {
            case .kind(let kind): return kind
            }
        }()
        let supportsFormatting = result.capabilities.documentFormattingProvider?.isSupported ?? false
        let supportsPullDiagnostics = result.capabilities.diagnosticProvider != nil
        let triggerCharacters = result.capabilities.completionProvider?.triggerCharacters ?? []
        let signatureTriggers = result.capabilities.signatureHelpProvider?.triggerCharacters ?? []
        let signatureRetriggers = result.capabilities.signatureHelpProvider?.retriggerCharacters ?? []
        return (syncKind, supportsFormatting, supportsPullDiagnostics, triggerCharacters, signatureTriggers, signatureRetriggers, result.capabilities.positionEncoding)
    }

    private static func fullRange(for text: String) -> LSPRange {
        let nsText = text as NSString
        let end = TextEditCoordinates.lspPosition(utf16Offset: nsText.length, in: text) ?? LSPPosition(line: 0, character: 0)
        return LSPRange(
            start: LSPPosition(line: 0, character: 0),
            end: end
        )
    }

    private static func incrementalChanges(edits: [EditorTextEdit]?, previousText: String, nextText: String) -> [[String: Any]]? {
        guard let edits, !edits.isEmpty else { return nil }
        var rollingText = previousText
        var changes: [[String: Any]] = []
        for edit in edits {
            guard let range = TextEditCoordinates.lspRange(for: edit.oldRange, in: rollingText),
                  let editedText = TextEditCoordinates.apply(edit, to: rollingText) else {
                return nil
            }
            changes.append([
                "range": range.json,
                "rangeLength": edit.oldLength,
                "text": edit.replacementText
            ])
            rollingText = editedText
        }
        return rollingText == nextText ? changes : nil
    }

    private func send(_ data: Data) throws {
        // Recheck at the write boundary: an inbound handler can suspend while
        // shutdown sends exit, then resume with a response for a dead server.
        guard state != .dead else { throw LSPError.transportClosed }
        try transport.send(data)
    }

    private func sendNotification(method: String, params: Any?) throws {
        let note = LSPNotification(method: method, params: params.map { AnyEncodable($0) })
        let data = try Self.outgoingJSONEncoder().encode(note)
        try send(data)
    }

    private nonisolated static func outgoingJSONEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return encoder
    }

    private nonisolated static func encodeInitializeRequest(id: LSPID, params: InitializeParams) throws -> Data {
        let idString: String
        switch id {
        case .int(let value):
            idString = String(value)
        case .string(let value):
            idString = try jsonString(value)
        }
        let rootUri = try jsonString(params.rootUri)
        let component = URL(string: params.rootUri)?.lastPathComponent ?? ""
        let folderName = try jsonString(component.isEmpty ? params.rootUri : component)
        let json = """
        {"jsonrpc":"2.0","id":\(idString),"method":"initialize","params":{"processId":\(params.processId),"rootUri":\(rootUri),
        "workspaceFolders":[{"uri":\(rootUri),"name":\(folderName)}],
        "capabilities":{"window":{"workDoneProgress":true},"general":{"positionEncodings":["utf-16"]},"textDocument":{"hover":{"contentFormat":["markdown","plaintext"]},"definition":{},"documentSymbol":{"hierarchicalDocumentSymbolSupport":true},"publishDiagnostics":{},"formatting":{"dynamicRegistration":false},"rangeFormatting":{"dynamicRegistration":false},"rename":{"dynamicRegistration":false,"prepareSupport":true,"prepareSupportDefaultBehavior":1},"completion":{"dynamicRegistration":false,"completionItem":{"documentationFormat":["markdown","plaintext"],"snippetSupport":true,"insertReplaceSupport":true,"insertTextModeSupport":{"valueSet":[1]},"resolveSupport":{"properties":["documentation","detail","additionalTextEdits","command"]}},"contextSupport":true,"completionList":{"itemDefaults":["commitCharacters","editRange","insertTextFormat","insertTextMode","data"]}},"signatureHelp":{"dynamicRegistration":false,"contextSupport":true,"signatureInformation":{"documentationFormat":["markdown","plaintext"],"activeParameterSupport":true,"parameterInformation":{"labelOffsetSupport":true}}}}}}}
        """
        let workspace = #""workspace":{"applyEdit":true,"configuration":true,"workspaceEdit":{"documentChanges":true,"resourceOperations":["create","rename","delete"],"changeAnnotationSupport":{"groupsOnLabel":false}},"executeCommand":{"dynamicRegistration":false}},"#
        let actions = #""codeAction":{"dynamicRegistration":false,"codeActionLiteralSupport":{"codeActionKind":{"valueSet":["quickfix","refactor","source","source.organizeImports"]}},"isPreferredSupport":true,"disabledSupport":true,"dataSupport":true,"resolveSupport":{"properties":["edit","command"]}},"#
        let semantics = #""semanticTokens":{"dynamicRegistration":false,"requests":{"range":true,"full":{"delta":false}},"tokenTypes":["namespace","type","class","enum","interface","struct","typeParameter","parameter","variable","property","enumMember","function","method","macro","keyword","comment","string","number","regexp","operator","decorator"],"tokenModifiers":["readonly"],"formats":["relative"],"overlappingTokenSupport":false,"multilineTokenSupport":false,"augmentsSyntaxTokens":true},"#
        let semanticWorkspace = workspace.replacingOccurrences(of: #""workspace":{"#,
                                                              with: #""workspace":{"semanticTokens":{"refreshSupport":true},"inlayHint":{"refreshSupport":true},"#)
        let inlays = #""inlayHint":{"dynamicRegistration":false,"resolveSupport":{"properties":["tooltip","textEdits","label.tooltip","label.location","label.command"]}},"#
        return Data(json.replacingOccurrences(of: #""textDocument":{"#,
                                              with: semanticWorkspace + #""textDocument":{"# + semantics + actions + inlays).utf8)
    }

    private nonisolated static func jsonString(_ value: String) throws -> String {
        let data = try outgoingJSONEncoder().encode(value)
        return String(decoding: data, as: UTF8.self)
    }

    private func consume() async {
        defer {
            state = .dead
            stopSemanticRequests()
            cancelInboundRequests()
            for continuation in pending.values { continuation.resume(throwing: LSPError.transportClosed) }
            pending.removeAll()
            for continuation in diagnosticsSubscribers.values { continuation.finish() }
            diagnosticsSubscribers.removeAll()
            reportExit(termination: nil)
            lifecycleContinuation.finish()
        }
        for await event in transport.incoming {
            switch event {
            case .frame(let data):
                handle(frame: data)
            case .stderr(let data):
                outputTail.append(data)
            case .exited(let termination):
                reportExit(termination: termination)
                state = .dead
                stopSemanticRequests()
                cancelInboundRequests()
                for (_, cont) in pending {
                    cont.resume(throwing: LSPError.transportClosed)
                }
                pending.removeAll()
                for (_, cont) in diagnosticsSubscribers { cont.finish() }
                diagnosticsSubscribers.removeAll()
            }
        }
    }

    /// Reports the first end of the server process once. Exits the client caused
    /// (`shutdown()`) are not crashes and emit nothing.
    private func reportExit(termination: SpawnedProcess.Termination?) {
        guard !hasExited else { return }
        hasExited = true
        progressTasks.removeAll()
        progressOrder.removeAll()
        guard !isShuttingDown else { return }
        lifecycleContinuation.yield(.exited(ExitDetail(
            termination: termination,
            uptime: startedAt.map { ContinuousClock.now - $0 },
            outputTail: outputTail.finish()
        )))
    }

    public func handle(frame: Data) {
        guard state != .dead else { return }
        // Classify by `(id, method)` rather than blindly trying `LSPResponse`
        // first — server-initiated requests carry both `id` *and* `method`,
        // and `LSPResponse`'s `result`/`error` are optional, so a naive
        // `decode(LSPResponse...)` would happily classify them as responses
        // and (worse) resume any pending continuation whose id collides with
        // the server's request id by nil.
        struct Envelope: Decodable {
            let id: LSPID?
            let method: String?
        }
        let env = (try? JSONDecoder().decode(Envelope.self, from: frame)) ?? Envelope(id: nil, method: nil)

        if env.method == nil, env.id != nil {
            // Pure response.
            guard let id = env.id, let value = try? LSPJSONValue.decode(from: frame) else { return }
            if let cont = pending.removeValue(forKey: id) {
                if let rawError = try? value["error"]?.encodedData(),
                   let err = try? JSONDecoder().decode(LSPResponseError.self, from: rawError) {
                    cont.resume(throwing: LSPError.responseError(err))
                } else {
                    // Keep opaque numbers intact; the general response decoder normalizes them.
                    cont.resume(returning: try? value["result"]?.encodedData())
                }
            }
            return
        }

        guard let method = env.method else { return }

        if env.id == nil {
            // Server-initiated notification.
            guard let value = try? LSPJSONValue.decode(from: frame) else { return }
            if method == "textDocument/publishDiagnostics", let params = value["params"],
               let uri = params["uri"]?.stringValue, case .array(let values) = params["diagnostics"],
               let diagnostics = try? LSPDiagnostic.decodeWire(values) {
                let batch = LSPPublishDiagnosticsParams(uri: uri, diagnostics: diagnostics)
                for (_, cont) in diagnosticsSubscribers { cont.yield(batch) }
            }
            if method == "$/cancelRequest", let value = try? LSPJSONValue.decode(from: frame),
               let rawID = try? value["params"]?["id"]?.encodedData(), let id = try? JSONDecoder().decode(LSPID.self, from: rawID) {
                cancelInboundRequest(id)
            }
            if method == "$/progress", let params = value["params"] {
                handleProgress(params)
            }
            return
        }

        guard let id = env.id else { return }
        if method == "window/workDoneProgress/create" {
            // Tokens are registered lazily on `begin`; the server only needs the ack.
            acknowledge(id)
            return
        }
        if method == "workspace/semanticTokens/refresh" || method == "workspace/inlayHint/refresh" {
            // Acknowledge before waking consumers. Never await highlighting here.
            acknowledge(id)
            let subscribers = method == "workspace/inlayHint/refresh" ? inlaySubscribers : semanticSubscribers
            for subscriber in subscribers.values { subscriber.yield(()) }
            return
        }
        guard inbound[id] == nil else { return }
        let params = (try? LSPJSONValue.decode(from: frame))?["params"] ?? .null
        let handler = serverRequests
        let generation = UUID()
        let task = Task {
            let reply = await handler.handle(method: method, params: params)
            guard self.inbound[id]?.generation == generation else { return }
            self.completeInbound(id: id, reply: reply)
        }
        inbound[id] = InboundRequest(generation: generation, method: method,
                                     commandSession: method == "workspace/applyEdit" ? commandSession : nil, task: task)
    }

    private func cancelInboundRequests() {
        for id in Array(inbound.keys) { cancelInboundRequest(id) }
    }

    private func cancelInboundRequest(_ id: LSPID) {
        guard let request = inbound[id] else { return }
        request.task.cancel()
        completeInbound(id: id, reply: request.method == "workspace/applyEdit"
            ? .init(result: LSPApplyEditResult.cancelled.wireValue)
            : .init(error: .init(code: -32800, message: "Request cancelled")))
    }

    private func completeInbound(id: LSPID, reply: LSPServerRequests.Reply) {
        guard let request = inbound.removeValue(forKey: id) else { return }
        if request.commandSession != nil, request.commandSession == commandSession,
           reply.result?["applied"] == .bool(false) {
            commandEditFailure = reply.result?["failureReason"]?.stringValue ?? "Workspace edit was not applied."
        }
        if let error = reply.error {
            try? sendErrorResponse(id: id, code: error.code, message: error.message)
        } else {
            let idValue: LSPJSONValue
            switch id { case .int(let value): idValue = .number(String(value))
            case .string(let value): idValue = .string(value) }
            if let data = try? LSPJSONValue.object(["jsonrpc": .string("2.0"), "id": idValue, "result": reply.result ?? .null]).encodedData() {
                try? send(data)
            }
        }
    }

    private func acknowledge(_ id: LSPID) {
        let idValue: LSPJSONValue
        switch id {
        case .int(let number): idValue = .number(String(number))
        case .string(let string): idValue = .string(string)
        }
        if let reply = try? LSPJSONValue.object(["jsonrpc": .string("2.0"), "id": idValue, "result": .null]).encodedData() {
            try? send(reply)
        }
    }

    private func handleProgress(_ params: LSPJSONValue) {
        guard let token = Self.progressToken(params["token"]),
              let value = params["value"],
              let kind = value["kind"]?.stringValue
        else { return }
        switch kind {
        case "begin":
            guard let title = value["title"]?.stringValue else { return }
            progressOrder.removeAll { $0 == token }
            progressOrder.append(token)
            progressTasks[token] = ProgressTask(
                token: token,
                title: title,
                message: value["message"]?.stringValue,
                percentage: Self.progressPercentage(value["percentage"])
            )
        case "report":
            guard var task = progressTasks[token] else { return }
            if let message = value["message"]?.stringValue { task.message = message }
            if let percentage = Self.progressPercentage(value["percentage"]) { task.percentage = percentage }
            progressTasks[token] = task
        case "end":
            guard progressTasks.removeValue(forKey: token) != nil else { return }
            progressOrder.removeAll { $0 == token }
        default:
            return
        }
        scheduleProgressSnapshot()
    }

    private func scheduleProgressSnapshot() {
        guard progressCoalescing > .zero else {
            emitProgressSnapshot()
            return
        }
        guard !progressFlushPending else { return }
        progressFlushPending = true
        let delay = progressCoalescing
        Task {
            try? await Task.sleep(for: delay)
            self.emitProgressSnapshot()
        }
    }

    private func emitProgressSnapshot() {
        progressFlushPending = false
        guard !hasExited else { return }
        lifecycleContinuation.yield(.progress(progressOrder.compactMap { progressTasks[$0] }))
    }

    private static func progressToken(_ value: LSPJSONValue?) -> String? {
        switch value {
        case .string(let token)?: return token
        case .number(let token)?: return token
        default: return nil
        }
    }

    private static func progressPercentage(_ value: LSPJSONValue?) -> Int? {
        guard case .number(let raw)? = value, let number = Double(raw), number.isFinite else { return nil }
        return Int(min(max(number.rounded(), 0), 100))
    }

    private func sendErrorResponse(id: LSPID, code: Int, message: String) throws {
        let idValue: Any
        switch id {
        case .int(let i):    idValue = i
        case .string(let s): idValue = s
        }
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": idValue,
            "error": ["code": code, "message": message] as [String: Any]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [])
        try send(data)
    }
}

public enum LSPError: Error, Sendable {
    case invalidPayload
    case commandAlreadyRunning
    case transportClosed
    case responseError(LSPResponseError)
    case requestTimedOut
    case unsupportedPositionEncoding(String)
}
