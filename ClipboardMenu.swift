import AppKit

final class ClipboardMenu: NSMenu, NSMenuDelegate {
    private let history: ClipboardHistory
    private let panel: ClipboardPanelController
    private let destination: NSRunningApplication?
    private let shortcutError: String?
    private var populated = false

    init(history: ClipboardHistory, panel: ClipboardPanelController,
         destination: NSRunningApplication?, shortcutError: String?) {
        self.history = history
        self.panel = panel
        self.destination = destination
        self.shortcutError = shortcutError
        super.init(title: "智能剪贴板")
        delegate = self
        addPanelCommand()
    }

    required init(coder: NSCoder) { fatalError("ClipboardMenu is created programmatically") }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard !populated else { return }
        populated = true
        removeAllItems()
        do {
            let entries = try history.recent()
            if entries.isEmpty {
                addItem(withTitle: "暂无复制记录", action: nil, keyEquivalent: "")
            }
            for entry in entries {
                let title = entry.title.count > 45 ? String(entry.title.prefix(44)) + "…" : entry.title
                let item = addItem(withTitle: title, action: #selector(selectEntry(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = entry
                item.toolTip = entry.title
                if let image = history.thumbnail(for: entry), image.size.width > 0, image.size.height > 0 {
                    let scale = 20 / max(image.size.width, image.size.height)
                    image.size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
                    item.image = image
                }
            }
        } catch {
            addItem(withTitle: error.localizedDescription, action: nil, keyEquivalent: "")
        }
        addItem(.separator())
        addPanelCommand()
        if let shortcutError {
            addItem(withTitle: shortcutError, action: nil, keyEquivalent: "")
        }
        if destination?.processIdentifier != ProcessInfo.processInfo.processIdentifier && !CGPreflightPostEventAccess() {
            let grant = addItem(withTitle: "授权自动粘贴…", action: #selector(ClipboardPanelController.requestPasteAccess), keyEquivalent: "")
            grant.target = panel
            grant.toolTip = "授权前，选中一条记录后可在原应用按 ⌘V 粘贴。"
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        populated = false
        // AppKit can deliver the selected item's action after menuDidClose.
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            guard let self, !self.populated else { return }
            self.removeAllItems()
            self.addPanelCommand()
        }
    }

    private func addPanelCommand() {
        let open = addItem(withTitle: "打开浮层…", action: #selector(openPanel), keyEquivalent: "")
        open.target = self
        if shortcutError == nil {
            open.keyEquivalent = panel.shortcut.keyEquivalent
            open.keyEquivalentModifierMask = panel.shortcut.modifiers
        }
    }

    @objc private func openPanel() { panel.show(for: destination) }

    @objc private func selectEntry(_ sender: NSMenuItem) {
        guard let entry = sender.representedObject as? ClipboardEntry else { return }
        panel.restoreAndPaste(entry, into: destination)
    }
}
