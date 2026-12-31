import Foundation
import SQLite3
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// Automatic backups to a folder the user picks once (iCloud Drive, On My iPhone, a
// USB drive...). That folder lives outside this app, so deleting or reinstalling the
// app leaves the backups behind, and "Restore from a backup" brings everything back.
//
// A backup is one SQLite file: a consistent copy of the ring database (synced events,
// imported Oura history, calibration), plus a table `open_oura_backup` holding the
// pairing key, the app's settings, and the small JSON files beside the database
// (profile, workouts, bedtime corrections, ring settings). Without the key a ring
// can only be recovered by a factory reset, which is why the key is in the file.

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

enum Backup {
    static let folderName = "Open Oura backups"
    static let filePrefix = "Open Oura backup "
    /// Backups kept in the folder; older ones are removed.
    static let keep = 10
    /// An automatic backup runs after a sync when the last one is older than this.
    static let interval: TimeInterval = 12 * 3600
    /// The Today tab warns once the last backup is older than this.
    static let staleAfter: TimeInterval = 3 * 86_400

    fileprivate static let bookmarkKey = "backup.folder-bookmark"
    /// A single backup file the user saved through "Save to Files"; updated in place.
    fileprivate static let fileBookmarkKey = "backup.file-bookmark"
    /// The name of that file.
    static let singleFileName = "Open Oura backup.db"
    fileprivate static let lastAtKey = "backup.last-at"
    fileprivate static let lastErrorKey = "backup.last-error"
    fileprivate static let lastFileKey = "backup.last-file"

    /// Settings that belong to this install or this phone, never restored.
    private static let localOnlyDefaults: Set<String> = [
        bookmarkKey, fileBookmarkKey, lastAtKey, lastErrorKey, lastFileKey,
        "ring.peripheral-uuid",
    ]
    /// Files beside the database that a backup carries.
    private static let sideFiles = ["profile.json", "workouts.json", "bedtime_overrides.json", "ring_settings.json"]

    // MARK: folder

    static var isConfigured: Bool {
        UserDefaults.standard.data(forKey: bookmarkKey) != nil || UserDefaults.standard.data(forKey: fileBookmarkKey) != nil
    }

    /// The backup file saved through "Save to Files", if that is how backups are set up.
    static func pickedFile() -> URL? {
        guard let data = UserDefaults.standard.data(forKey: fileBookmarkKey) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil,
                                 bookmarkDataIsStale: &stale) else { return nil }
        if stale {
            let scoped = url.startAccessingSecurityScopedResource()
            if let fresh = try? url.bookmarkData() { UserDefaults.standard.set(fresh, forKey: fileBookmarkKey) }
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
        return url
    }

