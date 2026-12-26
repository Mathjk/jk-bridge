import Darwin
import Foundation

/// Owns one supervisor process. Closing the control pipe also stops SSH after an app crash.
public final class Tunnel: @unchecked Sendable {
    private final class Session {
        let child = Process()
        let control = Pipe()
        let ready = Pipe()
        var connected = false

        init(plan: TunnelPlan, directory: URL) throws {
            _ = try plan.arguments()
            try plan.writePin(in: directory)
            let executable = Bundle.main.executableURL?.deletingLastPathComponent()
            let bundled = executable?.deletingLastPathComponent()
                .appendingPathComponent("Helpers/JKBridgeSupervisor")
            let built = executable?.appendingPathComponent("JKBridgeSupervisor")
            let helper = executable?.lastPathComponent == "MacOS" ? bundled : built
            guard let helper, FileManager.default.isExecutableFile(atPath: helper.path) else {
                throw TunnelExit.startup.failure
            }
            child.executableURL = helper
            child.currentDirectoryURL = directory
            child.standardInput = control
            child.standardOutput = ready
            child.standardError = FileHandle.nullDevice
            child.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin"]
            let writer = control.fileHandleForWriting
            do {
                let payload = try JSONEncoder().encode(plan) + [0x0a]
                guard payload.count <= 65536,
                      fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw TunnelExit.invalid.failure }
                try child.run()
                try writer.write(contentsOf: payload)
            } catch {
                try? writer.close()
                throw TunnelExit.startup.failure
            }
        }

        var failure: TunnelFailure? {
            guard !child.isRunning else { return nil }
            return (TunnelExit(rawValue: child.terminationStatus) ?? (connected ? .lost : .startup)).failure
        }

        func checkReady() throws -> Bool {
            if let failure { throw failure }
            var descriptor = pollfd(fd: ready.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
            if poll(&descriptor, 1, 0) > 0 && descriptor.revents & Int16(POLLIN) != 0 {
                var byte: UInt8 = 0
                connected = read(descriptor.fd, &byte, 1) == 1 && byte == 1
            }
            return connected
        }

        func stop() {
            try? control.fileHandleForWriting.close()
            // A quick disconnect/reconnect must release old listeners before a new SSH can bind.
            let deadline = ContinuousClock.now.advanced(by: .milliseconds(700))
            while child.isRunning && ContinuousClock.now < deadline { usleep(5_000) }
        }
    }

    private let lock = NSLock()
    private var session: Session?
    private var previousFailure: TunnelFailure?

    public init() {}

    deinit { stop() }

    public var isRunning: Bool {
        lock.withLock { session?.connected == true && session?.child.isRunning == true }
    }

    public var failure: TunnelFailure? {
        lock.withLock { session?.failure ?? previousFailure }
    }

    public func start(host: PairedHost, address: String, forwards: [Forward], directory: URL) async throws {
        let current: Session = try lock.withLock {
            try Task.checkCancellation()
            guard session?.child.isRunning != true else { throw TunnelFailure("已有 SSH 隧道正在运行。") }
            previousFailure = nil
            session = nil
            do {
                let plan = TunnelPlan(host: host, address: address, forwards: forwards)
                let fresh = try Session(plan: plan, directory: directory)
                session = fresh
                return fresh
            } catch {
                previousFailure = error as? TunnelFailure
                throw error
            }
        }

        do {
            let deadline = ContinuousClock.now.advanced(by: .seconds(17))
            while ContinuousClock.now < deadline {
                try Task.checkCancellation()
                let ready = try lock.withLock {
                    guard session === current else { throw CancellationError() }
                    return try current.checkReady()
                }
                if ready { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw TunnelExit.timeout.failure
        } catch {
            lock.withLock {
                if session === current {
                    current.stop()
                    session = nil
                    previousFailure = error as? TunnelFailure
                }
            }
            throw error
        }
    }

    public func stop() {
        lock.withLock {
            session?.stop()
            session = nil
            previousFailure = nil
        }
    }
}
