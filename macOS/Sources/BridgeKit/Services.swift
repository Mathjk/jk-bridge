import Foundation

public struct BridgeError: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public struct Service: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var note = ""
    public var icon: String
    public var favorite = false
    public var enabled = true
    public var localPort: Int
    public var remotePort: Int?
    public var host = "127.0.0.1"
    public var scheme = "http"
    public var path: String
    public var healthPath: String
    public var mode: HealthMode = .http
    public var restartPath = ""
    public var restartLocalPort = 0

    public init(id: String = UUID().uuidString.lowercased(), name: String = "", icon: String = "Globe",
                localPort: Int = 8080, remotePort: Int? = nil, path: String = "/") {
        self.id = id
        self.name = name
        self.icon = icon
        self.localPort = localPort
        self.remotePort = remotePort
        self.path = path
        healthPath = path.components(separatedBy: CharacterSet(charactersIn: "?#")).first ?? "/"
    }

    public var local: Bool { remotePort == nil }
    public var origin: String { "\(scheme)://\(host == "::1" ? "[::1]" : host):\(localPort)" }
    public var address: String { origin + path }
    public var url: URL? { checkedURL(path) }
    public var healthURL: URL? { checkedURL(healthPath) }

    private func checkedURL(_ path: String) -> URL? {
        guard host == "127.0.0.1" || (local && host == "::1"),
              scheme == "http" || scheme == "https", (1...65535).contains(localPort),
              path.hasPrefix("/"), !path.hasPrefix("//"), !path.contains("\\"),
              path.rangeOfCharacter(from: .controlCharacters.union(.whitespacesAndNewlines)) == nil,
              let url = URL(string: origin + path, encodingInvalidCharacters: false),
              url.user == nil, url.password == nil, url.port == localPort,
              url.host?.trimmingCharacters(in: CharacterSet(charactersIn: "[]")) == host else { return nil }
        return url
    }

    func validate() throws {
        guard id.range(of: #"^[a-z0-9](?:[a-z0-9-]{0,62}[a-z0-9])?\z"#, options: .regularExpression) != nil,
              !icon.trimmingCharacters(in: .whitespaces).isEmpty, icon.utf16.count <= 40, note.utf16.count <= 160,
              [name, note, icon].allSatisfy({ $0.rangeOfCharacter(from: .controlCharacters) == nil }) else {
            throw BridgeError("标识限 1–64 个小写字母、数字或内部短横线，说明限 160 字符。")
        }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.utf16.count <= 80 else {
            throw BridgeError("请填写 1 至 80 个字符的服务名称。")
        }
        guard (1...65535).contains(localPort), (1...65535).contains(remotePort ?? 1) else {
            throw BridgeError("端口必须是 1 至 65535 之间的整数。")
        }
        guard path.count <= 4096, url != nil else {
            throw BridgeError("打开路径必须以单个 / 开头，地址只能使用本机 HTTP 或 HTTPS。")
        }
        guard healthPath.count <= 2048, healthURL != nil, !healthPath.contains("#") else {
            throw BridgeError("检查路径必须以单个 / 开头，不能含锚点或空格。")
        }
        guard (0...65535).contains(restartLocalPort),
              restartPath.isEmpty || (restartPath.count <= 2048 && checkedURL(restartPath) != nil &&
                                      !restartPath.contains("?") && !restartPath.contains("#")) else {
            throw BridgeError("服务配置中的重启路径或端口无效。")
        }
    }

    public static var samples: [Service] {
        var leaf = Service(id: "overleaf", name: "Overleaf", icon: "Document", localPort: 8080, remotePort: 80, path: "/project")
        leaf.note = "论文协作与 LaTeX 编辑"
        leaf.favorite = true
        var gpu = Service(id: "gpu-dashboard", name: "GPU Dashboard", icon: "Gauge", localPort: 8765, remotePort: 8765)
        gpu.note = "显卡状态与任务监控"
        gpu.mode = .jsonOk
        gpu.healthPath = "/api/health"
        gpu.restartPath = "/api/restart"
        var news = Service(id: "investment-news", name: "Investment News", icon: "Newspaper", localPort: 8793, remotePort: 8793)
        news.note = "A 股产业链资讯与 AI 每日要点"
        return [leaf, gpu, news]
    }

    public static func validate(_ list: [Service]) throws {
        guard list.filter(\.local).count <= 128, list.filter({ !$0.local }).count <= 64 else {
            throw BridgeError("最多可以添加 64 个 Linux 服务和 128 个本机服务。")
        }
        var ids = Set<String>()
        var ports = Set<Int>()
        for service in list {
            try service.validate()
            guard ids.insert(service.id).inserted else { throw BridgeError("服务标识重复。") }
            guard ports.insert(service.localPort).inserted else {
                throw BridgeError("Mac 端口 \(service.localPort) 已分配给其他服务。请选择其他端口。")
            }
        }
        let tunnels = Set(list.filter { !$0.local }.map(\.localPort))
        for item in list where item.restartLocalPort != 0 && !item.restartPath.isEmpty {
            guard tunnels.contains(item.restartLocalPort) else {
                throw BridgeError("“\(item.name)”的重启端口必须对应已有 Linux 隧道，请先修改其控制设置。")
            }
        }
        guard Set(list.filter(\.enabled).compactMap(\.remotePort)).count <= 32 else {
            throw BridgeError("一次最多授权 32 个不同的 Linux 端口。")
        }
    }
}

