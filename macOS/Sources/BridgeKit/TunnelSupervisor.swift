import Darwin
import Foundation

extension Tunnel {
    /// Entry point for the bundled JKBridgeSupervisor CLI, never the GUI process.
    public static func runSupervisor() -> Never {
        var line = [CChar](repeating: 0, count: 65537)
        let count = Int32(line.count)
        guard fgets(&line, count, stdin) != nil,
              let end = line.firstIndex(of: 10),
              let plan = try? JSONDecoder().decode(TunnelPlan.self, from: Data(bytes: line, count: end)),
              let arguments = try? plan.arguments() else { exit(TunnelExit.invalid.rawValue) }

        // A broken readiness pipe must not kill the supervisor before it can reap SSH.
        guard fcntl(STDOUT_FILENO, F_SETNOSIGPIPE, 1) == 0 else { exit(TunnelExit.startup.rawValue) }
        let ssh = Process()
        ssh.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        ssh.arguments = arguments
        ssh.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin"]
        let ports = Set(plan.forwards.map(\.local))
        let result = supervise(ssh, ports: ports, control: STDIN_FILENO, ready: STDOUT_FILENO)
        exit(result?.rawValue ?? 0)
    }

    static func supervise(_ ssh: Process, ports: Set<Int>, control: Int32, ready: Int32) -> TunnelExit? {
        let errors = Pipe()
        ssh.standardInput = FileHandle.nullDevice
        ssh.standardOutput = FileHandle.nullDevice
        ssh.standardError = errors
        do { try ssh.run() } catch { return .startup }
        defer {
            if ssh.isRunning {
                ssh.terminate()
                let deadline = ContinuousClock.now.advanced(by: .milliseconds(300))
                while ssh.isRunning && ContinuousClock.now < deadline { usleep(5_000) }
                if ssh.isRunning { kill(ssh.processIdentifier, SIGKILL) }
            }
            ssh.waitUntilExit()
        }

        var descriptors = [
            pollfd(fd: control, events: Int16(POLLIN), revents: 0),
            pollfd(fd: errors.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        ]
        var connected = false
        var diagnostic = Data()
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while true {
            // No commands are valid after the plan. Any input or EOF means stop.
            let event = poll(&descriptors, 2, connected ? 1_000 : 50)
            if event < 0 {
                if errno == EINTR { continue }
                return .startup
            }
            if descriptors[0].revents != 0 { return nil }
            if descriptors[1].revents != 0 {
                var buffer = [UInt8](repeating: 0, count: 4096)
                let n = read(descriptors[1].fd, &buffer, buffer.count)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else {
                    return TunnelExit.classify(String(decoding: diagnostic, as: UTF8.self), connected: connected)
                }
                diagnostic.append(contentsOf: buffer.prefix(n))
                diagnostic = diagnostic.suffix(8192)
                if TunnelExit.classify(String(decoding: diagnostic, as: UTF8.self), connected: connected) == .denied {
                    return .denied
                }
                continue
            }
            if !connected {
                if listenerPorts(of: ssh.processIdentifier) == ports {
                    var byte: UInt8 = 1
                    guard write(ready, &byte, 1) == 1 else { return nil }
                    connected = true
                } else if ContinuousClock.now >= deadline {
                    return .listeners
                }
            }
        }
    }

    /// A successful TCP connect alone could point to a different process. Inspect only
    /// our SSH child's own descriptors and require an exact set of loopback listeners.
    static func listenerPorts(of pid: pid_t) -> Set<Int>? {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0, size <= 1024 * 1024 else { return nil }
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 16)
        let bytes = fds.withUnsafeMutableBytes { raw in
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, raw.baseAddress, Int32(raw.count))
        }
        guard bytes > 0, Int(bytes) < fds.count * stride else { return nil }
        let expected = Int32(MemoryLayout<socket_fdinfo>.size)
        var ports = Set<Int>()
        for fd in fds.prefix(Int(bytes) / stride) where fd.proc_fdtype == PROX_FDTYPE_SOCKET {
            var info = socket_fdinfo()
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, expected) == expected,
                  info.psi.soi_kind == SOCKINFO_TCP else { continue }
            let tcp = info.psi.soi_proto.pri_tcp
            guard tcp.tcpsi_state == TSI_S_LISTEN else { continue }
            guard info.psi.soi_family == AF_INET,
                  tcp.tcpsi_ini.insi_laddr.ina_46.i46a_addr4.s_addr == INADDR_LOOPBACK.bigEndian else {
                return nil
            }
            let port = UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport)
            ports.insert(Int(UInt16(bigEndian: port)))
        }
        return ports
    }
}
