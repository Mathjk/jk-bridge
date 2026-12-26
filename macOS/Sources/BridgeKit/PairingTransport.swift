import Darwin
import Foundation

/// One direct IPv4 exchange with jkbridge-linux.py. A numeric TCP socket avoids
/// system proxy/PAC routing, HTTP redirects, authentication retries and caches.
/// The helper always returns HTTP/1.0 with Content-Length and closes the socket.
final class PairingTransport: @unchecked Sendable {
    private static let maxBody = 64 * 1024
    private static let maxHeader = 8 * 1024
    private static let unreachable = PairingError("无法连接配对脚本，请确认 Linux 终端仍在等待，两台设备已接入同一个 Tailscale 网络。")
    private static let invalid = PairingError("Linux 配对响应过大或格式错误。请使用应用内的脚本。")
    private let lock = NSLock()
    private var cancelled = false

    static func post(endpoint: PairingCode, body: Data) async throws -> Data {
        let exchange = PairingTransport()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { result in
                DispatchQueue.global(qos: .userInitiated).async {
                    result.resume(with: Result { try exchange.run(endpoint, body) })
                }
            }
        } onCancel: {
            exchange.lock.withLock { exchange.cancelled = true }
        }
    }

    static func request(_ endpoint: PairingCode, _ body: Data) throws -> Data {
        guard body.count <= maxBody else { throw invalid }
        let headers = [
            "POST /v1/pair HTTP/1.0",
            "Host: \(endpoint.address):\(endpoint.port)",
            "Authorization: Bearer \(endpoint.token)",
            "Content-Type: application/json",
            "Content-Length: \(body.count)",
            "Connection: close", "", ""
        ]
        return Data(headers.joined(separator: "\r\n").utf8) + body
    }

    private func run(_ endpoint: PairingCode, _ body: Data) throws -> Data {
        let packet = try Self.request(endpoint, body)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = endpoint.port.bigEndian
        guard inet_pton(AF_INET, endpoint.address, &address.sin_addr) == 1 else { throw Self.invalid }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Self.unreachable }
        defer { close(fd) }
        var flag: Int32 = 1
        var length = socklen_t(MemoryLayout.size(ofValue: flag))
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &flag, length) == 0 else { throw Self.unreachable }
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard status == 0 || errno == EINPROGRESS else { throw Self.unreachable }
        let connectBy = ContinuousClock.now + .seconds(10)
        try wait(fd, POLLOUT, until: connectBy)
        var error: Int32 = 0
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0, error == 0 else {
            throw Self.unreachable
        }
        return try exchange(fd: fd, packet: packet)
    }

    func exchange(fd: Int32, packet: Data) throws -> Data {
        let sendBy = ContinuousClock.now + .seconds(10)
        try packet.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                try wait(fd, POLLOUT, until: sendBy)
                let sent = send(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset, 0)
                if sent < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                guard sent > 0 else { throw Self.unreachable }
                offset += sent
            }
        }
        let receiveBy = ContinuousClock.now + .seconds(30)
        var reply = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            try wait(fd, POLLIN, until: receiveBy)
            let count = recv(fd, &buffer, buffer.count, 0)
            if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard count >= 0 else { throw Self.unreachable }
            if count == 0 { return try Self.response(reply) }
            guard reply.count + count <= Self.maxBody + Self.maxHeader else { throw Self.invalid }
            reply.append(buffer, count: count)
        }
    }

    private func wait(_ fd: Int32, _ events: Int32, until deadline: ContinuousClock.Instant) throws {
        var item = pollfd(fd: fd, events: Int16(events), revents: 0)
        while ContinuousClock.now < deadline {
            if lock.withLock({ cancelled }) { throw CancellationError() }
            let count = poll(&item, 1, 250)
            if count > 0 { return }
            if count < 0 && errno != EINTR { throw Self.unreachable }
        }
        throw PairingError("等待 Linux 配对响应超时，请检查 Tailscale 连接并获取新配对码。")
    }

    static func response(_ data: Data) throws -> Data {
        guard let separator = data.range(of: Data("\r\n\r\n".utf8)), separator.upperBound <= maxHeader,
              let header = String(data: data[..<separator.lowerBound], encoding: .ascii) else { throw invalid }
        let lines = header.components(separatedBy: "\r\n")
        guard let status = lines.first?.wholeMatch(of: #/HTTP/1\.[01] ([0-9]{3})(?: .*)?/#) else {
            throw invalid
        }
        switch status.1 {
        case "200": break
        case "401": throw PairingError("配对码无效或已失效，请在 Linux 上重新运行配对命令。")
        case "400": throw PairingError("Linux 拒绝授权，请检查该用户的 SSH 目录是否安全，公钥是否重复。")
        default: throw PairingError("Linux 配对未完成（HTTP \(status.1)），请检查终端提示。")
        }
        var size: Int?
        for field in lines.dropFirst() {
            guard let colon = field.firstIndex(of: ":") else { throw invalid }
            switch field[..<colon].lowercased() {
            case "content-length":
                let text = field[field.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                guard size == nil, let value = Int(text), (1...maxBody).contains(value) else { throw invalid }
                size = value
            case "transfer-encoding": throw invalid
            default: break
            }
        }
        guard size == data.count - separator.upperBound else { throw invalid }
        return data.subdata(in: separator.upperBound..<data.endIndex)
    }
}
