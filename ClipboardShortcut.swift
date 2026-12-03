import AppKit
import Carbon.HIToolbox
import ServiceManagement

struct ClipboardShortcut {
    static let standard = ClipboardShortcut(keyCode: UInt16(kVK_ANSI_V), modifiers: [.command, .shift], keyEquivalent: "v")
    private static let preference = "clipboardPanelShortcut"
    private static let modifierKeys: [(NSEvent.ModifierFlags, Int, String)] = [
        (.control, controlKey, "⌃"), (.option, optionKey, "⌥"), (.shift, shiftKey, "⇧"), (.command, cmdKey, "⌘")
    ]
    private static let functionKeys = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
                                      kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20]
    private static let specialKeys = [
        kVK_Space: (" ", "空格"), kVK_Tab: ("\t", "⇥"), kVK_Return: ("\r", "↩"), kVK_ANSI_KeypadEnter: ("\u{3}", "⌤"),
        kVK_Delete: ("\u{7f}", "⌫"), kVK_ForwardDelete: ("\u{f728}", "⌦"),
        kVK_UpArrow: ("\u{f700}", "↑"), kVK_DownArrow: ("\u{f701}", "↓"), kVK_LeftArrow: ("\u{f702}", "←"), kVK_RightArrow: ("\u{f703}", "→"),
        kVK_Home: ("\u{f729}", "↖"), kVK_End: ("\u{f72b}", "↘"), kVK_PageUp: ("\u{f72c}", "⇞"), kVK_PageDown: ("\u{f72d}", "⇟")
    ]
    let keyCode: UInt16
    let modifiers: NSEvent.ModifierFlags
    let keyEquivalent: String

    var carbonModifiers: UInt32 {
        Self.modifierKeys.reduce(0) { $0 | (modifiers.contains($1.0) ? UInt32($1.1) : 0) }
    }

    var label: String {
        let function = Self.functionKeys.firstIndex(of: Int(keyCode)).map { "F" + String($0 + 1) }
        let key = function ?? Self.specialKeys[Int(keyCode)]?.1 ?? keyEquivalent.uppercased()
        return Self.modifierKeys.filter { modifiers.contains($0.0) }.map { $0.2 }.joined() + key
    }

    init(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, keyEquivalent: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers.intersection([.command, .shift, .option, .control])
        self.keyEquivalent = keyEquivalent
    }

    init(event: NSEvent) throws {
        let code = Int(event.keyCode)
        let key: String
        if let index = Self.functionKeys.firstIndex(of: code) {
            key = String(UnicodeScalar(NSF1FunctionKey + index)!)
        } else {
            key = Self.specialKeys[code]?.0 ?? event.characters(byApplyingModifiers: [])?.lowercased() ?? ""
        }
        self.init(keyCode: event.keyCode, modifiers: event.modifierFlags, keyEquivalent: key)
        try validate()
    }

    private func validate() throws {
        guard keyCode < 128, keyEquivalent.count == 1 else { throw Message("请换一个可以识别的按键。") }
        guard !modifiers.intersection([.command, .control, .option]).isEmpty || Self.functionKeys.contains(Int(keyCode)) else {
            throw Message("请同时按住 ⌘、⌥ 或 ⌃，也可以直接使用 F 功能键。")
        }
        if modifiers == .command && (["c", "x", "v"].contains(keyEquivalent) || Int(keyCode) == kVK_ANSI_V) {
            throw Message("请保留系统的复制、剪切和粘贴快捷键，换一个组合。")
        }
    }

    static func load(from defaults: UserDefaults = .standard) -> Self {
        guard let values = defaults.dictionary(forKey: preference),
              let code = values["code"] as? UInt16, let flags = values["flags"] as? UInt,
              let key = values["key"] as? String else { return .standard }
        let shortcut = Self(keyCode: code, modifiers: .init(rawValue: flags), keyEquivalent: key)
        return (try? shortcut.validate()) != nil ? shortcut : .standard
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(["code": Int(keyCode), "flags": modifiers.rawValue, "key": keyEquivalent], forKey: Self.preference)
    }
}

// Capture keystrokes only in this window, including combinations AppKit would send to a menu.
final class SettingsWindow: NSWindow {
    private let login = NSButton(checkboxWithTitle: "登录时自动启动", target: nil, action: nil)
    private let loginSettings = NSButton(title: "打开系统登录项…", target: nil, action: nil)
    private let recorder = NSButton()
    private let hint = NSTextField(wrappingLabelWithString: "")
    private var current: ClipboardShortcut
    private var recording = false
    private var registrationWarning: String?
    private let apply: (ClipboardShortcut) throws -> Void

