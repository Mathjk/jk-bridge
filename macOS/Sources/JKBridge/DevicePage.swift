import BridgeKit
import SwiftUI
import ServiceManagement

struct DevicePage: View {
    @EnvironmentObject var model: BridgeModel
    @State private var selection: Set<String> = []
    @State private var code = ""
    @State private var confirming = false
    @State private var forgetting = false
    @State private var setup = false
    @State private var showDetails = false
    var tunnels: [Service] { model.config.services.filter { !$0.local } }
    var ports: [Int] { Set(tunnels.filter { selection.contains($0.id) }.compactMap(\.remotePort)).sorted() }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if !model.networkOK {
                Card {
                    HStack(spacing: 14) {
                        if model.checkingNetwork || model.networkIssue.isEmpty {
                            ProgressView().controlSize(.small)
                            Text("正在检查 Tailscale…")
                        } else {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            Text(model.networkIssue).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        if let app = Tailnet.applicationURL {
                            Button("打开 Tailscale") { NSWorkspace.shared.open(app) }
                                .buttonStyle(.borderless)
                        } else {
                            Link("获取 Tailscale", destination: URL(string: "https://tailscale.com/download/mac")!)
                        }
                    }.padding(18)
                }
            }
            if let host = model.config.host, !setup {
                paired(host)
            } else {
                Card {
                    step(1, "在 Linux 终端运行配对命令") {
                        Text("两台设备须连接同一 Tailscale 网络。在 Linux 上以普通用户运行命令，保持终端打开。")
                        HStack(spacing: 14) {
                            Button { model.copyHelper() } label: { Label("复制配对命令", systemImage: "doc.on.doc") }
                                .buttonStyle(ActionStyle(primary: false))
                            Text("需要 Python 3.9+ 和 OpenSSH 服务").font(.caption)
                        }.padding(.top, 2)
                    }
                    Divider().padding(.leading, 61)
                    step(2, "选择允许访问的服务") {
                        if tunnels.isEmpty {
                            Button("添加 Linux 服务…") { model.add(local: false) }.buttonStyle(.borderless)
                        } else {
                            ForEach(tunnels) { service in
                                HStack(spacing: 8) {
                                    Toggle(service.name, isOn: Binding(get: { selection.contains(service.id) },
                                            set: { flag in
                                                if flag { selection.insert(service.id) } else { selection.remove(service.id) }
                                            }))
                                        .toggleStyle(.checkbox).foregroundStyle(.primary)
                                    Spacer()
                                    if model.conflicts.contains(service.localPort) {
                                        Button("端口被占用，自动更换") { model.resolvePort(service) }
                                            .buttonStyle(.borderless).foregroundStyle(.orange)
                                    }
                                    Text("Mac \(String(service.localPort))  →  Linux \(String(service.remotePort ?? 0))")
                                        .font(.system(size: 12, design: .monospaced))
                                }
                            }
                            Text("仅选中的服务会启用。Linux 将授权端口 \(ports.isEmpty ? "—" : ports.formattedPorts)。").font(.caption)
                        }
                    }
                    Divider().padding(.leading, 61)
                    step(3, "粘贴一次性配对码") {
                        Text("复制终端输出的整段 jkbridge:// 地址。即使提示中写着 Windows，此码也适用于 Mac。")
                        HStack(spacing: 12) {
                            SecureField("jkbridge://…", text: $code).textFieldStyle(.roundedBorder).controlSize(.large)
                                .onSubmit { if ready { requestPair() } }
                            Button("粘贴") { code = NSPasteboard.general.string(forType: .string) ?? "" }.controlSize(.large)
                        }
                        Text("默认 10 分钟内有效，成功后失效。配对码不会写入磁盘。").font(.caption)
                    }
                }
                HStack {
                    if model.paired {
                        Button("返回设备详情") { setup = false; code = "" }.buttonStyle(.borderless)
                    } else {
                        Button("导入 Windows 服务列表…") { model.importProfile() }.buttonStyle(.borderless)
                    }
                    Spacer()
                    if model.busy { ProgressView().controlSize(.small) }
                    Button(model.busy ? "正在配对…" : "配对并连接") { requestPair() }
                        .buttonStyle(ActionStyle()).disabled(!ready)
                }
            }
        }
        .disabled(model.busy || model.readOnly)
        .onAppear {
            reset()
            setup = !model.config.missing.isEmpty
            model.refreshNetwork()
        }
        .onChange(of: model.config.services) { old, new in
            if old.map(\.id) != new.map(\.id) || old.map(\.enabled) != new.map(\.enabled) { reset() }
        }
        .alert("更新配对和端口授权？", isPresented: $confirming) {
            Button("确认配对") { submit() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("这会断开当前隧道并使用新配对码固定主机密钥。请确认配对码来自可信的 Linux 终端。原设备上的旧授权需在该设备上单独撤销。")
        }
        .alert("移除这台 Mac 上的配对记录？", isPresented: $forgetting) {
            Button("移除配对", role: .destructive) { model.forget(); reset() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将断开连接并保留服务列表和专用密钥。此操作不会撤销 Linux 上的公钥授权，建议先复制撤销命令并在 Linux 上运行。")
        }
    }

    var ready: Bool { !model.busy && !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !ports.isEmpty }
    func reset() { selection = Set(model.config.tunnels.map(\.id)) }
    func requestPair() {
        if model.paired { confirming = true } else { submit() }
    }
    func submit() {
        let secret = code
        code = ""
        Task { await model.pair(secret, selection: selection) }
    }

    func step<C: View>(_ number: Int, _ title: String, @ViewBuilder content: () -> C) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Text("\(number)").font(.system(size: 13, weight: .bold, design: .rounded))
                .foregroundStyle(Color.brand).frame(width: 26, height: 26).background(Color.brand.opacity(0.12), in: Circle())
            VStack(alignment: .leading, spacing: 10) {
                Text(title).font(.system(size: 15, weight: .semibold)).padding(.top, 3)
                VStack(alignment: .leading, spacing: 10, content: content)
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).lineSpacing(2)
            }
        }.padding(.horizontal, 21).padding(.vertical, 19)
    }

    @ViewBuilder func paired(_ host: PairedHost) -> some View {
        Card {
            HStack(spacing: 14) {
                Image(systemName: "server.rack").font(.system(size: 26)).foregroundStyle(Color.brand)
                VStack(alignment: .leading, spacing: 5) {
                    Text(host.displayName).font(.title2.weight(.semibold))
                    Text(host.serverHost).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Spacer()
                Button("重新配对") { reset(); setup = true }.buttonStyle(ActionStyle())
            }.padding(22)
            Divider()
            InfoRow("隧道状态", value: model.phase.rawValue)
            InfoRow("SSH 账户", value: "\(host.sshUser) · 端口 \(host.sshPort)")
            InfoRow("Linux 授权端口", value: host.permitPorts.sorted().formattedPorts)
            if !model.config.unused.isEmpty {
                InfoRow("未使用的授权端口", value: "\(model.config.unused.formattedPorts)  ·  可重新配对收回")
            }
            DisclosureGroup("密钥与撤销授权", isExpanded: $showDetails) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Mac 公钥指纹").font(.headline)
                    Text(host.clientKeyFingerprint).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    Text("Linux 主机公钥").font(.headline)
                    Text(host.hostPublicKey).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    Text("在已配对的 Linux 终端运行下方命令，撤销此 Mac 的公钥授权。").foregroundStyle(.secondary)
                    Button("复制撤销命令") { model.copyHelper(removing: host) }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 10)
            }.padding(20)
        }
        HStack {
            Button("移除配对…", role: .destructive) { forgetting = true }
            Spacer()
            Button(model.connecting ? "断开连接" : "连接设备") { model.toggleConnection() }.buttonStyle(ActionStyle(primary: false))
        }
    }
}

