import SwiftUI
import BridgeKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        BridgeModel.shared.begin()
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationWillTerminate(_ notification: Notification) { BridgeModel.shared.shutdown() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main
struct BridgeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = BridgeModel.shared

    var body: some Scene {
        Window("JK Bridge", id: "main") {
            MainView()
                .environmentObject(model)
                .preferredColorScheme(model.colorScheme)
        }
        .defaultSize(width: 1040, height: 728)
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("添加 Linux 服务…") { model.add(local: false) }.keyboardShortcut("n")
                Button("添加本机服务…") { model.add(local: true) }.keyboardShortcut("n", modifiers: [.command, .shift])
                Divider()
                Button("导入服务列表…") { model.importProfile() }.keyboardShortcut("i", modifiers: [.command, .shift])
                Button("导出服务列表…") { model.exportProfile() }.keyboardShortcut("e", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .appSettings) {
                SettingsCommand(model: model)
            }
            CommandMenu("连接") {
                Button(model.connecting ? "断开连接" : model.needsPairing ? "设备配对" : "连接 Linux") {
                    model.toggleConnection()
                }.keyboardShortcut("k").disabled(model.busy)
                Button("刷新状态") { model.refreshNetwork(); model.refreshHealth() }.keyboardShortcut("r")
                Divider()
                Button("发现本机服务…") { model.sheet = .discover }.keyboardShortcut("d", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .help) {
                Link("JK Bridge 项目主页", destination: URL(string: "https://github.com/Mathjk/jk-bridge")!)
                Link("Linux 安装指南", destination: URL(string: "https://github.com/Mathjk/jk-bridge/blob/main/docs/INSTALLATION.zh-CN.md")!)
            }
        }

        MenuBarExtra {
            Tray(model: model)
        } label: {
            Image(systemName: model.connected ? "link.circle.fill" : "link.circle")
                .accessibilityLabel("JK Bridge")
        }
    }
}

struct SettingsCommand: View {
    @Environment(\.openWindow) var openWindow
    @ObservedObject var model: BridgeModel
    var body: some View {
        Button("设置…") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
            model.page = .settings
        }.keyboardShortcut(",")
    }
}

struct Tray: View {
    @Environment(\.openWindow) var openWindow
    @ObservedObject var model: BridgeModel
    func show(_ page: Page) {
        model.page = page
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }
    var body: some View {
        Text("JK Bridge · \(model.phase.rawValue)")
        Button(model.connecting ? "断开连接" : model.needsPairing ? "配对 Linux 设备…" : "连接 Linux") {
            if model.needsPairing { show(.pairing) } else { model.toggleConnection() }
        }.disabled(model.busy || model.readOnly)
        Divider()
        let favorites = model.config.services.filter { $0.enabled && $0.favorite }
        if !favorites.isEmpty {
            ForEach(favorites) { service in
                Button { model.open(service) } label: { Label(service.name, systemImage: service.symbol) }
                    .disabled(!model.canOpen(service))
            }
            Divider()
        }
        Button("显示 JK Bridge") { show(.all) }
        Button("设置…") { show(.settings) }
        Divider()
        Button("退出 JK Bridge") { NSApplication.shared.terminate(nil) }.keyboardShortcut("q")
    }
}

struct MainView: View {
    @EnvironmentObject var model: BridgeModel
    @Environment(\.colorScheme) var scheme

