import Darwin
import Foundation
import XCTest
@testable import BridgeKit

final class TunnelTests: XCTestCase {
    private let ip = "100.64.0.10"

    private func fixture() -> PairedHost {
        let prefix: [UInt8] = [0, 0, 0, 11] + Array("ssh-ed25519".utf8) + [0, 0, 0, 32]
        let blob = Data(prefix + Array(repeating: 11, count: 32))
        return PairedHost(serverHost: "lab.example.ts.net", tailnetDnsSuffix: "example.ts.net",
                          sshUser: "alice", hostPublicKey: "ssh-ed25519 " + blob.base64EncodedString(),
                          displayName: "Lab", clientKeyFingerprint: "SHA256:" + String(repeating: "A", count: 43),
                          sshPort: 22, permitPorts: [80, 8765])
    }

    private func status(running: Bool = true, peerOnline: Bool = true, ip: String? = nil,
                        name: String = "LAB.example.ts.net.", suffix: String = "Example.ts.net.",
                        duplicate: Bool = false) throws -> Tailnet {
        let peer: [String: Any] = ["DNSName": name, "TailscaleIPs": ["::1", ip ?? self.ip], "Online": peerOnline]
        let data = try JSONSerialization.data(withJSONObject: [
            "BackendState": running ? "Running" : "Stopped",
            "CurrentTailnet": ["MagicDNSSuffix": suffix],
            "Peer": duplicate ? ["a": peer, "b": peer] : ["a": peer]
        ])
        return try Tailnet(json: data)
    }

    func testResolvesOnlyExactOnlineTailnetPeer() throws {
        let snapshot = try status()
        XCTAssertTrue(snapshot.online)
        XCTAssertEqual(snapshot.peerCount, 1)
        XCTAssertTrue(snapshot.containsOnlinePeer(ipv4: ip))
        XCTAssertFalse(snapshot.containsOnlinePeer(ipv4: "::1"))
        XCTAssertEqual(try snapshot.resolve(fixture()), ip)
        for invalid in [try status(running: false), try status(peerOnline: false), try status(ip: "192.0.2.1"),
                        try status(name: "lab2.example.ts.net"), try status(suffix: "other.ts.net"),
                        try status(duplicate: true)] {
            XCTAssertThrowsError(try invalid.resolve(fixture()))
        }
        for invalid in ["100.63.255.255", "100.128.0.0", "100.064.0.10", ip + "\0", ip + " -v"] {
            XCTAssertFalse(Tailnet.isTailnetIPv4(invalid))
        }
        XCTAssertThrowsError(try Tailnet(json: Data("not status".utf8)))
    }

    func testIncompleteStatusRetriesWithoutAcceptingWrongNetwork() throws {
        for malformed in ["", "The Tailscale GUI failed to start.", "{\"BackendState\":"] {
            XCTAssertThrowsError(try Tailnet(json: Data(malformed.utf8))) { error in
                XCTAssertTrue((error as? TunnelFailure)?.retryable == true)
                XCTAssertFalse(error.localizedDescription.contains("GUI"))
            }
        }
        for transient in [try status(running: false), try status(peerOnline: false), try status(suffix: "")] {
            XCTAssertThrowsError(try transient.resolve(fixture())) { error in
                XCTAssertTrue((error as? TunnelFailure)?.retryable == true)
            }
        }
        for invalid in [try status(suffix: "other.ts.net"), try status(duplicate: true)] {
            XCTAssertThrowsError(try invalid.resolve(fixture())) { error in
                XCTAssertTrue((error as? TunnelFailure)?.retryable == false)
            }
        }
    }