    /// Remember the backup file the user just saved. Returns an error message, or nil.
    static func setFile(_ url: URL) -> String? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try url.bookmarkData()
            UserDefaults.standard.set(data, forKey: fileBookmarkKey)
            UserDefaults.standard.removeObject(forKey: bookmarkKey)
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastAtKey)
            UserDefaults.standard.set(url.lastPathComponent, forKey: lastFileKey)
            UserDefaults.standard.removeObject(forKey: lastErrorKey)
            dlog("backup", "file set: \(url.deletingLastPathComponent().lastPathComponent)/\(url.lastPathComponent) scoped=\(scoped)")
            return nil
        } catch {
            dlog("backup", "file FAILED \(url.lastPathComponent): \(error)")
            return "Saved, but automatic updates can't use that place: \(error.localizedDescription)"
        }
    }

    /// A fresh backup named for "Save to Files", for choosing where backups go.
    static func exportCandidate() async -> URL? {
        await Task.detached(priority: .userInitiated) {
            do {
                let built = try makeFile(reason: "auto")
                let named = built.deletingLastPathComponent().appendingPathComponent(singleFileName)
                try FileManager.default.moveItem(at: built, to: named)
                return named
            } catch { dlog("backup", "export copy FAILED: \(error)"); return nil }
        }.value
    }
    static var lastAt: Date? {
        let t = UserDefaults.standard.double(forKey: lastAtKey)
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }

    /// The folder the user picked, with a refreshed bookmark when iOS reports it stale.
    static func pickedFolder() -> URL? {
        guard let data = UserDefaults.standard.data(forKey: bookmarkKey) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil,
                                 bookmarkDataIsStale: &stale) else { return nil }
        if stale, let fresh = try? url.bookmarkData() {
            UserDefaults.standard.set(fresh, forKey: bookmarkKey)
        }
        return url
    }

    /// Remember the folder the user picked. Returns an error message, or nil.
    static func setFolder(_ url: URL) -> String? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try url.bookmarkData()
            UserDefaults.standard.set(data, forKey: bookmarkKey)
            UserDefaults.standard.removeObject(forKey: lastErrorKey)
            dlog("backup", "folder set: \(url.lastPathComponent) scoped=\(scoped)")
            return nil
        } catch {
            dlog("backup", "folder FAILED \(url.lastPathComponent): \(error)")
            return "Couldn't use that folder: \(error.localizedDescription)"
        }
    }

    static func forgetFolder() {
        for k in [bookmarkKey, fileBookmarkKey, lastAtKey, lastErrorKey, lastFileKey] { UserDefaults.standard.removeObject(forKey: k) }
    }

    /// "iCloud Drive › Open Oura backups", as far as the picked folder's name tells.
    static var locationLabel: String? {
        if let file = pickedFile() {
            let parent = file.deletingLastPathComponent().lastPathComponent
            let place = parent == "Mobile Documents" || parent == "com~apple~CloudDocs" ? "iCloud Drive" : parent
            return "\(place) › \(file.lastPathComponent)"
        }
        guard let url = pickedFolder() else { return nil }
        let name = url.lastPathComponent
        if name == folderName { return name }
        let parent = name == "Mobile Documents" || name == "com~apple~CloudDocs" ? "iCloud Drive" : name
        return "\(parent) › \(folderName)"
    }

    // MARK: writing

    /// Back up when the last backup is older than `interval` (after a sync).
    static func autoIfDue() async {
        guard isConfigured else { return }
        if let last = lastAt, Date().timeIntervalSince(last) < interval { return }
        _ = await write(reason: "auto")
    }

    /// Write a backup now. Returns nil on success, else what went wrong.
    @discardableResult
    static func write(reason: String) async -> String? {
        let file = pickedFile()
        let folder = file == nil ? pickedFolder() : nil
        guard file != nil || folder != nil else { return "No backup location chosen" }
        await BackupStore.shared.setBusy(true)
        let result: String? = await Task.detached(priority: .utility) {
            do {
                let name = try file.map { try writeInPlace($0) } ?? writeBlocking(to: folder!, reason: reason)
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastAtKey)
                UserDefaults.standard.set(name, forKey: lastFileKey)
                UserDefaults.standard.removeObject(forKey: lastErrorKey)
                dlog("backup", "wrote \(name) reason=\(reason)")
                return nil
            } catch {
                let message = "\(error.localizedDescription)"
                UserDefaults.standard.set(message, forKey: lastErrorKey)
                dlog("backup", "FAILED reason=\(reason): \(error)")
                return message
            }
        }.value
        await BackupStore.shared.setBusy(false)
        return result
    }

    /// Back up before a destructive step, when a folder is set and there is anything to
    /// keep. Never blocks the step itself.
    static func beforeDestructive(_ what: String) async {
        guard isConfigured, FileManager.default.fileExists(atPath: DB.url.path) || Keychain.loadKey() != nil else { return }
        _ = await write(reason: "before \(what)")
    }

    /// Build a complete backup file in the temporary folder, named for the Files app.
    static func makeFile(reason: String) throws -> URL {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("backup-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent(fileName(reason: reason))
        if fm.fileExists(atPath: DB.url.path) {
            try exportDatabase(dbPath: DB.url.path, outPath: tmp.path)
        }
        try addExtras(to: tmp)
        return tmp
    }

    /// Build a backup for the share sheet ("Save to Files", AirDrop...).
    static func shareableFile() async -> URL? {
        await Task.detached(priority: .userInitiated) {
            do { return try makeFile(reason: "manual") }
            catch { dlog("backup", "share copy FAILED: \(error)"); return nil }
        }.value
    }

    /// Overwrite the one backup file the user saved, keeping its place and name.
    private static func writeInPlace(_ file: URL) throws -> String {
        let fm = FileManager.default
        let tmp = try makeFile(reason: "auto")
        defer { try? fm.removeItem(at: tmp.deletingLastPathComponent()) }
        let data = try Data(contentsOf: tmp)
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        var failure: Error?
        var coordinatorError: NSError?
        NSFileCoordinator().coordinate(writingItemAt: file, options: .forReplacing, error: &coordinatorError) { url in
            do { try data.write(to: url) } catch { failure = error }
        }
        if let e = coordinatorError ?? failure { throw e }
        return file.lastPathComponent
    }

    private static func writeBlocking(to folder: URL, reason: String) throws -> String {
        let fm = FileManager.default
        let tmp = try makeFile(reason: reason)
        defer { try? fm.removeItem(at: tmp.deletingLastPathComponent()) }
        let name = tmp.lastPathComponent
        try copyInto(folder: folder, tmp: tmp, name: name)
        return name
    }

    private static func fileName(reason: String) -> String {
        let stamp: String = {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = reason == "auto" ? "yyyy-MM-dd" : "yyyy-MM-dd HHmm"
            return f.string(from: Date())
        }()
        let suffix = reason == "auto" ? "" : " (\(reason))"
        return "\(filePrefix)\(stamp)\(suffix).db"
    }

    private static func copyInto(folder: URL, tmp: URL, name: String) throws {
        let fm = FileManager.default
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        let dir = folder.lastPathComponent == folderName ? folder : folder.appendingPathComponent(folderName, isDirectory: true)
        var failure: Error?
        var coordinatorError: NSError?
        NSFileCoordinator().coordinate(writingItemAt: dir, options: [], error: &coordinatorError) { dir in
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                let dest = dir.appendingPathComponent(name)
                let partial = dir.appendingPathComponent(".\(name).partial")
                try? fm.removeItem(at: partial)
                try fm.copyItem(at: tmp, to: partial)
                if fm.fileExists(atPath: dest.path) {
                    _ = try fm.replaceItemAt(dest, withItemAt: partial)
                } else {
                    try fm.moveItem(at: partial, to: dest)
                }
                prune(dir)
            } catch { failure = error }
        }
        if let e = coordinatorError ?? failure { throw e }
    }

    private static func prune(_ dir: URL) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let backups = items
            .filter { $0.lastPathComponent.hasPrefix(filePrefix) && $0.pathExtension == "db" }
            .sorted {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return a > b
            }
        for old in backups.dropFirst(keep) { try? fm.removeItem(at: old) }
    }

    private static func addExtras(to file: URL) throws {
        var rows: [(String, Data)] = [("format", Data("1".utf8)),
                                      ("created_at", Data(ISO8601DateFormatter().string(from: Date()).utf8))]
        if let key = Keychain.loadKey() { rows.append(("pairing_key", Data(key.utf8))) }
        if let id = Bundle.main.bundleIdentifier,
           var domain = UserDefaults.standard.persistentDomain(forName: id) {
            for k in localOnlyDefaults { domain.removeValue(forKey: k) }
            if let plist = try? PropertyListSerialization.data(fromPropertyList: domain, format: .binary, options: 0) {
                rows.append(("defaults", plist))
            }
        }
        let dir = DB.url.deletingLastPathComponent()
        for name in sideFiles {
            if let data = try? Data(contentsOf: dir.appendingPathComponent(name)) { rows.append(("file:\(name)", data)) }
        }

        var db: OpaquePointer?
        guard sqlite3_open(file.path, &db) == SQLITE_OK else { sqlite3_close(db); throw BackupError.sqlite("open") }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, "CREATE TABLE IF NOT EXISTS open_oura_backup (name TEXT PRIMARY KEY, value BLOB NOT NULL)", nil, nil, nil) == SQLITE_OK
        else { throw BackupError.sqlite(String(cString: sqlite3_errmsg(db))) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO open_oura_backup (name, value) VALUES (?, ?)", -1, &stmt, nil) == SQLITE_OK
        else { throw BackupError.sqlite(String(cString: sqlite3_errmsg(db))) }
        defer { sqlite3_finalize(stmt) }
        for (name, value) in rows {
            sqlite3_reset(stmt)
            sqlite3_bind_text(stmt, 1, name, -1, SQLITE_TRANSIENT)
            _ = value.withUnsafeBytes { sqlite3_bind_blob(stmt, 2, $0.baseAddress, Int32(value.count), SQLITE_TRANSIENT) }
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw BackupError.sqlite(String(cString: sqlite3_errmsg(db))) }
        }
    }

    // MARK: restoring

    struct Restored {
        var message: String
        var ok: Bool
        var keyRestored = false
    }

    /// Restore a backup file (or a plain database exported earlier). The file is checked
    /// before it replaces anything: a truncated download or the wrong file entirely must
    /// not destroy a working database.
    static func restore(from picked: URL) async -> Restored {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("restore-candidate.db")
        do {
            let scoped = picked.startAccessingSecurityScopedResource()
            defer { if scoped { picked.stopAccessingSecurityScopedResource() } }
            try? fm.removeItem(at: staging)
            try fm.copyItem(at: picked, to: staging)
        } catch { return Restored(message: "Could not read that file: \(error.localizedDescription)", ok: false) }
        defer { try? fm.removeItem(at: staging) }

        do {
            let verdict = try databaseIntegrity(dbPath: staging.path)
            guard verdict.lowercased().contains("ok") else {
                return Restored(message: "That file is not a healthy database (\(verdict)). Nothing changed.", ok: false)
            }
        } catch { return Restored(message: "That file is not an Open Oura backup. Nothing changed.", ok: false) }

        let extras: [String: Data]
        do { extras = try takeExtras(from: staging) }
        catch { return Restored(message: "Could not read that backup (\(error)). Nothing changed.", ok: false) }

        // keep what this iPhone holds now, in case the wrong backup was picked
        await beforeDestructive("restore")

        do {
            try DB.resetWritableStore()
            try fm.copyItem(at: staging, to: DB.url)
        } catch { return Restored(message: "Restore failed midway: \(error.localizedDescription)", ok: false) }

        var keyRestored = false
        if let data = extras["pairing_key"], let key = String(data: data, encoding: .utf8), key.utf8.count == 32 {
            Keychain.saveKey(key)
            keyRestored = true
        }
        if let plist = extras["defaults"],
           let domain = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any] {
            for (k, v) in domain where !localOnlyDefaults.contains(k) { UserDefaults.standard.set(v, forKey: k) }
        }
        let dir = DB.url.deletingLastPathComponent()
        for (name, data) in extras where name.hasPrefix("file:") {
            let file = String(name.dropFirst(5))
            guard sideFiles.contains(file) else { continue }
            try? data.write(to: dir.appendingPathComponent(file), options: .atomic)
        }
        BatterySaver.writeFile()
        dlog("backup", "restored \(picked.lastPathComponent) key=\(keyRestored) extras=\(extras.count)")

        let base = extras.isEmpty
            ? "Restored your ring history."
            : "Restored your history\(keyRestored ? ", pairing key" : "") and settings."
        return Restored(message: base + " Close and reopen the app to finish.", ok: true, keyRestored: keyRestored)
    }

    /// Read and remove the backup table, so the key does not stay inside the live database.
    private static func takeExtras(from file: URL) throws -> [String: Data] {
        var db: OpaquePointer?
        guard sqlite3_open(file.path, &db) == SQLITE_OK else { sqlite3_close(db); throw BackupError.sqlite("open") }
        defer { sqlite3_close(db) }
        var out: [String: Data] = [:]
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT name, value FROM open_oura_backup", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let name = sqlite3_column_text(stmt, 0) else { continue }
                let n = Int(sqlite3_column_bytes(stmt, 1))
                let bytes = sqlite3_column_blob(stmt, 1)
                out[String(cString: name)] = bytes.map { Data(bytes: $0, count: n) } ?? Data()
            }
            sqlite3_finalize(stmt)
            guard sqlite3_exec(db, "DROP TABLE open_oura_backup", nil, nil, nil) == SQLITE_OK
            else { throw BackupError.sqlite(String(cString: sqlite3_errmsg(db))) }
        } else {
            sqlite3_finalize(stmt)   // a plain exported database: no extras
        }
        return out
    }

    enum BackupError: LocalizedError {
        case sqlite(String)
        var errorDescription: String? {
            switch self { case .sqlite(let m): return "Database error: \(m)" }
        }
    }
}

