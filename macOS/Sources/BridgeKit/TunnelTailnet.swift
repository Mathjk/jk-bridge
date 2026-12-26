import Darwin
import Foundation

/// A short-lived, read-only view of the tailnet. No raw status output is saved or logged.
public struct Tailnet: Sendable {
    private struct Peer: Decodable, Sendable {
        let DNSName: String?
        let Online: Bool?
        let TailscaleIPs: [String]?
    }

    private struct Status: Decodable {
        struct Network: Decodable {
            let MagicDNSSuffix: String?
        }
        let BackendState: String
        let CurrentTailnet: Network?
        let MagicDNSSuffix: String?
        let Peer: [String: Tailnet.Peer]?
    }

    public let online: Bool
    public var peerCount: Int { peers.count }
    private let suffix: String
    private let peers: [Peer]

    init(json: Data) throws {
        guard let status = try? JSONDecoder().decode(Status.self, from: json) else {
            throw TunnelFailure("无法读取 Tailscale 的状态数据。请检查客户端版本。")
        }
        online = status.BackendState == "Running"
        suffix = Self.canonical(status.CurrentTailnet?.MagicDNSSuffix ?? status.MagicDNSSuffix)
        peers = Array((status.Peer ?? [:]).values)
    }

    private static func canonical(_ name: String?) -> String {
        var value = name?.lowercased() ?? ""
        if value.hasSuffix(".") { value.removeLast() }
        return value
    }

    static func isTailnetIPv4(_ address: String) -> Bool {
        var parsed = in_addr()
        var canonical = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        // Darwin's inet_pton accepts leading zeroes. Do not forward an ambiguous spelling to SSH.
        guard inet_pton(AF_INET, address, &parsed) == 1,
              inet_ntop(AF_INET, &parsed, &canonical, socklen_t(INET_ADDRSTRLEN)) != nil,
              String(cString: canonical) == address else { return false }
        return UInt32(bigEndian: parsed.s_addr) & 0xffc0_0000 == 0x6440_0000  // 100.64.0.0/10
    }

    public func containsOnlinePeer(ipv4: String) -> Bool {
        online && Self.isTailnetIPv4(ipv4)
            && peers.contains { $0.Online == true && $0.TailscaleIPs?.contains(ipv4) == true }
    }

    /// Resolve again before every connection. Never use a stored IP or fall back to system DNS.
    public func resolve(_ host: PairedHost) throws -> String {
        guard online else {
            throw TunnelFailure("请打开 Tailscale 并连接网络。", retryable: true)
        }
        guard !suffix.isEmpty, suffix == Self.canonical(host.tailnetDnsSuffix) else {
            throw TunnelFailure("当前 Tailscale 网络与配对时不同。请切回原网络。")
        }
        let name = Self.canonical(host.serverHost)
        let matches = peers.filter { Self.canonical($0.DNSName) == name }
        guard let match = matches.first else {
            throw TunnelFailure("在当前 Tailscale 网络中找不到已配对的 Linux 设备。", retryable: true)
        }
        guard matches.count == 1, name.hasSuffix("." + suffix) else {
            throw TunnelFailure("无法唯一确定 Linux 设备，请检查 MagicDNS 名称。")
        }
        guard match.Online == true else {
            throw TunnelFailure("Linux 设备当前离线，请检查它的 Tailscale 连接。", retryable: true)
        }
        guard let ip = match.TailscaleIPs?.first(where: Self.isTailnetIPv4) else {
            throw TunnelFailure("Linux 设备没有可用的 Tailscale IPv4 地址。", retryable: true)
        }
        return ip
    }

    public static func status() async throws -> Tailnet {
        let paths = [
            "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Applications/Tailscale.app/Contents/MacOS/Tailscale").path,
            "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"
        ]
        guard let path = paths.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw TunnelFailure("未找到 Tailscale。请将 Tailscale 安装到“应用程序”文件夹。")
        }
        return try await status(executable: URL(fileURLWithPath: path))
    }

    static func status(executable: URL) async throws -> Tailnet {
        try Task.checkCancellation()
        let cli = Process()
        let output = Pipe()
        cli.executableURL = executable
        cli.arguments = ["status", "--json"]
        cli.standardOutput = output
        cli.standardError = FileHandle.nullDevice
        cli.standardInput = FileHandle.nullDevice
        let unavailable = TunnelFailure("无法获取 Tailscale 状态，请确认它已启动并登录。", retryable: true)
        do {
            try cli.run()
        } catch {
            throw unavailable
        }
        defer { if cli.isRunning { cli.terminate() } }
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        var data = Data()
        var eof = false
        // Drain while running so status output larger than the pipe cannot deadlock the CLI.
        while !eof || cli.isRunning {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else {
                throw TunnelFailure("读取 Tailscale 状态超时。", retryable: true)
            }
            let reader = output.fileHandleForReading
            var fd = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
            if !eof && poll(&fd, 1, 0) > 0 {
                do {
                    if let chunk = try reader.read(upToCount: 65536), !chunk.isEmpty {
                        data.append(chunk)
                        guard data.count <= 16 * 1024 * 1024 else { throw unavailable }
                    } else {
                        eof = true
                    }
                } catch {
                    throw unavailable
                }
            } else {
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        guard cli.terminationStatus == 0 else { throw unavailable }
        return try Tailnet(json: data)
    }
}
