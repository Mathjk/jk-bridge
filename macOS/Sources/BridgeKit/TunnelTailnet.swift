import Darwin
import Foundation

/// A short-lived view of the tailnet. No raw status output is saved or logged.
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
        let HaveNodeKey: Bool?
        let CurrentTailnet: Network?
        let MagicDNSSuffix: String?
        let Peer: [String: Tailnet.Peer]?
    }

    public var online: Bool { state == "Running" }
    public var peerCount: Int { peers.count }
    private let state: String
    private let hasNodeKey: Bool
    private let suffix: String
    private let peers: [Peer]

    public var connectionHint: String? {
        switch state {
        case "Running": return nil
        case "Starting", "NoState": return "Tailscale 正在启动，请稍候。"
        case "NeedsLogin": return "请打开 Tailscale 并登录已配对的网络。"
        case "NeedsMachineAuth": return "请让网络管理员批准这台 Mac 加入 Tailscale 网络。"
        case "Stopped": return "Tailscale 已断开，请在 Tailscale 中连接网络。"
        default: return "请检查 Tailscale 是否已连接。"
        }
    }

    init(json: Data) throws {
        guard let status = try? JSONDecoder().decode(Status.self, from: json) else {
            throw TunnelFailure("暂时无法读取 Tailscale 状态，请稍后再试。", retryable: true)
        }
        state = status.BackendState
        hasNodeKey = status.HaveNodeKey == true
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
        if let connectionHint {
            throw TunnelFailure(connectionHint, retryable: true)
        }
        guard !suffix.isEmpty else {
            throw TunnelFailure("正在等待 Tailscale 提供网络信息。", retryable: true)
        }
        guard suffix == Self.canonical(host.tailnetDnsSuffix) else {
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

    public static var applicationURL: URL? {
        [URL(fileURLWithPath: "/Applications/Tailscale.app"),
         FileManager.default.homeDirectoryForCurrentUser.appending(path: "Applications/Tailscale.app")]
            .first { FileManager.default.isExecutableFile(atPath: $0.appending(path: "Contents/MacOS/Tailscale").path) }
    }

    private static func executable() throws -> URL {
        if let applicationURL { return applicationURL.appending(path: "Contents/MacOS/Tailscale") }
        let paths = ["/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"]
        guard let path = paths.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw TunnelFailure("未找到 Tailscale。请将 Tailscale 安装到“应用程序”文件夹。")
        }
        return URL(fileURLWithPath: path)
    }

    public static func status() async throws -> Tailnet {
        try await status(executable: executable())
    }

    static func status(executable: URL) async throws -> Tailnet {
        try await Tailnet(json: run(.status, executable: executable))
    }

    /// Opt-in, once per startup or explicit connection. Background checks only call status().
    public static func resumeIfStopped(for host: PairedHost) async throws -> Tailnet {
        try await resumeIfStopped(for: host, executable: executable())
    }

    static func resumeIfStopped(for host: PairedHost, executable: URL) async throws -> Tailnet {
        let snapshot = try await status(executable: executable)
        guard snapshot.state == "Stopped", snapshot.hasNodeKey, !snapshot.suffix.isEmpty,
              snapshot.suffix == canonical(host.tailnetDnsSuffix) else { return snapshot }
        // Bare up preserves preferences. Never switch profiles, reset flags or pass credentials.
        _ = try await run(.up, executable: executable)
        return try await status(executable: executable)
    }

    private enum Command { case status, up }

    private static func run(_ command: Command, executable: URL) async throws -> Data {
        try Task.checkCancellation()
        let cli = Process()
        let output = Pipe()
        cli.executableURL = executable
        // The Mac app doubles as a CLI. Finder and login items do not supply shell hints.
        var environment = ProcessInfo.processInfo.environment
        environment["TAILSCALE_BE_CLI"] = "1"
        cli.environment = environment
        cli.arguments = command == .status ? ["status", "--json"] : ["up"]
        // An up invocation may emit an authentication URL. Never capture or display it.
        if command == .status { cli.standardOutput = output }
        else { cli.standardOutput = FileHandle.nullDevice }
        cli.standardError = FileHandle.nullDevice
        cli.standardInput = FileHandle.nullDevice
        let unavailable = TunnelFailure(command == .status
            ? "无法获取 Tailscale 状态，请确认它已启动并登录。"
            : "未能接通 Tailscale，请打开 Tailscale 检查登录和连接状态。", retryable: true)
        do {
            try cli.run()
        } catch {
            throw unavailable
        }
        defer { if cli.isRunning { cli.terminate() } }
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        var data = Data()
        var eof = command == .up
        // Drain while running so status output larger than the pipe cannot deadlock the CLI.
        while !eof || cli.isRunning {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else {
                throw TunnelFailure(command == .status ? "读取 Tailscale 状态超时。" : "连接 Tailscale 超时。", retryable: true)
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
        try Task.checkCancellation()
        guard cli.terminationReason == .exit, cli.terminationStatus == 0 else { throw unavailable }
        return data
    }
}
