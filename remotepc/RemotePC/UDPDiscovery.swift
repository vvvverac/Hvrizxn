import Foundation
import Darwin

/// Listens for RemotePC Host beacons on UDP 47901 and broadcasts a discovery probe once a second.
final class UDPDiscovery {
    static let udpPort: UInt16 = 47901
    private let queue = DispatchQueue(label: "remotepc.discovery")
    private var fd: Int32 = -1
    private var running = false
    var onHost: ((String, Int, String) -> Void)?

    func start() {
        queue.async { [weak self] in
            self?.run()
        }
    }

    func stop() {
        running = false
        if fd >= 0 {
            close(fd)
            fd = -1
        }
    }

    private func run() {
        let s = socket(AF_INET, SOCK_DGRAM, 0)
        if s < 0 { return }
        fd = s
        var yes: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(s, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = CFSwapInt16HostToBig(UDPDiscovery.udpPort)
        addr.sin_addr = in_addr(s_addr: inet_addr("0.0.0.0"))
        let bound = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(s, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if bound != 0 {
            close(s)
            fd = -1
            return
        }
        running = true
        var buf = [UInt8](repeating: 0, count: 512)
        while running {
            sendDiscovery(s)
            var from = sockaddr_in()
            var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = buf.withUnsafeMutableBytes { raw -> Int in
                withUnsafeMutablePointer(to: &from) { fp in
                    fp.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        recvfrom(s, raw.baseAddress, raw.count, 0, sa, &fromLen)
                    }
                }
            }
            if n > 0 {
                let text = String(decoding: buf[0..<n], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                let parts = text.split(separator: " ").map(String.init)
                if parts.count >= 3 && parts[0] == "REMOTEPC_HOST" {
                    let ip = String(cString: inet_ntoa(from.sin_addr))
                    let port = Int(parts[2]) ?? 47900
                    let name = parts.count > 3 ? parts[3] : "PC"
                    DispatchQueue.main.async { [weak self] in
                        self?.onHost?(ip, port, name)
                    }
                }
            }
        }
    }

    private func sendDiscovery(_ s: Int32) {
        var to = sockaddr_in()
        to.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        to.sin_family = sa_family_t(AF_INET)
        to.sin_port = CFSwapInt16HostToBig(UDPDiscovery.udpPort)
        to.sin_addr = in_addr(s_addr: inet_addr("255.255.255.255"))
        let msg = Array("REMOTEPC_DISCOVER 1\n".utf8)
        _ = msg.withUnsafeBytes { raw -> Int in
            withUnsafePointer(to: &to) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    sendto(s, raw.baseAddress, msg.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }
}
