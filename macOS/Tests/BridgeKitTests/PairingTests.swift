import Darwin
import XCTest
@testable import BridgeKit

final class PairingTests: XCTestCase {
    private let token = Data(repeating: 123, count: 32).base64EncodedString().dropLast()
    private var code: String { "jkbridge://100.64.0.10:5003/v1?token=\(token)" }

    private func key(_ value: UInt8 = 1) throws -> PairingKey {
        let prefix: [UInt8] = [0, 0, 0, 11] + Array("ssh-ed25519".utf8) + [0, 0, 0, 32]
        let blob = Data(prefix + Array(repeating: value, count: 32))
        return try XCTUnwrap(PairingKey("ssh-ed25519 " + blob.base64EncodedString()))
    }

    private func host(_ changes: [String: Any] = [:], client: PairingKey? = nil) throws -> PairedHost {
        let client = try client ?? key()
        var json: [String: Any] = [
            "protocolVersion": 1, "tailscaleIpv4": "100.64.0.10",
            "serverHost": "Worker.EXAMPLE.ts.net.", "tailnetDnsSuffix": "example.ts.net.",
            "sshUser": "alice", "sshPort": 22, "displayName": "worker",
            "hostPublicKey": try key(2).text, "clientKeyFingerprint": client.fingerprint,
            "permitPorts": [80, 8765]
        ]
        json.merge(changes) { _, new in new }
        let data = try JSONSerialization.data(withJSONObject: json)
        return try Pairing.receipt(data: data, endpoint: PairingCode(code), requested: [80, 8765],
                                   fingerprint: client.fingerprint)
    }

    func testEndpointIsStrictAndErrorNeverEchoesToken() throws {
        XCTAssertEqual(try Pairing.endpointIPv4(code: " \(code)\n"), "100.64.0.10")
        for (part, invalid) in [
            ("100.64", "100.63"), ("100.64", "100.128"), ("100.64", "user@100.64"),
            ("100.64", "100.064"), (".10:", ".256:"), ("5003", "0"), ("5003", "65536"),
            ("jkbridge", "http"), ("v1", "v2"), ("?token=", "?foo=1&token=")
        ] {
            XCTAssertThrowsError(try PairingCode(code.replacingOccurrences(of: part, with: invalid))) { error in
                XCTAssertFalse(error.localizedDescription.contains(self.token))
            }
        }
        for invalid in [code + "=", code + "#", code + "&a=1", String(code.dropLast()), code + "\r\nX: a"] {
            XCTAssertThrowsError(try PairingCode(invalid))
        }
        XCTAssertEqual(try Pairing.checkedPorts([8765, 80, 80]), [80, 8765])
        for invalid in [[], [0], [65536], Array(1...33)] {
            XCTAssertThrowsError(try Pairing.checkedPorts(invalid))
        }
    }

    func testReceiptAndPersistentState() throws {
        let result = try host(["displayName": "bad\nname", "permitPorts": [8765, 80]])
        XCTAssertEqual(result.displayName, "worker")
        XCTAssertEqual(result.serverHost, "worker.example.ts.net")
        XCTAssertEqual(result.permitPorts, [80, 8765])
        let stored = try JSONEncoder().encode(result)
        XCTAssertEqual(try JSONDecoder().decode(PairedHost.self, from: stored), result)
        let text = String(decoding: stored, as: UTF8.self)
        XCTAssertFalse(text.contains(token))
        XCTAssertFalse(text.contains("100.64.0.10"))
        let invalid: [[String: Any]] = [
            ["protocolVersion": 2], ["tailscaleIpv4": "127.0.0.1"], ["serverHost": "example.ts.net"],
            ["serverHost": "worker..example.ts.net"], ["serverHost": "evil-other.example.org"],
            ["serverHost": "-bad.example.ts.net"], ["tailnetDnsSuffix": "net"],
            ["sshUser": "-i"], ["sshUser": "alice@example"], ["sshPort": 0], ["sshPort": 65536],
            ["hostPublicKey": "ssh-ed25519 " + Data(repeating: 0, count: 51).base64EncodedString()],
            ["clientKeyFingerprint": try key(3).fingerprint], ["permitPorts": [80, 443]],
            ["permitPorts": [80, 8765, 8765]], ["permitPorts": [80, 8765, 443]]
        ]
        for edit in invalid { XCTAssertThrowsError(try host(edit)) }
    }

