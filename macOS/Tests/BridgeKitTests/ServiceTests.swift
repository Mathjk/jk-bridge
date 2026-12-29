import Foundation
import XCTest
@testable import BridgeKit

final class ServiceTests: XCTestCase {
    func testBrowserAndHealthUseOnlyTheLocalPort() throws {
        var item = Service(name: "文档", localPort: 8080, remotePort: 80, path: "/project?view=grid#new")
        item.scheme = "https"
        try item.validate()
        XCTAssertEqual(item.url?.absoluteString, "https://127.0.0.1:8080/project?view=grid#new")
        XCTAssertEqual(item.healthURL?.absoluteString, "https://127.0.0.1:8080/project")
        item.host = "::1"
        XCTAssertThrowsError(try item.validate())
        item.remotePort = nil
        try item.validate()
        XCTAssertEqual(item.healthURL?.absoluteString, "https://[::1]:8080/project")
        for host in ["localhost", "::", "127.0.0.2", "example.invalid", "127.0.0.1@192.0.2.1"] {
            item.host = host
            XCTAssertNil(item.url)
            XCTAssertNil(item.healthURL)
            XCTAssertThrowsError(try item.validate())
        }
    }

    func testRejectsMalformedRoutesAndLabels() {
        let edits: [(inout Service) -> Void] = [
            { $0.id = "a\nb" }, { $0.id = "-abc" }, { $0.id = "UPPER" },
            { $0.name = " " }, { $0.name = String(repeating: "a", count: 81) },
            { $0.note = "\n" }, { $0.icon = "" }, { $0.scheme = "file" },
            { $0.localPort = 0 }, { $0.remotePort = 65536 },
            { $0.path = "//example.invalid" }, { $0.path = "/\\host" },
            { $0.path = "relative" }, { $0.path = "/bad%zz" }, { $0.path = "/a b" },
            { $0.healthPath = "/#fragment" }, { $0.healthPath = "//example.invalid/" },
            { $0.restartPath = "/bad?param=1" }, { $0.restartLocalPort = -1 }
        ]
        for edit in edits {
            var item = Service.samples[0]
            edit(&item)
            XCTAssertThrowsError(try item.validate())
        }
    }

    func testUniqueIdentityAndPortCapacity() throws {
        let tunnels = (0..<65).map { i in
            Service(id: "lab-\(i)", name: "Lab", localPort: 10000 + i, remotePort: 1000 + i % 32)
        }
        let locals = (0..<129).map { i in
            Service(id: "mac-\(i)", name: "Mac", localPort: 20000 + i)
        }
        try Service.validate(Array(tunnels.prefix(64)) + Array(locals.prefix(128)))
        XCTAssertThrowsError(try Service.validate(tunnels))
        XCTAssertThrowsError(try Service.validate(locals))

        var other = locals[0]
        other.id = tunnels[0].id
        XCTAssertThrowsError(try Service.validate([other, tunnels[0]]))
        other = locals[0]
        other.localPort = tunnels[0].localPort
        XCTAssertThrowsError(try Service.validate([other, tunnels[0]]))

        var extra = Service(name: "Extra", localPort: 30000, remotePort: 443)
        XCTAssertThrowsError(try Service.validate(Array(tunnels.prefix(32)) + [extra]))
        extra.enabled = false
        try Service.validate(Array(tunnels.prefix(32)) + [extra])
    }

    func testOnlyEnabledLinuxDestinationsRequireAuthorization() throws {
        var settings = Configuration()
        XCTAssertNil(settings.host)
        XCTAssertEqual(settings.ports, [80, 8765, 8793])
        let header: [UInt8] = [0, 0, 0, 11] + Array("ssh-ed25519".utf8) + [0, 0, 0, 32]
        let pub = Data(header + Array(repeating: 11, count: 32)).base64EncodedString()
        settings.host = PairedHost(serverHost: "lab.example.ts.net", tailnetDnsSuffix: "example.ts.net",
                                   sshUser: "user", hostPublicKey: "ssh-ed25519 " + pub,
                                   displayName: "Lab", clientKeyFingerprint: "SHA256:" + String(repeating: "A", count: 43),
                                   sshPort: 22, permitPorts: [80, 8793])
        settings.services[2].enabled = false
        settings.services.append(Service(name: "Second route", localPort: 8081, remotePort: 80))
        settings.services.append(Service(name: "Mac", localPort: 8082))
        try settings.validate()
        XCTAssertEqual(settings.tunnels.count, 3)
        XCTAssertEqual(settings.ports, [80, 8765])
        XCTAssertEqual(settings.missing, [8765])
        XCTAssertEqual(settings.unused, [8793])
    }

    func testWindowsV1ProfileRoundTripExcludesMacServices() throws {
        var entries = Service.samples
        entries[2].scheme = "https"
        entries[2].mode = .tcp
        entries[2].enabled = false
        entries[2].path = "/login?lang=zh#top"
        entries[2].restartPath = "/api/restart/news"
        entries[2].restartLocalPort = 8765
        let local = Service(name: "Only on Mac", localPort: 9123)
        let data = try ServiceProfile.encode(entries + [local])
        let json = String(decoding: data, as: UTF8.self)
        for field in ["windowsLocalPort", "linuxLoopbackPort", "httpStatus", "tcpConnect", "jsonOk"] {
            XCTAssertTrue(json.contains(field))
        }
        for field in ["Only on Mac", "clientKeyFingerprint", "sshUser", "hostPublicKey", "restartToken", "permitPorts"] {
            XCTAssertFalse(json.contains(field))
        }
        XCTAssertEqual(try ServiceProfile.decode(data), entries)
        XCTAssertThrowsError(try ServiceProfile.encode([local]))
    }

