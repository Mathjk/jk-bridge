import AppKit
import BridgeKit
import SwiftUI
import ServiceManagement
import UserNotifications
import UniformTypeIdentifiers

enum Page: String, CaseIterable {
    case all = "全部服务", favorites = "我的收藏", linux = "Linux 隧道", local = "本机服务"
    case pairing = "设备配对", log = "连接日志", settings = "设置"
    var icon: String {
        switch self {
        case .all: return "square.grid.2x2"
        case .favorites: return "star"
        case .linux: return "server.rack"
        case .local: return "desktopcomputer"
        case .pairing: return "link"
        case .log: return "waveform.path.ecg"
        case .settings: return "gearshape"
        }
    }
    var isLibrary: Bool { [.all, .favorites, .linux, .local].contains(self) }
}

enum Sheet: Identifiable {
    case edit(Service), discover, review([Service]), control(Service)
    var id: String {
        switch self {
        case .edit(let service): return service.id
        case .discover: return "discover"
        case .review: return "review"
        case .control: return "control"
        }
    }
}

enum Phase: String {
    case unpaired = "未配对", idle = "未连接", pairing = "正在配对", connecting = "正在连接"
    case connected = "已连接", retry = "等待重连", failed = "连接失败"
}

struct Event: Identifiable {
    let id = UUID()
    let date = Date()
    let text: String
    let problem: Bool
}

@MainActor
final class BridgeModel: ObservableObject {
    static let shared = BridgeModel()
    @Published private(set) var config = Configuration()
    @Published var page: Page = .all { didSet { search = "" } }
    @Published private(set) var conflicts = Set<Int>()
    @Published var search = ""
    @Published var sheet: Sheet?
    @Published var deleteTarget: Service?
    @Published var alert: String?
    @Published var message = ""
    @Published private(set) var phase: Phase = .unpaired
    @Published private(set) var detail = ""
    @Published private(set) var tailnet: Tailnet?
    @Published private(set) var networkIssue = ""
    @Published private(set) var events: [Event] = []
    @Published private(set) var health: [String: HealthResult] = [:]
    @Published private(set) var checked: Date?
    @Published private(set) var probing = false
    @Published private(set) var checkingNetwork = false
    @Published private(set) var atLogin = SMAppService.mainApp.status == .enabled
    @Published private(set) var readOnly = false
    let store = ConfigStore(directory: URL.applicationSupportDirectory.appending(path: "JKBridge"))
    private var tunnel: Tunnel?
    private var connection: Task<Void, Never>?
    private var healthTask: Task<Void, Never>?
    private var bannerTask: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    private var lastNetwork = Date.distantPast
    private var networkRequest = UUID()
    private var generation = UUID()
    private var awakeObserver: NSObjectProtocol?
    private var wantsConnection = false
    private var instanceLock: Int32 = -1

    var paired: Bool { config.host != nil }
    var connected: Bool { phase == .connected && tunnel?.isRunning == true }
    var busy: Bool { phase == .pairing }
    var networkOK: Bool { tailnet?.online == true }
    var networkLabel: String {
        if networkOK { return "Tailscale 已连接" }
        if checkingNetwork { return "正在检查网络" }
        return tailnet == nil ? "Tailscale 状态未知" : "Tailscale 未连接"
    }
    var needsPairing: Bool { !paired || !config.missing.isEmpty }
    var connecting: Bool { [.connecting,.retry,.connected].contains(phase) }
    var loginPending: Bool { SMAppService.mainApp.status == .requiresApproval }
    var colorScheme: ColorScheme? {
        config.appearance == "dark" ? .dark : config.appearance == "light" ? .light : nil
    }