    func testHTTPExchangeWithoutNetwork() throws {
        let body = try JSONEncoder().encode(Pairing.PairingRequest(clientPublicKey: key().text, remotePorts: [80]))
        let request = try PairingTransport.request(PairingCode(code), body)
        let text = String(decoding: request, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("POST /v1/pair HTTP/1.0\r\n"))
        XCTAssertTrue(text.contains("\r\nAuthorization: Bearer \(token)\r\n"))
        XCTAssertEqual(text.components(separatedBy: token).count, 2)
        XCTAssertFalse(text.contains("?token="))

        var sockets: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else { return XCTFail("socketpair") }
        defer { sockets.forEach { close($0) } }
        let reply = Data("HTTP/1.0 200 OK\r\nContent-Length: 2\r\n\r\n{}".utf8)
        let written = reply.withUnsafeBytes { send(sockets[1], $0.baseAddress, $0.count, 0) }
        XCTAssertEqual(written, reply.count)
        shutdown(sockets[1], SHUT_WR)
        XCTAssertEqual(try PairingTransport().exchange(fd: sockets[0], packet: request), Data("{}".utf8))
        var sent = [UInt8](repeating: 0, count: request.count)
        XCTAssertEqual(recv(sockets[1], &sent, sent.count, MSG_DONTWAIT), request.count)
        XCTAssertEqual(Data(sent), request)
        for malformed in [
            "HTTP/1.1 307 Redirect\r\nLocation: https://example.invalid\r\n\r\n",
            "HTTP/1.0 401 Unauthorized\r\nContent-Length: 2\r\n\r\n{}",
            "HTTP/1.0 200 OK\r\nContent-Length: 65537\r\n\r\n{}",
            "HTTP/1.0 200 OK\r\nContent-Length: 1\r\n\r\n{}",
            "HTTP/1.0 200 OK\r\nContent-Length: 2\r\nContent-Length: 2\r\n\r\n{}",
            "HTTP/1.0 200 OK\r\nContent-Length: 2\r\nTransfer-Encoding: chunked\r\n\r\n{}"
        ] {
            XCTAssertThrowsError(try PairingTransport.response(Data(malformed.utf8)))
        }
    }

    func testDedicatedKeyReusePermissionsAndMismatch() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("Bridge Test \(UUID().uuidString)")
        defer { try? fm.removeItem(at: directory) }
        let secret = directory.appendingPathComponent("id_ed25519")
        XCTAssertThrowsError(try Pairing.verifyIdentity(host: host(), directory: directory))
        XCTAssertFalse(fm.fileExists(atPath: secret.path))

