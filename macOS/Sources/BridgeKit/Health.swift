import Foundation
import Network
import Security

public enum HealthMode: String, Codable, CaseIterable, Sendable {
    case http, tcp, jsonOk
}

public enum HealthResult: Equatable, Sendable {
    case healthy
    case warning(String)
    case offline
}

public struct DiscoveredService: Equatable, Sendable {
    public let host: String
    public let port: Int
    public let scheme: String
    public let process: String
    public let health: HealthResult
}

public enum ServiceProbe {
    public static func check(url: URL, mode: HealthMode) async -> HealthResult {
        guard let endpoint = LoopbackEndpoint(url) else { return .warning("只支持本机回环地址") }
        if mode == .tcp {
            return await TCPCheck(endpoint).connect() ? .healthy : .offline
        }
        return await web(endpoint, mode: mode, discovery: false, timeout: 2) ?? .offline
    }

    // nil means there was no HTTP response. Only discovery may accept an
    // unverified certificate, for a single HEAD / without any credentials.
    static func web(_ endpoint: LoopbackEndpoint, mode: HealthMode, discovery: Bool,
                    timeout: TimeInterval) async -> HealthResult? {
        guard !Task.isCancelled, timeout > 0,
              !discovery || (mode == .http && endpoint.url.path == "/" && endpoint.url.query == nil)
        else { return nil }

        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable as String: false,
            kCFNetworkProxiesHTTPSEnable as String: false,
            kCFNetworkProxiesSOCKSEnable as String: false,
            kCFNetworkProxiesProxyAutoConfigEnable as String: false,
            kCFNetworkProxiesProxyAutoDiscoveryEnable as String: false
        ]
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        let delegate = ProbeDelegate(discovery: discovery)
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: endpoint.url)
        request.httpMethod = mode == .jsonOk ? "GET" : "HEAD"
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        do {
            let (stream, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { return nil }
            if delegate.untrusted { return .warning("HTTPS 证书未通过验证") }
            let status = http.statusCode
            if mode == .http {
                return (200...499).contains(status) ? .healthy : .warning("HTTP \(status)")
            }
            guard (200...299).contains(status) else { return .warning("HTTP \(status)") }
            var body = Data()
            for try await byte in stream {
                guard body.count < 65536 else { return .warning("健康检查响应超过 64 KiB") }
                body.append(byte)
            }
            struct Payload: Decodable { let ok: Bool }
            return (try? JSONDecoder().decode(Payload.self, from: body).ok) == true
                ? .healthy : .warning("健康检查未返回 ok=true")
        } catch {
            if discovery { return nil }
            if delegate.untrusted { return .warning("HTTPS 证书未通过验证") }
            switch (error as? URLError)?.code {
            case .serverCertificateUntrusted, .serverCertificateHasBadDate,
                 .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
                return .warning("HTTPS 证书未通过验证")
            case .secureConnectionFailed: return .warning("无法建立 HTTPS 连接")
            case .timedOut: return .warning("健康检查超时")
            default: return nil
            }
        }
    }
}

struct LoopbackEndpoint {
    let url: URL
    let host: NWEndpoint.Host
    let port: NWEndpoint.Port

    init?(_ url: URL) {
        guard ["http", "https"].contains(url.scheme), url.user == nil, url.password == nil,
              let value = url.port, (1...65535).contains(value),
              let port = NWEndpoint.Port(rawValue: UInt16(value)),
              !url.path(percentEncoded: true).hasPrefix("//"),
              url.absoluteString.utf8.count <= 4224 else { return nil }
        switch url.host(percentEncoded: true) {
        case "127.0.0.1": host = .ipv4(.loopback)
        case "::1", "[::1]": host = .ipv6(.loopback)
        default: return nil
        }
        self.url = url
        self.port = port
    }
}

private final class ProbeDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let discovery: Bool
    private let lock = NSLock()
    private var invalidCertificate = false
    var untrusted: Bool { lock.withLock { invalidCertificate } }

    init(discovery: Bool) { self.discovery = discovery }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge)
        async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = space.serverTrust else { return (.rejectProtectionSpace, nil) }
        SecTrustSetNetworkFetchAllowed(trust, false)
        if !SecTrustEvaluateWithError(trust, nil) {
            lock.withLock { invalidCertificate = true }
            guard discovery else { return (.cancelAuthenticationChallenge, nil) }
        }
        return (.useCredential, URLCredential(trust: trust))
    }
}

// Completion, timeout and cancellation share one serial queue. A TCP check
// confirms a listening socket only. It deliberately sends no application data.
private final class TCPCheck: @unchecked Sendable {
    private let queue = DispatchQueue(label: "JKBridge.tcp.health")
    private let connection: NWConnection
    private var pending: CheckedContinuation<Bool, Never>?
    private var cancelled = false

    init(_ endpoint: LoopbackEndpoint) {
        let params = NWParameters.tcp
        params.preferNoProxies = true
        params.requiredInterfaceType = .loopback
        connection = NWConnection(host: endpoint.host, port: endpoint.port, using: params)
    }

    func connect() async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.async {
                    self.pending = continuation
                    if self.cancelled { self.finish(false); return }
                    self.connection.stateUpdateHandler = { state in
                        switch state {
                        case .ready: self.finish(true)
                        case .waiting, .failed, .cancelled: self.finish(false)
                        default: break
                        }
                    }
                    self.connection.start(queue: self.queue)
                    self.queue.asyncAfter(deadline: .now() + 2) { [weak self] in self?.finish(false) }
                }
            }
        } onCancel: {
            self.queue.async {
                self.cancelled = true
                self.finish(false)
            }
        }
    }

    private func finish(_ result: Bool) {
        guard let continuation = pending else { return }
        pending = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        continuation.resume(returning: result)
    }
}
