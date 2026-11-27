import Foundation

public struct InterfaceAddress: Equatable, Sendable {
    /// The system's name for the interface; `en0` is Wi-Fi on an iPhone.
    public let interface: String
    public let address: String
}

/// The IPv4 addresses this device can be reached at, Wi-Fi first. Loopback is left out.
public func localIPv4Addresses() -> [InterfaceAddress] {
    var found: [InterfaceAddress] = []
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0, let first = list else { return [] }
    defer { freeifaddrs(list) }
    for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
        let flags = Int32(entry.pointee.ifa_flags)
        guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
            let address = entry.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET)
        else { continue }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let length = socklen_t(address.pointee.sa_len)
        guard getnameinfo(address, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
        found.append(InterfaceAddress(interface: String(cString: entry.pointee.ifa_name), address: String(cString: host)))
    }
    return found.sorted { left, right in
        (left.interface == "en0" ? 0 : 1, left.interface, left.address)
            < (right.interface == "en0" ? 0 : 1, right.interface, right.address)
    }
}
