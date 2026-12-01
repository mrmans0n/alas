import Foundation

/// Reads an HTTP response as a bounded byte stream rather than buffering it
/// in full via `URLSession.data(for:)`, which has no byte limit of its own.
/// Used wherever the origin being dialed is attacker-controlled — it
/// travels with a peer's own advertisement, or is one this Mac already
/// stored and dials automatically — since a malicious or compromised
/// endpoint could otherwise make an automatic request consume unbounded
/// memory, or stay occupied indefinitely on a connection that just keeps a
/// trickle of bytes coming.
///
/// The byte cap alone does not bound elapsed time: `timeoutInterval` resets
/// on every chunk received, so an endpoint that sends one byte just inside
/// each interval can keep this running for hours before ever reaching
/// `maxBytes`. `request.timeoutInterval` is therefore raced as an absolute
/// deadline for the whole read, not just relied on as URLSession's own
/// per-chunk timeout — every caller already sets it to the total budget it
/// wants this call to take.
///
/// On Linux `session` is not used: every fetch runs on `BoundedFetchSession`.
public func boundedFetch(_ request: URLRequest, session: URLSession = .shared, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
    try await withThrowingTaskGroup(of: (Data, HTTPURLResponse).self) { group in
        group.addTask {
            #if canImport(FoundationNetworking)
            return try await BoundedDataTask(request: request, maxBytes: maxBytes).run()
            #else
            let (stream, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            var data = Data()
            for try await byte in stream {
                data.append(byte)
                if data.count > maxBytes { throw URLError(.dataLengthExceedsMaximum) }
            }
            return (data, http)
            #endif
        }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(request.timeoutInterval * 1_000_000_000))
            throw URLError(.timedOut)
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}

/// The one session every `BoundedDataTask` runs on, routing each task's
/// callbacks to its fetch. Linux's URLSession aborts the process when one
/// session is torn down while another starts a task (its `_MultiHandle`
/// outlives its deinit), so a session per fetch crashed a host that fetched
/// twice in a row, as its self-update does. This one lives for the process.
/// Ephemeral and cookieless: the origins fetched are not trusted.
final class BoundedFetchSession: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = BoundedFetchSession()
    private let lock = NSLock()
    private var fetches: [Int: BoundedDataTask] = [:]
    private(set) lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    func dataTask(with request: URLRequest, for fetch: BoundedDataTask) -> URLSessionDataTask {
        let task = lock.withLock {
            let task = session.dataTask(with: request)
            fetches[task.taskIdentifier] = fetch
            return task
        }
        return task
    }

    func remove(_ task: URLSessionTask) {
        lock.withLock { fetches[task.taskIdentifier] = nil }
    }

    private func fetch(for task: URLSessionTask) -> BoundedDataTask? {
        lock.withLock { fetches[task.taskIdentifier] }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        fetch(for: dataTask)?.urlSession(session, dataTask: dataTask, didReceive: chunk)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        fetch(for: task)?.urlSession(session, task: task, didCompleteWithError: error)
        remove(task)
    }
}

/// Linux's URLSession has no `bytes(for:)`; a delegate sees each chunk as it
/// arrives instead and cancels the task once the cap is passed. Built on
/// every platform so its tests run everywhere; only Linux uses it.
final class BoundedDataTask: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let request: URLRequest
    private let maxBytes: Int
    private let lock = NSLock()
    private var data = Data()
    private var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
    /// A result that arrived before `run()` installed its continuation (the
    /// caller was cancelled as it started), kept so that `run()` still returns.
    private var early: Result<(Data, HTTPURLResponse), Error>?

    init(request: URLRequest, maxBytes: Int) {
        self.request = request
        self.maxBytes = maxBytes
    }

    func run() async throws -> (Data, HTTPURLResponse) {
        let task = BoundedFetchSession.shared.dataTask(with: request, for: self)
        defer { BoundedFetchSession.shared.remove(task) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let pending = lock.withLock {
                    if self.early == nil { self.continuation = continuation }
                    return self.early
                }
                if let pending {
                    continuation.resume(with: pending)
                } else if Task.isCancelled {
                    finish(.failure(CancellationError()))
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        let over = lock.withLock {
            data.append(chunk)
            return data.count > maxBytes
        }
        if over {
            finish(.failure(URLError(.dataLengthExceedsMaximum)))
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finish(.failure(error))
        } else if let http = task.response as? HTTPURLResponse {
            finish(.success((lock.withLock { data }, http)))
        } else {
            finish(.failure(URLError(.badServerResponse)))
        }
    }

    private func finish(_ result: Result<(Data, HTTPURLResponse), Error>) {
        let continuation = lock.withLock {
            defer { self.continuation = nil }
            if self.continuation == nil, self.early == nil { self.early = result }
            return self.continuation
        }
        continuation?.resume(with: result)
    }
}
