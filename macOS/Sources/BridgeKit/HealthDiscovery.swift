import Foundation

extension ServiceProbe {
    public static func discover(excluding ports: Set<Int>) async throws -> [DiscoveredService] {
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        try Task.checkCancellation()
        let snapshot = try await LocalListener.snapshot()
        let candidates = LocalListener.parse(snapshot, excluding: ports)
        let services = await identify(candidates, deadline: deadline)
        try Task.checkCancellation()
        return services
    }

    static func identify(_ listeners: [LocalListener], deadline: TimeInterval) async -> [DiscoveredService] {
        await withTaskGroup(of: DiscoveredService.self) { group in
            var services: [DiscoveredService] = []
            var remaining = listeners.makeIterator()
            func enqueue() {
                guard !Task.isCancelled, ProcessInfo.processInfo.systemUptime < deadline,
                      let candidate = remaining.next() else { return }
                group.addTask {
                    for scheme in ["http", "https"] {
                        let budget = deadline - ProcessInfo.processInfo.systemUptime
                        let literal = candidate.host == "::1" ? "[::1]" : candidate.host
                        guard budget > 0, !Task.isCancelled,
                              let url = URL(string: "\(scheme)://\(literal):\(candidate.port)/"),
                              let endpoint = LoopbackEndpoint(url) else { break }
                        if let health = await web(endpoint, mode: .http, discovery: true, timeout: min(0.6, budget)) {
                            return candidate.service(scheme, health)
                        }
                    }
                    return candidate.service("tcp", .warning("仅检测到 TCP 监听，尚未确认网页服务"))
                }
            }
            for _ in 0..<8 { enqueue() }
            while let result = await group.next() {
                services.append(result)
                enqueue()
            }
            return services.sorted {
                let lhs = ($0.scheme == "tcp" ? 1 : 0, $0.port, $0.host)
                let rhs = ($1.scheme == "tcp" ? 1 : 0, $1.port, $1.host)
                return lhs < rhs
            }
        }
    }
}

struct LocalListener: Equatable, Sendable {
    let host: String
    let port: Int
    let process: String

    func service(_ scheme: String, _ health: HealthResult) -> DiscoveredService {
        DiscoveredService(host: host, port: port, scheme: scheme, process: process, health: health)
    }

    // Numeric, NUL-delimited fields avoid resolving names or splitting a
    // command containing spaces. Each record starts just after a newline.
    static func parse(_ data: Data, excluding ports: Set<Int>) -> [Self] {
        var command = ""
        var seen = Set<String>()
        var candidates: [Self] = []
        for field in data.split(separator: 0) {
            let bytes = field.drop(while: { $0 == 10 })
            let value = String(decoding: bytes.dropFirst(), as: UTF8.self)
            switch bytes.first {
            case 112: command = "" // p: new process
            case 99: // c: command
                command = String(value.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(80))
            case 110: // n: address
                guard let divider = value.lastIndex(of: ":") else { continue }
                let literal = value[..<divider]
                let digits = value[value.index(after: divider)...]
                guard literal == "127.0.0.1" || literal == "[::1]",
                      let port = Int(digits), String(port) == digits,
                      (1...65535).contains(port), !ports.contains(port),
                      seen.insert(value).inserted else { continue }
                candidates.append(Self(host: literal == "[::1]" ? "::1" : "127.0.0.1",
                                       port: port, process: command))
            default: break
            }
        }
        return Array(candidates.sorted { ($0.port, $0.host) < ($1.port, $1.host) }.prefix(256))
    }

    // Read the system's existing TCP LISTEN table once, without root or
    // range probing. Bound both lsof's runtime and the size of its output.
    static func snapshot(ownedBy pid: pid_t? = nil) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let task = Process()
                task.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
                let scope = pid.map { ["-a", "-p", String($0)] } ?? []
                task.arguments = scope + ["-nP", "-w", "+c", "0", "-iTCP", "-sTCP:LISTEN", "-F0pcn"]
                task.standardInput = FileHandle.nullDevice
                task.standardError = FileHandle.nullDevice
                let stdout = Pipe()
                task.standardOutput = stdout
                do {
                    try task.run()
                    let timeout = DispatchWorkItem { if task.isRunning { task.terminate() } }
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2, execute: timeout)
                    defer { timeout.cancel() }
                    var output = Data()
                    while let chunk = try stdout.fileHandleForReading.read(upToCount: 16384), !chunk.isEmpty {
                        guard output.count + chunk.count <= 1 << 20 else { throw DiscoveryError() }
                        output.append(chunk)
                    }
                    task.waitUntilExit()
                    guard task.terminationReason == .exit,
                          task.terminationStatus == 0 || (task.terminationStatus == 1 && output.isEmpty)
                    else { throw DiscoveryError() }
                    continuation.resume(returning: output)
                } catch {
                    if task.isRunning { task.terminate() }
                    continuation.resume(throwing: DiscoveryError())
                }
            }
        }
    }

    private struct DiscoveryError: LocalizedError {
        var errorDescription: String? { "无法读取 Mac 的本机监听端口。请重试或手动添加服务。" }
    }
}
