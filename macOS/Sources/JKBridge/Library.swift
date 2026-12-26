import SwiftUI
import BridgeKit

struct Library: View {
    @EnvironmentObject var model: BridgeModel
    var body: some View {
        let query = model.search.trimmingCharacters(in: .whitespacesAndNewlines)
        let list = model.config.services.filter { s in
            (model.page != .favorites || s.favorite) && (model.page != .local || s.local) &&
            (model.page != .linux || !s.local) && (query.isEmpty ||
            [s.name,s.note,s.address,String(s.remotePort ?? 0)].joined(separator: " ").localizedCaseInsensitiveContains(query))
        }
        let linux = list.filter { !$0.local }
        let local = list.filter(\.local)
        if query.isEmpty && [.all,.linux].contains(model.page) {
            ConnectionCard()
        }
        if list.isEmpty && (!query.isEmpty || model.page == .favorites) {
            ContentUnavailableView(!query.isEmpty ? "没有匹配的服务" : "还没有收藏", systemImage: !query.isEmpty ? "magnifyingglass" : "star",
                                   description: Text(!query.isEmpty ? "请换个名称或端口试试。" : "点亮服务旁的星标，即可从菜单栏快速打开。"))
                .frame(height: 310)
        } else {
            if !linux.isEmpty || (query.isEmpty && [.all, .linux].contains(model.page)) {
                group(linux, local: false)
            }
            if !local.isEmpty || (query.isEmpty && [.all, .local].contains(model.page)) {
                group(local, local: true)
            }
        }
    }

    func group(_ items: [Service], local: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(local ? "本机服务" : "Linux 服务").font(.system(size: 16, weight: .semibold))
                Text("\(items.count)").font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                Spacer()
                if local && !items.isEmpty {
                    Button { model.sheet = .discover } label: { Label("发现服务", systemImage: "dot.radiowaves.left.and.right") }
                        .buttonStyle(.borderless).disabled(model.readOnly)
                } else if !local && !model.paired && !items.isEmpty {
                    Text("配对时可选择要连接的服务").font(.system(size: 12)).foregroundStyle(.secondary)
                }
                if !items.isEmpty && (local || model.connected) {
                    Button { model.refreshHealth() } label: { Image(systemName: "arrow.clockwise").frame(width: 20) }
                        .buttonStyle(.borderless).disabled(model.probing).help("刷新服务状态  ⌘R")
                }
            }.padding(.horizontal, 2)
            Card {
                if items.isEmpty {
                    HStack(spacing: 14) {
                        Image(systemName: local ? "macbook" : "server.rack")
                            .font(.system(size: 24)).foregroundStyle(.secondary).frame(width: 42)
                        Text(local ? "查找这台 Mac 上正在运行的网页服务" : "添加需要从 Linux 转发的网页服务")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            if local { model.sheet = .discover }
                            else { model.add(local: false) }
                        } label: {
                            Label(local ? "发现服务" : "添加服务", systemImage: local ? "dot.radiowaves.left.and.right" : "plus")
                        }.buttonStyle(ActionStyle(primary: false)).disabled(model.readOnly)
                    }.padding(.horizontal, 18).frame(height: 78)
                }
                ForEach(items) { service in
                    ServiceRow(service: service)
                    if service.id != items.last?.id { Divider().opacity(0.65).padding(.leading, 76) }
                }
            }
        }
    }
}

struct ConnectionCard: View {
    @EnvironmentObject var model: BridgeModel
    @Environment(\.colorScheme) var scheme

    var title: String {
        if model.busy { return "正在配对设备" }
        if let host = model.config.host { return host.displayName }
        return "连接你的 Linux 设备"
    }
    var subtitle: String {
        if !model.detail.isEmpty { return model.detail }
        if !model.paired { return "通过 Tailscale 和 SSH，在 Mac 上直接打开 Linux 网页服务。" }
        if !model.config.missing.isEmpty { return "Linux 端口 \(model.config.missing.formattedPorts) 需要重新授权。" }
        if model.config.tunnels.isEmpty { return "请先在下方的服务菜单中启用一个 Linux 服务。" }
        if model.connected { return "正在将 \(model.config.tunnels.count) 个 Linux 服务转发到这台 Mac。" }
        return "使用已配对的专用密钥建立 SSH 隧道。"
    }
    var action: String {
        if model.busy { return "正在配对" }
        if model.phase == .connected { return "断开连接" }
        if model.connecting { return "取消连接" }
        if model.needsPairing { return model.paired ? "重新配对" : "配对设备" }
        return "连接设备"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(title).font(.system(size: 21, weight: .semibold)).lineLimit(1)
                        if model.paired {
                            StatusDot(color: model.connected ? .emerald : .orange).padding(.leading, 8)
                            Text(model.phase.rawValue).foregroundStyle(.secondary)
                        }
                    }
                    Text(subtitle).font(.system(size: 13))
                        .foregroundStyle(.secondary).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 16) {
                        Button { model.toggleConnection() } label: {
                            HStack(spacing: 6) {
                                Image(systemName: model.connecting ? "stop.circle" : "link")
                                Text(action)
                            }
                        }
                        .buttonStyle(ActionStyle(primary: !model.connected))
                        .disabled(model.busy || model.readOnly || (model.paired && model.config.tunnels.isEmpty))
                        if model.paired {
                            Button("设备详情") { model.page = .pairing }.buttonStyle(.borderless)
                        }
                    }.padding(.top, 9)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 25)
                BridgeDrawing(active: model.connected).frame(minWidth: 205, idealWidth: 280, maxWidth: 290, maxHeight: 148)
                    .layoutPriority(-1)
            }
            .padding(.leading, 26).padding(.trailing, 16)
            .background(LinearGradient(colors: scheme == .dark
                  ? [Color(rgb: 0x292941),Color(rgb: 0x252f3b)]
                  : [Color(rgb: 0xefefff), Color(rgb: 0xeaf4ff)], startPoint: .topLeading, endPoint: .bottomTrailing))
            .clipShape(RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(Color.brand.opacity(0.09)))
        }
    }
}

