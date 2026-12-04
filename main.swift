import AppKit
import CoreLocation
import CoreWLAN
import OSLog
import SwiftUI
import SystemConfiguration

enum WiFiLocationAccess {
    case allowed, notRequested, denied, servicesOff, restricted

    init(status: CLAuthorizationStatus, servicesEnabled: Bool) {
        if status == .restricted { self = .restricted; return }
        if !servicesEnabled { self = .servicesOff; return }
        switch status {
        case .authorized: self = .allowed
        case .notDetermined: self = .notRequested
        case .denied: self = .denied
        default: self = .restricted
        }
    }

    var label: String {
        switch self {
        case .allowed: return "未连接或名称暂不可用"
        case .notRequested: return "等待读取名称的权限"
        case .denied: return "定位权限未开启"
        case .servicesOff: return "系统定位服务已关闭"
        case .restricted: return "定位权限受限"
        }
    }

    var command: String? {
        switch self {
        case .allowed: return nil
        case .notRequested, .denied: return "授权识别 Wi-Fi…"
        case .servicesOff: return "开启系统定位服务…"
        case .restricted: return "查看定位权限限制…"
        }
    }

    var explanation: String {
        switch self {
        case .servicesOff:
            return "在「隐私与安全性 → 定位服务」打开总开关，再允许「小小工具」读取 Wi-Fi 名称。"
        case .denied:
            return "在「隐私与安全性 → 定位服务」为「小小工具」打开开关，即可按 Wi-Fi 名称切换配置。"
        case .restricted:
            return "系统限制了定位权限。请检查屏幕使用时间中的隐私限制，或联系设备管理员。"
        case .notRequested, .allowed:
            return "macOS 需要定位权限才能读取 Wi-Fi 名称。小小工具用名称匹配你保存的 IP、网关和 DNS 配置。"
        }
    }
}

private enum EditorTarget: Hashable {
    case new, saved(Data)

    var savedID: Data? {
        if case .saved(let id) = self { return id }
        return nil
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate, CLLocationManagerDelegate, CWEventDelegate {
    private let client = CWWiFiClient.shared()
    private let location = CLLocationManager()
    private let locationQueue = DispatchQueue(label: "local.wifiswitch.location-status", qos: .utility)
    private var servicesEnabled = true
    private var locationAccess: WiFiLocationAccess {
        WiFiLocationAccess(status: location.authorizationStatus, servicesEnabled: servicesEnabled)
    }
    private let writer = NetworkWriter()
    private let worker = DispatchQueue(label: "local.wifiswitch.network")
    private let clipboard = ClipboardHistory()
    private lazy var clipboardPanel = ClipboardPanelController(history: clipboard)
    private var shortcutError: String?
    private var settingsWindow: SettingsWindow?
    private var item: NSStatusItem!
    private var editors: [EditorTarget: NSWindow] = [:]
    private var timer: Timer?
    private var delayed: DispatchWorkItem?
    private var rules: ProfileRules?
    private var loadError: String?
    private var revision = 0
    private var writing = false
    private var checkAgain = false
    private var authorizationBlocked = false
    private var applied: Mode?
    private var manualDefault: AutomaticConnection?
    private var status = "等待配置"
    private var quitting = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let pasteAccess = CGPreflightPostEventAccess() ? "granted" : "missing"
        Logger(subsystem: "local.kuokuo.wifiswitch", category: "paste").notice("Post event access: \(pasteAccess, privacy: .public)")
        let mainMenu = NSMenu()
        let edit = NSMenu(title: "编辑")
        for (title, action, key) in [("剪切", "cut:", "x"), ("拷贝", "copy:", "c"),
                                    ("粘贴", "paste:", "v"), ("全选", "selectAll:", "a")] {
            edit.addItem(withTitle: title, action: Selector(action), keyEquivalent: key)
        }
        let editItem = NSMenuItem(title: "编辑", action: nil, keyEquivalent: "")
        editItem.submenu = edit
        mainMenu.addItem(editItem)
        NSApp.mainMenu = mainMenu
        do { rules = try ProfileRules.load() }
        catch { loadError = error.localizedDescription }
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let skull = NSImage(named: "SkullTemplate") {
            skull.size = NSSize(width: 18, height: 18)
            skull.isTemplate = true
            item.button?.image = skull
        }
        item.button?.setAccessibilityLabel("小小工具")
        item.button?.toolTip = "小小工具"
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        clipboard.start()
        do { try clipboardPanel.registerShortcut(clipboardPanel.shortcut) }
        catch { shortcutError = error.localizedDescription }
        location.delegate = self
        refreshLocationAccess()
        client.delegate = self
        try? client.startMonitoringEvent(with: .ssidDidChange)
        try? client.startMonitoringEvent(with: .linkDidChange)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(woke),
            name: NSWorkspace.didWakeNotification, object: nil)
        // Also catches external preference edits and a restarted Wi-Fi event service.
        timer = Timer.scheduledTimer(withTimeInterval: 12, repeats: true) { [weak self] _ in self?.check() }
        timer?.tolerance = 2
        if loadError != nil { report("无法读取已保存的配置"); openPreferredEditor() }
        else if rules != nil { scheduleCheck() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if let settingsWindow, settingsWindow.isVisible {
            settingsWindow.makeKeyAndOrderFront(nil)
        } else if let editor = editors.values.first(where: { $0.isVisible }) {
            editor.makeKeyAndOrderFront(nil)
        } else {
            item.button?.performClick(nil)
        }
        return false
    }

    func applicationWillTerminate(_ notification: Notification) { clipboard.stop() }

    @objc private func woke() { refreshLocationAccess() }
    func applicationDidBecomeActive(_ notification: Notification) { refreshLocationAccess() }
    func ssidDidChangeForWiFiInterface(withName interfaceName: String) { eventReceived() }
    func linkDidChangeForWiFiInterface(withName interfaceName: String) { eventReceived() }
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) { refreshLocationAccess() }
    private func eventReceived() { DispatchQueue.main.async { self.scheduleCheck() } }

