import AppKit
import ImageIO
import SQLite3
import UniformTypeIdentifiers

enum ClipboardKind: String, Codable { case text, image, files, other }

struct ClipboardEntry: Identifiable {
    let id: UUID
    let date: Date
    let title: String
    let kind: ClipboardKind
    let hasTextRepresentation: Bool
}

private struct ArchiveError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

// Open only during an operation, so SQLite's page cache and prepared statements
// are released while the menu bar app is idle.
private final class ClipboardDatabase {
    let connection: OpaquePointer
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var handle: OpaquePointer?
        let path = directory.appendingPathComponent("history.sqlite3").path
        let status = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard status == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw ArchiveError("无法打开本机剪贴板历史。")
        }
        connection = handle
        sqlite3_busy_timeout(handle, 2000)
        try execute("""
            PRAGMA cache_size = -512;
            CREATE TABLE IF NOT EXISTS copies (
                seq INTEGER PRIMARY KEY, uuid TEXT NOT NULL UNIQUE, moment REAL NOT NULL,
                title TEXT NOT NULL, kind TEXT NOT NULL, thumbnail BLOB
            );
            CREATE TABLE IF NOT EXISTS formats (
                copy INTEGER NOT NULL, item INTEGER NOT NULL, flavor TEXT NOT NULL, bytes BLOB NOT NULL
            );
            CREATE INDEX IF NOT EXISTS by_copy ON formats(copy);
            """)
    }

    deinit { sqlite3_close(connection) }

    func check(_ status: Int32, expecting: Int32 = SQLITE_OK) throws {
        guard status == expecting else {
            throw ArchiveError("剪贴板历史读写失败：" + String(cString: sqlite3_errmsg(connection)))
        }
    }

    func execute(_ sql: String) throws { try check(sqlite3_exec(connection, sql, nil, nil, nil)) }

    func statement<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var statement: OpaquePointer?
        try check(sqlite3_prepare_v2(connection, sql, -1, &statement, nil))
        guard let statement else { throw ArchiveError("无法读取剪贴板数据。") }
        defer { sqlite3_finalize(statement) }
        return try body(statement)
    }

    func bind(_ text: String, to index: Int32, in statement: OpaquePointer) throws {
        try check(sqlite3_bind_text(statement, index, text, -1, Self.transient))
    }

    // Keep the bytes alive only for this step, avoiding a second large Swift/SQLite copy.
    func step(_ statement: OpaquePointer, binding data: Data?, to index: Int32) throws {
        func finish() throws {
            defer {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
            }
            try check(sqlite3_step(statement), expecting: SQLITE_DONE)
        }
        guard let data, !data.isEmpty else {
            let status = data == nil ? sqlite3_bind_null(statement, index) : sqlite3_bind_zeroblob(statement, index, 0)
            try check(status)
            try finish()
            return
        }
        try data.withUnsafeBytes { bytes in
            try check(sqlite3_bind_blob64(statement, index, bytes.baseAddress, UInt64(bytes.count), nil))
            try finish()
        }
    }

    static func text(_ statement: OpaquePointer, _ column: Int32) -> String {
        String(cString: sqlite3_column_text(statement, column))
    }

    static func data(_ statement: OpaquePointer, _ column: Int32) -> Data {
        guard let bytes = sqlite3_column_blob(statement, column) else { return Data() }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
    }
}

private struct ClipboardPreview {
    var title = "剪贴板内容"
    var kind = ClipboardKind.other
    var thumbnail: Data?
    private var fileCount = 0
    private var firstFile = ""
    private var fileItems = Set<Int>()

    mutating func observe(type: NSPasteboard.PasteboardType, data: Data, item: Int) {
        if type == .fileURL {
            if fileItems.insert(item).inserted {
                fileCount += 1
                if firstFile.isEmpty, data.count < 32_768,
                   let urlString = String(data: data, encoding: .utf8),
                   let url = URL(string: urlString), url.isFileURL {
                    firstFile = url.lastPathComponent
                }
            }
            kind = .files
            thumbnail = nil
            title = firstFile.isEmpty ? "文件" : firstFile
            if fileCount > 1 { title += " 等 " + String(fileCount) + " 个文件" }
            return
        }
        guard kind != .files else { return }
        if let uti = UTType(type.rawValue), uti.conforms(to: .image) {
            guard kind != .image || thumbnail == nil else { return }
            kind = .image
            title = "图片"
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithData(data as CFData, options) else { return }
            if let metadata = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
               let width = metadata[kCGImagePropertyPixelWidth] as? Int,
               let height = metadata[kCGImagePropertyPixelHeight] as? Int {
                title = "图片 · " + String(width) + " × " + String(height)
            }
            let thumbnailOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 96,
                kCGImageSourceShouldCacheImmediately: true
            ]
            if let small = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) {
                thumbnail = NSBitmapImageRep(cgImage: small).representation(using: .png, properties: [:])
            }
            return
        }
        guard kind != .image else { return }
        if type == .string || (type == .URL && kind == .other) {
            // Most text pastes contain UTF-8. Decode just the first bytes for the menu.
            let prefix = String(decoding: data.prefix(600), as: UTF8.self)
                .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            title = prefix.isEmpty ? "空白文本" : String(prefix.prefix(150))
            kind = .text
        } else if kind == .other, type == .rtf || type == .rtfd || type == .html {
            title = "富文本"
            kind = .text
        }
    }
}

