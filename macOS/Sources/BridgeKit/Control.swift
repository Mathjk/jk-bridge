import Foundation
import Security

public enum ControlAction: Equatable, Sendable {
    case status, log, restart, restartDirect
}

/// The caller checks the live SSH process and authorization receipt, and
/// obtains confirmation for a restart. Never persist requests or responses.
public enum ServiceControl {
    private static let daemon = "jkbridge-ctl"

    public static func perform(_ action: ControlAction, target: Service, via: Service,
                               token: String) async throws -> String {
        let request = try makeRequest(action, target: target, via: via, token: token)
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
        config.timeoutIntervalForResource = request.timeoutInterval
        let session = URLSession(configuration: config, delegate: ControlDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        guard !Task.isCancelled else { throw BridgeError("操作已取消。") }
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, http.url == request.url else {
                throw BridgeError("服务返回了无效响应。")
            }
            switch http.statusCode {
            case 200...299: break
            case 300...399: throw BridgeError("控制请求不允许重定向，请核对服务地址。")
            case 401, 403: throw BridgeError("令牌被拒绝，请核对控制服务的令牌。")
            case 404: throw BridgeError("Linux 未找到此服务或操作路径。")
            default: throw BridgeError("Linux 未接受请求（HTTP \(http.statusCode)）。")
            }
            let limit = action == .log ? 256 * 1024 : 64 * 1024
            let oversized = BridgeError("服务响应过大，已停止读取。")
            guard http.expectedContentLength <= limit else { throw oversized }
            var body = Data()
            for try await byte in bytes {
                guard body.count < limit else { throw oversized }
                body.append(byte)
            }
            return try render(action, id: target.id, body: body, mime: http.mimeType, token: token)
        } catch let error as BridgeError {
            throw error
        } catch {
            if action == .restart || action == .restartDirect {
                throw BridgeError("无法确认重启请求是否送达。请先核对服务状态，避免重复重启。")
            }
            throw BridgeError(Task.isCancelled ? "操作已取消。" : "无法读取 Linux 服务信息，请检查隧道和控制服务。")
        }
    }

    static func makeRequest(_ action: ControlAction, target: Service, via: Service,
                            token: String) throws -> URLRequest {
        try target.validate()
        try via.validate()
        guard target.enabled, via.enabled, !target.local, !via.local,
              target == via || (target.localPort != via.localPort && target.id != via.id) else {
            throw BridgeError("请先启用对应的 Linux 服务和 SSH 隧道。")
        }
        guard action == .restartDirect || via.id == daemon else {
            throw BridgeError("请使用标识为 jkbridge-ctl 的 Linux 控制服务。")
        }
        guard !token.isEmpty || (action == .restartDirect && via.id != daemon),
              token.utf8.count <= 256, token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw BridgeError("请填写有效令牌，不能包含空格、换行或控制字符。")
        }
        let path: String
        switch action {
        case .status: path = "/api/status/" + target.id
        case .log: path = "/api/log/" + target.id + "?lines=100"
        case .restart: path = "/api/restart/" + target.id
        case .restartDirect:
            path = target.restartPath
            let port = target.restartLocalPort == 0 ? target.localPort : target.restartLocalPort
            guard via.localPort == port, !path.isEmpty, let decoded = path.removingPercentEncoding,
                  !decoded.hasPrefix("//"), !decoded.contains("\\"), !decoded.contains("?"), !decoded.contains("#"),
                  decoded.rangeOfCharacter(from: .controlCharacters) == nil,
                  !decoded.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
                  via.id != daemon || path == "/api/restart/" + target.id else {
                throw BridgeError("重启路径或端口与已启用的隧道不匹配。")
            }
        }
        guard let url = URL(string: via.origin + path, encodingInvalidCharacters: false),
              url.host == "127.0.0.1", url.port == via.localPort, url.user == nil, url.password == nil else {
            throw BridgeError("控制服务必须使用本机回环地址。")
        }
        let post = action == .restart || action == .restartDirect
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: post ? 15 : 20)
        request.httpMethod = post ? "POST" : "GET"
        request.httpShouldHandleCookies = false
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if post {
            request.httpBody = Data("{}".utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if !token.isEmpty { request.setValue(token, forHTTPHeaderField: "X-JKBridge-Restart-Token") }
        return request
    }

    private static func render(_ action: ControlAction, id: String, body: Data, mime: String?,
                               token: String) throws -> String {
        struct Reply: Decodable {
            let ok: Bool
            let target, detail, restarting: String?
        }
        let failure = BridgeError("Linux 未返回有效结果，请核对服务标识和控制服务配置。")
        let accepted = "Linux 已接受重启请求，请稍后检查服务状态。"
        let display: String
        switch action {
        case .log:
            // The daemon also returns HTTP 200 for command failures, but
            // those responses are JSON and may contain sensitive diagnostics.
            guard mime == "text/plain" else { throw failure }
            display = String(decoding: body, as: UTF8.self)
        case .status, .restart:
            guard let reply = try? JSONDecoder().decode(Reply.self, from: body), reply.ok else { throw failure }
            if action == .restart {
                guard reply.restarting == id else { throw failure }
                return accepted
            }
            guard reply.target == id, let detail = reply.detail else { throw failure }
            display = detail
        case .restartDirect:
            // Service-owned endpoints may return 204 or an arbitrary success
            // body. Honor an explicit rejection without displaying that body.
            struct DirectReply: Decodable { let ok: Bool }
            if let reply = try? JSONDecoder().decode(DirectReply.self, from: body), !reply.ok { throw failure }
            return accepted
        }
        let safe = String(display.unicodeScalars.filter {
            $0 == "\n" || $0 == "\t" || !CharacterSet.controlCharacters.contains($0)
        }).replacingOccurrences(of: token, with: "••••", options: .literal)
        return safe.isEmpty ? "暂无内容" : safe
    }
}

private final class ControlDelegate: NSObject, URLSessionTaskDelegate {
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
        guard SecTrustEvaluateWithError(trust, nil) else { return (.cancelAuthenticationChallenge, nil) }
        return (.useCredential, URLCredential(trust: trust))
    }
}
