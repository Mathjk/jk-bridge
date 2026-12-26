import CryptoKit
import Darwin
import Foundation

/// Only the public, length-prefixed OpenSSH key blob is handled by the app.
struct PairingKey {
    let text: String
    let fingerprint: String

    init?(_ line: String) {
        let parts = line.split(whereSeparator: \.isWhitespace)
        let prefix: [UInt8] = [0, 0, 0, 11] + Array("ssh-ed25519".utf8) + [0, 0, 0, 32]
        guard parts.count >= 2, parts[0] == "ssh-ed25519",
              let blob = Data(base64Encoded: String(parts[1])),
              blob.count == prefix.count + 32, blob.starts(with: prefix) else { return nil }
        text = "ssh-ed25519 " + blob.base64EncodedString()
        fingerprint = "SHA256:" + Data(SHA256.hash(data: blob)).base64EncodedString().dropLast()
    }

    private static let unsafe = PairingError("专用密钥目录或文件的类型、所有者或权限异常，已停止操作。")
    private static let unavailable = PairingError("无法创建或读取专用密钥，请检查 OpenSSH 和应用数据目录。")

    static func local(directory: URL, create: Bool) throws -> PairingKey {
        guard directory.isFileURL, directory.pathComponents.count > 2 else { throw unsafe }
        let manager = FileManager.default
        if create {
            var existing = directory
            while !manager.fileExists(atPath: existing.path) && existing.pathComponents.count > 1 {
                existing.deleteLastPathComponent()
            }
            try checkPath(existing)
            do {
                try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
            } catch { throw unavailable }
        }
        let key = directory.appendingPathComponent("id_ed25519")
        let sidecar = key.appendingPathExtension("pub")
        try checkDirectory(directory)
        if try !checkFile(key) {
            guard create else { throw PairingError("找不到这台 Mac 的专用私钥，请重新配对。") }
            guard try !checkFile(sidecar, secret: false) else {
                throw PairingError("密钥目录中只有公钥，缺少对应私钥。请先备份并移走旧公钥。")
            }
            _ = try keygen(["-q", "-t", "ed25519", "-N", "", "-C", "JK Bridge", "-f", key.path])
            guard try checkFile(key) else { throw unavailable }
        }
        // The .pub sidecar could be stale. Always derive the actual public key.
        let derived = try keygen(["-y", "-P", "", "-f", key.path])
        guard let result = PairingKey(derived) else { throw unavailable }
        // OpenSSH may consult the sidecar before it reads the private key.
        if try checkFile(sidecar, secret: false) {
            let current = try? String(contentsOf: sidecar, encoding: .utf8)
            if current.flatMap(PairingKey.init)?.text != result.text {
                guard create else { throw PairingError("专用公钥和私钥不匹配，请重新配对。") }
                do {
                    try Data("\(result.text) JK Bridge\n".utf8).write(to: sidecar, options: .atomic)
                } catch { throw unavailable }
            }
        }
        return result
    }

    private static func checkPath(_ directory: URL) throws {
        // macOS itself redirects /var and /tmp to /private. Reject other path redirections.
        let path = directory.standardizedFileURL.path
        let alias = ["/var", "/tmp"].contains { path == $0 || path.hasPrefix($0 + "/") }
        let expected = alias ? "/private" + path : path
        guard let actual = realpath(path, nil) else { throw unavailable }
        defer { free(actual) }
        guard String(cString: actual) == expected else { throw unsafe }
    }

    private static func checkDirectory(_ directory: URL) throws {
        try checkPath(directory)
        let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw unavailable }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == geteuid(),
              fchmod(descriptor, 0o700) == 0 else { throw unsafe }
    }

    private static func checkFile(_ url: URL, secret: Bool = true) throws -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return false }
            throw unavailable
        }
        guard info.st_uid == geteuid(), info.st_nlink == 1,
              (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= 8192 else { throw unsafe }
        if secret {
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard fd >= 0 else { throw unsafe }
            defer { close(fd) }
            var opened = stat()
            guard fstat(fd, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino,
                  fchmod(fd, 0o600) == 0 else { throw unsafe }
        }
        return true
    }

    private static func keygen(_ arguments: [String]) throws -> String {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.environment = ["SSH_ASKPASS_REQUIRE": "never"]
        do { try process.run() } catch { throw unavailable }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw unavailable }
        return String(decoding: data, as: UTF8.self)
    }
}
