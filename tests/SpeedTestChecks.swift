import Foundation

/// Answers the manager's own requests, which name Cloudflare, without the network.
final class Offline: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var refused: Set<String> = [], pings = true
    private let lock = NSLock()
    private var stopped = false
    private var isStopped: Bool { lock.withLock { stopped } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { lock.withLock { stopped = true } }

    override func startLoading() {
        let url = request.url!, ping = url.query == "bytes=0"
        guard !ping || Self.pings else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let status = !ping && Self.refused.contains(url.path) ? 403 : 200
        DispatchQueue.global().async { [self] in
            usleep(20_000)
            guard !isStopped else { return }
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            for _ in 0..<(ping ? 0 : 10) {
                usleep(50_000)
                guard !isStopped else { return }
                client?.urlProtocol(self, didLoad: Data(count: 100_000))
            }
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}

extension URLSessionConfiguration {
    /// Swapped in for `ephemeral`.
    @objc dynamic class func offline() -> URLSessionConfiguration {
        let configuration = offline()
        configuration.protocolClasses = [Offline.self]
        return configuration
    }
}

/// A transfer the server refused is no measurement. The server is one of this check's own, on 127.0.0.1.
@main
struct SpeedTestChecks {
    /// Answers one request with `status`: at once for an upload, a slow body for a download.
    static func serve(status: Int, chunks: Int = 0) -> URL {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                precondition(bind(listener, $0, length) == 0 && listen(listener, 1) == 0 && getsockname(listener, $0, &length) == 0)
            }
        }
        Thread.detachNewThread {
            let connection = accept(listener, nil, nil)
            close(listener)
            var noSignal: Int32 = 1
            setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
            var request = Data()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            var expected: Int?
            while expected.map({ request.count < $0 }) ?? true {
                let count = read(connection, &buffer, buffer.count)
                guard count > 0 else { break }
                request.append(contentsOf: buffer[..<count])
                if expected == nil, let end = request.range(of: Data("\r\n\r\n".utf8)) {
                    let head = String(decoding: request[..<end.lowerBound], as: UTF8.self).lowercased()
                    let body = head.components(separatedBy: "content-length: ").dropFirst().first
                        .flatMap { Int($0.prefix { $0.isNumber }) } ?? 0
                    expected = end.upperBound + body
                }
            }
            let chunk = [UInt8](repeating: 0, count: 20_000)
            let head = "HTTP/1.1 \(status) Status\r\nContent-Length: \(chunks * chunk.count)\r\nConnection: close\r\n\r\n"
            _ = Array(head.utf8).withUnsafeBytes { write(connection, $0.baseAddress, $0.count) }
            for _ in 0..<chunks {
                guard write(connection, chunk, chunk.count) > 0 else { break }
                usleep(100_000)
            }
            close(connection)
        }
        return URL(string: "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))/")!
    }

    static func upload(status: Int) async -> Double? {
        var request = URLRequest(url: serve(status: status))
        request.httpMethod = "POST"
        return await SpeedProbe { _ in }.run(request: request, body: Data(count: 200_000), cap: 30, endsAtCompletion: true)
    }

    static func download(status: Int, chunks: Int = 12, cap: TimeInterval = 30) async -> Double? {
        await SpeedProbe { _ in }.run(request: URLRequest(url: serve(status: status, chunks: chunks)), body: nil, cap: cap)
    }

    static func budgets() {
        precondition(SpeedTestBudget.pick(hotspot: false, expensive: false) == .full)
        let metered = SpeedTestBudget.pick(hotspot: true, expensive: false)
        precondition(metered == .metered && SpeedTestBudget.pick(hotspot: false, expensive: true) == .metered)

        let most = metered.downloadBytes + SpeedTestBudget.uploadProbeBytes + metered.uploadBytes(probedMbps: 10_000)
        precondition(most < 40_000_000, "a test on a hotspot may take \(most) bytes")
        precondition(metered.uploadBytes(probedMbps: 0.1) == SpeedTestBudget.uploadProbeBytes)
        precondition(SpeedTestBudget.full.uploadBytes(probedMbps: 40) == 30_000_000)
    }

    /// A cancelled test leaves nothing behind, and one that measured half says which half failed.
    @MainActor static func outcomes() async {
        URLProtocol.registerClass(Offline.self)
        method_exchangeImplementations(class_getClassMethod(URLSessionConfiguration.self, #selector(getter: URLSessionConfiguration.ephemeral))!,
                                       class_getClassMethod(URLSessionConfiguration.self, #selector(URLSessionConfiguration.offline))!)
        let manager = SpeedTestManager.shared
        func reach(_ phase: SpeedTestPhase) async {
            for _ in 0..<1000 where manager.phase != phase { try? await Task.sleep(for: .milliseconds(10)) }
            precondition(manager.phase == phase, "\(manager.phase), not \(phase)")
        }
        func isBlank() -> Bool {
            manager.phase == .idle && manager.latencyMs == nil && manager.downloadMbps == nil && manager.uploadMbps == nil
                && manager.finishedAt == nil && manager.errorMessage == nil
        }
        for phase in [SpeedTestPhase.ping, .download, .upload] {
            manager.start()
            await reach(phase)
            manager.cancel()
            precondition(isBlank(), "cancelled in \(phase)")
            // The transfer it was in ends after the cancel.
            try? await Task.sleep(for: .milliseconds(200))
            precondition(isBlank(), "written to after the cancel in \(phase)")
        }

        for (refused, message) in [([], nil), (["/__up"], "업로드 측정 실패"), (["/__down"], "다운로드 측정 실패"),
                                   (["/__down", "/__up"], "측정 실패")] as [(Set<String>, String?)] {
            Offline.refused = refused
            manager.cancel()
            manager.start()
            await reach(message == nil ? .finished : .failed)
            precondition(manager.errorMessage == message && (manager.finishedAt == nil) == (message != nil), "\(refused): \(manager.errorMessage ?? "")")
            precondition((manager.downloadMbps == nil) == refused.contains("/__down") && (manager.uploadMbps == nil) == refused.contains("/__up"))
        }
        Offline.pings = false
        manager.cancel()
        manager.start()
        await reach(.failed)
        precondition(manager.latencyMs == nil && manager.errorMessage == "연결 없음", "\(manager.errorMessage ?? "")")
    }

    static func main() async {
        budgets()
        let taken = await upload(status: 200)
        precondition(taken ?? 0 > 0, "An upload the server took")
        for status in [403, 429, 500] {
            let refused = await upload(status: status)
            precondition(refused == nil, "\(status) gave \(refused ?? 0)")
        }
        let whole = await download(status: 200)
        precondition(whole ?? 0 > 0)
        let cut = await download(status: 200, chunks: 100, cap: 3)
        precondition(cut ?? 0 > 0, "The time cap is a download's normal end")
        let short = await download(status: 200, chunks: 2)
        precondition(short ?? 0 > 0, "A whole body counts however fast it came")
        let cutShort = await download(status: 200, chunks: 100, cap: 0.25)
        precondition(cutShort == nil, "A moment of a longer one is no measurement")
        let refused = await download(status: 403)
        precondition(refused == nil)
        await outcomes()
        print("SpeedTestChecks passed")
    }
}
