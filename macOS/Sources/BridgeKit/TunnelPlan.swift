import Darwin
import Foundation

public struct Forward: Equatable, Sendable, Codable {
    public let local: Int
    public let remote: Int

    public init(local: Int, remote: Int) {
        self.local = local
        self.remote = remote
    }
}

public struct TunnelFailure: LocalizedError, Sendable {
    public let errorDescription: String?
    public let retryable: Bool

    init(_ message: String, retryable: Bool = false) {
        errorDescription = message
        self.retryable = retryable
    }
}

/// Only these exit codes cross the supervisor boundary, never raw SSH messages.
enum TunnelExit: Int32 {
    case invalid = 10, hostKey, identity, auth, bind, denied, timeout, refused, network, lost, startup, listeners

    var failure: TunnelFailure {
        switch self {
        case .invalid: return TunnelFailure("SSH 配置无效，请检查已配对的设备与转发端口。")
        case .hostKey: return TunnelFailure("Linux 主机密钥不匹配。请先在 Linux 上核实设备身份，再重新配对。")
        case .identity: return TunnelFailure("无法读取专用 SSH 密钥，请检查文件权限或重新配对。")
        case .auth: return TunnelFailure("Linux 拒绝了本机密钥，请检查授权或重新配对。")
        case .bind: return TunnelFailure("无法监听本机端口。请关闭占用端口的应用或更换端口。")
        case .denied: return TunnelFailure("Linux 拒绝了端口转发。请确认 SSH 允许转发并重新配对。")
        case .timeout: return TunnelFailure("SSH 连接超时，请检查网络与 Linux 的 SSH 服务。", retryable: true)
        case .refused: return TunnelFailure("Linux 拒绝了 SSH 连接，请确认 SSH 服务已启动。", retryable: true)
        case .network: return TunnelFailure("无法通过 Tailscale 到达 Linux 设备。", retryable: true)
        case .lost: return TunnelFailure("SSH 隧道连接中断。", retryable: true)
        case .startup: return TunnelFailure("无法启动 SSH 隧道，请检查应用是否完整及系统 OpenSSH 是否可用。")
        case .listeners: return TunnelFailure("未能确认全部本机转发端口由本次 SSH 连接监听。")
        }
    }

    static func classify(_ detail: String, connected: Bool) -> Self {
        let text = detail.lowercased()
        func contains(_ values: String...) -> Bool { values.contains { text.contains($0) } }
        if contains("host identification has changed", "host key verification", "no matching host key",
                    "no ed25519 host key is known", "offending ed25519") { return .hostKey }
        if contains("load key", "identity file", "no such identity", "unprotected private key") { return .identity }
        if contains("address already in use", "cannot listen to port", "could not request local forwarding",
                    "bind [127.0.0.1]") { return .bind }
        if contains("permission denied", "authentication failures", "no mutual signature") { return .auth }
        if contains("administratively prohibited", "forwarding is disabled", "forwarding request denied") { return .denied }
        if connected { return .lost }
        if contains("bad configuration", "bad local forwarding", "illegal option", "command-line line") { return .invalid }
        if contains("timed out", "connection timeout") { return .timeout }
        if contains("connection refused") { return .refused }
        if contains("no route to host", "network is unreachable", "network unreachable") { return .network }
        if contains("connection reset", "connection closed", "closed by remote host", "broken pipe",
                    "ssh_dispatch_run_fatal", "kex_exchange_identification") { return .lost }
        return .startup
    }
}

struct TunnelPlan: Codable {
    let host: PairedHost
    let address: String
    let forwards: [Forward]

    static let alias = "jk-bridge-linux"

    func arguments() throws -> [String] {
        try host.validate()
        guard Tailnet.isTailnetIPv4(address), !forwards.isEmpty, forwards.count <= 256,
              Set(forwards.map(\.local)).count == forwards.count,
              forwards.allSatisfy({ (1...65535).contains($0.local) && (1...65535).contains($0.remote) }) else {
            throw TunnelExit.invalid.failure
        }
        guard Set(forwards.map(\.remote)).isSubset(of: Set(host.permitPorts)) else {
            throw TunnelFailure("有 Linux 端口尚未授权。请重新配对后再连接。")
        }
        // Relative file names are resolved in the private app directory. Absolute user paths
        // may contain spaces or OpenSSH substitution tokens and must not be parsed as options.
        var result = ["-F", "none", "-4", "-n", "-N", "-T", "-p", String(host.sshPort)]
        for option in [
            "IdentityFile=./id_ed25519", "IdentitiesOnly=yes", "IdentityAgent=none", "CertificateFile=none",
            "BatchMode=yes", "PreferredAuthentications=publickey", "PubkeyAcceptedAlgorithms=ssh-ed25519",
            "PasswordAuthentication=no", "KbdInteractiveAuthentication=no", "PermitLocalCommand=no",
            "ProxyCommand=none", "ForwardAgent=no", "ForwardX11=no", "ControlMaster=no",
            "HostKeyAlias=\(Self.alias)", "HostKeyAlgorithms=ssh-ed25519", "UserKnownHostsFile=./known_hosts",
            "GlobalKnownHostsFile=/dev/null", "StrictHostKeyChecking=yes", "CheckHostIP=no", "UpdateHostKeys=no",
            "ExitOnForwardFailure=yes", "GatewayPorts=no", "ConnectTimeout=10", "ConnectionAttempts=1",
            "ServerAliveInterval=15", "ServerAliveCountMax=3", "LogLevel=ERROR"
        ] {
            result += ["-o", option]
        }
        for route in forwards {
            result += ["-L", "127.0.0.1:\(route.local):127.0.0.1:\(route.remote)"]
        }
        return result + ["-l", host.sshUser, address]
    }

    func writePin(in directory: URL) throws {
        let failure = TunnelFailure("无法安全写入 SSH 主机密钥，请检查应用数据目录权限。")
        var attributes = stat()
        guard directory.isFileURL, lstat(directory.path, &attributes) == 0,
              attributes.st_uid == geteuid(), attributes.st_mode & S_IFMT == S_IFDIR,
              attributes.st_mode & 0o077 == 0 else { throw failure }
        let target = directory.appendingPathComponent("known_hosts")
        let temporary = directory.appendingPathComponent(".pin-\(UUID().uuidString)")
        let fd = open(temporary.path, O_WRONLY | O_NOFOLLOW | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw failure }
        let writer = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        do {
            try writer.write(contentsOf: Data("\(Self.alias) \(host.hostPublicKey)\n".utf8))
            try writer.synchronize()
            try writer.close()
            guard rename(temporary.path, target.path) == 0 else { throw failure }
        } catch {
            throw failure
        }
    }
}
