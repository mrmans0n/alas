import Foundation
import Synchronization
import Testing
import AlasCore

struct PeerPortForwardTests {
    /// Nil is a stale or stopped run; `0.0.0.0` would reach the listener but
    /// isn't a loopback endpoint.
    @Test(arguments: [nil, "0.0.0.0"])
    func aStaleOrStoppedRunIsRefusedWithoutDialling(endpointHost: String?) async throws {
        let server = try await EchoServer.start()
        defer { server.stop() }
        let events = EventLog()
        let port = server.port
        let host = PeerPortForwardHost(resolve: { _ in endpointHost.map { ($0, port) } }, send: { events.append($1) })
        let stream = UUID()

        host.receive(.open(stream: stream, runID: "stale"), from: UUID())

        try await eventually { events.all.contains(.refused(stream: stream, message: PeerPortForwardHost.notRunningMessage)) }
        #expect(server.accepted == 0)
    }

    /// `localhost` is dialled as declared and reaches the IPv4 listener.
    @Test(arguments: ["127.0.0.1", "localhost"])
    func aPeerExceedingItsWindowLosesTheStream(endpointHost: String) async throws {
        let server = try await EchoServer.start()
        defer { server.stop() }
        let events = EventLog()
        let port = server.port
        let host = PeerPortForwardHost(resolve: { _ in (endpointHost, port) }, send: { events.append($1) })
        let connection = UUID()
        let stream = UUID()

        host.receive(.open(stream: stream, runID: "run"), from: connection)
        try await eventually { events.all.contains(.opened(stream: stream)) }

        // The Mac sends back to back and ignores credit. Chunks queue faster
        // than the host's writes complete, so its unwritten bytes pass the
        // window. Should writes keep up, the host stops reading the echo once
        // the Mac's window is spent, the echo server stops reading, and the
        // writes stall until they don't.
        let chunk = Data(repeating: 7, count: PeerPortForwardLimits().maxChunk)
        for _ in 0..<4096 where !events.all.contains(.closed(stream: stream)) {
            host.receive(.data(stream: stream, bytes: chunk), from: connection)
            await Task.yield()
        }
        try await eventually { events.all.contains(.closed(stream: stream)) }
    }

    @Test func anOversizedCreditIsClampedNotOverflowed() async throws {
        let server = try await EchoServer.start()
        defer { server.stop() }
        let events = EventLog()
        let port = server.port
        let host = PeerPortForwardHost(resolve: { _ in ("127.0.0.1", port) }, send: { events.append($1) })
        let connection = UUID()
        let stream = UUID()

        host.receive(.open(stream: stream, runID: "run"), from: connection)
        try await eventually { events.all.contains(.opened(stream: stream)) }
        host.receive(.credit(stream: stream, bytes: .max), from: connection)
        host.receive(.data(stream: stream, bytes: Data("ping".utf8)), from: connection)
        try await eventually { events.received == Data("ping".utf8) }
    }

    @Test func moreThanAWindowEchoesBackInOrderWhileCreditIsReturned() async throws {
        let server = try await EchoServer.start()
        defer { server.stop() }
        let events = EventLog()
        let port = server.port
        let hostBox = Mutex<PeerPortForwardHost?>(nil)
        let uncredited = Mutex(0)
        let connection = UUID()
        let stream = UUID()
        let limits = PeerPortForwardLimits()
        let host = PeerPortForwardHost(resolve: { _ in ("127.0.0.1", port) }, send: { _, event in
            events.append(event)
            // Credit only once the whole window is spent, so the host must
            // pause its reads and resume them on credit.
            guard case .data(_, let bytes) = event else { return }
            let credit = uncredited.withLock { pending -> Int in
                pending += bytes.count
                guard pending >= limits.window else { return 0 }
                defer { pending = 0 }
                return pending
            }
            if credit > 0 {
                hostBox.withLock { $0 }?.receive(.credit(stream: stream, bytes: credit), from: connection)
            }
        })
        hostBox.withLock { $0 = host }
        let payload = Data((0..<(4 * limits.window)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 9) })

