import CryptoKit
import Foundation

/// Persistent V1 receipt. The temporary IP and bearer token never enter this type.
public struct PairedHost: Codable, Equatable, Sendable {
    public let serverHost: String
    public let tailnetDnsSuffix: String
    public let sshUser: String
    public let hostPublicKey: String
    public let displayName: String
    public let clientKeyFingerprint: String
    public let sshPort: Int
    public let permitPorts: [Int]

    public init(serverHost: String, tailnetDnsSuffix: String, sshUser: String,
                hostPublicKey: String, displayName: String, clientKeyFingerprint: String,
                sshPort: Int, permitPorts: [Int]) {
        self.serverHost = serverHost
        self.tailnetDnsSuffix = tailnetDnsSuffix
        self.sshUser = sshUser
        self.hostPublicKey = hostPublicKey
        self.displayName = displayName
        self.clientKeyFingerprint = clientKeyFingerprint
        self.sshPort = sshPort
        self.permitPorts = permitPorts
    }

    public func validate() throws {
        let labels = serverHost.split(separator: ".", omittingEmptySubsequences: false)
        guard serverHost.utf8.count <= 253, labels.count >= 3,
              labels.dropFirst().joined(separator: ".") == tailnetDnsSuffix,
              labels.allSatisfy({ $0.wholeMatch(of: #/[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?/#) != nil }),
              labels.last?.first?.isLetter == true else {
            throw PairingError("Linux 返回的 MagicDNS 名称与网络后缀无效，请检查 Tailscale。")
        }
        guard sshUser.wholeMatch(of: #/[a-zA-Z_][a-zA-Z0-9_.-]{0,63}/#) != nil,
              (1...65535).contains(sshPort), Self.validName(displayName) else {
            throw PairingError("Linux 的设备名称、用户名或 SSH 端口无效。")
        }
        guard let key = PairingKey(hostPublicKey), key.text == hostPublicKey else {
            throw PairingError("Linux 的 SSH 主机公钥无效，需要 Ed25519 公钥。")
        }
        guard clientKeyFingerprint.wholeMatch(of: #/SHA256:[A-Za-z0-9+/]{43}/#) != nil,
              let digest = Data(base64Encoded: clientKeyFingerprint.dropFirst(7) + "="),
              digest.count == 32, "SHA256:" + digest.base64EncodedString().dropLast() == clientKeyFingerprint else {
            throw PairingError("本机的密钥指纹格式无效，请重新配对。")
        }
        guard try Pairing.checkedPorts(permitPorts).count == permitPorts.count else {
            throw PairingError("Linux 授权回执包含重复端口。")
        }
    }

    fileprivate static func validName(_ name: String) -> Bool {
        (1...128).contains(name.count) &&
            name.trimmingCharacters(in: .whitespacesAndNewlines) == name &&
            name.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
    }
}

struct PairingError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct PairingCode: Sendable {
    let address: String
    let port: UInt16
    let token: String

    init(_ value: String) throws {
        let code = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard code.utf8.count < 160,
              let match = code.wholeMatch(of: #/jkbridge://(100\.([0-9]{2,3})\.([0-9]{1,3})\.([0-9]{1,3})):([1-9][0-9]{0,4})/v1\?token=([A-Za-z0-9_-]{43})/#),
              let second = UInt8(match.2), (64...127).contains(second),
              let third = UInt8(match.3), let fourth = UInt8(match.4),
              "100.\(second).\(third).\(fourth)" == match.1,
              let port = UInt16(match.5) else {
            throw PairingError("请完整粘贴 Linux 终端里的 jkbridge:// 配对码，地址须为 Tailscale IPv4。")
        }
        let base64 = match.6.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/") + "="
        guard let bytes = Data(base64Encoded: base64), bytes.count == 32, bytes.base64EncodedString() == base64 else {
            throw PairingError("配对码中的一次性令牌无效，请重新复制。")
        }
        address = String(match.1)
        self.port = port
        token = String(match.6)
    }
}

public enum Pairing {
    /// Same pinned helper revision as the Windows bootstrap. Apple's zlib compressor
    /// emits raw DEFLATE, so Python decompresses with a negative window size.
    private static let helperHash = "e0d56bdff7272af173b3f23b78d2de63d773d0a98ed2b64cb96b89b85ff134b0"

    public static func command(helper: Data) throws -> String {
        try bootstrap(helper: helper) + " pair"
    }

    public static func removalCommand(helper: Data, host: PairedHost) throws -> String {
        try host.validate()
        return try bootstrap(helper: helper) + " remove --fingerprint '\(host.clientKeyFingerprint)'"
    }

    private static func bootstrap(helper: Data) throws -> String {
        let digest = SHA256.hash(data: helper).map { String(format: "%02x", $0) }.joined()
        guard digest == helperHash,
              let compressed = try? (helper as NSData).compressed(using: .zlib) as Data else {
            throw PairingError("配对脚本未通过完整性校验，请重新安装 JK Bridge。")
        }
        return "python3 -c \"import base64,hashlib,sys,zlib;" +
            "x=zlib.decompress(base64.b64decode('\(compressed.base64EncodedString())'),-15);" +
            "hashlib.sha256(x).hexdigest()=='\(helperHash)' or sys.exit('JK Bridge helper checksum mismatch');" +
            "exec(compile(x,'jkbridge-linux.py','exec'))\""
    }

    public static func endpointIPv4(code: String) throws -> String { try PairingCode(code).address }

    public static func pair(code: String, ports: [Int], directory: URL) async throws -> PairedHost {
        let endpoint = try PairingCode(code)
        let requested = try checkedPorts(ports)
        try Task.checkCancellation()
        let key = try PairingKey.local(directory: directory, create: true)
        let payload = PairingRequest(clientPublicKey: key.text, remotePorts: requested)
        let data = try await PairingTransport.post(endpoint: endpoint, body: JSONEncoder().encode(payload))
        return try receipt(data: data, endpoint: endpoint, requested: requested, fingerprint: key.fingerprint)
    }

    public static func verifyIdentity(host: PairedHost, directory: URL) throws {
        try host.validate()
        let key = try PairingKey.local(directory: directory, create: false)
        guard host.clientKeyFingerprint == key.fingerprint else {
            throw PairingError("Mac 上的专用密钥和 Linux 授权记录不匹配，请重新配对。")
        }
    }

    static func checkedPorts(_ ports: [Int]) throws -> [Int] {
        let unique = Set(ports)
        guard (1...32).contains(unique.count), unique.allSatisfy({ (1...65535).contains($0) }) else {
            throw PairingError("请启用 1 到 32 个 Linux 目标端口，端口号范围为 1 到 65535。")
        }
        return unique.sorted()
    }

    struct PairingRequest: Encodable {
        let protocolVersion = 1
        let clientPublicKey: String
        let remotePorts: [Int]
    }

    private struct ResponseMetadata: Decodable {
        let protocolVersion: Int
        let tailscaleIpv4: String
    }

    static func receipt(data: Data, endpoint: PairingCode, requested: [Int],
                        fingerprint: String) throws -> PairedHost {
        let decoder = JSONDecoder()
        guard data.count <= 65536, let metadata = try? decoder.decode(ResponseMetadata.self, from: data),
              let raw = try? decoder.decode(PairedHost.self, from: data) else {
            throw PairingError("Linux 配对响应无效，请使用当前版本的配对脚本重试。")
        }
        guard metadata.protocolVersion == 1, metadata.tailscaleIpv4 == endpoint.address else {
            throw PairingError("Linux 返回的版本或 Tailscale 地址与配对码不一致。")
        }
        guard raw.clientKeyFingerprint == fingerprint, raw.permitPorts.sorted() == requested else {
            throw PairingError("Linux 确认的授权端口或密钥指纹与 Mac 的请求不一致。")
        }
        guard let hostKey = PairingKey(raw.hostPublicKey) else {
            throw PairingError("Linux 未提供有效的 Ed25519 主机公钥。")
        }
        func normalized(_ dns: String) -> String {
            let text = dns.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return text.hasSuffix(".") ? String(text.dropLast()) : text
        }
        let name = normalized(raw.serverHost)
        let display = raw.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let result = PairedHost(serverHost: name, tailnetDnsSuffix: normalized(raw.tailnetDnsSuffix),
                                sshUser: raw.sshUser, hostPublicKey: hostKey.text,
                                displayName: PairedHost.validName(display) ? display : String(name.prefix { $0 != "." }),
                                clientKeyFingerprint: fingerprint, sshPort: raw.sshPort, permitPorts: requested)
        try result.validate()
        return result
    }
}
