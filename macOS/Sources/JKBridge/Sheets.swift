import BridgeKit
import SwiftUI

struct ServiceEditor: View {
    @EnvironmentObject var model: BridgeModel
    @Environment(\.dismiss) var dismiss
    @State var service: Service
    @State private var localPort: String
    @State private var remotePort: String
    @State private var error = ""
    @State private var tab = 0
    @State private var targetID: String
    @State private var restartPort: String

    init(service: Service) {
        _service = State(initialValue: service)
        _targetID = State(initialValue: service.id)
        _restartPort = State(initialValue: service.restartLocalPort == 0 ? "" : String(service.restartLocalPort))
        _localPort = State(initialValue: String(service.localPort))
        _remotePort = State(initialValue: String(service.remotePort ?? 0))
    }
    var isNew: Bool { !model.config.services.contains { $0.id == service.id } }
    var draft: Service {
        var edited = service
        edited.name = service.name.trimmingCharacters(in: .whitespacesAndNewlines)
        edited.localPort = Int(localPort) ?? 0
        if !edited.local { edited.remotePort = Int(remotePort) ?? 0 }
        if !edited.local {
            edited.restartLocalPort = restartPort.isEmpty || edited.restartPath.isEmpty ? 0 : (Int(restartPort) ?? -1)
            if isNew { edited.id = targetID }
        }
        return edited
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                ServiceIcon(service: service)
                Text((isNew ? "添加" : "编辑") + (service.local ? "本机服务" : " Linux 服务"))
                    .font(.title2.weight(.semibold))
                Spacer()
                Toggle("启用", isOn: $service.enabled).toggleStyle(.switch)
            }
            Picker("", selection: $tab) {
                Text("地址").tag(0)
                Text("健康检查").tag(1)
                if !service.local { Text("服务控制").tag(2) }
            }.labelsHidden().pickerStyle(.segmented)
            VStack(alignment: .leading, spacing: 16) {
            if tab == 0 {
            field("服务名称") {
                TextField("例如 JupyterLab", text: $service.name)
                Picker("图标", selection: $service.icon) {
                    ForEach(icons, id: \.self) { icon in
                        Image(systemName: Service(icon: icon).symbol).tag(icon)
                    }
                }.labelsHidden().frame(width: 68)
            }
            field("Mac 端口") {
                TextField("1–65535", text: $localPort)
                if service.local {
                    Picker("地址", selection: $service.host) {
                        Text("127.0.0.1").tag("127.0.0.1")
                        Text("[::1]").tag("::1")
                    }.frame(width: 190)
                } else {
                    Image(systemName: "arrow.right").foregroundStyle(.secondary)
                    Text("Linux 端口")
                    TextField("1–65535", text: $remotePort)
                }
            }
            field("打开路径") {
                Picker("协议", selection: $service.scheme) {
                    Text("http").tag("http")
                    Text("https").tag("https")
                }.labelsHidden().frame(width: 92)
                TextField("/", text: $service.path)
            }
            HStack {
                Image(systemName: "safari").foregroundStyle(Color.brand)
                Text(draft.url == nil ? "请检查网址与端口" : draft.address)
                    .font(.system(size: 12, design: .monospaced)).textSelection(.enabled).lineLimit(2)
                Spacer()
            }.padding(12).background(Color.brand.opacity(0.07), in: RoundedRectangle(cornerRadius: 9))
            Toggle("收藏到菜单栏", isOn: $service.favorite)
            } else if tab == 1 {
                VStack(alignment: .leading, spacing: 16) {
                    field("检查方式") {
                        Picker("", selection: $service.mode) {
                            Text("HTTP 状态").tag(HealthMode.http)
                            Text("TCP 连接").tag(HealthMode.tcp)
                            Text("JSON · ok").tag(HealthMode.jsonOk)
                        }.labelsHidden().pickerStyle(.segmented)
                    }
                    if service.mode != .tcp {
                        field("检查路径") { TextField("/", text: $service.healthPath) }
                    }
                    field("说明") { TextField("可选", text: $service.note) }
                    Text("HTTP 检查响应状态，JSON 要求返回 ok=true。自签名 HTTPS 服务可使用 TCP 检查，它只确认本机端口能建立连接。")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                if service.id == "jkbridge-ctl" {
                    Label("Linux 控制守护进程", systemImage: "server.rack").font(.headline)
                    Text("请先在 Linux 配置 jkbridge-ctl，默认端口为 8890。连接后，在各服务的菜单里选择“管理 Linux 服务”，即可使用控制令牌查看状态、日志或重启。")
                        .fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
                } else {
                    field("服务标识") {
                        TextField("例如 gpu-dashboard", text: $targetID).disabled(!isNew)
                    }
                    Text("使用 jkbridge-ctl 时，服务标识应与 Linux 上的目标一致。下列自定义重启选项仅供带有重启 API 的服务使用。")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    field("重启路径") { TextField("可选，例如 /api/restart", text: $service.restartPath) }
                    field("重启端口") { TextField("默认复用当前服务的 Mac 端口", text: $restartPort).disabled(service.restartPath.isEmpty) }
                }
            }
            }.frame(maxWidth: .infinity, minHeight: 222, alignment: .topLeading)
            if service.id == "jkbridge-ctl" && tab == 0 {
                Text("需要 Linux 端已配置 jkbridge-ctl。令牌在使用时单独输入。").foregroundStyle(.secondary)
            }
            if !error.isEmpty { Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            else if let port = draft.remotePort, service.enabled, let host = model.config.host, !host.permitPorts.contains(port) {
                Text("新端口需要重新配对。保存后，当前隧道会暂停，直到完成授权。").foregroundStyle(.orange)
            } else if !service.local && model.connected {
                Text("修改启用状态或端口后，将重新建立 SSH 隧道。").foregroundStyle(.secondary)
            }
            Divider()
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isNew ? "添加服务" : "保存修改") { save() }.keyboardShortcut(.defaultAction)
            }
        }
        .controlSize(.large).textFieldStyle(.roundedBorder).padding(26).frame(width: 530)
    }

    var icons: [String] {
        let defaults = ["Globe","Document","Gauge","Newspaper","Code","Chart","Terminal","Database"]
        return defaults.contains(service.icon) ? defaults : defaults + [service.icon]
    }

    func field<C: View>(_ label: String, @ViewBuilder content: () -> C) -> some View {
        HStack(spacing: 10) {
            Text(label).frame(width: 66, alignment: .leading)
            content()
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    func save() {
        if isNew && model.config.services.contains(where: { $0.id == draft.id }) {
            error = "服务标识已存在，请在“服务控制”中更换标识。"
            return
        }
        if model.update(draft) {
            if isNew && model.page != .pairing { model.page = service.local ? .local : .linux }
            model.search = ""
            model.notify(isNew ? "已添加服务" : "已保存修改")
            dismiss()
        } else {
            error = model.alert ?? "服务暂时无法保存，请稍后重试。"
            model.alert = nil
        }
    }
}

struct Discovery: View {
    @EnvironmentObject var model: BridgeModel
    @Environment(\.dismiss) var dismiss
    @State private var found: [DiscoveredService] = []
    @State private var scanning = true
    @State private var failure: String?
    @State private var runID = UUID()
    @State private var showTCP = false
    @State private var edit: Service?
    var shown: [DiscoveredService] { found.filter { showTCP || $0.scheme != "tcp" } }

    var body: some View {
        if let edit {
            ServiceEditor(service: edit)
        } else {
            VStack(alignment: .leading, spacing: 15) {
                Text("发现本机服务").font(.title2.weight(.semibold))
                Text("只检查这台 Mac 已监听的回环端口，跳过已保存的服务和 Linux 隧道。").foregroundStyle(.secondary)
                Divider()
                Group {
                    if scanning {
                        VStack(spacing: 12) { ProgressView(); Text("正在检查 HTTP 和 HTTPS…").foregroundStyle(.secondary) }
                    } else if shown.isEmpty {
                        ContentUnavailableView("未发现可添加的网页", systemImage: "network",
                                               description: Text(failure ?? "请先启动本机网页服务，或通过“添加服务”手动填写端口。"))
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 10) {
                                ForEach(Array(shown.enumerated()), id: \.offset) { _, item in
                                    HStack {
                                        Image(systemName: "globe").font(.title2).foregroundStyle(Color.brand)
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(item.process.isEmpty ? "本机服务" : item.process).font(.headline)
                                            Text("\(item.scheme)://\(item.host == "::1" ? "[::1]" : item.host):\(String(item.port))/")
                                                .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                                            if case .warning(let issue) = item.health { Text(issue).font(.caption).foregroundStyle(.orange) }
                                        }
                                        Spacer()
                                        Button("添加…") {
                                            var service = Service(name: String(item.process.prefix(60)) + " \(item.port)", localPort: item.port)
                                            service.host = item.host
                                            service.scheme = item.scheme
                                            if case .warning = item.health, item.scheme == "https" { service.mode = .tcp }
                                            edit = service
                                        }.disabled(item.scheme == "tcp")
                                    }.padding(.horizontal, 8)
                                    Divider()
                                }
                            }
                        }
                    }
                }.frame(maxWidth: .infinity).frame(height: 295)
                Divider()
                HStack {
                    Toggle("显示仅 TCP 监听的端口", isOn: $showTCP)
                    Spacer()
                    Button("重新检查") { runID = UUID() }.disabled(scanning)
                    Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }.padding(24).frame(width: 560)
                .task(id: runID) {
                    scanning = true
                    failure = nil
                    do {
                        found = try await ServiceProbe.discover(excluding: Set(model.config.services.map(\.localPort)))
                    } catch { failure = error.localizedDescription; found = [] }
                    scanning = false
                }
        }
    }
}