    init(shortcut: ClipboardShortcut, warning: String?, apply: @escaping (ClipboardShortcut) throws -> Void) {
        current = shortcut
        registrationWarning = warning
        self.apply = apply
        super.init(contentRect: NSRect(x: 0, y: 0, width: 412, height: 204),
                   styleMask: [.titled, .closable], backing: .buffered, defer: false)
        title = "小小工具 · 设置"
        isReleasedWhenClosed = false

        login.frame = NSRect(x: 20, y: 160, width: 235, height: 26)
        login.target = self
        login.action = #selector(toggleLaunchAtLogin)
        loginSettings.bezelStyle = .rounded
        loginSettings.sizeToFit()
        loginSettings.frame.origin = NSPoint(x: 390 - loginSettings.frame.width, y: 157)
        loginSettings.target = self
        loginSettings.action = #selector(openLoginSettings)
        let divider = NSBox(frame: NSRect(x: 22, y: 144, width: 368, height: 1))
        divider.boxType = .separator

        let label = NSTextField(labelWithString: "打开剪贴板浮层")
        label.font = .systemFont(ofSize: 14, weight: .semibold)
        label.frame = NSRect(x: 22, y: 98, width: 160, height: 22)
        recorder.frame = NSRect(x: 196, y: 91, width: 196, height: 36)
        recorder.bezelStyle = .rounded
        recorder.target = self
        recorder.action = #selector(startRecording)
        let reset = NSButton(title: "恢复默认快捷键", target: self, action: #selector(resetShortcut))
        reset.bezelStyle = .rounded
        reset.sizeToFit()
        reset.frame.origin = NSPoint(x: 17, y: 12)
        hint.font = .systemFont(ofSize: 12)
        hint.frame = NSRect(x: 22, y: 48, width: 368, height: 37)
        for view in [login, loginSettings, divider, label, recorder, hint, reset] as [NSView] { contentView?.addSubview(view) }
        if let release = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
            let version = NSTextField(labelWithString: "版本 " + release)
            version.font = .systemFont(ofSize: 12)
            version.textColor = .secondaryLabelColor
            version.alignment = .right
            version.frame = NSRect(x: 174, y: 17, width: 216, height: 18)
            contentView?.addSubview(version)
        }
        updateLoginSetting()
        updateControls()
        center()
    }

    private func updateLoginSetting() {
        let status = SMAppService.mainApp.status
        loginSettings.isHidden = status != .requiresApproval
        login.isEnabled = status == .enabled || status == .notRegistered || status == .requiresApproval
        login.allowsMixedState = status == .requiresApproval
        login.toolTip = nil
        switch status {
        case .enabled, .notRegistered:
            login.title = "登录时自动启动"
            login.state = status == .enabled ? .on : .off
        case .requiresApproval:
            login.title = "登录时自动启动（待系统允许）"
            login.state = .mixed
            login.toolTip = "点开关可取消自动启动。点「打开系统登录项」可前往允许。"
        case .notFound:
            login.title = "登录时自动启动（系统找不到应用）"
            login.state = .off
        @unknown default:
            login.title = "登录时自动启动（状态未知）"
            login.state = .off
        }
    }

    override func becomeKey() {
        super.becomeKey()
        updateLoginSetting()
    }

    @objc private func openLoginSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    @objc private func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        let previous = service.status
        defer { updateLoginSetting() }
        do {
            switch previous {
            case .notRegistered:
                try service.register()
                if service.status == .requiresApproval { openLoginSettings() }
            case .enabled, .requiresApproval:
                try service.unregister()
            default: break
            }
        } catch {
            if previous == .notRegistered && service.status == .requiresApproval { openLoginSettings() }
            else {
                let alert = NSAlert()
                alert.messageText = "无法更改登录启动设置"
                alert.informativeText = error.localizedDescription
                alert.beginSheetModal(for: self)
            }
        }
    }

    @objc private func startRecording() {
        recording.toggle()
        updateControls()
    }

    @objc private func resetShortcut() { accept(.standard) }

    private func updateControls(error: String? = nil) {
        recorder.title = recording ? "请按下新快捷键…" : "更改快捷键…"
        recorder.setAccessibilityLabel(recording ? "请按下打开剪贴板浮层的新快捷键" : "更改剪贴板浮层快捷键，当前为" + current.label)
        let warning = error ?? (recording ? nil : registrationWarning)
        hint.textColor = warning == nil ? .secondaryLabelColor : .systemRed
        hint.stringValue = warning ?? (recording ? "同时按下你想用的按键即可保存，按 Esc 取消。" : "当前快捷键　" + current.label)
    }

    private func accept(_ shortcut: ClipboardShortcut) {
        do {
            try apply(shortcut)
            current = shortcut
            recording = false
            registrationWarning = nil
            updateControls()
        } catch {
            updateControls(error: error.localizedDescription)
        }
    }

    func acceptCurrentShortcutIfRecording() -> Bool {
        guard recording else { return false }
        accept(current)
        return true
    }

    private func capture(_ event: NSEvent) -> Bool {
        guard recording, event.type == .keyDown else { return false }
        if event.isARepeat { return true }
        if Int(event.keyCode) == kVK_Escape {
            recording = false
            updateControls()
        } else {
            do { accept(try ClipboardShortcut(event: event)) }
            catch { updateControls(error: error.localizedDescription) }
        }
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        capture(event) || super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if !capture(event) { super.sendEvent(event) }
    }

    override func resignKey() {
        super.resignKey()
        recording = false
        updateControls()
    }
}