/// What the backup UI shows; refreshed after each write.
@MainActor
final class BackupStore: ObservableObject {
    static let shared = BackupStore()
    @Published private(set) var busy = false
    @Published private(set) var tick = 0

    func setBusy(_ value: Bool) {
        busy = value
        tick += 1
    }
    func refresh() { tick += 1 }

    var configured: Bool { Backup.isConfigured }
    var lastAt: Date? { Backup.lastAt }
    var lastError: String? { UserDefaults.standard.string(forKey: Backup.lastErrorKey) }
    var lastFile: String? { UserDefaults.standard.string(forKey: Backup.lastFileKey) }

    /// Worth a warning on Today: a paired ring and no recent, working backup.
    var needsAttention: Bool {
        guard Keychain.loadKey() != nil else { return false }
        guard configured, let last = lastAt else { return true }
        return lastError != nil || Date().timeIntervalSince(last) > Backup.staleAfter
    }

    var lastLabel: String {
        guard let last = lastAt else { return "Never" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US")
        if Calendar.current.isDateInToday(last) { f.dateFormat = "'Today,' h:mm a" }
        else if Calendar.current.isDateInYesterday(last) { f.dateFormat = "'Yesterday,' h:mm a" }
        else { f.dateFormat = "MMM d, h:mm a" }
        return f.string(from: last)
    }
}

/// "Backups & pairing key": the folder, the last backup, back up now, and the key
/// itself with a copy button. Shown in the ring sheet and on the pairing screen.
struct BackupCard: View {
    @ObservedObject private var store = BackupStore.shared
    @State private var note: String?
    @State private var reveal = false
    @State private var copied = false

