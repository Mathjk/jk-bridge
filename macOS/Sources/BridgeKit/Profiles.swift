import Foundation

/// JK Bridge Service Profile V1 uses the original wire field names on both platforms.
public enum ServiceProfile {
    public static let limit = 1024 * 1024

    struct Profile: Codable {
        var format = "jkbridge-service-profile"
        var formatVersion = 1
        var displayName = "JK Bridge services"
        var services: [Entry]
    }

    struct Entry: Codable {
        var id, name, description, icon: String
        var enabled, favorite: Bool
        var windowsLocalPort, linuxLoopbackPort: Int
        var openUrl, healthPath, healthKind: String
        var restartPath: String?
        var restartLocalPort: Int?
        init(_ service: Service) {
            id = service.id
            name = service.name
            description = service.note
            icon = service.icon
            enabled = service.enabled
            favorite = service.favorite
            windowsLocalPort = service.localPort
            linuxLoopbackPort = service.remotePort ?? 0
            openUrl = service.address
            healthPath = service.healthPath
            switch service.mode {
            case .tcp: healthKind = "tcpConnect"
            case .http: healthKind = "httpStatus"
            case .jsonOk: healthKind = "jsonOk"
            }
            restartPath = service.restartPath
            restartLocalPort = service.restartLocalPort
        }

        func service() throws -> Service {
            var value = Service(id: id, name: name, icon: icon, localPort: windowsLocalPort, remotePort: linuxLoopbackPort)
            value.note = description
            value.enabled = enabled
            value.favorite = favorite
            value.scheme = openUrl.hasPrefix("https://") ? "https" : "http"
            guard openUrl.hasPrefix(value.origin + "/") else { throw BridgeError("导入的地址必须指向 127.0.0.1 并使用对应的本机端口。") }
            value.path = String(openUrl.dropFirst(value.origin.count))
            value.healthPath = healthPath
            switch healthKind {
            case "tcpConnect": value.mode = .tcp
            case "httpStatus": value.mode = .http
            case "jsonOk": value.mode = .jsonOk
            default: throw BridgeError("无法识别服务的健康检查类型。")
            }
            value.restartPath = restartPath ?? ""
            value.restartLocalPort = restartLocalPort ?? 0
            return value
        }
    }

    public static func encode(_ services: [Service]) throws -> Data {
        let tunnels = services.filter { !$0.local }
        guard !tunnels.isEmpty else { throw BridgeError("没有可导出的 Linux 服务。") }
        try Service.validate(tunnels)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(Profile(services: tunnels.map(Entry.init)))
        guard data.count <= limit else { throw BridgeError("服务配置超过 1 MB。") }
        return data
    }

    // JSONSerialization collapses repeated keys. In V1, only the root object
    // and the flat entries can have fields. Count separators outside strings.
    static func fieldCount(_ data: Data) -> Int {
        var quoted = false, escape = false, count = 0
        for byte in data {
            if escape { escape = false }
            else if byte == 92 && quoted { escape = true }
            else if byte == 34 { quoted.toggle() }
            else if byte == 58 && !quoted { count += 1 }
        }
        return count
    }

    public static func decode(_ data: Data) throws -> [Service] {
        guard data.count <= limit,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == ["format", "formatVersion", "displayName", "services"],
              let entries = object["services"] as? [[String: Any]],
              fieldCount(data) == object.count + entries.reduce(0, { $0 + $1.count }),
              entries.allSatisfy({ Set($0.keys).isSubset(of: ["id","name","description","icon","enabled","favorite",
                  "windowsLocalPort","linuxLoopbackPort","openUrl","healthPath","healthKind","restartPath","restartLocalPort"]) }),
              let profile = try? JSONDecoder().decode(Profile.self, from: data),
              !profile.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, profile.displayName.utf16.count <= 80,
              profile.displayName.rangeOfCharacter(from: .controlCharacters) == nil,
              profile.format == "jkbridge-service-profile", profile.formatVersion == 1, !profile.services.isEmpty else {
            throw BridgeError("请选择 JK Bridge 导出的 V1 服务列表（不超过 1 MB）。不能导入设备配置或密钥。")
        }
        let services = try profile.services.map { try $0.service() }
        try Service.validate(services)
        return services
    }
}
