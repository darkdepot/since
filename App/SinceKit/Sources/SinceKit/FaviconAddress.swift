import Foundation
import Darwin

enum FaviconAddress {
    static func host(_ raw: String) -> String {
        BuiltInLinkIcon.normalizedHost(raw).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    }

    static func permits(_ url: URL, host expected: String) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443,
              let raw = url.host, host(raw) == expected, publicHost(expected) else { return false }
        return true
    }

    static func publicHost(_ name: String) -> Bool {
        if let result = publicIP(name) { return result }
        guard name.contains("."), name != "localhost", !name.hasSuffix(".localhost") else { return false }
        return !["local", "internal", "lan", "home.arpa"].contains { name == $0 || name.hasSuffix("." + $0) }
    }

    /// nil is a DNS name; metrics must be an actual, public numeric IP.
    static func publicIP(_ raw: String) -> Bool? {
        let address = raw.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        var v4 = in_addr()
        if inet_pton(AF_INET, address, &v4) == 1 || inet_aton(address, &v4) == 1 {
            let n = UInt32(bigEndian: v4.s_addr)
            let a = n >> 24, b = (n >> 16) & 255, c = (n >> 8) & 255
            return !(a == 0 || a == 10 || a == 127 || a >= 224 ||
                (a == 100 && (64...127).contains(b)) || (a == 169 && b == 254) ||
                (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168) ||
                (a == 192 && b == 0 && (c == 0 || c == 2)) ||
                (a == 198 && (b == 18 || b == 19 || (b == 51 && c == 100))) ||
                (a == 203 && b == 0 && c == 113))
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, address, &v6) == 1 {
            let bytes = withUnsafeBytes(of: &v6) { Array($0) }
            if bytes.prefix(10).allSatisfy({ $0 == 0 }), bytes[10] == 255, bytes[11] == 255 {
                return publicIP(bytes.suffix(4).map(String.init).joined(separator: "."))
            }
            // Public IPv6 global unicast only; excludes ULA, link-local, loopback,
            // multicast, unspecified and scoped/IPv4-compatible local addresses.
            guard bytes[0] & 0xe0 == 0x20 else { return false }
            if bytes[0...3] == [0x20, 0x01, 0x0d, 0xb8] { return false }
            return true
        }
        // Colon/zone syntax cannot be a safe DNS name if numeric parsing failed.
        return address.contains(":") || address.contains("%") ? false : nil
    }
}
