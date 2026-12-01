import Foundation
import Testing
@testable import AlasRemoteKit
import AlasFoundation

@Suite struct RemoteBoundedFetchTests {
    /// A caller cancelled as the fetch starts makes the delegate report the
    /// cancelled task before `run()` waits for it. That result must still end
    /// the fetch: the server here never answers, so a dropped result waits
    /// out the five-minute request timeout, well past the time limit.
    @Test(.timeLimit(.minutes(5)))
    func aResultBeforeTheFetchWaitsStillEndsIt() async throws {
        let server = try SilentServer()
        defer { server.close() }
        let request = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)/")!, timeoutInterval: 300)
        let fetch = BoundedDataTask(request: request, maxBytes: 16)
        fetch.urlSession(.shared, task: URLSession.shared.dataTask(with: request), didCompleteWithError: URLError(.cancelled))
        await #expect(throws: URLError(.cancelled)) { try await fetch.run() }
    }

    /// Linux's URLSession aborted the process when one fetch's session was
    /// torn down as the next one started, as a host's self-update fetches.
    @Test(.timeLimit(.minutes(5)))
    func fetchesBackToBackAllFinish() async throws {
        let server = try SilentServer()
        defer { server.close() }
        server.answerEach(with: "ok")
        let request = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)/")!, timeoutInterval: 60)
        for _ in 0 ..< 20 {
            let (data, response) = try await boundedFetch(request, maxBytes: 16)
            #expect(response.statusCode == 200)
            #expect(data == Data("ok".utf8))
        }
    }
}

/// Accepts connections into its backlog and never answers, unless told to.
private struct SilentServer {
    let fd: Int32
    let port: UInt16

    init() throws {
        let fd = socket(AF_INET, streamSocketType, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && listen(fd, 8) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        guard bound else { throw POSIXError(.EADDRNOTAVAIL) }
        self.fd = fd
        port = UInt16(bigEndian: address.sin_port)
    }

    /// Answers each connection with `body`, until closed.
    func answerEach(with body: String) {
        let fd = fd
        let reply = Array("HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)".utf8)
        Thread.detachNewThread {
            while case let client = accept(fd, nil, nil), client >= 0 {
                var buffer = [UInt8](repeating: 0, count: 4096)
                _ = read(client, &buffer, buffer.count)
                _ = reply.withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
                _ = Foundation.close(client)
            }
        }
    }

    func close() {
        _ = Foundation.close(fd)
    }
}