struct InfoRow: View {
    var title: String
    var value: String
    init(_ title: String, value: String) { self.title = title; self.value = value }
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value).multilineTextAlignment(.trailing).textSelection(.enabled)
        }.padding(.horizontal, 22).padding(.vertical, 14)
    }
}

struct Preferences: View {
    @EnvironmentObject var model: BridgeModel
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Card {
                option("外观") {
                    Picker("", selection: model.setting(\.appearance)) {
                        Text("跟随系统").tag("system")
                        Text("浅色").tag("light")
                        Text("深色").tag("dark")
                    }.pickerStyle(.segmented).labelsHidden().frame(width: 242)
                }
                Divider().padding(.leading, 20)
                option("登录 Mac 时启动", note: model.loginPending ? "需要在系统设置中批准" : nil) {
                    Toggle("", isOn: Binding(get: { model.atLogin }, set: model.setLogin))
                }
                Divider().padding(.leading, 20)
                option("启动时自动连接", note: "Tailscale 就绪后连接已配对的 Linux 服务") {
                    Toggle("", isOn: model.setting(\.autoConnect))
                }
                Divider().padding(.leading, 20)
                option("连接时自动接通 Tailscale", note: "仅在启动连接或点击连接时，尝试接通已登录的同一网络") {
                    Toggle("连接时自动接通 Tailscale", isOn: model.setting(\.autoConnectTailscale))
                }
                Divider().padding(.leading, 20)
                option("网络恢复后自动重连", note: "主机密钥异常或端口冲突时停止重试") {
                    Toggle("", isOn: model.setting(\.autoRetry))
                }
            }.disabled(model.readOnly)
            Card {
                option("健康检查间隔") {
                    Picker("", selection: model.setting(\.interval)) {
                        ForEach([10, 30, 60, 120, 300], id: \.self) { Text("\($0) 秒").tag($0) }
                    }.labelsHidden().frame(width: 115)
                }
                Divider().padding(.leading, 20)
                option("服务异常通知", note: "在线服务首次检查失败时发送桌面通知") {
                    Toggle("", isOn: Binding(get: { model.config.alerts }, set: model.setAlerts))
                }
            }.disabled(model.readOnly)
            Card {
                option("服务迁移", note: "与 Windows 版共享 Linux 服务列表，不含密钥和设备授权") {
                    Button("导入…") { model.importProfile() }.disabled(model.readOnly)
                    Button("导出…") { model.exportProfile() }
                }
                Divider().padding(.leading, 20)
                option("本机数据", note: "包含设备信息和专用私钥，请勿分享整个目录") {
                    Button("在访达中显示") { NSWorkspace.shared.open(model.store.directory) }
                }
            }
            HStack {
                Text("JK Bridge for Mac   \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")")
                Spacer()
                Text("关闭窗口后，连接会保留在菜单栏。")
            }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 4)
        }.toggleStyle(.switch)
    }

    func option<C: View>(_ title: String, note: String? = nil, @ViewBuilder controls: () -> C) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 14, weight: .medium))
                if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer()
            controls().labelsHidden()
        }.padding(.horizontal, 20).frame(minHeight: note == nil ? 54 : 64)
    }
}

extension BridgeModel {
    func copyLog() {
        copy(events.reversed().map { "\($0.date.formatted(date: .omitted, time: .standard))  \($0.text)" }.joined(separator: "\n"))
    }
}

struct LogPage: View {
    @EnvironmentObject var model: BridgeModel
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("仅保留本次运行最近 200 条记录，退出时清空。").foregroundStyle(.secondary)
                Spacer()
                Button("刷新状态") { model.refreshNetwork(); model.refreshHealth() }
            }
            Card {
                if model.events.isEmpty { Text("暂无记录").foregroundStyle(.secondary).padding(24) }
                ForEach(model.events) { event in
                    HStack(alignment: .firstTextBaseline, spacing: 14) {
                        Text(event.date, style: .time).monospacedDigit().foregroundStyle(.secondary)
                        Image(systemName: event.problem ? "exclamationmark.triangle" : "circle.fill")
                            .font(.system(size: event.problem ? 12 : 7)).foregroundStyle(event.problem ? Color.orange : Color.brand)
                        Text(event.text).textSelection(.enabled)
                        Spacer()
                    }.padding(.horizontal, 20).padding(.vertical, 14)
                    if event.id != model.events.last?.id { Divider().padding(.leading, 20) }
                }
            }
        }
    }
}