        let local = try PairingKey.local(directory: directory, create: true)
        let receipt = try host(client: local)
        try Pairing.verifyIdentity(host: receipt, directory: directory)
        XCTAssertThrowsError(try Pairing.verifyIdentity(host: host(), directory: directory))
        try Data("stale".utf8).write(to: secret.appendingPathExtension("pub"))
        XCTAssertThrowsError(try Pairing.verifyIdentity(host: receipt, directory: directory))
        let reused = try PairingKey.local(directory: directory, create: true)
        XCTAssertEqual(local.fingerprint, reused.fingerprint)
        try Pairing.verifyIdentity(host: receipt, directory: directory)
        XCTAssertEqual(try fm.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int, 0o700)
        XCTAssertEqual(try fm.attributesOfItem(atPath: secret.path)[.posixPermissions] as? Int, 0o600)
        try fm.removeItem(at: secret)
        XCTAssertThrowsError(try PairingKey.local(directory: directory, create: true))
        try fm.createSymbolicLink(at: secret, withDestinationURL: secret.appendingPathExtension("pub"))
        XCTAssertThrowsError(try PairingKey.local(directory: directory, create: true))
    }

    private var helperURL: URL {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { root.deleteLastPathComponent() }
        return root.appendingPathComponent("scripts/jkbridge-linux.py")
    }

    func testLinuxHelperWireCompatibilityInMemory() throws {
        // Feed the real Python handler a synthetic request over BytesIO. No
        // listening socket, Tailscale account or authorized_keys is involved.
        let endpoint = try PairingCode(code)
        let client = try key()
        let ports = [80, 8765]
        let payload = Pairing.PairingRequest(clientPublicKey: client.text, remotePorts: ports)
        let packet = try PairingTransport.request(endpoint, JSONEncoder().encode(payload))
        let fixture = """
        import contextlib, io, runpy, sys, types
        module = runpy.run_path(sys.argv[1])
        module['socket'].gethostname = lambda: 'worker'
        cls = module['PairingRequestHandler']
        def fake_install(home, key, ports):
            assert ports == [80, 8765]
            return dict(fingerprint=module['normalize_ed25519_key'](key)[1], backup=None, authorizedKeys='')
        cls._handle_pair.__globals__['install_authorized_key'] = fake_install
        handler = object.__new__(cls)
        handler.rfile = io.BytesIO(sys.stdin.buffer.read())
        handler.wfile = io.BytesIO()
        handler.client_address = ('100.64.0.10', 5003)
        handler.server = types.SimpleNamespace(
            identity=dict(dnsName='worker.example.ts.net', suffix='example.ts.net', ipv4='100.64.0.10'),
            token='\(token)', home=None, ssh_user='alice', ssh_port=22, failed_attempts=0,
            completed=False, host_public_key='\(try key(2).text)')
        with contextlib.redirect_stdout(io.StringIO()):
            handler.handle_one_request()
        sys.stdout.buffer.write(handler.wfile.getvalue())
        """
        let python = Process(), input = Pipe(), output = Pipe()
        python.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        python.arguments = ["-c", fixture, helperURL.path]
        python.standardInput = input
        python.standardOutput = output
        try python.run()
        try input.fileHandleForWriting.write(contentsOf: packet)
        try input.fileHandleForWriting.close()
        let response = output.fileHandleForReading.readDataToEndOfFile()
        python.waitUntilExit()
        XCTAssertEqual(python.terminationStatus, 0)
        let host = try Pairing.receipt(data: PairingTransport.response(response), endpoint: endpoint,
                                       requested: ports, fingerprint: client.fingerprint)
        XCTAssertEqual(host.permitPorts, ports)
        XCTAssertEqual(host.hostPublicKey, try key(2).text)
    }

    func testRemoveDoesNotRestoreOldGrantFromBackup() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConfigStore(directory: root)
        var client = Configuration()
        client.host = try host()
        try store.save(client)
        client.host = nil
        try store.save(client)
        try FileManager.default.removeItem(at: store.file)
        let result = try store.load()
        XCTAssertTrue(result.recovered)
        XCTAssertNil(result.value.host)
    }

    func testRevocationUsesOriginalEmbeddedHelperAndOnlyOwnFingerprint() throws {
        let helper = try Data(contentsOf: helperURL)
        let receipt = try host()
        let revoke = try Pairing.removalCommand(helper: helper, host: receipt)
        XCTAssertTrue(revoke.hasSuffix("\" remove --fingerprint '\(receipt.clientKeyFingerprint)'"))
        XCTAssertTrue(revoke.hasPrefix("python3 -c "))
        XCTAssertFalse(revoke.contains(token))
        XCTAssertThrowsError(try Pairing.removalCommand(helper: Data(), host: receipt))
    }

    func testPinnedOfflineCommand() throws {
        let helper = try Data(contentsOf: helperURL)
        XCTAssertThrowsError(try Pairing.command(helper: helper + Data([0])))
        let command = try Pairing.command(helper: helper)
        XCTAssertTrue(command.hasSuffix("\" pair"))
        XCTAssertFalse(command.contains("\n"))
        // --help stops at argparse before touching a network or a user profile.
        let python = Process()
        python.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        let source = try XCTUnwrap(command.split(separator: "\"").dropFirst().first)
        python.arguments = ["-c", String(source), "pair", "--help"]
        python.standardOutput = FileHandle.nullDevice
        try python.run()
        python.waitUntilExit()
        XCTAssertEqual(python.terminationStatus, 0)
    }
}
