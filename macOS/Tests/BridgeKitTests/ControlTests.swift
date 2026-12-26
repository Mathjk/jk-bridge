import Darwin
import Foundation
import XCTest
@testable import BridgeKit

final class ControlTests: XCTestCase {
    private let token = "fixture-control-value"
    private var target: Service { Service.samples[0] }
    private var ctl: Service {
        Service(id: "jkbridge-ctl", name: "Control", localPort: 8890, remotePort: 8890)
    }

    func testExactControlRequests() throws {
        for (action, path, method) in [
            (ControlAction.status, "/api/status/overleaf", "GET"),
            (.log, "/api/log/overleaf?lines=100", "GET"),
            (.restart, "/api/restart/overleaf", "POST")
        ] {
            let request = try ServiceControl.makeRequest(action, target: target, via: ctl, token: token)
            XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:8890" + path)
            XCTAssertEqual(request.httpMethod, method)
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-JKBridge-Restart-Token"), token)
            XCTAssertFalse(request.httpShouldHandleCookies)
            XCTAssertEqual(request.httpBody, method == "POST" ? Data("{}".utf8) : nil)
        }
    }

    func testRejectsInvalidCredentialsAndRoutesBeforeSending() {
        for invalid in ["", " ", "x\r\ny", "\0", "x y", String(repeating: "a", count: 257)] {
            XCTAssertThrowsError(try ServiceControl.makeRequest(.status, target: target, via: ctl, token: invalid))
        }
        let edits: [(inout Service) -> Void] = [
            { $0.id = "not-control" }, { $0.remotePort = nil }, { $0.host = "192.0.2.1" },
            { $0.enabled = false }, { $0.localPort = 8080 }
        ]
        for edit in edits {
            var invalid = ctl
            edit(&invalid)
            XCTAssertThrowsError(try ServiceControl.makeRequest(.restart, target: target, via: invalid, token: token))
        }
        var invalid = target
        invalid.id = "other/../overleaf"
        XCTAssertThrowsError(try ServiceControl.makeRequest(.log, target: invalid, via: ctl, token: token))
    }

    func testServiceOwnedRestartRequiresMatchingPortAndPath() throws {
        var service = target
        service.restartPath = "/api/restart"
        let own = try ServiceControl.makeRequest(.restartDirect, target: service, via: service, token: "")
        XCTAssertEqual(own.url?.absoluteString, "http://127.0.0.1:8080/api/restart")
        XCTAssertNil(own.value(forHTTPHeaderField: "X-JKBridge-Restart-Token"))

        var gateway = Service(id: "gateway", name: "Gateway", localPort: 4430, remotePort: 443)
        gateway.scheme = "https"
        XCTAssertThrowsError(try ServiceControl.makeRequest(.restartDirect, target: service, via: gateway, token: token))
        service.restartLocalPort = gateway.localPort
        let other = try ServiceControl.makeRequest(.restartDirect, target: service, via: gateway, token: token)
        XCTAssertEqual(other.url?.absoluteString, "https://127.0.0.1:4430/api/restart")
        for invalid in ["", "//other", "/%2fother", "/bad?cmd=1", "/bad#fragment", "/path/%2e%2e/other"] {
            service.restartPath = invalid
            XCTAssertThrowsError(try ServiceControl.makeRequest(.restartDirect, target: service, via: gateway, token: token))
        }
    }

    func testStatusLogAndRestartAcknowledgements() async throws {
        let state = try await exchange(.status, body: #"{"ok":true,"target":"overleaf","detail":"running"}"#)
        XCTAssertEqual(state, "running")
        let log = try await exchange(.log, mime: "text/plain", body: "first\n\(token)\nsecond")
        XCTAssertEqual(log, "first\n••••\nsecond")
        let result = try await exchange(.restart, body: #"{"ok":true,"restarting":"overleaf"}"#)
        XCTAssertTrue(result.contains("已接受"))
        let direct = try await exchange(.restartDirect, status: 204, body: "")
        XCTAssertTrue(direct.contains("已接受"))
    }

    func testRejectsRedirectsOversizedAndMismatchedRepliesWithoutLeakingBody() async throws {
        for (action, status, body) in [
            (ControlAction.log, 302, token), (.status, 401, token),
            (.log, 200, "{\"ok\":false,\"output\":\"\(token)\"}"),
            (.status, 200, String(repeating: "x", count: 65537)),
            (.restart, 200, #"{"ok":true,"restarting":"other"}"#),
            (.restartDirect, 200, #"{"ok":false,"detail":{"reason":"unavailable"}}"#)
        ] {
            do {
                _ = try await exchange(action, status: status, body: body)
                XCTFail("Unexpected acknowledgement")
            } catch let failure as BridgeError {
                XCTAssertFalse(failure.message.contains(token))
                if status == 302 { XCTAssertTrue(failure.message.contains("重定向")) }
                if body.count > 65536 { XCTAssertTrue(failure.message.contains("过大")) }
            }
        }
    }

    // Each request hits only this test's ephemeral IPv4 listener. The
    // listener sends a canned HTTP response and never executes an action.
    private func exchange(_ action: ControlAction, status: Int = 200, mime: String = "application/json",
                          body: String) async throws -> String {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EBADF) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        var length = socklen_t(address.sin_len)
        let listening = withUnsafeMutablePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0 && listen(fd, 1) == 0
            }
        }
        guard listening else { close(fd); throw POSIXError(.EADDRNOTAVAIL) }
        DispatchQueue.global().async {
            defer { close(fd) }
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&p, 1, 3000) > 0 else { return }
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            defer { close(client) }
            p.fd = client
            var buffer = [UInt8](repeating: 0, count: 8192)
            guard poll(&p, 1, 3000) > 0, recv(client, &buffer, buffer.count, 0) > 0 else { return }
            var flag: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &flag, 4)
            let redirect = status == 302 ? "Location: /other\r\n" : ""
            let headers = "HTTP/1.1 \(status) Test\r\n\(redirect)Connection: close\r\nContent-Type: \(mime)\r\n"
            let response = headers + "Content-Length: \(body.utf8.count)\r\n\r\n" + body
            _ = response.utf8CString.withUnsafeBytes { send(client, $0.baseAddress, $0.count - 1, 0) }
        }
        var service = target
        var route = ctl
        route.localPort = Int(UInt16(bigEndian: address.sin_port))
        if action == .restartDirect {
            service.localPort = route.localPort
            service.restartPath = "/test"
            route = service
        }
        return try await ServiceControl.perform(action, target: service, via: route, token: token)
    }
}