    var body: some View {
        let _ = store.tick
        let key = Keychain.loadKey()
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                ObsTag("Backups", icon: "externaldrive.badge.checkmark")
                Spacer()
                Text(store.configured ? (store.lastError == nil ? "ON" : "FAILING") : "OFF")
                    .font(Obs.label(10)).tracking(1.4)
                    .foregroundStyle(store.configured ? (store.lastError == nil ? Obs.signal : Obs.alert) : Obs.alert)
            }
            if store.configured {
                ObsStat(label: "Last backup", value: store.busy ? "Backing up…" : store.lastLabel)
                if let where_ = Backup.locationLabel {
                    Text(where_).font(Obs.mono(12)).foregroundStyle(Obs.ink2)
                }
                if let err = store.lastError {
                    Text("Last attempt failed: \(err)").font(Obs.mono(12)).foregroundStyle(Obs.alert)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 10) {
                    pillButton("Back up now", icon: "arrow.clockwise", filled: true, disabled: store.busy) {
                        Task { note = await Backup.write(reason: "manual").map { "Backup failed: \($0)" } ?? "Backed up." }
                    }
                    pillButton("Change location", icon: "folder", filled: false, disabled: store.busy) { chooseLocation() }
                }
                Text("Backs up after a sync, at most every 12 hours, and before anything that erases data, by updating the backup file in place.")
                    .font(Obs.mono(12)).foregroundStyle(Obs.muted).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Your history, settings and pairing key live only inside this app. Deleting the app erases them. Save a backup somewhere outside the app, such as iCloud Drive, and it stays up to date on its own.")
                    .font(Obs.mono(13)).foregroundStyle(Obs.ink2).fixedSize(horizontal: false, vertical: true)
                pillButton("Choose where to save backups", icon: "folder.badge.plus", filled: true, disabled: store.busy) { chooseLocation() }
                Text("Pick a place such as iCloud Drive, then tap Move or Save in the top corner.")
                    .font(Obs.mono(12)).foregroundStyle(Obs.muted).fixedSize(horizontal: false, vertical: true)
            }
            if let note { Text(note).font(Obs.mono(12)).foregroundStyle(Obs.ink2).fixedSize(horizontal: false, vertical: true) }
            Button(action: shareCopy) {
                (Text("Or ").foregroundStyle(Obs.ink2) + Text("save a backup copy by hand").foregroundStyle(Obs.ink).underline())
                    .font(Obs.mono(12))
            }
            .buttonStyle(.plain)