    func testOlderWindowsProfileAndInvalidInput() throws {
        let text = """
        {"format":"jkbridge-service-profile","formatVersion":1,"displayName":"Lab","services":[
          {"id":"test","name":"Example","description":"","icon":"Globe","enabled":true,"favorite":false,
           "windowsLocalPort":9001,"linuxLoopbackPort":443,"openUrl":"https://127.0.0.1:9001/secure",
           "healthPath":"/api/health","healthKind":"jsonOk"}
        ]}
        """
        let item = try XCTUnwrap(ServiceProfile.decode(Data(text.utf8)).first)
        XCTAssertEqual(item.mode, .jsonOk)
        XCTAssertEqual(item.restartPath, "")
        XCTAssertEqual(item.restartLocalPort, 0)
        XCTAssertEqual(item.remotePort, 443)
        XCTAssertEqual(item.healthURL?.absoluteString, "https://127.0.0.1:9001/api/health")

        for (find, replacement) in [
            (#""formatVersion":1"#, #""formatVersion":2"#),
            (#""displayName":"Lab""#, #""displayName":"Lab","sshUser":"unsafe""#),
            (#""id":"test""#, #""id":"test","restartToken":"unsafe""#),
            (#""displayName":"Lab""#, #""displayName":" ""#),
            (#""id":"test""#, #""id":"test","id":"test""#),
            (#""id":"test""#, #""id":"test","restartPath":"/restart","restartLocalPort":9002"#),
            ("jsonOk", "unsupported"), ("127.0.0.1", "192.0.2.1"),
            (":9001/secure", ":9002/secure"), ("/secure", "//example.invalid"),
            ("/api/health", "http://example.invalid"), ("https://", "file://")
        ] {
            let changed = text.replacingOccurrences(of: find, with: replacement)
            XCTAssertThrowsError(try ServiceProfile.decode(Data(changed.utf8)))
        }
        XCTAssertThrowsError(try ServiceProfile.decode(Data(repeating: 32, count: ServiceProfile.limit + 1)))
        XCTAssertThrowsError(try ServiceProfile.decode(JSONEncoder().encode(Configuration())))
    }

    func testLegacyConfigurationDoesNotEnableTailscaleResume() throws {
        let data = try JSONEncoder().encode(Configuration())
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("resumeTailscale"))
        var legacy = try JSONDecoder().decode(Configuration.self, from: data)
        XCTAssertFalse(legacy.autoConnectTailscale)
        XCTAssertTrue(legacy.autoConnect)
        XCTAssertTrue(legacy.autoRetry)
        legacy.autoConnectTailscale = true
        let saved = try JSONDecoder().decode(Configuration.self, from: JSONEncoder().encode(legacy))
        XCTAssertTrue(saved.autoConnectTailscale)
    }

    func testPrivateStorageValidationAndLastGoodBackup() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("Bridge Tests \(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let store = ConfigStore(directory: root)
        let initial = try store.load()
        XCTAssertFalse(initial.recovered)
        XCTAssertEqual(initial.value, Configuration())
        var first = initial.value
        first.autoConnect = false
        try store.save(first)
        var next = first
        next.interval = 60
        try store.save(next)
        XCTAssertEqual(try store.load().value, next)
        for (url, mode) in [(root, 0o700), (store.identity, 0o700), (store.file, 0o600), (store.backup, 0o600)] {
            XCTAssertEqual(try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, mode)
        }
        for invalid in [4, 3601] {
            var rejected = next
            rejected.interval = invalid
            XCTAssertThrowsError(try store.save(rejected))
        }
        XCTAssertEqual(try store.load().value, next)

        try Data("{".utf8).write(to: store.file)
        let restored = try store.load()
        XCTAssertTrue(restored.recovered)
        XCTAssertEqual(restored.value, first)
        try store.save(next)
        try Data("{".utf8).write(to: store.file)
        XCTAssertEqual(try store.load().value, first)
        try Data("[]".utf8).write(to: store.backup)
        XCTAssertThrowsError(try store.load())
    }

    func testLocalPortConflictAndAlternative() throws {
        XCTAssertFalse(LocalPorts.available(0))
        XCTAssertFalse(LocalPorts.available(65536))
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
        var size = socklen_t(addr.sin_len)
        let result = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, size) == 0 && getsockname(fd, $0, &size) == 0
            }
        }
        XCTAssertTrue(result)
        let port = Int(UInt16(bigEndian: addr.sin_port))
        XCTAssertFalse(LocalPorts.available(port))
        let blocked = Service(name: "Reserved", localPort: port + 1)
        let free = try XCTUnwrap(LocalPorts.alternative(to: port, in: [blocked]))
        XCTAssertNotEqual(blocked.localPort, free)
        XCTAssertNotEqual(free, port)
        XCTAssertTrue(LocalPorts.available(free))
    }

    func testRefusesSymlinkedSettingsAndKeyFolder() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let store = ConfigStore(directory: root)
        try store.prepare()
        let other = root.appendingPathComponent("other.json")
        try JSONEncoder().encode(Configuration()).write(to: other)
        try fm.createSymbolicLink(at: store.file, withDestinationURL: other)
        XCTAssertThrowsError(try store.load())
        try fm.removeItem(at: store.identity)
        try fm.createSymbolicLink(at: store.identity, withDestinationURL: root)
        XCTAssertThrowsError(try store.prepare())
    }
}
