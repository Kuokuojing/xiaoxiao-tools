import AppKit
import Carbon.HIToolbox

// A nonactivating panel takes keyboard focus temporarily while preserving the
// insertion point in the application that requested the clipboard.
private final class HistoryPanel: NSPanel {
    var handleKey: ((NSEvent) -> Bool)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, handleKey?(event) == true { return }
        super.sendEvent(event)
    }
}

private final class PlainTextCell: NSTableCellView {
    let button = NSButton(title: "粘贴纯文本", target: nil, action: nil)
    private var hoverArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if hoverArea == nil {
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            hoverArea = area
        }
        if let window {
            button.isHidden = !visibleRect.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
        }
    }

    override func mouseEntered(with event: NSEvent) { button.isHidden = false }
    override func mouseExited(with event: NSEvent) { button.isHidden = true }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { button.contentTintColor = backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : .linkColor }
    }
}

private final class HistoryTable: NSTableView {
    var choose: ((Int) -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        if hit is NSButton { return hit }
        // Labels and image thumbnails are part of the same clickable row.
        return row(at: convert(point, from: superview)) >= 0 ? self : hit
    }

    override func mouseDown(with event: NSEvent) {
        let index = row(at: convert(event.locationInWindow, from: nil))
        guard index >= 0 else { return }
        // NSTableView can receive the click even when it lands on a cell control.
        if let cell = view(atColumn: 0, row: index, makeIfNecessary: false) as? PlainTextCell,
           !cell.button.isHidden, cell.button.bounds.contains(cell.button.convert(event.locationInWindow, from: nil)) {
            cell.button.performClick(nil)
            return
        }
        choose?(index)
    }

    func step(_ offset: Int) {
        guard numberOfRows > 0 else { return }
        let next = min(numberOfRows - 1, max(0, selectedRow + offset))
        selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
        scrollRowToVisible(next)
    }
}

private final class HistoryScrollView: NSScrollView {
    private var distance: CGFloat = 0

    override func scrollWheel(with event: NSEvent) {
        guard event.momentumPhase.isEmpty, let table = documentView as? HistoryTable else { return }
        let y = event.scrollingDeltaY
        guard y != 0, abs(y) >= abs(event.scrollingDeltaX) else { return }
        if !event.hasPreciseScrollingDeltas { table.step(y < 0 ? 1 : -1); return }
        if event.phase.contains(.began) || distance * y < 0 { distance = 0 }
        distance += y
        let rows = Int(distance / 24)
        if rows != 0 {
            table.step(-rows)
            distance -= CGFloat(rows) * 24
        }
    }
}