            if let key {
                Rectangle().fill(Obs.rule).frame(height: 1)
                HStack(alignment: .firstTextBaseline) {
                    Text("Pairing key").font(Obs.mono(13)).foregroundStyle(Obs.ink)
                    Spacer()
                    Button(reveal ? "Hide" : "Show") { reveal.toggle() }
                        .font(Obs.mono(13)).foregroundStyle(Obs.ink2)
                    Button(copied ? "Copied" : "Copy") {
                        UIPasteboard.general.string = key
                        copied = true
                    }
                    .font(Obs.mono(13)).foregroundStyle(Obs.signal)
                }
                if reveal {
                    Text(KeyFormat.grouped(key)).font(.system(.callout, design: .monospaced))
                        .foregroundStyle(Obs.ink).textSelection(.enabled)
                }
                Text("Keep a copy in Passwords or Notes too. Without it, the ring can only be recovered with a factory reset.")
                    .font(Obs.mono(12)).foregroundStyle(Obs.muted).fixedSize(horizontal: false, vertical: true)
            }
        }
        .obsCard()
    }

    /// Save a first backup through the system "Save to Files" picker, then keep that
    /// file up to date. (A folder picker returned "cancelled" on Open for some
    /// locations; saving a file works everywhere Files can write.)
    private func chooseLocation() {
        note = "Preparing a backup file…"
        Task {
            guard let file = await Backup.exportCandidate() else { note = "Couldn't make a backup file."; return }
            note = nil
            FolderPicker.shared.export(file) { saved in
                guard let saved else { dlog("backup", "save picker cancelled"); return }
                if let err = Backup.setFile(saved) { note = err; return }
                store.refresh()
                note = "Saved. Future backups update this file on their own."
            }
        }
    }

    private func shareCopy() {
        note = "Preparing a backup file…"
        Task {
            guard let url = await Backup.shareableFile() else { note = "Couldn't make a backup file."; return }
            note = nil
            FolderPicker.share(url)
        }
    }

    private func pillButton(_ title: String, icon: String, filled: Bool, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(Obs.mono(13))
                .padding(.horizontal, 14).frame(minHeight: 40)
                .foregroundStyle(filled ? Obs.paper : Obs.ink)
                .background(filled ? Obs.ink : Color.clear, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Obs.rule))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.5 : 1)
    }
}

