import BridgeKit
import CryptoKit
import Security
import SwiftUI

/// Only explicit save / load actions access the user's login keychain.
/// Scope credentials to the pinned Linux identity and the exact control endpoint.
private struct ControlCredential {
    let account: String
    init(host: PairedHost, route: Service, actionPath: String) {
        let fields = [host.serverHost, host.hostPublicKey, host.sshUser, String(host.sshPort),
                      route.id, route.scheme, String(route.remotePort ?? 0), actionPath]
        account = SHA256.hash(data: Data(fields.joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.mathjk.jkbridge.control",
         kSecAttrAccount as String: account]
    }

    func load() throws -> String {
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let code = SecItemCopyMatching(lookup as CFDictionary, &value)
        if code == errSecItemNotFound { throw BridgeError("钥匙串里没有这个端点的令牌。") }
        guard code == errSecSuccess, let data = value as? Data, let token = String(data: data, encoding: .utf8)
        else { throw BridgeError("无法读取钥匙串。") }
        return token
    }

    func save(_ token: String) throws {
        guard !token.isEmpty, token.utf8.count <= 256, token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw BridgeError("请检查控制令牌格式。")
        }
        let data = [kSecValueData as String: Data(token.utf8)]
        var item = query
        item[kSecAttrLabel as String] = "JK Bridge · Linux 服务控制"
        item[kSecValueData as String] = Data(token.utf8)
        var code = SecItemAdd(item as CFDictionary, nil)
        if code == errSecDuplicateItem { code = SecItemUpdate(query as CFDictionary, data as CFDictionary) }
        guard code == errSecSuccess else { throw BridgeError("未能保存到钥匙串。") }
    }

    func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw BridgeError("未能移除钥匙串中的令牌。") }
    }
}

struct ControlPanel: View {
    @EnvironmentObject var model: BridgeModel
    @Environment(\.dismiss) var dismiss
    let target: Service
    @State private var token = ""
    @State private var output = ""
    @State private var busy = false
    @State private var direct = false
    @State private var confirmRestart = false
    @State private var confirmingRemoval = false
    @State private var error = false
    @State private var request: Task<Void, Never>?

    private var useDirect: Bool { direct || model.control == nil }
    private var route: Service? {
        if !useDirect { return model.control }
        let port = target.restartLocalPort == 0 ? target.localPort : target.restartLocalPort
        return model.config.tunnels.first { $0.localPort == port }
    }

    private var credentials: ControlCredential? {
        guard let host = model.config.host, let route else { return nil }
        return ControlCredential(host: host, route: route, actionPath: useDirect ? target.id + target.restartPath : "/api/")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                ServiceIcon(service: target)
                VStack(alignment: .leading) {
                    Text(target.name).font(.title2.bold()).lineLimit(1)
                    Text("Linux 服务控制 · \(target.id)").foregroundStyle(.secondary)
                }
                Spacer()
                if model.control != nil && !target.restartPath.isEmpty {
                    Picker("", selection: $direct) {
                        Text("控制守护进程").tag(false)
                        Text("自定义重启").tag(true)
                    }.pickerStyle(.segmented).labelsHidden().frame(width: 224)
                    .onChange(of: direct) { _, _ in token = ""; output = "" }
                    .disabled(busy)
                }
            }
            if let route {
                Text("Mac \(String(route.localPort)) → Linux \(String(route.remotePort ?? 0)) · \(useDirect ? target.restartPath : "jkbridge-ctl")")
                    .font(.system(.body, design: .monospaced)).textSelection(.enabled)
            } else {
                Text("对应的控制隧道未启用。").foregroundStyle(.orange)
            }
            HStack {
                SecureField(useDirect ? "重启令牌，依服务配置填写" : "jkbridge-ctl 控制令牌", text: $token)
                    .textFieldStyle(.roundedBorder).controlSize(.large)
                Menu("钥匙串") {
                    Button("读取令牌") {
                        credentialAction { token = try $0.load(); output = "已读取令牌。" }
                    }
                    Button("保存当前令牌") {
                        credentialAction { try $0.save(token); output = "已保存到本机钥匙串。" }
                    }.disabled(token.isEmpty)
                    Button("移除令牌…", role: .destructive) { confirmingRemoval = true }
                }.fixedSize()
            }.disabled(busy || route == nil)
            HStack {
                if !useDirect {
                    Button("查看状态") { perform(.status) }
                    Button("查看日志") { perform(.log) }
                }
                Spacer()
                Button("重启服务…", role: .destructive) { confirmRestart = true }
            }.disabled(busy || route == nil || !model.canOpen(target) || (!useDirect && token.isEmpty))
            ScrollView {
                Text(output.isEmpty ? "结果只在此窗口显示。令牌仅在你选择保存时写入钥匙串。" : output)
                    .font(.system(.body, design: .monospaced)).textSelection(.enabled)
                    .foregroundStyle(error ? .red : output.isEmpty ? .secondary : Color.primary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(13)
            }.frame(height: 225).background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
            HStack {
                if busy { ProgressView().controlSize(.small); Text("正在等待 Linux 响应…").foregroundStyle(.secondary) }
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.padding(25).frame(width: 630)
        .alert("重启“\(target.name)”？", isPresented: $confirmRestart) {
            Button("确认重启", role: .destructive) { perform(useDirect ? .restartDirect : .restart) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("这将向配对的 Linux 设备发送重启请求，可能中断其他人正在使用的服务。请先保存工作。")
        }
        .alert("移除钥匙串中的控制令牌？", isPresented: $confirmingRemoval) {
            Button("移除", role: .destructive) {
                credentialAction { try $0.remove(); token = ""; output = "本机已移除令牌。" }
            }
            Button("取消", role: .cancel) {}
        }
        .onDisappear { request?.cancel(); token = ""; output = "" }
    }

    private func credentialAction(_ action: (ControlCredential) throws -> Void) {
        guard let credentials else { return }
        do { try action(credentials); error = false }
        catch let problem { output = problem.localizedDescription; error = true }
    }

    private func perform(_ action: ControlAction) {
        guard let route, model.canOpen(target), model.canOpen(route), !busy else { return }
        let restart = action == .restart || action == .restartDirect
        busy = true
        output = ""
        error = false
        if restart { model.log("用户确认重启 Linux 端口 \(target.remotePort ?? 0) 对应的服务") }
        request = Task {
            defer { busy = false }
            do {
                guard model.canOpen(target), model.canOpen(route) else { throw BridgeError("SSH 连接已断开。") }
                let result = try await ServiceControl.perform(action, target: target, via: route, token: token)
                try Task.checkCancellation()
                output = result.isEmpty ? "没有返回内容。" : result
                if restart {
                    model.log("Linux 已接受重启请求")
                    try await Task.sleep(for: .seconds(3))
                    model.refreshHealth()
                }
            } catch let problem {
                if Task.isCancelled { return }
                if restart { model.log("重启请求未获确认", problem: true) }
                error = true
                output = problem.localizedDescription
            }
        }
    }
}