    private func scheduleCheck() {
        delayed?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.check() }
        delayed = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    private func report(_ message: String, applied mode: Mode? = nil) {
        status = message
        applied = mode
        updatePermissionReminder()
    }

    private func refreshLocationAccess(then action: (() -> Void)? = nil) {
        locationQueue.async {
            let enabled = CLLocationManager.locationServicesEnabled()
            DispatchQueue.main.async {
                self.servicesEnabled = enabled
                self.updatePermissionReminder()
                self.scheduleCheck()
                action?()
            }
        }
    }

    private func updatePermissionReminder() {
        guard let item, let button = item.button else { return }
        let access = locationAccess
        let needsPermission = rules?.needsSSID == true && access != .allowed
        let marker = needsPermission ? "!" : ""
        if button.title != marker {
            item.length = needsPermission ? NSStatusItem.variableLength : NSStatusItem.squareLength
            button.title = marker
            button.imagePosition = needsPermission ? .imageLeft : .imageOnly
        }
        button.toolTip = needsPermission ? "按 Wi-Fi 名称切换已暂停。" + access.explanation : "小小工具 · " + status
        button.setAccessibilityLabel(needsPermission ? "小小工具，识别 Wi-Fi 需要定位权限" : "小小工具")
    }

    private func check() {
        guard !quitting, rules != nil || manualDefault != nil else { return }
        if writing { checkAgain = true; return }
        guard let iface = client.interface(), let device = iface.interfaceName else {
            report("等待 Wi-Fi 连接")
            return
        }
        let needsSSID = rules?.needsSSID == true
        let ssid = (needsSSID || manualDefault != nil) && locationAccess == .allowed ? iface.ssidData() : nil
        if var selection = manualDefault {
            if selection.matches(device: device, ssid: ssid) { manualDefault = selection }
            else {
                manualDefault = nil
                authorizationBlocked = false
            }
        }
        let restoring = manualDefault != nil
        guard restoring || !needsSSID || locationAccess == .allowed else {
            report("按 Wi-Fi 名称切换已暂停")
            return
        }
        guard let mode = restoring ? Mode.automatic : rules?.mode(for: ssid) else {
            report(rules == nil ? "等待配置" : "等待 Wi-Fi 连接")
            return
        }
        if restoring, manualDefault?.ssid != nil, ssid == nil {
            report("等待 Wi-Fi 连接")
            return
        }
        if authorizationBlocked { report("网络设置未获授权，点「重新检查」重试。"); return }
        if mode != applied { report("正在检查网络配置…") }
        let version = revision
        writing = true
        worker.async {
            let connectionMatches = {
                guard let current = self.client.interface(), current.interfaceName == device else { return false }
                return ssid == nil || current.ssidData() == ssid
            }
            let fresh = {
                connectionMatches() &&
                    DispatchQueue.main.sync { self.revision == version && !self.quitting }
            }
            let result = Result { try self.writer.reconcile(mode, device: device, stillCurrent: fresh) }
            DispatchQueue.main.async {
                self.writing = false
                guard !self.quitting else { return }
                if self.revision == version && connectionMatches() {
                    switch result {
                    case .success(true):
                        if restoring && !needsSSID { self.manualDefault = nil }
                        let automatic = restoring ? "自动获取（本次手动恢复）" : "自动获取"
                        self.report(mode == .automatic ? automatic : "固定配置", applied: mode)
                    case .success(false): self.checkAgain = true
                    case .failure(let error):
                        self.authorizationBlocked = (error as? NetworkFailure)?.needsRetryButton == true
                        self.report(error.localizedDescription)
                    }
                } else { self.checkAgain = true }
                if self.checkAgain {
                    self.checkAgain = false
                    self.scheduleCheck()
                }
            }
        }
    }