/// Presents UIKit's folder picker and share sheet over whatever is on screen.
final class FolderPicker: NSObject, UIDocumentPickerDelegate {
    static let shared = FolderPicker()
    private var completion: ((URL?) -> Void)?

    func present(_ completion: @escaping (URL?) -> Void) {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.allowsMultipleSelection = false
        picker.delegate = self
        self.completion = completion
        guard let top = Self.topController() else { dlog("backup", "no screen to present the picker on"); completion(nil); return }
        top.present(picker, animated: true)
    }

    /// "Save to Files": move `file` wherever the user picks; returns its new location.
    func export(_ file: URL, _ completion: @escaping (URL?) -> Void) {
        let picker = UIDocumentPickerViewController(forExporting: [file], asCopy: false)
        picker.delegate = self
        self.completion = completion
        guard let top = Self.topController() else { dlog("backup", "no screen to present the picker on"); completion(nil); return }
        top.present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        dlog("backup", "picker returned \(urls.count) item(s)")
        completion?(urls.first)
        completion = nil
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        dlog("backup", "picker reported cancel")
        completion?(nil)
        completion = nil
    }

    static func share(_ url: URL) {
        let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        guard let top = topController() else { return }
        sheet.popoverPresentationController?.sourceView = top.view
        top.present(sheet, animated: true)
    }