struct Review: View {
    let entries: [Service]
    @EnvironmentObject var model: BridgeModel
    @Environment(\.dismiss) var dismiss
    @State private var error = ""
    var previous: [Service] { model.config.services.filter { !$0.local } }
    var removed: [Service] { previous.filter { old in !entries.contains(where: { $0.id == old.id }) } }

    func status(_ item: Service) -> String {
        if previous.contains(item) { return "保留" }
        return previous.contains(where: { $0.id == item.id }) ? "修改" : "新增"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("预览导入的 Linux 服务").font(.title2.weight(.semibold))
            Text("将替换当前 Linux 服务列表。本机服务、密钥与设备授权保持不变。").foregroundStyle(.secondary)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 13) {
                    ForEach(entries + removed) { item in
                        HStack {
                            ServiceIcon(service: item)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.name).font(.headline)
                                Text("\(item.address) → Linux :\(String(item.remotePort ?? 0))")
                                    .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if !item.enabled { Text("已停用").foregroundStyle(.secondary) }
                            if removed.contains(item) { Text("移除").foregroundStyle(.red) }
                            else { Text(status(item)).foregroundStyle(Color.brand) }
                        }
                    }
                }
            }.frame(height: 268)
            if !error.isEmpty { Text(error).foregroundStyle(.red) }
            else { Text("仅导入你信任的服务列表。新增的 Linux 端口需重新配对。").font(.caption).foregroundStyle(.secondary) }
            Divider()
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("确认导入") {
                    var next = model.config
                    next.services = entries + next.services.filter(\.local)
                    if model.save(next) {
                        if model.page != .pairing { model.page = .all }
                        model.notify("已导入 \(entries.count) 个 Linux 服务")
                        dismiss()
                    } else { error = model.alert ?? "保存失败"; model.alert = nil }
                }.keyboardShortcut(.defaultAction)
            }
        }.frame(width: 530).padding(26)
    }
}