    private init() {
        do {
            let loaded = try store.load()
            let fd = Darwin.open(store.directory.appending(path: ".lock").path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw BridgeError("无法锁定本机配置文件夹。") }
            if flock(fd, LOCK_EX | LOCK_NB) != 0 {
                Darwin.close(fd)
                if let app = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
                    .first(where: { $0.processIdentifier != getpid() }) {
                    app.activate(options: [])
                    exit(0)
                }
                throw BridgeError("已有 JK Bridge 实例正在使用配置。")
            }
            instanceLock = fd
            config = loaded.value
            if !store.hasProfile {
                var first = config
                for index in first.services.indices {
                    let port = first.services[index].localPort
                    if !LocalPorts.available(port), let free = LocalPorts.alternative(to: port, in: first.services) {
                        first.services[index].localPort = free
                        log("初始示例的 Mac 端口 \(port) 已占用，改用 \(free)")
                    }
                }
                if first != config { try store.save(first); config = first }
            }
            phase = paired ? .idle : .unpaired
            if loaded.recovered {
                alert = "主配置文件无法读取，已载入上次有效备份。请核对设备和服务，再手动连接。"
            }
        } catch {
            readOnly = true
            alert = error.localizedDescription
        }
    }

    func begin() {
        guard monitor == nil else { return }
        log("JK Bridge 已启动")
        refreshPorts()
        if !readOnly && alert == nil && config.autoConnect && paired && !config.tunnels.isEmpty {
            connect(resumeTailscale: config.autoConnectTailscale)
        }
        else { refreshNetwork() }
        refreshHealth()
        awakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.log("Mac 已唤醒")
                if self.wantsConnection && self.config.autoRetry && !self.busy { self.connect() }
                else { self.refreshNetwork(); self.refreshHealth() }
            }
        }
        monitor = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                if Date().timeIntervalSince(lastNetwork) >= 60 && phase != .retry { refreshNetwork() }
                if Date().timeIntervalSince(checked ?? .distantPast) >= Double(config.interval) && !probing {
                    refreshHealth()
                }
            }
        }
    }

    func shutdown() {
        monitor?.cancel()
        healthTask?.cancel()
        connection?.cancel()
        tunnel?.stop()
        if let awakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(awakeObserver) }
    }

    func log(_ text: String, problem: Bool = false) {
        events.insert(Event(text: text, problem: problem), at: 0)
        if events.count > 200 { events.removeLast() }
    }

    func clearLog() { events = [] }
    func notify(_ text: String) {
        bannerTask?.cancel()
        message = text
        bannerTask = Task {
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            message = ""
        }
    }

    func copy(_ text: String, confirmation: String = "已复制") {
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(text, forType: .string) { notify(confirmation) }
        else { alert = "无法写入剪贴板。" }
    }

    func refreshNetwork() {
        guard !checkingNetwork, !busy, phase != .connecting else { return }
        // A user-initiated refresh should not sit through the remainder of a retry delay.
        if phase == .retry && wantsConnection && config.autoRetry { connect(); return }
        refreshPorts()
        Task { _ = try? await readNetwork() }
    }

    /// Discard a slow background refresh if a connection or pairing started in the meantime.
    private func readNetwork(resumingFor host: PairedHost? = nil) async throws -> Tailnet {
        let request = UUID()
        networkRequest = request
        checkingNetwork = true
        defer { if networkRequest == request { checkingNetwork = false } }
        do {
            let value: Tailnet
            if let host { value = try await Tailnet.resumeIfStopped(for: host) }
            else { value = try await Tailnet.status() }
            try Task.checkCancellation()
            if networkRequest == request { network(value) }
            return value
        } catch {
            if networkRequest == request && !Task.isCancelled { network(nil, error: error) }
            throw error
        }
    }

    private func network(_ value: Tailnet?, error: Error? = nil) {
        let wasOnline = networkOK
        tailnet = value
        lastNetwork = .now
        networkIssue = error?.localizedDescription ?? value?.connectionHint ?? ""
        if wasOnline != networkOK { log(networkOK ? "Tailscale 已连接" : networkIssue, problem: !networkOK) }
    }

    func refreshPorts() {
        guard !connecting else { conflicts = []; return }
        conflicts = Set(config.services.filter { !$0.local && !LocalPorts.available($0.localPort) }.map(\.localPort))
    }

    func resolvePort(_ service: Service) {
        guard let free = LocalPorts.alternative(to: service.localPort, in: config.services) else {
            alert = "附近没有可用端口，请编辑服务并手动指定其他端口。"
            return
        }
        var changed = service
        changed.localPort = free
        if update(changed) { notify("已改用 Mac 端口 \(free)") }
    }

    func copyHelper(removing host: PairedHost? = nil) {
        do {
            guard let url = Bundle.main.url(forResource: "jkbridge-linux", withExtension: "py") else {
                throw BridgeError("未找到配对脚本，请从打包后的应用启动。")
            }
            let data = try Data(contentsOf: url)
            let command = try host.map { try Pairing.removalCommand(helper: data, host: $0) } ?? Pairing.command(helper: data)
            copy(command, confirmation: "已复制，请在 Linux 终端中粘贴并运行")
        } catch { alert = error.localizedDescription }
    }

    func pair(_ code: String, selection: Set<String>) async {
        guard !busy && !readOnly else { return }
        var candidate = config
        for i in candidate.services.indices where !candidate.services[i].local {
            candidate.services[i].enabled = selection.contains(candidate.services[i].id)
        }
        guard !candidate.ports.isEmpty else { alert = "请至少选择一个 Linux 服务。"; return }
        do {
            let ip = try Pairing.endpointIPv4(code: code)
            try candidate.validate()
            stop()
            let blocked = candidate.tunnels.map(\.localPort).filter { conflicts.contains($0) }
            guard blocked.isEmpty else {
                throw BridgeError("Mac 端口 \(blocked.formattedPorts) 已被其他程序占用。请先更换端口，配对码尚未使用。")
            }
            phase = .pairing
            log("开始配对，申请 \(candidate.ports.count) 个 Linux 端口")
            let status = try await readNetwork()
            if let hint = status.connectionHint { throw BridgeError(hint) }
            guard status.containsOnlinePeer(ipv4: ip) else {
                throw BridgeError("未找到配对码对应的在线设备。请确认两台设备均已连接到同一个 Tailscale 网络。")
            }
            let host = try await Pairing.pair(code: code, ports: candidate.ports, directory: store.identity)
            guard try status.resolve(host) == ip else { throw BridgeError("配对结果与 Tailscale 设备身份不符，已停止连接。") }
            candidate.host = host
            try store.save(candidate)
            config = candidate
            phase = .idle
            log("设备配对成功，已核对 SSH 公钥和端口授权")
            page = .all
            notify("配对成功")
            connect()
        } catch {
            if phase == .pairing { phase = paired ? .idle : .unpaired }
            alert = error.localizedDescription
            log("配对未完成，请核对配对码、网络与授权", problem: true)
        }
    }

    func forget() {
        guard !busy else { return }
        stop()
        var next = config
        next.host = nil
        if save(next) { phase = .unpaired; log("已移除本机配对记录") }
    }

    func toggleConnection() {
        if connecting { stop() }
        else if needsPairing { page = .pairing }
        else { connect(resumeTailscale: config.autoConnectTailscale) }
    }

    func stop() {
        guard !busy else { return }
        wantsConnection = false
        generation = UUID()
        connection?.cancel()
        connection = nil
        tunnel?.stop()
        tunnel = nil
        if connecting { log("已断开 SSH 隧道") }
        phase = paired ? .idle : .unpaired
        detail = ""
        refreshPorts()
        refreshHealth()
    }

    private func connect(resumeTailscale: Bool = false) {
        guard !busy, !readOnly, let host = config.host else { return }
        stop()
        guard !config.tunnels.isEmpty else { detail = "请先启用一个 Linux 服务。"; return }
        guard config.missing.isEmpty else {
            detail = "有新的 Linux 端口需要授权，请重新配对。"
            log(detail, problem: true)
            return
        }
        let blocked = config.tunnels.map(\.localPort).filter { conflicts.contains($0) }
        guard blocked.isEmpty else {
            detail = "Mac 端口 \(blocked.formattedPorts) 已被占用，请选择其他本机端口。"
            phase = .failed
            log(detail, problem: true)
            return
        }
        let forwards = config.tunnels.compactMap { service in service.remotePort.map { Forward(local: service.localPort, remote: $0) } }
        let id = generation
        let directory = store.identity
        wantsConnection = true
        phase = .connecting
        connection = Task {
            var delay = 3
            var mayResume = resumeTailscale
            while !Task.isCancelled, generation == id {
                let current = Tunnel()
                tunnel = current
                phase = .connecting
                detail = ""
                log("正在检查 Tailscale 和已配对的设备")
                do {
                    try await Task.detached { try Pairing.verifyIdentity(host: host, directory: directory) }.value
                    try Task.checkCancellation()
                    // Never override a subsequent manual disconnect on a retry or wake.
                    let resume = mayResume && config.autoConnectTailscale
                    mayResume = false
                    let status = try await readNetwork(resumingFor: resume ? host : nil)
                    try Task.checkCancellation()
                    let address = try status.resolve(host)
                    log("正在建立 SSH 隧道")
                    try await current.start(host: host, address: address, forwards: forwards, directory: directory)
                    guard !Task.isCancelled, generation == id else { current.stop(); return }
                    phase = .connected
                    delay = 3
                    log("SSH 已连接，正在转发 \(forwards.count) 项服务")
                    refreshHealth()
                    while current.isRunning { try await Task.sleep(for: .seconds(1)) }
                    if let failure = current.failure { throw failure }
                    throw BridgeError("SSH 隧道已意外退出。")
                } catch {
                    guard !Task.isCancelled, generation == id else { current.stop(); return }
                    current.stop()
                    tunnel = nil
                    let retry = config.autoRetry && ((error as? TunnelFailure)?.retryable == true || phase == .connected && !(error is TunnelFailure))
                    phase = retry ? .retry : .failed
                    detail = error.localizedDescription
                    log(detail, problem: true)
                    refreshPorts()
                    refreshHealth()
                    guard retry else { wantsConnection = false; return }
                    log("\(delay) 秒后将尝试重新连接")
                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                    delay = min(networkOK ? 60 : 15, delay * 2)
                }
            }
        }
    }

    func canOpen(_ service: Service) -> Bool {
        service.enabled && (service.local || connected) && config.services.contains(service)
    }
    func open(_ service: Service) {
        guard canOpen(service), let url = service.url else { return }
        if !NSWorkspace.shared.open(url) { alert = "无法使用默认浏览器打开服务。" }
    }

    func refreshHealth() {
        healthTask?.cancel()
        let list = config.services.filter(canOpen)
        health = health.filter { entry in list.contains { $0.id == entry.key } }
        guard !list.isEmpty else { probing = false; checked = .now; return }
        probing = true
        healthTask = Task {
            await withTaskGroup(of: (Service, HealthResult).self) { group in
                var iterator = list.makeIterator()
                func enqueue(_ service: Service) {
                    group.addTask {
                        guard let target = service.healthURL else { return (service, .offline) }
                        return (service, await ServiceProbe.check(url: target, mode: service.mode))
                    }
                }
                for _ in 0..<min(list.count, 6) { if let next = iterator.next() { enqueue(next) } }
                for await (service, result) in group {
                    guard !Task.isCancelled else { group.cancelAll(); return }
                    if canOpen(service) {
                        if health[service.id] == .healthy && result != .healthy {
                            log("端口 \(service.localPort) 健康检查异常", problem: true)
                            if config.alerts {
                                let content = UNMutableNotificationContent()
                                content.title = "服务状态异常"
                                content.body = "\(service.name) 未通过健康检查"
                                try? await UNUserNotificationCenter.current().add(.init(identifier: service.id, content: content, trigger: nil))
                            }
                        }
                        if !Task.isCancelled { health[service.id] = result }
                    }
                    if let next = iterator.next() { enqueue(next) }
                }
            }
            guard !Task.isCancelled else { return }
            checked = .now
            probing = false
        }
    }

    @discardableResult
    func save(_ next: Configuration) -> Bool {
        guard !busy, !readOnly else { return false }
        do {
            try store.save(next)
            let previous = config
            let reconnect = wantsConnection && previous.tunnels.map { [$0.localPort, $0.remotePort ?? 0] } != next.tunnels.map { [$0.localPort, $0.remotePort ?? 0] }
            config = next
            if !connecting { detail = ""; refreshPorts() }
            if reconnect { connect() }
            else if phase == .retry && !next.autoRetry { stop() }
            else if previous.services != next.services { refreshHealth() }
            return true
        } catch { alert = error.localizedDescription; return false }
    }

    func update(_ service: Service) -> Bool {
        var next = config
        if let index = next.services.firstIndex(where: { $0.id == service.id }) {
            let previous = next.services[index].localPort
            next.services[index] = service
            if !service.local && previous != service.localPort {
                for i in next.services.indices where next.services[i].restartLocalPort == previous {
                    next.services[i].restartLocalPort = service.localPort
                }
            }
        } else { next.services.append(service) }
        return save(next)
    }

    func change(_ service: Service, _ key: WritableKeyPath<Service, Bool>) {
        var changed = service
        changed[keyPath: key].toggle()
        _ = update(changed)
    }

    func delete(_ service: Service) {
        var next = config
        next.services.removeAll { $0.id == service.id }
        if save(next) { notify("服务已移除") }
    }

    var control: Service? { config.tunnels.first { $0.id == "jkbridge-ctl" } }

    func addControl() {
        if let existing = config.services.first(where: { $0.id == "jkbridge-ctl" }) {
            sheet = .edit(existing)
        } else {
            var item = Service(id: "jkbridge-ctl", name: "Linux 服务控制", icon: "Terminal", localPort: 8890, remotePort: 8890, path: "/api/health")
            item.mode = .jsonOk
            sheet = .edit(item)
        }
    }

    func add(local: Bool) {
        let used = Set(config.services.map(\.localPort))
        let free = (8080...8095).first { !used.contains($0) && LocalPorts.available($0) }
        let port = (local ? nil : free) ?? (8080...65535).first { !used.contains($0) } ?? 8080
        sheet = .edit(Service(localPort: port, remotePort: local ? nil : port))
    }

    func setting<T>(_ key: WritableKeyPath<Configuration, T>) -> Binding<T> {
        Binding(get: { self.config[keyPath: key] }, set: { value in
            var next = self.config
            next[keyPath: key] = value
            self.save(next)
        })
    }

    func setAlerts(_ enabled: Bool) {
        if !enabled { setting(\.alerts).wrappedValue = false; return }
        Task {
            do {
                if try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) {
                    setting(\.alerts).wrappedValue = true
                } else { alert = "请在“系统设置 → 通知”中允许 JK Bridge 发送通知。" }
            } catch { alert = "无法申请通知权限，请检查系统设置。" }
        }
    }

    func setLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            if loginPending { SMAppService.openSystemSettingsLoginItems() }
        } catch { alert = "无法更改登录项。请将应用放入“应用程序”文件夹，并检查系统设置中的登录项。" }
        atLogin = SMAppService.mainApp.status == .enabled
    }

    func importProfile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.prompt = "预览"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { throw BridgeError("请选择普通 JSON 文件。") }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let entries = try ServiceProfile.decode(try file.read(upToCount: ServiceProfile.limit + 1) ?? Data())
            try Service.validate(entries + config.services.filter(\.local))
            sheet = .review(entries)
        } catch { alert = error.localizedDescription }
    }

    func exportProfile() {
        do {
            let data = try ServiceProfile.encode(config.services)
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.json]
            panel.nameFieldStringValue = "jkbridge-services.json"
            panel.message = "仅包含 Linux 服务和网址。分享前请检查路径中是否包含敏感信息。"
            guard panel.runModal() == .OK, let url = panel.url else { return }
            try data.write(to: url, options: .atomic)
            notify("服务列表已导出")
        } catch { alert = error.localizedDescription }
    }
}
