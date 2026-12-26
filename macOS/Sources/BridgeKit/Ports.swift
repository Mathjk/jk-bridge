import Darwin
import Foundation

public enum LocalPorts {
    /// Try a short-lived bind on our own loopback. Never listen, connect or stop another process.
    public static func available(_ port: Int) -> Bool {
        guard let number = UInt16(exactly: port), number > 0 else { return false }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
        address.sin_port = number.bigEndian
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }

    /// Try a small range for a convenient alternative, skipping other configured routes.
    public static func alternative(to port: Int, in services: [Service]) -> Int? {
        let reserved = Set(services.map(\.localPort))
        let start = port >= 1024 && port < 65524 ? port + 1 : 8080
        return (start..<(start + 12)).first { !reserved.contains($0) && available($0) }
    }
}