final class ClipboardHistory {
    private let directory: URL
    private let board: NSPasteboard
    private let queue = DispatchQueue(label: "local.xiaoxiaokuo.clipboard", qos: .utility,
                                      autoreleaseFrequency: .workItem)
    private var timer: DispatchSourceTimer?
    private var observed: Int?
    private var lastFailure: Error?
    private var retryAfter = Date.distantPast

    private static let ignoredTypes: Set<String> = [
        "org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
        "de.petermaurer.TransientPasteboardType", "com.agilebits.onepassword",
        "com.typeit4me.clipping", "Pasteboard generator type"
    ]

    init(directory: URL? = nil, pasteboard: NSPasteboard = .general) {
        // Keep the original directory so upgrades can read existing history in place.
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("小小阔/Clipboard", isDirectory: true)
        board = pasteboard
    }

    func start() {
        queue.sync {
            guard timer == nil else { return }
            observed = board.changeCount
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.schedule(deadline: .now() + .milliseconds(180), repeating: .milliseconds(180),
                            leeway: .milliseconds(30))
            source.setEventHandler { [weak self] in
                autoreleasepool { self?.poll() }
            }
            timer = source
            source.resume()
        }
    }

    func stop() {
        queue.sync { timer?.cancel(); timer = nil }
    }

    deinit { timer?.cancel() }

    private func poll() {
        let change = board.changeCount
        guard change != observed, Date() >= retryAfter else { return }
        do {
            try capture(change)
            observed = change
            lastFailure = nil
            retryAfter = .distantPast
        } catch {
            lastFailure = error
            retryAfter = Date().addingTimeInterval(2)
        }
    }

    private func capture(_ change: Int) throws {
        if #available(macOS 15.4, *), board.accessBehavior == .alwaysDeny { return }
        guard let items = board.pasteboardItems, !items.isEmpty,
              !items.contains(where: { $0.types.contains { Self.ignoredTypes.contains($0.rawValue) } }) else { return }
        let db = try ClipboardDatabase(directory: directory)
        try db.execute("BEGIN IMMEDIATE")
        var committed = false
        defer { if !committed { try? db.execute("ROLLBACK") } }
        try db.statement("INSERT INTO copies(uuid,moment,title,kind) VALUES(?,?,'','other')") { statement in
            try db.bind(UUID().uuidString, to: 1, in: statement)
            try db.check(sqlite3_bind_double(statement, 2, Date().timeIntervalSince1970))
            try db.check(sqlite3_step(statement), expecting: SQLITE_DONE)
        }
        let sequence = sqlite3_last_insert_rowid(db.connection)
        var preview = ClipboardPreview()
        let capturedAll = try db.statement("INSERT INTO formats(copy,item,flavor,bytes) VALUES(?,?,?,?)") { insert in
            for (index, item) in items.enumerated() {
                var wroteItem = false
                for flavor in item.types {
                    try autoreleasepool {
                        guard let data = item.data(forType: flavor) else { return }
                        preview.observe(type: flavor, data: data, item: index)
                        try db.check(sqlite3_bind_int64(insert, 1, sequence))
                        try db.check(sqlite3_bind_int64(insert, 2, Int64(index)))
                        try db.bind(flavor.rawValue, to: 3, in: insert)
                        try db.step(insert, binding: data, to: 4)
                        wroteItem = true
                    }
                }
                guard wroteItem else { return false }
            }
            return true
        }
        // An empty or changing clipboard is never recorded as a partial copy.
        guard capturedAll, board.changeCount == change else { return }
        try db.statement("UPDATE copies SET title=?, kind=?, thumbnail=? WHERE seq=?") { statement in
            try db.bind(preview.title, to: 1, in: statement)
            try db.bind(preview.kind.rawValue, to: 2, in: statement)
            try db.check(sqlite3_bind_int64(statement, 4, sequence))
            try db.step(statement, binding: preview.thumbnail, to: 3)
        }
        try db.execute("COMMIT")
        committed = true
    }