final class ClipboardPanelController: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private enum PasteFailure: Error { case permissionRequired, unavailable }
    private static let signature: OSType = 0x58584B56  // XXKV
    private let history: ClipboardHistory
    private let paste: (NSRunningApplication) throws -> Void
    private var pasteRequest = 0
    private var explainedPastePermission = false
    private(set) var shortcut = ClipboardShortcut.load()
    private var hotKeyID: UInt32 = 0
    private var hotKey: EventHotKeyRef?
    private var hotKeyHandler: EventHandlerRef?
    private var panel: HistoryPanel?
    private weak var table: HistoryTable?
    private var entries: [ClipboardEntry] = []
    private var destination: NSRunningApplication?

    init(history: ClipboardHistory, paste: @escaping (NSRunningApplication) throws -> Void = ClipboardPanelController.pasteInto) {
        self.history = history
        self.paste = paste
    }

    private func installShortcutHandler() throws {
        guard hotKeyHandler == nil else { return }
        let target = GetEventDispatcherTarget()
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let installed = InstallEventHandler(target, { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var key = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &key)
            let controller = Unmanaged<ClipboardPanelController>.fromOpaque(context).takeUnretainedValue()
            guard status == noErr, key.signature == ClipboardPanelController.signature, key.id == controller.hotKeyID else {
                return OSStatus(eventNotHandledErr)
            }
            if let settings = NSApp.keyWindow as? SettingsWindow, settings.acceptCurrentShortcutIfRecording() { return noErr }
            if let panel = controller.panel { panel.close() } else { controller.show() }
            return noErr
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &hotKeyHandler)
        guard installed == noErr else { throw Message("无法监听剪贴板快捷键（\(installed)）。") }
    }

    func registerShortcut(_ candidate: ClipboardShortcut) throws {
        if hotKey != nil, shortcut.keyCode == candidate.keyCode, shortcut.modifiers == candidate.modifiers {
            shortcut = candidate
            return
        }
        try installShortcutHandler()
        let key = EventHotKeyID(signature: Self.signature, id: hotKeyID &+ 1)
        var replacement: EventHotKeyRef?
        let status = RegisterEventHotKey(UInt32(candidate.keyCode), candidate.carbonModifiers, key,
            GetEventDispatcherTarget(), UInt32(kEventHotKeyExclusive), &replacement)
        guard status == noErr, let replacement else {
            throw Message("\(candidate.label) 注册失败，可能已被占用。请在「设置」里换一个快捷键。")
        }
        // Reserve the replacement first so a conflict leaves the existing shortcut usable.
        if let hotKey, UnregisterEventHotKey(hotKey) != noErr {
            UnregisterEventHotKey(replacement)
            throw Message("未能替换原快捷键，请重试。")
        }
        hotKey = replacement
        hotKeyID = key.id
        shortcut = candidate
    }

    func unregisterShortcut() {
        if let hotKey { UnregisterEventHotKey(hotKey); self.hotKey = nil }
        if let hotKeyHandler { RemoveEventHandler(hotKeyHandler); self.hotKeyHandler = nil }
    }

    deinit { unregisterShortcut() }

    func show(for front: NSRunningApplication? = NSWorkspace.shared.frontmostApplication) {
        pasteRequest &+= 1
        if let panel { panel.makeKeyAndOrderFront(nil); return }
        var message = ""
        do { entries = try history.recent() }
        catch { message = error.localizedDescription; entries.removeAll() }
        destination = front
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 800, height: 600)
        let width = min(494, visible.width - 24)
        let listHeight = entries.isEmpty ? 68 : min(CGFloat(entries.count) * 42, visible.height - 148)
        let size = NSSize(width: width, height: listHeight + 88)
        let panel = HistoryPanel(contentRect: NSRect(origin: .zero, size: size),
                                 styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        self.panel = panel
        panel.title = "智能剪贴板"
        panel.delegate = self
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.acceptsMouseMovedEvents = true
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.handleKey = { [weak self] in self?.handle($0) ?? false }

        let content = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        content.material = .popover
        content.state = .active
        content.wantsLayer = true
        // AppKit uses this mask for both the behind-window material and the window shadow.
        let radius: CGFloat = 15
        let side = radius * 2 + 1
        let mask = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSColor.white.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        mask.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        mask.resizingMode = .stretch
        content.maskImage = mask
        panel.contentView = content
        let title = NSTextField(labelWithString: "智能剪贴板")
        title.font = .systemFont(ofSize: 16, weight: .semibold)
        title.frame = NSRect(x: 18, y: size.height - 34, width: width - 68, height: 22)
        content.addSubview(title)
        let close = NSButton(title: "×", target: self, action: #selector(dismissPanel))
        if let image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "关闭浮层") {
            close.image = image
            close.imagePosition = .imageOnly
        }
        close.isBordered = false
        close.contentTintColor = .secondaryLabelColor
        close.toolTip = "关闭浮层（Esc）"
        close.setAccessibilityLabel("关闭浮层")
        close.frame = NSRect(x: width - 44, y: size.height - 39, width: 30, height: 30)
        content.addSubview(close)

        if entries.isEmpty {
            let empty = NSTextField(wrappingLabelWithString: message.isEmpty ? "复制内容后，最近的记录会出现在这里。" : message)
            empty.textColor = .secondaryLabelColor
            empty.alignment = .center
            empty.frame = NSRect(x: 16, y: 48, width: width - 32, height: 42)
            content.addSubview(empty)
        } else {
            let scroll = HistoryScrollView(frame: NSRect(x: 8, y: 40, width: width - 16, height: listHeight))
            scroll.drawsBackground = false
            scroll.hasVerticalScroller = listHeight < CGFloat(entries.count) * 42
            scroll.autohidesScrollers = true
            scroll.scrollerStyle = .overlay
            let table = HistoryTable(frame: scroll.bounds)
            self.table = table
            table.style = .plain
            table.backgroundColor = .clear
            table.headerView = nil
            table.intercellSpacing = .zero
            table.rowHeight = 42
            table.selectionHighlightStyle = .regular
            table.allowsEmptySelection = false
            table.focusRingType = .none
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("entry"))
            column.width = scroll.contentSize.width
            column.resizingMask = .autoresizingMask
            table.addTableColumn(column)
            table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
            table.target = self
            table.action = #selector(clicked(_:))
            table.choose = { [weak self] row in self?.choose(row) }
            table.dataSource = self
            table.delegate = self
            scroll.documentView = table
            content.addSubview(scroll)
            table.reloadData()
            table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        }

        if !entries.isEmpty && !CGPreflightPostEventAccess() && front?.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            let help = NSButton(title: "授权自动粘贴…", target: self, action: #selector(requestPasteAccess))
            help.bezelStyle = .inline
            help.sizeToFit()
            help.frame.origin = NSPoint(x: width - help.frame.width - 14, y: 12)
            content.addSubview(help)
            addHint("选择后在原处按 ⌘V 粘贴", width: help.frame.minX - 22, to: content)
        } else {
            addHint(entries.isEmpty ? "Esc 关闭" : "数字键直接粘贴   ·   ↑ ↓ 选择   ·   ↩ 粘贴   ·   Esc 关闭", width: width - 36, to: content)
        }

        let y = visible.midY - size.height / 2 + min(visible.height * 0.08, 48)
        panel.setFrameOrigin(NSPoint(x: visible.midX - width / 2, y: min(visible.maxY - size.height - 6, y)))
        panel.makeKeyAndOrderFront(nil)
        if let table { panel.makeFirstResponder(table) }
    }

    private func addHint(_ text: String, width: CGFloat, to view: NSView) {
        let hint = NSTextField(labelWithString: text)
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        hint.frame = NSRect(x: 18, y: 13, width: max(0, width), height: 15)
        view.addSubview(hint)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard entries.indices.contains(row) else { return nil }
        let entry = entries[row]
        let plainCell = entry.hasTextRepresentation ? PlainTextCell() : nil
        let cell = plainCell ?? NSTableCellView()
        let key = NSTextField(labelWithString: row == 9 ? "0" : String(row + 1))
        key.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        key.textColor = .secondaryLabelColor
        key.alignment = .center
        let icon = NSImageView()
        let symbol: String
        switch entry.kind {
        case .text: symbol = "text.alignleft"
        case .files: symbol = "doc.on.doc"
        case .image: symbol = "photo"
        case .other: symbol = "doc"
        }
        let thumbnail = entry.kind == .image ? history.thumbnail(for: entry) : nil
        icon.image = thumbnail ?? NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.contentTintColor = thumbnail == nil ? .secondaryLabelColor : nil
        let title = NSTextField(labelWithString: entry.title)
        title.lineBreakMode = .byTruncatingTail
        title.font = .systemFont(ofSize: 14)
        let textRow = NSStackView(views: [title])
        textRow.orientation = .horizontal
        textRow.distribution = .fill
        textRow.alignment = .centerY
        textRow.spacing = 8
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        if let button = plainCell?.button {
            button.tag = row
            button.target = self
            button.action = #selector(pastePlainText(_:))
            button.bezelStyle = .inline
            button.isBordered = false
            button.contentTintColor = .linkColor
            button.font = .systemFont(ofSize: 12, weight: .medium)
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 26).isActive = true
            button.isHidden = true
            textRow.addArrangedSubview(button)
        }
        for view in [key, icon, textRow] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(view)
        }
        NSLayoutConstraint.activate([
            key.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            key.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            key.widthAnchor.constraint(equalToConstant: 23),
            icon.leadingAnchor.constraint(equalTo: key.trailingAnchor, constant: 3),
            icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 27),
            icon.heightAnchor.constraint(equalToConstant: 27),
            textRow.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
            textRow.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -10),
            textRow.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        cell.textField = title
        cell.setAccessibilityLabel("\(key.stringValue)，\(entry.title)")
        return cell
    }

    private func handle(_ event: NSEvent) -> Bool {
        if event.keyCode == UInt16(kVK_Escape) { panel?.close(); return true }
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty, let table else { return false }
        switch Int(event.keyCode) {
        case kVK_UpArrow, kVK_DownArrow:
            table.step(Int(event.keyCode) == kVK_UpArrow ? -1 : 1)
        case kVK_Return, kVK_ANSI_KeypadEnter: choose(table.selectedRow)
        default:
            guard let input = event.charactersIgnoringModifiers, input.count == 1, let digit = Int(input) else { return false }
            choose(digit == 0 ? 9 : digit - 1)
        }
        return true
    }

    @objc private func dismissPanel() { panel?.close() }

    @objc private func clicked(_ sender: NSTableView) { choose(sender.clickedRow) }

    @objc private func pastePlainText(_ sender: NSButton) {
        guard entries.indices.contains(sender.tag) else { return }
        restoreAndPaste(entries[sender.tag], into: destination, plainTextOnly: true)
    }

    @objc func requestPasteAccess() {
        panel?.close()
        _ = CGRequestPostEventAccess()
        if !CGPreflightPostEventAccess(),
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        if let window = notification.object as? NSWindow, window === panel, window.isVisible { window.close() }
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? HistoryPanel, window === panel else { return }
        window.delegate = nil
        window.handleKey = nil
        panel = nil
        destination = nil
        table = nil
        entries.removeAll()
    }

    private func choose(_ row: Int) {
        guard entries.indices.contains(row) else { NSSound.beep(); return }
        restoreAndPaste(entries[row], into: destination)
    }

    func restoreAndPaste(_ entry: ClipboardEntry, into target: NSRunningApplication?, plainTextOnly: Bool = false) {
        pasteRequest &+= 1
        let change: Int
        do { change = try history.restore(entry, plainTextOnly: plainTextOnly) }
        catch {
            panel?.close()
            let warning = NSAlert()
            warning.messageText = "无法恢复这条剪贴板记录"
            warning.informativeText = error.localizedDescription
            NSApp.activate(ignoringOtherApps: true)
            warning.runModal()
            return
        }
        panel?.close()
        guard let target else { return }
        let request = pasteRequest
        let deadline = ProcessInfo.processInfo.systemUptime + 0.8
        var yielded = false
        func deliver() {
            guard request == pasteRequest, !target.isTerminated, history.isCurrent(change) else { return }
            let front = NSWorkspace.shared.frontmostApplication
            if front == target {
                do {
                    try paste(target)
                    explainedPastePermission = false
                } catch PasteFailure.permissionRequired {
                    explainPastePermission(for: target)
                } catch {
                    showManualPasteNotice(for: target)
                }
                return
            }
            // A brief handoff to this utility (or no front app yet) can happen
            // as the panel closes. Never reactivate over a different app.
            guard front == nil || front == .current else { return }
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                showManualPasteNotice(for: target)
                return
            }
            if front == .current && !yielded {
                yielded = true
                NSApp.yieldActivation(to: target)
                target.activate(options: [])
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: deliver)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: deliver)
    }

    private func explainPastePermission(for target: NSRunningApplication) {
        guard !explainedPastePermission else { return }
        explainedPastePermission = true
        let alert = NSAlert()
        alert.messageText = "自动粘贴需要辅助功能权限"
        alert.informativeText = "内容已放到剪贴板。请在「系统设置 → 隐私与安全性 → 辅助功能」允许「小小工具」。也可以回到原输入框按 ⌘V。"
        alert.addButton(withTitle: "前往授权…")
        alert.addButton(withTitle: "手动粘贴")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { requestPasteAccess() }
        else if NSWorkspace.shared.frontmostApplication == .current { target.activate(options: []) }
    }

    private func showManualPasteNotice(for target: NSRunningApplication) {
        let alert = NSAlert()
        alert.messageText = "内容已复制到剪贴板"
        alert.informativeText = "请点回原来的输入框，按 ⌘V 粘贴。"
        alert.addButton(withTitle: "好")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
        if NSWorkspace.shared.frontmostApplication == .current { target.activate(options: []) }
    }

    static func pasteInto(_ target: NSRunningApplication) throws {
        if target.processIdentifier == ProcessInfo.processInfo.processIdentifier {
            guard NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil) else { throw PasteFailure.unavailable }
            return
        }
        guard CGPreflightPostEventAccess() else { throw PasteFailure.permissionRequired }
        let source = CGEventSource(stateID: .privateState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false) else { throw PasteFailure.unavailable }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.postToPid(target.processIdentifier)
        up.postToPid(target.processIdentifier)
    }
}
