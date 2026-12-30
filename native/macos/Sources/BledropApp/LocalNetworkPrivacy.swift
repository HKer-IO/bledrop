import Darwin
import Foundation

/// Best-effort Local Network TCC trigger (Apple TN3179).
/// Connecting a UDP socket to a local-network address surfaces the privacy
/// alert without sending traffic. No public API exists to show the alert.
enum LocalNetworkPrivacy {
    static func triggerAlert() {
        connectUDP(host: "224.0.0.251", port: 5353)  // mDNS multicast
        connectUDP(host: "255.255.255.255", port: 9)  // limited broadcast / discard
    }

    private static func connectUDP(host: String, port: UInt16) {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.stride)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { return }
        _ = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.stride))
            }
        }
    }
}