struct ServiceRow: View {
    @EnvironmentObject var model: BridgeModel
    let service: Service
    @State private var hovered = false
    var status: (String, Color) {
        if !service.enabled { return ("已停用", .secondary) }
        if !service.local {
            if model.conflicts.contains(service.localPort) { return ("端口占用", .orange) }
            if !model.paired { return ("待配对", .secondary) }
            if let port = service.remotePort, model.config.missing.contains(port) { return ("待授权", .orange) }
            if !model.connected { return (model.phase == .connecting ? "连接中" : "未连接", .secondary) }
        }
        switch model.health[service.id] {
        case .healthy: return ("在线", .emerald)
        case .warning: return ("异常", .orange)
        case .offline: return ("离线", .secondary)
        case nil: return ("检查中", .brand)
        }
    }

    var hint: String {
        if case .warning(let text) = model.health[service.id] { return text }
        return service.note.isEmpty ? service.address : service.note
    }

    var body: some View {
        HStack(spacing: 14) {
            ServiceIcon(service: service)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 7) {
                    Text(service.name).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                    Button { model.change(service, \.favorite) } label: {
                        Image(systemName: service.favorite ? "star.fill" : "star").font(.system(size: 11))
                            .foregroundStyle(service.favorite ? Color(rgb: 0xf1ad31) : .secondary.opacity(0.55))
                            .frame(width: 16, height: 16)
                    }.buttonStyle(.plain).help(service.favorite ? "取消收藏" : "收藏到菜单栏").disabled(model.readOnly)
                }
                Text(service.address).font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(service.address)
            }.frame(maxWidth: .infinity, alignment: .leading)
            if let port = service.remotePort {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.right").font(.caption)
                    Text("Linux :\(String(port))").monospacedDigit()
                }.foregroundStyle(.secondary).font(.system(size: 12))
                    .frame(width: 106, alignment: .leading)
                    .help("Mac \(String(service.localPort)) → Linux 127.0.0.1:\(String(port))")
            }
            HStack(spacing: 8) {
                StatusDot(color: status.1)
                Text(status.0).font(.system(size: 12)).foregroundStyle(.secondary)
            }.frame(width: 70, alignment: .leading).help(hint)
            if model.canOpen(service) {
                Button("打开") { model.open(service) }.buttonStyle(.bordered).controlSize(.regular)
                    .help("使用默认浏览器打开")
            } else {
                Button { model.sheet = .edit(service) } label: { Image(systemName: "slider.horizontal.3").frame(width: 26, height: 26) }
                    .buttonStyle(HoverStyle()).foregroundStyle(.secondary).help("编辑服务").disabled(model.readOnly)
            }
            Menu { actions } label: {
                Image(systemName: "ellipsis").font(.system(size: 16, weight: .medium)).frame(width: 23, height: 25)
                    .contentShape(Rectangle())
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("服务操作")
        }
        .padding(.leading, 18).padding(.trailing, 15).frame(height: 77)
        .background(hovered ? Color.brand.opacity(0.035) : .clear)
        .contentShape(Rectangle()).onHover { hovered = $0 }
        .contextMenu { actions }
        .onTapGesture(count: 2) {
            if model.canOpen(service) { model.open(service) }
            else if !model.readOnly { model.sheet = .edit(service) }
        }
    }

    @ViewBuilder var actions: some View {
        Button("在浏览器中打开") { model.open(service) }.disabled(!model.canOpen(service))
        Button("复制本机网址") { model.copy(service.address) }
        if case .warning(let text) = model.health[service.id] { Text(text) }
        Divider()
        Group {
            if !service.local && (model.control != nil || !service.restartPath.isEmpty) {
                Button("管理 Linux 服务…") { model.sheet = .control(service) }
                    .disabled(!model.canOpen(service))
            }
            if !service.local && model.conflicts.contains(service.localPort) {
                Button("自动更换为可用端口") { model.resolvePort(service) }
            }
            Button("编辑服务…") { model.sheet = .edit(service) }
            Button(service.favorite ? "取消收藏" : "收藏到菜单栏") { model.change(service, \.favorite) }
            Button(service.enabled ? "停用" : "启用") { model.change(service, \.enabled) }
            Divider()
            Button("移除服务…", role: .destructive) { model.deleteTarget = service }
        }.disabled(model.readOnly)
    }
}

extension Array where Element == Int {
    var formattedPorts: String { map(String.init).joined(separator: "、") }
}