    func recent() throws -> [ClipboardEntry] {
        try queue.sync {
            try autoreleasepool {
                poll()
                let db = try ClipboardDatabase(directory: directory)
                let entries = try db.statement("""
                    SELECT uuid, moment, title, kind, EXISTS (
                        SELECT 1 FROM formats WHERE copy=c.seq AND flavor IN (\(ClipboardText.sqlTypes))
                    ) FROM copies c ORDER BY seq DESC LIMIT 10
                    """) { s in
                    var entries = [ClipboardEntry]()
                    var status = sqlite3_step(s)
                    while status == SQLITE_ROW {
                        if let id = UUID(uuidString: ClipboardDatabase.text(s, 0)),
                           let kind = ClipboardKind(rawValue: ClipboardDatabase.text(s, 3)) {
                            entries.append(ClipboardEntry(id: id, date: Date(timeIntervalSince1970: sqlite3_column_double(s, 1)),
                                                          title: ClipboardDatabase.text(s, 2), kind: kind,
                                                          hasTextRepresentation: sqlite3_column_int(s, 4) != 0))
                        }
                        status = sqlite3_step(s)
                    }
                    try db.check(status, expecting: SQLITE_DONE)
                    return entries
                }
                if entries.isEmpty, let lastFailure { throw lastFailure }
                if #available(macOS 15.4, *), entries.isEmpty, board.accessBehavior == .alwaysDeny {
                    throw ArchiveError("请在系统设置中允许「小小工具」访问剪贴板。")
                }
                return entries
            }
        }
    }

    func thumbnail(for entry: ClipboardEntry) -> NSImage? {
        guard entry.kind == .image else { return nil }
        return try? queue.sync {
            let db = try ClipboardDatabase(directory: directory)
            return try db.statement("SELECT thumbnail FROM copies WHERE uuid=? AND thumbnail IS NOT NULL") { s in
                try db.bind(entry.id.uuidString, to: 1, in: s)
                guard sqlite3_step(s) == SQLITE_ROW else { return nil }
                return NSImage(data: ClipboardDatabase.data(s, 0))
            }
        }
    }

    private func plainTextItem(for entry: ClipboardEntry, in db: ClipboardDatabase) throws -> NSPasteboardItem {
        // Sort metadata only. Load one representation at a time and skip images and rich
        // alternatives as soon as an item has readable text.
        let text = try db.statement("""
            SELECT f.item, f.flavor, f.rowid FROM formats f JOIN copies c ON f.copy=c.seq
            WHERE c.uuid=? AND f.flavor IN (\(ClipboardText.sqlTypes))
            ORDER BY f.item, CASE f.flavor \(ClipboardText.sqlPriority) END
            """) { formats in
            try db.bind(entry.id.uuidString, to: 1, in: formats)
            return try db.statement("SELECT bytes FROM formats WHERE rowid=?") { payload in
                var pieces = [String]()
                var lastConverted: Int64?
                var status = sqlite3_step(formats)
                while status == SQLITE_ROW {
                    let item = sqlite3_column_int64(formats, 0)
                    if lastConverted != item {
                        let type = NSPasteboard.PasteboardType(ClipboardDatabase.text(formats, 1))
                        try db.check(sqlite3_bind_int64(payload, 1, sqlite3_column_int64(formats, 2)))
                        try db.check(sqlite3_step(payload), expecting: SQLITE_ROW)
                        let value = autoreleasepool { ClipboardText.string(from: ClipboardDatabase.data(payload, 0), type: type) }
                        try db.check(sqlite3_reset(payload))
                        if let value, !value.isEmpty { pieces.append(value); lastConverted = item }
                    }
                    status = sqlite3_step(formats)
                }
                try db.check(status, expecting: SQLITE_DONE)
                return pieces.joined(separator: "\n")
            }
        }
        let plain = NSPasteboardItem()
        guard !text.isEmpty, plain.setString(text, forType: .string) else {
            throw ArchiveError("这条记录没有可粘贴的文本。")
        }
        return plain
    }

    func isCurrent(_ change: Int) -> Bool { board.changeCount == change }

    @discardableResult
    func restore(_ entry: ClipboardEntry, plainTextOnly: Bool = false) throws -> Int {
        try queue.sync {
            try autoreleasepool {
                poll()
                let db = try ClipboardDatabase(directory: directory)
                let items = plainTextOnly ? [try plainTextItem(for: entry, in: db)] : try db.statement("""
                    SELECT f.item,f.flavor,f.bytes FROM formats f JOIN copies c ON f.copy=c.seq
                    WHERE c.uuid=? ORDER BY f.rowid
                    """) { s in
                    try db.bind(entry.id.uuidString, to: 1, in: s)
                    var items = [NSPasteboardItem]()
                    var status = sqlite3_step(s)
                    while status == SQLITE_ROW {
                        try autoreleasepool {
                            let index = Int(sqlite3_column_int64(s, 0))
                            if index == items.count { items.append(NSPasteboardItem()) }
                            let type = NSPasteboard.PasteboardType(ClipboardDatabase.text(s, 1))
                            guard items.indices.contains(index),
                                  items[index].setData(ClipboardDatabase.data(s, 2), forType: type) else {
                                throw ArchiveError("无法还原这条剪贴板记录。")
                            }
                        }
                        status = sqlite3_step(s)
                    }
                    try db.check(status, expecting: SQLITE_DONE)
                    return items
                }
                guard !items.isEmpty else { throw ArchiveError("没有找到这条剪贴板记录。") }
                board.clearContents()
                guard board.writeObjects(items) else { throw ArchiveError("无法写入剪贴板。") }
                let change = board.changeCount
                observed = change
                return change
            }
        }
    }
}
