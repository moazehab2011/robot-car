import Darwin
import Foundation

enum LocalNetwork {
    /// Addresses worth trying for the car: every /24 this phone is on, hotspot first.
    /// `bridge100` is the iPhone's own hotspot; `en0` is the Wi-Fi it has joined.
    static func candidateHosts() -> [String] {
        var hosts: [String] = []
        #if targetEnvironment(simulator)
        hosts.append("127.0.0.1")   // web/mock_car.py on this Mac
        #endif

        let addresses = interfaceAddresses()
        for name in ["bridge100", "en0"] {
            guard let own = addresses[name] else { continue }
            let parts = own.split(separator: ".")
            guard parts.count == 4 else { continue }
            let prefix = parts[0...2].joined(separator: ".")
            hosts += (1...254).map { "\(prefix).\($0)" }.filter { $0 != own }
        }
        return hosts
    }

    private static func interfaceAddresses() -> [String: String] {
        var result: [String: String] = [:]
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return result }
        defer { freeifaddrs(head) }

        var cursor = head
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let address = entry.pointee.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let status = getnameinfo(address, socklen_t(address.pointee.sa_len), &text, socklen_t(text.count), nil, 0, NI_NUMERICHOST)
            if status == 0 {
                result[String(cString: entry.pointee.ifa_name)] = String(cString: text)
            }
        }
        return result
    }
}