    // Mimic the Mac app: exit 0 with non-JSON output unless forced into CLI mode.
    private func fakeCLI(in root: URL) throws -> URL {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let file = root.appendingPathComponent("Tailscale")
        let script = #"""
        #!/bin/sh
        set -e
        cd "$(dirname "$0")"
        if [ "$TAILSCALE_BE_CLI" != 1 ]; then
            echo 'Cannot run Tailscale GUI. Another instance is already running.'
            exit 0
        fi
        echo "$*" >> calls
        case "$*" in
            "status --json") cat snapshot ;;
            "up") echo 'private authentication link'; mv next snapshot ;;
            *) exit 1 ;;
        esac
        """#
        try script.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        return file
    }

    func testStatusForcesCLIAndRechecksAfterOptInResume() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Tailnet Test \(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let cli = try fakeCLI(in: root)
        let stopped = #"{"BackendState":"Stopped","HaveNodeKey":true,"CurrentTailnet":{"MagicDNSSuffix":"Example.ts.net."}}"#
        let running = #"{"BackendState":"Running","MagicDNSSuffix":"example.ts.net","Peer":{"1":{"DNSName":"lab.example.ts.net.","Online":true,"TailscaleIPs":["100.64.0.10"]}}}"#
        try Data(stopped.utf8).write(to: root.appendingPathComponent("snapshot"))
        try Data(running.utf8).write(to: root.appendingPathComponent("next"))
        let snapshot = try await Tailnet.status(executable: cli)
        XCTAssertFalse(snapshot.online)
        XCTAssertNotNil(snapshot.connectionHint)
        let calls = root.appendingPathComponent("calls")
        XCTAssertEqual(try String(contentsOf: calls, encoding: .utf8), "status --json\n")
        let online = try await Tailnet.resumeIfStopped(for: fixture(), executable: cli)
        XCTAssertEqual(try online.resolve(fixture()), ip)
        XCTAssertNil(online.connectionHint)
        XCTAssertEqual(try String(contentsOf: calls, encoding: .utf8), "status --json\nstatus --json\nup\nstatus --json\n")
    }

    func testNoResumeForUnknownOrOtherNetworksAndNoLoginAttempts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Tailnet Test \(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let cli = try fakeCLI(in: root)
        for (state, key, suffix) in [
            ("Stopped", false, "example.ts.net"), ("Stopped", true, ""), ("Stopped", true, "other.ts.net"),
            ("NeedsLogin", true, "example.ts.net"), ("NeedsMachineAuth", true, "example.ts.net"),
            ("Running", true, "example.ts.net"), ("Starting", true, "example.ts.net")
        ] {
            let data = try JSONSerialization.data(withJSONObject: [
                "BackendState": state, "HaveNodeKey": key, "MagicDNSSuffix": suffix
            ])
            try data.write(to: root.appendingPathComponent("snapshot"))
            let result = try await Tailnet.resumeIfStopped(for: fixture(), executable: cli)
            XCTAssertEqual(result.online, state == "Running")
        }
        XCTAssertFalse(try String(contentsOf: root.appendingPathComponent("calls"), encoding: .utf8).contains("up"))
    }

    func testStrictOpenSSHArguments() throws {
        let first = Forward(local: 8080, remote: 80)
        let plan = TunnelPlan(host: fixture(), address: ip, forwards: [first, Forward(local: 8765, remote: 8765)])
        let args = try plan.arguments()
        XCTAssertEqual(args.filter { $0 == "-L" }.count, 2)
        for arg in ["127.0.0.1:8080:127.0.0.1:80", "127.0.0.1:8765:127.0.0.1:8765", "ExitOnForwardFailure=yes",
                    "UserKnownHostsFile=./known_hosts", "StrictHostKeyChecking=yes", "IdentityFile=./id_ed25519",
                    "IdentityAgent=none", "BatchMode=yes", "HostKeyAlgorithms=ssh-ed25519", "GatewayPorts=no"] {
            XCTAssertTrue(args.contains(arg))
        }
        XCTAssertFalse(args.contains("-R"))
        XCTAssertEqual(args.last, ip)
        for bad in [[], [first, first], [Forward(local: 0, remote: 80)], [Forward(local: 8080, remote: 81)]] {
            XCTAssertThrowsError(try TunnelPlan(host: fixture(), address: ip, forwards: bad).arguments())
        }
        XCTAssertThrowsError(try TunnelPlan(host: fixture(), address: "127.0.0.1", forwards: [first]).arguments())

        // -G prints the effective configuration and exits without connecting.
        let ssh = Process()
        ssh.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        ssh.arguments = ["-G"] + args
        ssh.standardOutput = FileHandle.nullDevice
        ssh.standardError = FileHandle.nullDevice
        try ssh.run()
        ssh.waitUntilExit()
        XCTAssertEqual(ssh.terminationStatus, 0)
    }

    func testPinReplacesLinkWithoutFollowingIt() throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent("JK Bridge \(UUID().uuidString)")
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: directory) }
        let plan = TunnelPlan(host: fixture(), address: ip, forwards: [Forward(local: 8080, remote: 80)])
        let pin = directory.appendingPathComponent("known_hosts")
        let unrelated = directory.appendingPathComponent("fixture.txt")
        try Data("untouched".utf8).write(to: unrelated)
        try manager.createSymbolicLink(at: pin, withDestinationURL: unrelated)
        try plan.writePin(in: directory)
        XCTAssertEqual(try String(contentsOf: unrelated, encoding: .utf8), "untouched")
        XCTAssertEqual(try String(contentsOf: pin, encoding: .utf8), "jk-bridge-linux \(fixture().hostPublicKey)\n")
        let attributes = try manager.attributesOfItem(atPath: pin.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
    }

    func testExitClassificationIsRedacted() {
        for (input, kind) in [
            ("Host key verification failed", TunnelExit.hostKey), ("Permission denied (publickey)", .auth),
            ("channel 1 open failed: administratively prohibited", .denied), ("address already in use", .bind),
            ("connection refused", .refused), ("operation timed out", .timeout)
        ] {
            let exit = TunnelExit.classify(input + " sensitive-data", connected: false)
            XCTAssertEqual(exit, kind)
            XCTAssertFalse(exit.failure.localizedDescription.contains("sensitive-data"))
        }
        XCTAssertFalse(TunnelExit.hostKey.failure.retryable)
        XCTAssertTrue(TunnelExit.network.failure.retryable)
        XCTAssertEqual(TunnelExit.classify("connect failed: Connection refused", connected: true), .lost)
    }

    func testSupervisorAcknowledgesOwnedListenerAndReapsOnEOF() async throws {
        // Let macOS choose a free ephemeral loopback port for an isolated child process.
        let socketFD = socket(AF_INET, SOCK_STREAM, 0)
        guard socketFD >= 0 else { throw POSIXError(.EBADF) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        var length = socklen_t(address.sin_len)
        let allocated = withUnsafeMutablePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(socketFD, $0, length) == 0 && getsockname(socketFD, $0, &length) == 0
            }
        }
        close(socketFD)
        guard allocated else { throw POSIXError(.EADDRNOTAVAIL) }
        let port = Int(UInt16(bigEndian: address.sin_port))
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        child.arguments = ["-4", "-l", "127.0.0.1", String(port)]
        let control = Pipe()
        let ready = Pipe()
        let task = Task.detached {
            Tunnel.supervise(child, ports: [port], control: control.fileHandleForReading.fileDescriptor,
                             ready: ready.fileHandleForWriting.fileDescriptor)
        }
        var fd = pollfd(fd: ready.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while poll(&fd, 1, 0) == 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(fd.revents & Int16(POLLIN) != 0)
        XCTAssertTrue(child.isRunning)
        XCTAssertEqual(Tunnel.listenerPorts(of: child.processIdentifier), [port])
        try control.fileHandleForWriting.close()
        let result = await task.value
        XCTAssertNil(result)
        XCTAssertFalse(child.isRunning)
    }
}
