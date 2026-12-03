import Foundation
import Security
import SystemConfiguration

struct NetworkFailure: LocalizedError {
    let step: String
    let code: Int32
    var needsRetryButton: Bool {
        [Int32(kSCStatusAccessError), errAuthorizationDenied, errAuthorizationCanceled,
         errAuthorizationInteractionNotAllowed].contains(code)
    }
    var errorDescription: String? {
        if needsRetryButton { return "网络设置未获授权，点「重新检查」重试。" }
        return "\(step)失败（\(code)），稍后会重试。"
    }
}

// All preference sessions and the authorization reference belong to one serial worker.
final class NetworkWriter {
    private var authorization: AuthorizationRef?
    private var writeSession: SCPreferences?
    private let clientName = "小小工具 · 网络切换" as CFString
    private let pendingKey = "networkApplyPending"

    deinit {
        writeSession = nil
        if let authorization { AuthorizationFree(authorization, []) }
    }

    private func sessionForWriting() throws -> SCPreferences {
        if let writeSession { return writeSession }
        if authorization == nil {
            let status = AuthorizationCreate(nil, nil, [], &authorization)
            guard status == errAuthorizationSuccess else { throw NetworkFailure(step: "申请授权", code: status) }
        }
        guard let p = SCPreferencesCreateWithAuthorization(nil, clientName, nil, authorization) else {
            throw NetworkFailure(step: "打开网络设置", code: SCError())
        }
        writeSession = p
        return p
    }

    private func wifi(in prefs: SCPreferences, device: String) throws -> SCNetworkService {
        guard let set = SCNetworkSetCopyCurrent(prefs),
              let services = SCNetworkSetCopyServices(set) as? [SCNetworkService] else {
            throw Message("等待系统网络配置就绪…")
        }
        let order = SCNetworkSetGetServiceOrder(set) as? [String] ?? []
        let matches = services.filter {
            guard SCNetworkServiceGetEnabled($0), let iface = SCNetworkServiceGetInterface($0) else { return false }
            return SCNetworkInterfaceGetInterfaceType(iface) as String? == kSCNetworkInterfaceTypeIEEE80211 as String
                && SCNetworkInterfaceGetBSDName(iface) as String? == device
        }
        func position(_ s: SCNetworkService) -> Int {
            order.firstIndex(of: SCNetworkServiceGetServiceID(s) as String? ?? "") ?? Int.max
        }
        guard let service = matches.min(by: { position($0) < position($1) }) else {
            throw Message("等待 Wi-Fi 网络服务就绪…")
        }
        return service
    }

    private struct Change {
        let kind: String
        let settings: [String: Any]
    }

    private func changes(_ mode: Mode, service: SCNetworkService) -> [Change] {
        let kinds = mode == .automatic ? ["IPv4", "IPv6", "DNS"] : ["IPv4", "DNS"]
        return kinds.compactMap { kind in
            let proto = SCNetworkServiceCopyProtocol(service, kind as CFString)
            let old = proto.flatMap { SCNetworkProtocolGetConfiguration($0) as? [String: Any] } ?? [:]
            let new = mode.configuration(for: kind, current: old)
            let disabled = proto.map { !SCNetworkProtocolGetEnabled($0) } ?? false
            guard !(old as NSDictionary).isEqual(to: new) || disabled else { return nil }
            return Change(kind: kind, settings: new)
        }
    }

    // The network may change while macOS is asking for authorization.
    // Return false if the caller should resample the SSID.
    func reconcile(_ mode: Mode, device: String, stillCurrent: () -> Bool) throws -> Bool {
        guard let read = SCPreferencesCreate(nil, clientName, nil) else {
            throw NetworkFailure(step: "读取网络设置", code: SCError())
        }
        let initial = try wifi(in: read, device: device)
        if changes(mode, service: initial).isEmpty && !UserDefaults.standard.bool(forKey: pendingKey) {
            return stillCurrent()
        }
        guard stillCurrent() else { return false }
        let prefs = try sessionForWriting()
        SCPreferencesSynchronize(prefs)
        guard SCPreferencesLock(prefs, false) else {
            let error = NetworkFailure(step: "访问网络设置", code: SCError())
            writeSession = nil
            throw error
        }
        defer { SCPreferencesUnlock(prefs) }
        let service = try wifi(in: prefs, device: device)
        let edits = changes(mode, service: service)
        for change in edits {
            let type = change.kind as CFString
            if SCNetworkServiceCopyProtocol(service, type) == nil {
                guard SCNetworkServiceAddProtocolType(service, type) else {
                    throw NetworkFailure(step: "建立 \(change.kind) 配置", code: SCError())
                }
            }
            guard let proto = SCNetworkServiceCopyProtocol(service, type),
                  SCNetworkProtocolSetConfiguration(proto, change.settings as CFDictionary),
                  SCNetworkProtocolGetEnabled(proto) || SCNetworkProtocolSetEnabled(proto, true) else {
                throw NetworkFailure(step: "设置 \(change.kind)", code: SCError())
            }
        }
        guard stillCurrent() else { return false }
        if !edits.isEmpty {
            UserDefaults.standard.set(true, forKey: pendingKey)
            guard SCPreferencesCommitChanges(prefs) else { throw NetworkFailure(step: "保存配置", code: SCError()) }
        }
        if UserDefaults.standard.bool(forKey: pendingKey) {
            guard SCPreferencesApplyChanges(prefs) else { throw NetworkFailure(step: "应用配置", code: SCError()) }
            UserDefaults.standard.removeObject(forKey: pendingKey)
        }
        return true
    }
}