    var body: some View {
        HStack(spacing: 0) {
            Sidebar().frame(width: 208)
                .background(.thinMaterial)
            Divider().opacity(0.55)
            VStack(spacing: 0) {
                Header()
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        if model.readOnly {
                            Text("当前配置只读，请在设置中检查数据目录。").foregroundStyle(.orange)
                        }
                        if model.page.isLibrary { Library() }
                        else if model.page == .pairing { DevicePage() }
                        else if model.page == .settings { Preferences() }
                        else { LogPage() }
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(.horizontal, 32).padding(.bottom, 30).padding(.top, 6)
                }
                .id(model.page)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(scheme == .dark ? Color(rgb: 0x1b1c20) : Color(rgb: 0xfcfcfe))
        }
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 915, minHeight: 630)
        .tint(.brand)
        .overlay(alignment: .bottom) {
            if !model.message.isEmpty {
                Label(model.message, systemImage: "checkmark.circle.fill")
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(.white)
                    .padding(.horizontal, 18).padding(.vertical, 11).background(.black.opacity(0.83), in: Capsule())
                    .shadow(color: .black.opacity(0.15), radius: 10, y: 3).padding(.bottom, 24)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .animation(.easeInOut(duration: 0.18), value: model.message)
        .sheet(item: $model.sheet) { sheet in
            Group {
                switch sheet {
                case .edit(let service): ServiceEditor(service: service)
                case .discover: Discovery()
                case .review(let entries): Review(entries: entries)
                case .control(let service): ControlPanel(target: service)
                }
            }.environmentObject(model).tint(.brand).preferredColorScheme(model.colorScheme)
        }
        .alert("JK Bridge", isPresented: Binding(get: { model.alert != nil && model.sheet == nil }, set: { if !$0 { model.alert = nil } })) {
            Button("知道了", role: .cancel) { model.alert = nil }
        } message: { Text(model.alert ?? "") }
        .alert("移除这项服务？", isPresented: Binding(get: { model.deleteTarget != nil }, set: { if !$0 { model.deleteTarget = nil } }),
               presenting: model.deleteTarget) { service in
            Button("移除", role: .destructive) { model.delete(service) }
            Button("取消", role: .cancel) {}
        } message: { service in
            Text("“\(service.name)”将从列表中移除。原服务会继续运行。" + (service.local ? "" : "如需收回 Linux 端口授权，请重新配对。"))
        }
    }
}

struct Sidebar: View {
    @EnvironmentObject var model: BridgeModel
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 40, height: 40)
                Text("JK Bridge").font(.system(size: 19, weight: .bold, design: .rounded))
            }
            .padding(.leading, 7).padding(.top, 48).padding(.bottom, 28)
            section("服务", pages: [.all, .favorites, .linux, .local])
            section("管理", pages: [.pairing, .log]).padding(.top, 26)
            Spacer(minLength: 30)
            Button { model.refreshNetwork() } label: {
                HStack(spacing: 9) {
                    StatusDot(color: model.networkOK ? .emerald : .orange)
                    Text(model.networkOK ? "Tailscale 已连接" : model.checkingNetwork ? "正在检查网络" : "Tailscale 未连接")
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                    Spacer()
                    Image(systemName: "arrow.clockwise").font(.caption).foregroundStyle(.secondary)
                }.padding(12).contentShape(Rectangle())
            }.buttonStyle(.plain).help(model.networkOK ? "刷新 Tailscale 状态" : model.networkIssue)
            Divider().padding(.horizontal, 8).padding(.bottom, 9)
            nav(.settings)
        }
        .padding(.horizontal, 14).padding(.bottom, 17)
        .disabled(model.busy)
    }

    func section(_ title: String, pages: [Page]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                .padding(.leading, 12).padding(.bottom, 6)
            ForEach(pages, id: \.self) { nav($0) }
        }
    }

    func nav(_ page: Page) -> some View {
        let selected = model.page == page
        return Button { model.page = page } label: {
            HStack(spacing: 11) {
                Image(systemName: selected && [.all, .favorites].contains(page) ? page.icon + ".fill" : page.icon)
                    .font(.system(size: 15, weight: .medium)).frame(width: 19)
                    .foregroundStyle(selected ? Color.brand : .secondary)
                Text(page.rawValue).font(.system(size: 14, weight: selected ? .semibold : .regular))
                Spacer()
                if page == .all {
                    Text("\(model.config.services.count)").font(.system(size: 12, weight: .medium)).opacity(0.76)
                }
            }
            .padding(.horizontal, 12).frame(height: 38).contentShape(Rectangle())
            .foregroundStyle(selected ? Color.brand : Color.primary)
            .background(selected ? Color.brand.opacity(0.13) : .clear, in: RoundedRectangle(cornerRadius: 9))
        }.buttonStyle(HoverStyle())
    }
}

struct Header: View {
    @EnvironmentObject var model: BridgeModel
    @FocusState var searching: Bool
    var body: some View {
        HStack(spacing: 12) {
            Text(model.page.rawValue).font(.system(size: 25, weight: .bold))
            Spacer()
            if model.page.isLibrary {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("搜索服务或端口", text: $model.search).textFieldStyle(.plain).focused($searching)
                    if !model.search.isEmpty {
                        Button { model.search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }.buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10).frame(width: 190, height: 33)
                .background(Color.secondary.opacity(0.09), in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(searching ? Color.brand.opacity(0.8) : .clear, lineWidth: 1.5))
                .background(Button("") { searching = true }.keyboardShortcut("f").hidden())
                Menu {
                    Button("Linux 隧道…") { model.add(local: false) }
                    Button("本机服务…") { model.add(local: true) }
                    Button("发现本机服务…") { model.sheet = .discover }
                    Divider()
                    Button("配置 Linux 服务控制…") { model.addControl() }
                    Divider()
                    Button("导入服务列表…") { model.importProfile() }
                    Button("导出服务列表…") { model.exportProfile() }
                } label: {
                    Label("添加服务", systemImage: "plus")
                }
                .menuStyle(.borderlessButton).fixedSize()
                .padding(.horizontal, 11).frame(height: 33)
                .background(Color.brand.opacity(0.10), in: RoundedRectangle(cornerRadius: 9))
                .foregroundStyle(Color.brand).disabled(model.readOnly)
            } else if model.page == .log {
                Button("复制日志") { model.copyLog() }.disabled(model.events.isEmpty)
                Button("清空") { model.clearLog() }.disabled(model.events.isEmpty)
            } else if model.page == .pairing {
                Button { model.refreshNetwork() } label: { Label("检查网络", systemImage: "arrow.clockwise") }
                    .disabled(model.checkingNetwork || model.busy)
            }
        }
        .frame(height: 40).padding(.horizontal, 32).padding(.top, 37).padding(.bottom, 18)
    }
}
