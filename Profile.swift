import Darwin
import Foundation

struct Message: LocalizedError {
    let text: String
    init(_ text: String) { self.text = text }
    var errorDescription: String? { text }
}

struct Profile: Codable, Equatable {
    var ssid: String
    var address = ""
    var mask = ""
    var router = ""
    var dns = ""

    var ssidBytes: Data { Data(ssid.utf8) }

    static func dhcp(ssid: String) -> Profile { Profile(ssid: ssid, address: "") }

    // Old versions only saved fully validated fixed configurations.
    // Four empty fields therefore represent DHCP without a storage migration.
    var usesDHCP: Bool {
        [address, mask, router, dns].allSatisfy { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    var mode: Mode { usesDHCP ? .automatic : .fixed(self) }

    var servers: [String] {
        dns.components(separatedBy: CharacterSet(charactersIn: ",，;；").union(.whitespacesAndNewlines))
            .filter { !$0.isEmpty }
    }

    func validated() throws -> Profile {
        var p = self
        let whitespace = CharacterSet.whitespacesAndNewlines
        guard !ssid.trimmingCharacters(in: whitespace).isEmpty, ssid.utf8.count <= 32 else {
            throw Message("Wi-Fi 名称应为 1 至 32 个字节。")
        }
        if usesDHCP { return .dhcp(ssid: ssid) }
        p.address = address.trimmingCharacters(in: whitespace)
        p.mask = mask.trimmingCharacters(in: whitespace)
        p.router = router.trimmingCharacters(in: whitespace)
        func v4(_ s: String) -> UInt32? {
            var value = in_addr()
            guard inet_pton(AF_INET, s, &value) == 1, !s.utf8.contains(0) else { return nil }
            return UInt32(bigEndian: value.s_addr)
        }
        func unicast(_ n: UInt32) -> Bool {
            let first = n >> 24
            return first > 0 && first != 127 && first < 224
        }
        guard let ip = v4(p.address), unicast(ip) else { throw Message("请填写有效的固定 IPv4 地址。") }
        guard let m = v4(p.mask), m != 0, m != .max, (~m & (~m &+ 1)) == 0 else {
            throw Message("请填写连续的子网掩码，例如 255.255.255.0。")
        }
        guard let gateway = v4(p.router), unicast(gateway), gateway != ip, (ip & m) == (gateway & m) else {
            throw Message("网关应与固定 IP 在同一子网，且两个地址应不同。")
        }
        if ~m > 1, [ip, gateway].contains(where: { ($0 & ~m) == 0 || ($0 & ~m) == ~m }) {
            throw Message("固定 IP 和网关应使用主机地址。")
        }
        guard !servers.isEmpty else { throw Message("请填写至少一个 DNS 服务器地址。") }
        for server in servers {
            var v6 = in6_addr()
            guard !server.utf8.contains(0), v4(server) != nil || inet_pton(AF_INET6, server, &v6) == 1 else {
                throw Message("DNS 地址无效：" + server)
            }
        }
        p.dns = servers.joined(separator: ", ")
        return p
    }
}

struct ProfileRules {
    private(set) var profiles: [Profile] = []
    private static let key = "wifiProfiles"
    private static let legacyKey = "fixedWiFiProfile"

    // nil means first launch. A saved empty list means all networks use DHCP.
    static func load(from defaults: UserDefaults = .standard) throws -> ProfileRules? {
        let decoder = JSONDecoder()
        var rules = ProfileRules()
        if let data = defaults.data(forKey: key) {
            for p in try decoder.decode([Profile].self, from: data) {
                try rules.save(p, replacing: nil)
            }
        } else if let data = defaults.data(forKey: legacyKey) {
            try rules.save(decoder.decode(Profile.self, from: data), replacing: nil)
            try rules.persist(to: defaults)
        } else { return nil }
        return rules
    }

    func persist(to defaults: UserDefaults = .standard) throws {
        defaults.set(try JSONEncoder().encode(profiles), forKey: Self.key)
    }

    mutating func save(_ profile: Profile, replacing original: Data?) throws {
        // Enabling the default rule needs neither a name nor an entry.
        if original == nil && profile.ssid.isEmpty && profile.usesDHCP { return }
        let p = try profile.validated()
        if p.ssidBytes != original && profiles.contains(where: { $0.ssidBytes == p.ssidBytes }) {
            throw Message("已为这个 Wi-Fi 建立配置，请从菜单中选择它进行编辑。")
        }
        if let original {
            guard let index = profiles.firstIndex(where: { $0.ssidBytes == original }) else {
                throw Message("这条配置已删除，请重新新建。")
            }
            profiles[index] = p
        } else {
            profiles.append(p)
        }
    }

    mutating func remove(_ id: Data) { profiles.removeAll { $0.ssidBytes == id } }

    var needsSSID: Bool { profiles.contains { !$0.usesDHCP } }

    func profile(for connected: Data?) -> Profile? {
        guard let connected else { return nil }
        return profiles.first { $0.ssidBytes == connected }
    }

    func mode(for connected: Data?) -> Mode? {
        if !needsSSID { return .automatic }
        guard let connected, !connected.isEmpty else { return nil }
        return profile(for: connected)?.mode ?? .automatic
    }
}

// Keep a manual reset scoped to this Wi-Fi while the app is running.
// A temporarily unavailable SSID is not evidence that the network changed.
struct AutomaticConnection {
    let device: String
    var ssid: Data?

    mutating func matches(device: String, ssid observed: Data?) -> Bool {
        guard self.device == device else { return false }
        guard let observed, !observed.isEmpty else { return true }
        if let ssid { return ssid == observed }
        ssid = observed
        return true
    }
}

enum Mode: Equatable {
    case automatic
    case fixed(Profile)

    func configuration(for kind: String, current: [String: Any]) -> [String: Any] {
        var d = current
        switch kind {
        case "IPv4":
            for key in ["Addresses", "SubnetMasks", "Router", "DestAddresses", "BroadcastAddresses"] {
                d.removeValue(forKey: key)
            }
            switch self {
            case .automatic:
                d["ConfigMethod"] = "DHCP"
            case .fixed(let p):
                d["ConfigMethod"] = "Manual"
                d["Addresses"] = [p.address]
                d["SubnetMasks"] = [p.mask]
                d["Router"] = p.router
            }
        case "DNS":
            if case .fixed(let p) = self {
                d["ServerAddresses"] = p.servers
            } else {
                for key in ["ServerAddresses", "SearchDomains", "DomainName"] { d.removeValue(forKey: key) }
            }
        case "IPv6":
            if self == .automatic {
                for key in ["Addresses", "PrefixLength", "Router", "DestAddresses"] { d.removeValue(forKey: key) }
                d["ConfigMethod"] = "Automatic"
            }
        default: break
        }
        return d
    }
}