    static func topController() -> UIViewController? {
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first { $0.isKeyWindow }
        var top = window?.rootViewController
        while let next = top?.presentedViewController { top = next }
        return top
    }
}

enum KeyFormat {
    /// "ABCD EF01 …" for reading aloud or copying by hand.
    static func grouped(_ key: String) -> String {
        stride(from: 0, to: key.count, by: 4).map { i -> String in
            let a = key.index(key.startIndex, offsetBy: i)
            let b = key.index(a, offsetBy: 4, limitedBy: key.endIndex) ?? key.endIndex
            return String(key[a..<b]).uppercased()
        }.joined(separator: " ")
    }
}

/// Shown right after a new key is installed on the ring: the only moment the key can
/// be saved somewhere else. It stays up until the user confirms they saved it.
struct SaveKeySheet: View {
    let key: String
    let serial: String?
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false
    @State private var confirmed = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("Save your pairing key").font(Obs.serif(28)).foregroundStyle(Obs.ink)
                    Text("The ring now only talks to this key. It can't be read back from the ring, and if it's lost the ring has to be factory-reset. Save it somewhere outside this app.")
                        .font(Obs.mono(14)).foregroundStyle(Obs.ink2).fixedSize(horizontal: false, vertical: true)
                    Text(KeyFormat.grouped(key))
                        .font(.system(.title3, design: .monospaced))
                        .foregroundStyle(Obs.ink)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                        .background(Obs.rule.opacity(0.3), in: RoundedRectangle(cornerRadius: 14))
                    HStack(spacing: 10) {
                        Button {
                            UIPasteboard.general.string = key
                            copied = true
                        } label: {
                            Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                                .font(Obs.mono(15)).frame(maxWidth: .infinity, minHeight: 48)
                                .foregroundStyle(Obs.paper).background(Obs.ink, in: RoundedRectangle(cornerRadius: 14))
                        }
                        .buttonStyle(.plain)
                        ShareLink(item: "Open Oura pairing key\(serial.map { " for ring \($0)" } ?? ""): \(key)") {
                            Label("Save to…", systemImage: "square.and.arrow.up")
                                .font(Obs.mono(15)).frame(maxWidth: .infinity, minHeight: 48)
                                .foregroundStyle(Obs.ink)
                                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Obs.rule))
                        }
                    }
                    BackupCard()
                    Toggle(isOn: $confirmed) {
                        Text("I saved the key outside this app").font(Obs.mono(14)).foregroundStyle(Obs.ink)
                    }
                    .tint(Obs.signal)
                    Button { dismiss() } label: {
                        Text("Done").font(Obs.mono(16)).frame(maxWidth: .infinity, minHeight: 52)
                            .foregroundStyle(confirmed ? Obs.paper : Obs.muted)
                            .background(confirmed ? Obs.ink : Obs.rule, in: RoundedRectangle(cornerRadius: 14))
                    }
                    .buttonStyle(.plain)
                    .disabled(!confirmed)
                }
                .padding(24)
            }
            .background(Obs.paper)
        }
        .interactiveDismissDisabled(!confirmed)
    }
}
