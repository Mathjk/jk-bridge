import Darwin
import Foundation
import XCTest
@testable import BridgeKit

// One disposable listener per test. No service discovery is run against this Mac.
private struct HealthFixture {
    let port: Int
    let request: Task<String, Never>
    var url: URL { URL(string: "http://127.0.0.1:\(port)/api/health")! }

    init(_ status: Int = 200, headers: String = "", body: String = "") throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EBADF) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(address.sin_len)
        let ready = withUnsafeMutablePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0 && listen(fd, 1) == 0
            }
        }
        guard ready else { close(fd); throw POSIXError(.EADDRNOTAVAIL) }
        port = Int(UInt16(bigEndian: address.sin_port))

        request = Task.detached {
            defer { close(fd) }
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&p, 1, 3000) > 0 else { return "timeout" }
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return "accept" }
            defer { close(client) }
            p.fd = client
            var buffer = [UInt8](repeating: 0, count: 8192)
            guard poll(&p, 1, 3000) > 0 else { return "timeout" }
            let count = recv(client, &buffer, buffer.count, 0)
            guard count > 0 else { return "" }
            var flag: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &flag, 4)
            let response = "HTTP/1.1 \(status) Test\r\nConnection: close\r\n\(headers)Content-Length: \(body.utf8.count)\r\n\r\n\(body)"
            _ = response.utf8CString.withUnsafeBytes { send(client, $0.baseAddress, $0.count - 1, 0) }
            return String(decoding: buffer.prefix(count), as: UTF8.self)
        }
    }
}

final class HealthTests: XCTestCase {
    func testLocalAddressValidation() {
        for allowed in ["http://127.0.0.1:8080/", "https://[::1]:443/"] {
            XCTAssertNotNil(LoopbackEndpoint(URL(string: allowed)!))
        }
        for invalid in ["http://localhost:80/", "http://127.0.0.2:80/", "http://[::]:80/",
                        "http://user@127.0.0.1:80/", "http://127.0.0.1:0/", "ftp://127.0.0.1:90/",
                        "http://127.0.0.1:80//host", "http://127.0.0.1:65536/"] {
            XCTAssertNil(LoopbackEndpoint(URL(string: invalid)!))
        }
    }

    func testListenerFilters() {
        let output = "p1\0cTest App\0\nf2\0n127.0.0.1:8080\0\nf3\0n*:80\0\nf4\0n192.0.2.1:23\0\n"
            + "p2\0cOther\0\nf5\0n[::1]:443\0\nf6\0n127.0.0.1:8080\0\nf7\0n127.0.0.1:6000\0\n"
        let listeners = LocalListener.parse(Data(output.utf8), excluding: [6000])
        XCTAssertEqual(listeners, [
            LocalListener(host: "::1", port: 443, process: "Other"),
            LocalListener(host: "127.0.0.1", port: 8080, process: "Test App")
        ])
        let many = (1...300).map { "n127.0.0.1:\($0)\0" }.joined()
        XCTAssertEqual(LocalListener.parse(Data(many.utf8), excluding: []).count, 256)
    }

    func testHeaderOnlyAndRedirect() async throws {
        let fixture = try HealthFixture(302, headers: "Location: /login\r\nSet-Cookie: test=value\r\n")
        let result = await ServiceProbe.check(url: fixture.url, mode: .http)
        let request = await fixture.request.value
        XCTAssertEqual(result, .healthy)
        XCTAssertTrue(request.hasPrefix("HEAD /api/health HTTP/1.1"))
        XCTAssertFalse(request.lowercased().contains("cookie:"))
        XCTAssertFalse(request.lowercased().contains("authorization:"))
    }

    func testDiscoveryProbesRoot() async throws {
        let fixture = try HealthFixture(503)
        let snapshot = try await LocalListener.snapshot(ownedBy: getpid())
        let listeners = LocalListener.parse(snapshot, excluding: []).filter {
            $0.host == "127.0.0.1" && $0.port == fixture.port
        }
        XCTAssertEqual(listeners.count, 1)
        let services = await ServiceProbe.identify(listeners, deadline: ProcessInfo.processInfo.systemUptime + 2)
        let request = await fixture.request.value
        XCTAssertEqual(services.first?.scheme, "http")
        XCTAssertEqual(services.first?.health, .warning("HTTP 503"))
        XCTAssertTrue(request.hasPrefix("HEAD / HTTP/1.1"))
    }

    func testJSONBoundAndBoolean() async throws {
        for (body, expected) in [
            (#"{"ok":true}"#, HealthResult.healthy),
            (#"{"ok":1}"#, HealthResult.warning("健康检查未返回 ok=true")),
            (String(repeating: " ", count: 65537), HealthResult.warning("健康检查响应超过 64 KiB"))
        ] {
            let fixture = try HealthFixture(body: body)
            let result = await ServiceProbe.check(url: fixture.url, mode: .jsonOk)
            let request = await fixture.request.value
            XCTAssertEqual(result, expected)
            XCTAssertTrue(request.hasPrefix("GET /api/health HTTP/1.1"))
        }
    }

    func testTCPSendsNoData() async throws {
        let fixture = try HealthFixture()
        let result = await ServiceProbe.check(url: fixture.url, mode: .tcp)
        let request = await fixture.request.value
        XCTAssertEqual(result, .healthy)
        XCTAssertEqual(request, "")
    }
}