public struct Configuration: Codable, Equatable, Sendable {
    public var version = 1
    public var host: PairedHost?
    public var services = Service.samples
    public var autoConnect = true
    public var autoRetry = true
    // Older configurations have no consent to bring a stopped Tailscale network online.
    private var resumeTailscale: Bool?
    public var autoConnectTailscale: Bool {
        get { resumeTailscale == true }
        set { resumeTailscale = newValue ? true : nil }
    }
    public var interval = 30
    public var alerts = false
    public var appearance = "system"

    public init() {}
    public var tunnels: [Service] { services.filter { !$0.local && $0.enabled } }
    public var ports: [Int] { Set(tunnels.compactMap(\.remotePort)).sorted() }
    public var missing: [Int] { Set(ports).subtracting(host?.permitPorts ?? []).sorted() }
    public var unused: [Int] { Set(host?.permitPorts ?? []).subtracting(ports).sorted() }

    public func validate() throws {
        guard version == 1, (5...3600).contains(interval) else { throw BridgeError("配置版本或检查间隔无效。") }
        try host?.validate()
        try Service.validate(services)
    }
}

public struct ConfigStore {
    public let directory: URL
    public var identity: URL { directory.appendingPathComponent("ssh", isDirectory: true) }
    var file: URL { directory.appendingPathComponent("settings.json") }
    var backup: URL { directory.appendingPathComponent("settings.json.bak") }

    public init(directory: URL) { self.directory = directory }
    public func prepare() throws {
        let fm = FileManager.default
        for dir in [directory, identity] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let attrs = try fm.attributesOfItem(atPath: dir.path)
            guard attrs[.type] as? FileAttributeType == .typeDirectory,
                  (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else {
                throw BridgeError("配置文件夹不是当前用户拥有的普通目录。")
            }
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        }
    }

    private func read(_ url: URL) throws -> Configuration {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              (attrs[.size] as? Int ?? Int.max) <= 4 * 1024 * 1024 else { throw BridgeError("配置文件无效。") }
        let config = try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: url))
        try config.validate()
        return config
    }

    public var hasProfile: Bool {
        [file, backup].contains { FileManager.default.fileExists(atPath: $0.path) }
    }

    public func load() throws -> (value: Configuration, recovered: Bool) {
        try prepare()
        if let value = try? read(file) { return (value, false) }
        if let previous = try? read(backup) { return (previous, true) }
        if [file, backup].contains(where: { FileManager.default.fileExists(atPath: $0.path) }) {
            throw BridgeError("配置和备份均无法读取。已暂停自动连接与写入，请在设置中打开配置目录并检查文件。")
        }
        return (Configuration(), false)
    }

    public func save(_ config: Configuration) throws {
        try config.validate()
        try prepare()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        func write(_ value: Configuration, to url: URL) throws {
            let bytes = try encoder.encode(value)
            guard bytes.count <= 4 * 1024 * 1024 else { throw BridgeError("配置文件超过 4 MB，请缩短网址或说明。") }
            try bytes.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.synchronize()
        }
        if let valid = try? read(file) {
            // A discarded pairing must not reappear after restoring a damaged settings file.
            try write(valid.host == config.host ? valid : config, to: backup)
        } else if FileManager.default.fileExists(atPath: backup.path),
                  (try? read(backup))?.host != config.host {
            try write(config, to: backup)
        }
        try write(config, to: file)
    }
}
