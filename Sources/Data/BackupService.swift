import Foundation
import GRDB
import SwiftUI
import UniformTypeIdentifiers
import ZIPFoundation

/// Creates local archives and installs verified assets before publishing restored records.
enum BackupService {
    private static let databasePath = "readword.sqlite"
    private static let manifestPath = "manifest.json"
    private static let pdfPrefix = "PDFs/"
    private static let graphPrefix = "KnowledgeGraphAssets/"
    private static let dictionaryPrefix = "Dictionaries/"
    private static let legacyDictionaryPath = dictionaryPrefix + "legacy.sqlite"
    private static let preferencesPath = "ReaderPreferences.plist"
    private static let metadataSizeLimit = 8 * 1024 * 1024

    struct PersonalData {
        let dictionaryDirectory: URL
        let legacyDictionary: URL
        let defaults: UserDefaults

        static func current() throws -> Self {
            try Self(dictionaryDirectory: DictionaryStore.dictionaryDirectory(),
                     legacyDictionary: DictionaryStore.userDatabaseURL(),
                     defaults: .standard)
        }
    }

    private struct Manifest: Codable {
        let format: Int
        var entries: [String: String]?
    }

    static func exportBackup(db: AppDatabase) throws -> URL {
        try exportBackup(db: db, pdfDirectory: DocumentStore(db: db).pdfDirectory,
                         graphDirectory: GraphAssets.directory(), personal: PersonalData.current())
    }

    static func exportBackup(db: AppDatabase, pdfDirectory: URL, graphDirectory: URL,
                             personal: PersonalData? = nil) throws -> URL {
        try withStage { stage in
            let fm = FileManager.default
            let database = stage.appendingPathComponent(databasePath)
            try db.snapshotTo(url: database)
            let records = try snapshotRecords(at: database)
            let pdfs = try pdfEntries(for: records)
            let assets = try fm.contentsOfDirectory(at: graphDirectory, includingPropertiesForKeys: [.isRegularFileKey])
                .filter { isGraphAsset($0.lastPathComponent) }

            let zip = fm.temporaryDirectory.appendingPathComponent("跃文备份-\(UUID().uuidString).zip")
            let archive = try Archive(url: zip, accessMode: .create)
            do {
                var checksums = [databasePath: try DocumentStore.sha256(ofFileAt: database)]
                try archive.addEntry(with: databasePath, fileURL: database)
                for (path, expected) in pdfs.sorted(by: { $0.key < $1.key }) {
                    let source = pdfDirectory.appendingPathComponent(String(path.dropFirst(pdfPrefix.count)))
                    guard isRegularFile(source) else { throw BackupError.missingPDF(source.lastPathComponent) }
                    checksums[path] = try addAsset(at: source, as: path, stagedIn: stage, to: archive, expected: expected)
                }
                for source in assets {
                    let path = graphPrefix + source.lastPathComponent
                    checksums[path] = try addAsset(at: source, as: path, stagedIn: stage, to: archive)
                }
                if let personal {
                    let preferences = stage.appendingPathComponent(preferencesPath)
                    let settings = try BackupPreferences.export(from: personal.defaults, records: records)
                    guard settings.count <= metadataSizeLimit else { throw BackupError.invalidManifest }
                    try settings.write(to: preferences)
                    checksums[preferencesPath] = try DocumentStore.sha256(ofFileAt: preferences)
                    try archive.addEntry(with: preferencesPath, fileURL: preferences)
                    let dictionaries = try fm.contentsOfDirectory(at: personal.dictionaryDirectory,
                                                                    includingPropertiesForKeys: nil)
                    for source in dictionaries where isDictionaryName(source.lastPathComponent) {
                        let path = dictionaryPrefix + source.lastPathComponent
                        checksums[path] = try addAsset(at: source, as: path, stagedIn: stage, to: archive)
                    }
                    if fm.fileExists(atPath: personal.legacyDictionary.path) {
                        checksums[legacyDictionaryPath] = try addAsset(at: personal.legacyDictionary,
                            as: legacyDictionaryPath, stagedIn: stage, to: archive)
                    }
                }
                let manifest = stage.appendingPathComponent(manifestPath)
                try JSONEncoder().encode(Manifest(format: personal == nil ? 2 : 3, entries: checksums)).write(to: manifest)
                try archive.addEntry(with: manifestPath, fileURL: manifest)
            } catch {
                try? fm.removeItem(at: zip)
                throw error
            }
            DiagLog.log("backup: exported database and assets")
            return zip
        }
    }

    static func restoreBackup(from zip: URL, to db: AppDatabase) throws {
        try restoreBackup(from: zip, to: db, pdfDirectory: DocumentStore(db: db).pdfDirectory,
                          graphDirectory: GraphAssets.directory(), personal: PersonalData.current())
    }