    @objc private func authorizeSSID() {
        refreshLocationAccess {
            let access = self.locationAccess
            switch access {
            case .allowed: break
            case .notRequested:
                NSApp.activate(ignoringOtherApps: true)
                self.location.requestWhenInUseAuthorization()
            case .denied, .servicesOff:
                let settings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices")!
                if !NSWorkspace.shared.open(settings) { self.alert("开启定位服务", access.explanation) }
            case .restricted: self.alert("定位权限受限", access.explanation)
            }
        }
    }

    private func addLocationCommand(to menu: NSMenu, access: WiFiLocationAccess) {
        guard let title = access.command else { return }
        let grant = menu.addItem(withTitle: title, action: #selector(authorizeSSID), keyEquivalent: "")
        grant.target = self
        grant.toolTip = access.explanation
    }

    @objc private func retry() {
        authorizationBlocked = false
        if manualDefault != nil { check(); return }
        guard let rules else { openPreferredEditor(); return }
        if rules.needsSSID { authorizeSSID() }
        check()
    }

    private func openPreferredEditor() {
        if let window = editors.values.first(where: { $0.isVisible }) {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }
        if locationAccess == .allowed, let p = rules?.profile(for: client.interface()?.ssidData()) {
            openEditor(.saved(p.ssidBytes))
        } else if let p = rules?.profiles.first { openEditor(.saved(p.ssidBytes)) }
        else { openEditor(.new) }
    }

    @objc private func addProfile() { openEditor(.new) }
    @objc private func editProfile(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? Data { openEditor(.saved(id)) }
    }

    private func openEditor(_ target: EditorTarget) {
        NSApp.activate(ignoringOtherApps: true)
        if let loadError { alert("无法读取已保存的 Wi-Fi 配置", loadError); return }
        if let window = editors[target] { window.makeKeyAndOrderFront(nil); return }
        let draft: Profile
        switch target {
        case .new:
            let ssid = locationAccess == .allowed ? client.interface()?.ssid() ?? "" : ""
            let used = rules?.profiles.contains { $0.ssidBytes == Data(ssid.utf8) } ?? false
            draft = .dhcp(ssid: used ? "" : ssid)
        case .saved(let id):
            guard let p = rules?.profiles.first(where: { $0.ssidBytes == id }) else { return }
            draft = p
        }
        let view = ProfileEditor(profile: draft, useDHCP: target.savedID == nil || draft.usesDHCP,
            savedSSID: target.savedID == nil ? nil : draft.ssid,
            save: { [weak self] p in
                guard let self else { return }
                var updated = self.rules ?? ProfileRules()
                try updated.save(p, replacing: target.savedID)
                try self.commit(updated, from: target)
            }, remove: target.savedID.map { id in
                { [weak self] in
                    guard let self, var updated = self.rules else { return }
                    updated.remove(id)
                    try self.commit(updated, from: target)
                }
            }, cancel: { [weak self] in self?.editors[target]?.close() })
        let host = NSHostingController(rootView: view)
        host.sizingOptions = [.preferredContentSize]
        let window = NSWindow(contentViewController: host)
        window.styleMask = [.titled, .closable]
        window.title = target.savedID == nil ? "小小工具 · 网络切换" : "网络切换 · " + draft.ssid
        window.isReleasedWhenClosed = false
        window.center()
        window.delegate = self
        editors[target] = window
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === settingsWindow { settingsWindow = nil; return }
        guard let key = editors.first(where: { $0.value === window })?.key else { return }
        editors.removeValue(forKey: key)
    }

    private func commit(_ updated: ProfileRules, from target: EditorTarget) throws {
        try updated.persist()
        // Saving a change to the current Wi-Fi explicitly enables its new settings.
        if let selection = manualDefault {
            let ssid = selection.ssid ?? (locationAccess == .allowed ? client.interface()?.ssidData() : nil)
            if ssid == nil || rules?.profile(for: ssid) != updated.profile(for: ssid) || target.savedID == ssid {
                manualDefault = nil
            }
        }
        rules = updated
        revision += 1
        applied = nil
        authorizationBlocked = false
        editors[target]?.close()
        updatePermissionReminder()
        if updated.needsSSID && locationAccess == .notRequested { authorizeSSID() }
        scheduleCheck()
    }

    @objc private func openSettings() {
        NSApp.activate(ignoringOtherApps: true)
        if let settingsWindow { settingsWindow.makeKeyAndOrderFront(nil); return }
        let window = SettingsWindow(shortcut: clipboardPanel.shortcut, warning: shortcutError) { [weak self] shortcut in
            guard let self else { return }
            try self.clipboardPanel.registerShortcut(shortcut)
            shortcut.save()
            self.shortcutError = nil
        }
        settingsWindow = window
        window.delegate = self
        window.makeKeyAndOrderFront(nil)
    }

    private func alert(_ title: String, _ detail: String) {
        let panel = NSAlert()
        panel.messageText = title
        panel.informativeText = detail
        NSApp.activate(ignoringOtherApps: true)
        panel.runModal()
    }

    private func currentIP(_ device: String?) -> String? {
        guard let device,
              let store = SCDynamicStoreCreate(nil, "小小工具" as CFString, nil, nil),
              let state = SCDynamicStoreCopyValue(store, "State:/Network/Interface/\(device)/IPv4" as CFString)
                as? [String: Any] else { return nil }
        return (state["Addresses"] as? [String])?.first
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let iface = client.interface()
        let ip = currentIP(iface?.interfaceName)
        let access = locationAccess
        let blocked = rules?.needsSSID == true && access != .allowed
        let state = blocked && manualDefault == nil ? "按 Wi-Fi 名称切换已暂停" : status
        menu.addItem(withTitle: "当前：" + state + (ip.map { " · " + $0 } ?? ""), action: nil, keyEquivalent: "")
        let wifiName = access == .allowed ? iface?.ssid() : nil
        menu.addItem(withTitle: "Wi-Fi：" + (wifiName ?? access.label), action: nil, keyEquivalent: "")
        if blocked { addLocationCommand(to: menu, access: access) }
        menu.addItem(.separator())

        let network = NSMenu(title: "网络切换")
        menu.addItem(withTitle: network.title, action: nil, keyEquivalent: "").submenu = network
        fillNetworkMenu(network, connected: access == .allowed ? iface?.ssidData() : nil)
        if access != .allowed {
            network.addItem(.separator())
            addLocationCommand(to: network, access: access)
        }

        let history = ClipboardMenu(history: clipboard, panel: clipboardPanel,
                                    destination: NSWorkspace.shared.frontmostApplication, shortcutError: shortcutError)
        menu.addItem(withTitle: history.title, action: nil, keyEquivalent: "").submenu = history
        menu.addItem(.separator())
        let settings = menu.addItem(withTitle: "设置…", action: #selector(openSettings), keyEquivalent: "")
        settings.target = self
        settings.image = nil
        if #available(macOS 27.0, *) { settings.preferredImageVisibility = .hidden }
        menu.addItem(withTitle: "退出", action: #selector(quit), keyEquivalent: "").target = self
    }

    private func fillNetworkMenu(_ menu: NSMenu, connected: Data?) {
        func row(_ title: String, _ action: Selector? = nil, checked: Bool = false, id: Data? = nil) {
            let entry = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            entry.target = self
            entry.state = checked ? .on : .off
            entry.representedObject = id
        }
        let matched = rules?.profile(for: connected)
        for p in rules?.profiles ?? [] {
            row("\(p.ssid)   " + (p.usesDHCP ? "DHCP 全自动" : p.address), #selector(editProfile(_:)),
                checked: manualDefault == nil && matched?.ssidBytes == p.ssidBytes && applied == p.mode, id: p.ssidBytes)
        }
        row("其他 Wi-Fi   自动获取", checked: manualDefault == nil && applied == .automatic && matched == nil && (connected != nil || rules?.profiles.isEmpty == true))
        menu.addItem(.separator())
        row("新建配置…", #selector(addProfile))
        row("重新检查", #selector(retry))
        menu.addItem(.separator())
        row("恢复默认网络设置", #selector(restoreNetworkDefaults), checked: manualDefault != nil && applied == .automatic)
    }

    @objc private func restoreNetworkDefaults() {
        guard let iface = client.interface(), let device = iface.interfaceName else {
            alert("无法恢复默认网络设置", "当前找不到 Wi-Fi 网卡。")
            return
        }
        manualDefault = AutomaticConnection(device: device, ssid: locationAccess == .allowed ? iface.ssidData() : nil)
        revision += 1
        authorizationBlocked = false
        report("正在恢复自动获取…")
        check()
    }

    @objc private func quit() {
        quitting = true
        delayed?.cancel()
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.setActivationPolicy(.accessory)
app.delegate = delegate
app.run()