        host.receive(.open(stream: stream, runID: "run"), from: connection)
        try await eventually { events.all.contains(.opened(stream: stream)) }
        var offset = 0
        while offset < payload.count {
            let chunk = payload[offset..<min(offset + limits.maxChunk, payload.count)]
            let end = offset + chunk.count
            try await eventually { end - events.credited <= limits.window }
            host.receive(.data(stream: stream, bytes: Data(chunk)), from: connection)
            offset += chunk.count
        }
        try await eventually { events.received.count >= payload.count }
        #expect(events.received == payload)
        #expect(!events.all.contains(.closed(stream: stream)))
    }

    /// `localhost` listens on both loopbacks; a browser may try `::1` first.
    @Test(arguments: [("127.0.0.1", "127.0.0.1"), ("[::1]", "::1"), ("localhost", "127.0.0.1"), ("localhost", "::1")])
    func aForwardedConnectionRelaysBothWaysAndEndsWithTheRun(endpointHost: String, clientHost: String) async throws {
        let server = try await EchoServer.start()
        defer { server.stop() }
        let serverPort = server.port
        let running = Mutex(true)
        let connection = UUID()
        let forwarderBox = Mutex<PeerPortForwarder?>(nil)
        let host = PeerPortForwardHost(
            resolve: { _ in running.withLock { $0 } ? ("127.0.0.1", serverPort) : nil },
            send: { _, event in forwarderBox.withLock { $0 }?.receive(event) }
        )
        // Let the forwarder bind its own port. A port released by a separate
        // listener can be taken by another parallel test before this bind.
        let endpoint = try #require(URL(string: "http://\(endpointHost):0/app?x=1"))
        let forwarder = PeerPortForwarder(runID: "run", endpoint: endpoint) { host.receive($0, from: connection) }
        forwarderBox.withLock { $0 = forwarder }
        defer { forwarder.stop() }

        let url = try await forwarder.start()
        let endpointPort = try #require(url.port)
        #expect(endpointPort > 0)
        var expected = try #require(URLComponents(url: endpoint, resolvingAgainstBaseURL: false))
        expected.port = endpointPort
        #expect(url == expected.url)

        // The endpoint's port is now taken, so another forward binds elsewhere.
        let other = PeerPortForwarder(runID: "run", endpoint: url) { _ in }
        defer { other.stop() }
        let otherURL = try await other.start()
        expected.port = otherURL.port
        #expect(otherURL.port != endpointPort)
        #expect(otherURL == expected.url)

        let client = try await TestClient.connect(host: clientHost, port: endpointPort)
        let payload = Data((0..<(4 * PeerPortForwardLimits().window)).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ $0 >> 11) })
        client.send(payload)
        try await eventually { client.received.bytes.count >= payload.count }
        #expect(client.received.bytes == payload)

        running.withLock { $0 = false }
        host.runEnded("run")
        try await eventually { client.received.ended }
        #expect(client.received.bytes == payload)
        // The host refuses the next connection, which stops the forward.
        let late = try await TestClient.connect(host: clientHost, port: endpointPort)
        try await eventually { late.received.ended }
        try await eventually { (try? await TestClient.connect(host: clientHost, port: endpointPort)) == nil }
    }

    @Test(arguments: [true, false])
    func anEndpointWithItsSchemesDefaultPortIsForwarded(preferEndpointPort: Bool) async throws {
        let server = try await EchoServer.start()
        defer { server.stop() }
        let serverPort = server.port
        let forwarderBox = Mutex<PeerPortForwarder?>(nil)
        let host = PeerPortForwardHost(
            resolve: { _ in ("127.0.0.1", serverPort) },
            send: { _, event in forwarderBox.withLock { $0 }?.receive(event) }
        )
        let endpoint = try #require(URL(string: "http://127.0.0.1/app"))
        let connection = UUID()
        let forwarder = PeerPortForwarder(runID: "run", endpoint: endpoint) { host.receive($0, from: connection) }
        forwarderBox.withLock { $0 = forwarder }
        defer { forwarder.stop() }

        let url = try await forwarder.start(preferEndpointPort: preferEndpointPort)
        if !preferEndpointPort { #expect(url.port != nil && url.port != 80) }
        let client = try await TestClient.connect(host: "127.0.0.1", port: url.port ?? 80)
        client.send(Data("ping".utf8))
        try await eventually { client.received.bytes == Data("ping".utf8) }
    }

    /// The app hands every forward of a peer each event, so a refusal of
    /// another forward's stream must neither stop nor reach this one.
    @Test func onlyItsOwnStreamsRefusalReachesAForwarder() async throws {
        let busy = try await EchoServer.start()
        defer { busy.stop() }
        let opened = Mutex<[UUID]>([])
        let refusals = Mutex<[String]>([])
        let endpoint = try #require(URL(string: "http://127.0.0.1:\(busy.port)"))
        let forwarder = PeerPortForwarder(runID: "run", endpoint: endpoint, onRefused: { message in
            refusals.withLock { $0.append(message) }
        }) { request in
            if case .open(let stream, _) = request { opened.withLock { $0.append(stream) } }
        }
        defer { forwarder.stop() }
        let port = try #require(try await forwarder.start().port)

        forwarder.receive(.refused(stream: UUID(), message: PeerPortForwardHost.notRunningMessage))
        let client = try await TestClient.connect(host: "127.0.0.1", port: port)
        try await eventually { opened.withLock { $0.count } == 1 }
        #expect(refusals.withLock { $0 }.isEmpty)

        let stream = try #require(opened.withLock { $0.first })
        forwarder.receive(.refused(stream: stream, message: "Nope."))
        try await eventually { refusals.withLock { $0 } == ["Nope."] }
        withExtendedLifetime(client) {}
    }

    /// A host built on the run store ends a run's streams once the run finishes.
    @MainActor
    @Test func aForwardEndsWhenItsRunFinishes() async throws {
        let server = try await EchoServer.start()
        defer { server.stop() }
        let core = AlasCoreContext(projects: ProjectsManager(persistedProjects: []), runHistoryStore: nil, attentionStore: .scratch())
        core.runRecords.begin(RunRecord(
            id: "run", scriptKey: "dev", scriptName: "dev", worktreeID: "w", branch: "main",
            target: RunExecutionTarget(host: nil, workingDirectory: "/w"),
            endpoint: URL(string: "http://127.0.0.1:\(server.port)"), status: .starting, startedAt: .now))
        core.runRecords.markRunning(runID: "run", sessionID: nil)
        let host = PeerPortForwardHost(core: core)
        let events = EventLog()
        let connection = UUID()
        let stream = UUID()
        host.connect(connection) { events.append($0) }

        host.receive(.open(stream: stream, runID: "run"), from: connection)
        try await eventually { events.all.contains(.opened(stream: stream)) }
        core.runRecords.finish(runID: "run", outcome: .succeeded, at: .now)

        try await eventually { events.all.contains(.closed(stream: stream)) }
    }

    @Test func bytesSentJustBeforeCloseStillReachTheRun() async throws {
        let server = try await EchoServer.start()
        defer { server.stop() }
        let events = EventLog()
        let port = server.port
        let host = PeerPortForwardHost(resolve: { _ in ("127.0.0.1", port) }, send: { events.append($1) })
        let connection = UUID()
        let stream = UUID()
        let chunk = Data(repeating: 1, count: PeerPortForwardLimits().maxChunk)

        host.receive(.open(stream: stream, runID: "run"), from: connection)
        try await eventually { events.all.contains(.opened(stream: stream)) }
        host.receive(.data(stream: stream, bytes: chunk), from: connection)
        host.receive(.close(stream: stream), from: connection)

        try await eventually { server.received == chunk.count }
    }

    @Test(arguments: [
        ("http://localhost:3000", true),
        ("http://127.0.0.1:5173/x", true),
        ("http://[::1]:8080", true),
        ("http://dev.example:3000", false),
        ("http://0.0.0.0:3000", false),
    ])
    func loopbackEndpointsAreRecognised(url: String, isLoopback: Bool) throws {
        #expect(PeerPortForwardEndpoint.isLoopback(try #require(URL(string: url))) == isLoopback)
    }

    /// The host forwards only its own current running run's loopback port.
    @Test(arguments: [
        ("http://localhost:3000", nil, true, true, "localhost:3000"),
        ("https://127.0.0.1", nil, true, true, "127.0.0.1:443"),
        ("http://[::1]", nil, true, true, "::1:80"),
        ("http://dev.example:3000", nil, true, true, nil),
        ("http://localhost:3000", "box", true, true, nil),
        ("http://localhost:3000", nil, false, true, nil),
        ("http://localhost:3000", nil, true, false, nil),
    ] as [(String, String?, Bool, Bool, String?)])
    func aForwardTargetsOnlyTheCurrentRunningLocalLoopbackEndpoint(
        endpoint: String, sshHost: String?, running: Bool, current: Bool, expected: String?
    ) throws {
        func record(_ id: String) throws -> RunRecord {
            RunRecord(
                id: id, scriptKey: "dev", scriptName: "dev", worktreeID: "w", branch: "main",
                target: RunExecutionTarget(host: sshHost, workingDirectory: "/w"),
                endpoint: try #require(URL(string: endpoint)), status: .starting, startedAt: .now)
        }
        var store = RunRecordStore()
        store.begin(try record("run"))
        if running { store.markRunning(runID: "run", sessionID: nil) }
        if !current { store.begin(try record("restarted")) }
        let target = store.peerForwardTarget(runID: "run")
        #expect(target.map { "\($0.host):\($0.port)" } == expected)
    }
}

private final class EventLog: Sendable {
    private let events = Mutex<[PeerPortForwardEvent]>([])
    var all: [PeerPortForwardEvent] { events.withLock { $0 } }
    func append(_ event: PeerPortForwardEvent) { events.withLock { $0.append(event) } }
    /// Bytes the host relayed from the run, in order.
    var received: Data {
        all.reduce(into: Data()) { if case .data(_, let bytes) = $1 { $0.append(bytes) } }
    }
    /// Bytes the host acknowledged writing.
    var credited: Int {
        all.reduce(0) { if case .credit(_, let bytes) = $1 { $0 + bytes } else { $0 } }
    }
}

/// A TCP echo server, on loopback unless told otherwise, that reads only once its previous echo was
/// written, so it stops reading when its peer stops reading.
final class EchoServer: Sendable {
    private let listener: any TCPListener
    private let acceptedCount = Mutex(0)
    private let receivedCount = Mutex(0)
    private let boundPort = Mutex(0)
    private let queue = DispatchQueue(label: "PeerPortForwardTests.echo")

    var accepted: Int { acceptedCount.withLock { $0 } }
    /// Bytes read from every connection.
    var received: Int { receivedCount.withLock { $0 } }
    var port: Int { boundPort.withLock { $0 } }

    private init(host: TCPHost) throws {
        listener = try TCP.listener(host: host, port: 0)
    }

    /// Throws a `SocketStepError` naming `host` if the listener can't bind.
    static func start(host: TCPHost = .loopbackV4) async throws -> EchoServer {
        let step = "echo server listen on \(host)"
        let server = try SocketStepError.labeling(step) { try EchoServer(host: host) }
        let failure = Mutex<(any Error)?>(nil)
        server.listener.start(queue: server.queue, onState: { [weak server] state in
            switch state {
            case .ready(let port): server?.boundPort.withLock { $0 = Int(port) }
            case .failed(let error): failure.withLock { $0 = $0 ?? error }
            case .cancelled: break
            }
        }, onConnection: { [weak server] connection in
            guard let server else { return connection.cancel() }
            server.acceptedCount.withLock { $0 += 1 }
            connection.start(queue: server.queue) { _ in }
            server.echo(connection)
        })
        try await eventually { server.port != 0 || failure.withLock { $0 } != nil }
        if server.port == 0, let error = failure.withLock({ $0 }) {
            server.stop()
            throw SocketStepError(step: step, underlying: error)
        }
        return server
    }

    func stop() { listener.cancel() }

    private func echo(_ connection: any TCPStream) {
        connection.receive(maximumLength: 64 * 1024) { [self] data, isComplete, error in
            receivedCount.withLock { $0 += data?.count ?? 0 }
            guard error == nil, !isComplete, let data else { return connection.cancel() }
            connection.send(data) { [self] error in
                guard error == nil else { return connection.cancel() }
                echo(connection)
            }
        }
    }
}

/// A socket fixture's failure, naming the step and endpoint. The error alone,
/// such as `EADDRINUSE`, doesn't say whether a listener or a connection failed.
struct SocketStepError: Error, CustomStringConvertible {
    let step: String
    let underlying: any Error

    var description: String { "\(step) failed: \(underlying)" }

    static func labeling<T>(_ step: String, _ body: () throws -> T) throws -> T {
        do { return try body() } catch { throw SocketStepError(step: step, underlying: error) }
    }

    static func labeling<T>(_ step: String, _ body: () async throws -> T) async throws -> T {
        do { return try await body() } catch { throw SocketStepError(step: step, underlying: error) }
    }
}

/// A loopback TCP client.
final class TestClient: Sendable {
    private let connection: any TCPStream
    private let state = Mutex((bytes: Data(), ended: false, finished: false))

    private init(_ connection: any TCPStream) { self.connection = connection }

    deinit { connection.cancel() }

    /// Throws unless the connection becomes ready.
    static func connect(host: String, port: Int, sending initialData: Data? = nil) async throws -> TestClient {
        let connection = TCP.connect(host: host, port: try #require(UInt16(exactly: port)))
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let pending = Mutex<CheckedContinuation<Void, Error>?>(continuation)
            connection.start(queue: DispatchQueue(label: "PeerPortForwardTests.client")) { state in
                switch state {
                case .ready:
                    guard let ready = pending.withLock({ $0.take() }) else { return }
                    guard let initialData else { return ready.resume() }
                    // Send protocol headers on the network queue. A busy test
                    // executor must not leave an accepted connection idle.
                    connection.send(initialData) { _ in }
                    ready.resume()
                case .failed(let error):
                    connection.cancel()
                    pending.withLock { $0.take() }?.resume(throwing: SocketStepError(step: "connect to \(host):\(port)", underlying: error))
                case .cancelled:
                    pending.withLock { $0.take() }?.resume(throwing: CancellationError())
                }
            }
        }
        let client = TestClient(connection)
        client.readUntilEnd()
        return client
    }

    func send(_ data: Data) {
        connection.send(data) { _ in }
    }

    /// Bytes read so far, EOF, and whether receiving finished with EOF or an error.
    var received: (bytes: Data, ended: Bool, finished: Bool) { state.withLock { $0 } }

    private func readUntilEnd() {
        connection.receive(maximumLength: 64 * 1024) { [self] data, isComplete, error in
            state.withLock {
                $0.bytes.append(data ?? Data())
                $0.ended = isComplete
                $0.finished = isComplete || error != nil
            }
            if !isComplete, error == nil { readUntilEnd() }
        }
    }
}