    static func restoreBackup(from zip: URL, to db: AppDatabase, pdfDirectory: URL, graphDirectory: URL,
                              personal: PersonalData? = nil) throws {
        try withStage { stage in
            let fm = FileManager.default
            let scope = zip.startAccessingSecurityScopedResource()
            defer { if scope { zip.stopAccessingSecurityScopedResource() } }
            guard let archive = try? Archive(url: zip, accessMode: .read) else { throw BackupError.badArchive }

            var entries: [String: Entry] = [:]
            for entry in archive where entry.path == manifestPath || entry.path == databasePath
                || entry.path == preferencesPath || entry.path.hasPrefix(dictionaryPrefix)
                || entry.path.hasPrefix(pdfPrefix) || entry.path.hasPrefix(graphPrefix) {
                guard entries[entry.path] == nil, entry.type == .file else { throw BackupError.invalidManifest }
                entries[entry.path] = entry
            }
            let manifest: Manifest
            if let entry = entries.removeValue(forKey: manifestPath) {
                guard entry.uncompressedSize <= metadataSizeLimit else { throw BackupError.invalidManifest }
                let manifestURL = stage.appendingPathComponent(manifestPath)
                try extract(entry, from: archive, to: manifestURL)
                manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestURL))
            } else {
                manifest = Manifest(format: 1)
            }
            guard let database = entries[databasePath],
                  (1...3).contains(manifest.format) else { throw BackupError.invalidManifest }
            let paths = Set(entries.keys)
            let checksums = manifest.entries ?? [:]
            let personalPaths = paths.filter { $0 == preferencesPath || $0.hasPrefix(dictionaryPrefix) }
            if manifest.format == 3 {
                guard personal != nil, paths.contains(preferencesPath) else { throw BackupError.invalidManifest }
            } else if !personalPaths.isEmpty {
                throw BackupError.invalidManifest
            }
            if manifest.format >= 2 {
                guard paths == Set(checksums.keys), checksums.values.allSatisfy(isDigest),
                      paths.allSatisfy(isSupportedPath) else { throw BackupError.invalidManifest }
            } else {
                guard checksums.isEmpty, !paths.contains(where: { $0.hasPrefix(pdfPrefix) })
                else { throw BackupError.invalidManifest }
            }
            let snapshot = stage.appendingPathComponent(databasePath)
            try extract(database, from: archive, to: snapshot, expected: checksums[databasePath])
            var restoredPreferences: [String: Any] = [:]
            try db.replaceDatabase(withFileAt: snapshot) { records in
                let pdfs = try pdfEntries(for: records)
                if manifest.format >= 2 {
                    guard pdfs == checksums.filter({ $0.key.hasPrefix(pdfPrefix) })
                    else { throw BackupError.invalidManifest }
                }
                var stagedAssets: [(URL, URL, String?)] = []
                for (path, entry) in entries.sorted(by: { $0.key < $1.key }) where path != databasePath {
                    guard isSupportedPath(path) else { throw BackupError.invalidManifest }
                    let temporary = stage.appendingPathComponent(UUID().uuidString)
                    let expected = checksums[path]
                    if path == preferencesPath {
                        guard entry.uncompressedSize <= metadataSizeLimit else { throw BackupError.invalidManifest }
                        try extract(entry, from: archive, to: temporary, expected: expected)
                        restoredPreferences = try BackupPreferences.validated(Data(contentsOf: temporary), records: records)
                        continue
                    }
                    let name = String(path.split(separator: "/")[1])
                    let destination: URL
                    if path.hasPrefix(dictionaryPrefix), let personal {
                        destination = path == legacyDictionaryPath ? personal.legacyDictionary
                            : personal.dictionaryDirectory.appendingPathComponent(name)
                        try extract(entry, from: archive, to: temporary, expected: expected)
                        try validateDictionary(at: temporary)
                    } else {
                        destination = (path.hasPrefix(pdfPrefix) ? pdfDirectory : graphDirectory)
                            .appendingPathComponent(name)
                        try extract(entry, from: archive, to: temporary, expected: expected)
                    }
                    stagedAssets.append((temporary, destination, expected))
                }
                // Check all existing assets before installing any missing ones.
                for (_, url, expected) in stagedAssets where fm.fileExists(atPath: url.path) {
                    guard isRegularFile(url) else { throw BackupError.assetConflict(url.lastPathComponent) }
                    if let expected, try DocumentStore.sha256(ofFileAt: url) != expected {
                        throw BackupError.assetConflict(url.lastPathComponent)
                    }
                }
                for (temporary, url, _) in stagedAssets where !fm.fileExists(atPath: url.path) {
                    try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.moveItem(at: temporary, to: url)
                }
            }
            for (key, value) in restoredPreferences { personal?.defaults.set(value, forKey: key) }
        }
    }

    private static func snapshotRecords(at url: URL) throws -> [DocumentRecord] {
        var config = Configuration()
        config.readonly = true
        return try DatabaseQueue(path: url.path, configuration: config).read { try DocumentRecord.fetchAll($0) }
    }

    private static func pdfEntries(for records: [DocumentRecord]) throws -> [String: String] {
        var entries: [String: String] = [:]
        for record in records {
            guard isDigest(record.sha256), record.fileName == record.sha256 + ".pdf" else {
                throw BackupError.invalidManifest
            }
            entries[pdfPrefix + record.fileName] = record.sha256
        }
        return entries
    }

    private static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func isGraphAsset(_ name: String) -> Bool {
        !name.contains("/") && !name.contains("\\") && !name.contains("..") &&
            ["png", "jpg"].contains(URL(fileURLWithPath: name).pathExtension)
    }

    private static func isDictionaryName(_ name: String) -> Bool {
        name.hasSuffix(".sqlite") && UUID(uuidString: String(name.dropLast(".sqlite".count))) != nil
    }

    private static func validateDictionary(at url: URL) throws {
        var config = Configuration()
        config.readonly = true
        try DatabaseQueue(path: url.path, configuration: config).read { db in
            guard try String.fetchAll(db, sql: "PRAGMA quick_check") == ["ok"] else {
                throw BackupError.invalidManifest
            }
            _ = try db.makeStatement(sql: "SELECT word, phonetic, translation, definition, pos, collins, oxford, tag, bnc, frq FROM dict LIMIT 0")
            _ = try db.makeStatement(sql: "SELECT key, value FROM meta LIMIT 0")
            _ = try db.makeStatement(sql: "SELECT form, word FROM form LIMIT 0")
        }
    }

    private static func isSupportedPath(_ path: String) -> Bool {
        if path == databasePath || path == preferencesPath || path == legacyDictionaryPath { return true }
        if path.hasPrefix(dictionaryPrefix) { return isDictionaryName(String(path.dropFirst(dictionaryPrefix.count))) }
        if path.hasPrefix(graphPrefix) { return isGraphAsset(String(path.dropFirst(graphPrefix.count))) }
        return path.hasPrefix(pdfPrefix) && path.hasSuffix(".pdf") &&
            isDigest(String(path.dropFirst(pdfPrefix.count).dropLast(4)))
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        return values?.isRegularFile == true && values?.isSymbolicLink != true
    }

    private static func addAsset(at source: URL, as path: String, stagedIn stage: URL,
                                 to archive: Archive, expected: String? = nil) throws -> String {
        let fm = FileManager.default
        guard isRegularFile(source) else { throw BackupError.assetConflict(source.lastPathComponent) }
        let copy = stage.appendingPathComponent(UUID().uuidString)
        try fm.copyItem(at: source, to: copy)
        defer { try? fm.removeItem(at: copy) }
        let checksum = try DocumentStore.sha256(ofFileAt: copy)
        guard expected == nil || expected == checksum else { throw BackupError.invalidChecksum(path) }
        try archive.addEntry(with: path, fileURL: copy)
        return checksum
    }

    private static func extract(_ entry: Entry, from archive: Archive, to url: URL, expected: String? = nil) throws {
        guard try archive.extract(entry, to: url) == entry.checksum else {
            throw BackupError.invalidChecksum(entry.path)
        }
        if let expected, try DocumentStore.sha256(ofFileAt: url) != expected {
            throw BackupError.invalidChecksum(entry.path)
        }
    }

    private static func withStage<T>(_ body: (URL) throws -> T) throws -> T {
        let fm = FileManager.default
        let stage = fm.temporaryDirectory.appendingPathComponent("yuewen-archive-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: stage) }
        return try body(stage)
    }

    private enum BackupError: LocalizedError {
        case badArchive
        case invalidManifest
        case invalidChecksum(String)
        case missingPDF(String)
        case assetConflict(String)

        var errorDescription: String? {
            switch self {
            case .badArchive: return "不是有效的备份文件。"
            case .invalidManifest: return "备份清单不完整或格式不受支持。"
            case .invalidChecksum(let path): return "备份文件校验失败：\(path)"
            case .missingPDF(let name): return "书库缺少 PDF 副本：\(name)"
            case .assetConflict(let name): return "本机已有同名但内容不同的文件：\(name)"
            }
        }
    }
}

extension Notification.Name {
    /// 数据恢复完成(文档库据此刷新)
    static let yuewenDataDidRestore = Notification.Name("yuewenDataDidRestore")
}

/// 备份 zip 选择器(v0.12.0;沿用文档库的 UIDocumentPicker asCopy 方案——iPadOS 26 上
/// SwiftUI .fileImporter 存在安全作用域失效回归)。
struct ZipImportPicker: UIViewControllerRepresentable {
    var onPick: (URL) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.zip, .data], asCopy: true)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick)
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void

        init(onPick: @escaping (URL) -> Void) {
            self.onPick = onPick
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let url = urls.first {
                onPick(url)
            }
        }
    }
}
