import Foundation
import GRDB
import XCTest
import ZIPFoundation
@testable import PdfVocab

final class BackupRestoreTests: XCTestCase {
    func testRestoringOlderSnapshotMigratesAndKeepsExistingQueue() throws {
        try withDatabases { directory, live, source in
            let connection = live.dbQueue
            try self.addFolder("existing", to: live)
            try self.addFolder("restored", to: source)
            try source.dbQueue.write { db in
                try db.execute(sql: "DROP TABLE document_original")
                try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = ?", arguments: ["v17.documentOriginal"])
                try db.execute(sql: "DROP TABLE context_translation_payload")
                try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = ?", arguments: ["v16.contextTranslationPayloads"])
                try db.execute(sql: "CREATE TABLE knowledge_graph(id TEXT PRIMARY KEY, payload BLOB NOT NULL)")
                try db.execute(sql: "INSERT INTO knowledge_graph VALUES (?, ?)", arguments: ["fixture", Data("graph".utf8)])
            }
            let snapshot = directory.appendingPathComponent("snapshot.sqlite")
            try source.snapshotTo(url: snapshot)
            let original = try Data(contentsOf: snapshot)

            try live.replaceDatabase(withFileAt: snapshot)

            XCTAssertTrue(connection === live.dbQueue)
            XCTAssertEqual(try self.folderIDs(in: live), ["restored"])
            try connection.read { db in
                XCTAssertTrue(try db.tableExists("context_translation_payload"))
                XCTAssertTrue(try db.tableExists("document_original"))
                XCTAssertEqual(try Data.fetchOne(db, sql: "SELECT payload FROM knowledge_graph"), Data("graph".utf8))
            }
            XCTAssertEqual(try Data(contentsOf: snapshot), original)
        }
    }

    func testInvalidOrNewerSnapshotLeavesLiveDatabaseReadableAndWritable() throws {
        try withDatabases { directory, live, source in
            try self.addFolder("existing", to: live)
            let damaged = directory.appendingPathComponent("damaged.sqlite")
            try Data("SQLite format 3".utf8).write(to: damaged)
            XCTAssertThrowsError(try live.replaceDatabase(withFileAt: damaged))

            try source.dbQueue.write { db in
                try db.execute(sql: "INSERT INTO grdb_migrations(identifier) VALUES (?)", arguments: ["vFuture"])
            }
            let newer = directory.appendingPathComponent("newer.sqlite")
            try source.snapshotTo(url: newer)
            XCTAssertThrowsError(try live.replaceDatabase(withFileAt: newer))
            XCTAssertEqual(try self.folderIDs(in: live), ["existing"])

            try self.addFolder("after-rejection", to: live)
            XCTAssertEqual(try self.folderIDs(in: live), ["after-rejection", "existing"])
        }
    }

    @MainActor
    func testLibraryBackupRestoresPDFBytesReadingStateAndGraphImages() throws {
        try withDatabases { directory, live, source in
            let from = directory.appendingPathComponent("source-assets", isDirectory: true)
            let to = directory.appendingPathComponent("restored-assets", isDirectory: true)
            try FileManager.default.createDirectory(at: from, withIntermediateDirectories: true)
            let record = try self.addBook(to: source, directory: from)
            let credential = Data("device-only-test-bookmark-\(UUID())".utf8)
            try source.dbQueue.write { db in
                try db.execute(sql: "INSERT INTO document_original VALUES (?, ?, ?)",
                               arguments: [record.sha256, "original.pdf", credential])
            }
            let image = Data([137, 80, 78, 71])
            try image.write(to: from.appendingPathComponent("saved.png"))

            let zip = try BackupService.exportBackup(db: source, pdfDirectory: from, graphDirectory: from)
            defer { try? FileManager.default.removeItem(at: zip) }
            let archive = try Archive(url: zip, accessMode: .read)
            let entry = try XCTUnwrap(archive["readword.sqlite"])
            var snapshotBytes = Data()
            _ = try archive.extract(entry) { snapshotBytes.append($0) }
            XCTAssertNil(snapshotBytes.range(of: credential))
            XCTAssertEqual(try DocumentStore(db: source).original(for: record)?.bookmark, credential)
            try BackupService.restoreBackup(from: zip, to: live, pdfDirectory: to, graphDirectory: to)

            XCTAssertEqual(try live.dbQueue.read { try DocumentRecord.fetchOne($0, key: record.id) }, record)
            let restoredOriginal = try XCTUnwrap(DocumentStore(db: live).original(for: record))
            XCTAssertEqual(restoredOriginal.fileName, "original.pdf")
            XCTAssertNil(restoredOriginal.bookmark)
            XCTAssertEqual(try Data(contentsOf: to.appendingPathComponent(record.fileName)),
                           try Data(contentsOf: from.appendingPathComponent(record.fileName)))
            XCTAssertEqual(try Data(contentsOf: to.appendingPathComponent("saved.png")), image)
        }
    }

    @MainActor
    func testChangedArchivePDFLeavesDatabaseAndDestinationIntact() throws {
        try withDatabases { directory, live, source in
            try self.addFolder("existing", to: live)
            let from = directory.appendingPathComponent("source-assets", isDirectory: true)
            let to = directory.appendingPathComponent("restored-assets", isDirectory: true)
            try FileManager.default.createDirectory(at: from, withIntermediateDirectories: true)
            let record = try self.addBook(to: source, directory: from)
            let zip = try BackupService.exportBackup(db: source, pdfDirectory: from, graphDirectory: from)
            defer { try? FileManager.default.removeItem(at: zip) }
            let modified = directory.appendingPathComponent("changed.pdf")
            try Data("different file".utf8).write(to: modified)
            do {
                let archive = try Archive(url: zip, accessMode: .update)
                let path = "PDFs/" + record.fileName
                try archive.remove(XCTUnwrap(archive[path]))
                try archive.addEntry(with: path, fileURL: modified)
            }

            XCTAssertThrowsError(try BackupService.restoreBackup(from: zip, to: live, pdfDirectory: to,
                                                                 graphDirectory: to))
            XCTAssertEqual(try self.folderIDs(in: live), ["existing"])
            XCTAssertFalse(FileManager.default.fileExists(atPath: to.path))
        }
    }

    func testDatabaseOnlyLegacyArchiveCanStillRestore() throws {
        try withDatabases { directory, live, source in
            try self.addFolder("legacy", to: source)
            let snapshot = directory.appendingPathComponent("readword.sqlite")
            try source.snapshotTo(url: snapshot)
            let zip = directory.appendingPathComponent("legacy.zip")
            do {
                let archive = try Archive(url: zip, accessMode: .create)
                try archive.addEntry(with: "readword.sqlite", fileURL: snapshot)
            }
            try BackupService.restoreBackup(from: zip, to: live, pdfDirectory: directory,
                                            graphDirectory: directory)
            XCTAssertEqual(try self.folderIDs(in: live), ["legacy"])
        }
    }

    @MainActor
    func testPersonalBackupRestoresDictionariesAndPortableSettings() throws {
        try withDatabases { directory, live, source in
            let originals = directory.appendingPathComponent("originals", isDirectory: true)
            let restored = directory.appendingPathComponent("restored", isDirectory: true)
            let from = try self.makePersonalData(in: originals)
            let to = try self.makePersonalData(in: restored)
            defer {
                from.defaults.removePersistentDomain(forName: self.preferencesDomain(for: originals))
                to.defaults.removePersistentDomain(forName: self.preferencesDomain(for: restored))
            }
            let book = try self.addBook(to: source, directory: originals)
            let imported = UUID().uuidString + ".sqlite"
            try self.writeDictionary(at: from.dictionaryDirectory.appendingPathComponent(imported), meaning: "能量")
            try self.writeDictionary(at: from.legacyDictionary, meaning: "旧释义")
            from.defaults.set([imported], forKey: "dictionary.disabled.v1")
            from.defaults.set("horizontal", forKey: "readerLayoutMode")
            from.defaults.set(false, forKey: "pencilHoverPreview")
            from.defaults.set(0.34, forKey: "pencil.doc.\(book.sha256).dockX")
            PencilToolStateStore.saveDoc(PencilToolState(), sha: book.sha256, defaults: from.defaults)
            from.defaults.set("source-only", forKey: "test.unrelated")
            to.defaults.set("target-value", forKey: "test.unrelated")

            let zip = try BackupService.exportBackup(db: source, pdfDirectory: originals,
                                                     graphDirectory: originals, personal: from)
            defer { try? FileManager.default.removeItem(at: zip) }
            try BackupService.restoreBackup(from: zip, to: live, pdfDirectory: restored,
                                            graphDirectory: restored, personal: to)

            XCTAssertEqual(try self.dictionaryMeaning(at: to.dictionaryDirectory.appendingPathComponent(imported)), "能量")
            XCTAssertEqual(try self.dictionaryMeaning(at: to.legacyDictionary), "旧释义")
            XCTAssertEqual(to.defaults.stringArray(forKey: "dictionary.disabled.v1"), [imported])
            XCTAssertEqual(to.defaults.string(forKey: "readerLayoutMode"), "horizontal")
            XCTAssertEqual(to.defaults.object(forKey: "pencilHoverPreview") as? Bool, false)
            XCTAssertEqual(to.defaults.double(forKey: "pencil.doc.\(book.sha256).dockX"), 0.34, accuracy: 0.001)
            XCTAssertNotNil(PencilToolStateStore.loadDoc(book.sha256, defaults: to.defaults))
            XCTAssertEqual(to.defaults.string(forKey: "test.unrelated"), "target-value")
        }
    }

    func testDictionaryConflictPreservesLocalRecordsAndSettings() throws {
        try withDatabases { directory, live, source in
            try self.addFolder("existing", to: live)
            let originals = directory.appendingPathComponent("originals", isDirectory: true)
            let restored = directory.appendingPathComponent("restored", isDirectory: true)
            let from = try self.makePersonalData(in: originals)
            let to = try self.makePersonalData(in: restored)
            defer {
                from.defaults.removePersistentDomain(forName: self.preferencesDomain(for: originals))
                to.defaults.removePersistentDomain(forName: self.preferencesDomain(for: restored))
            }
            try self.writeDictionary(at: from.legacyDictionary, meaning: "备份")
            try self.writeDictionary(at: to.legacyDictionary, meaning: "本机")
            from.defaults.set("horizontal", forKey: "readerLayoutMode")
            to.defaults.set("vertical", forKey: "readerLayoutMode")

            let zip = try BackupService.exportBackup(db: source, pdfDirectory: originals,
                                                     graphDirectory: originals, personal: from)
            defer { try? FileManager.default.removeItem(at: zip) }
            XCTAssertThrowsError(try BackupService.restoreBackup(from: zip, to: live, pdfDirectory: restored,
                                                                 graphDirectory: restored, personal: to))
            XCTAssertEqual(try self.folderIDs(in: live), ["existing"])
            XCTAssertEqual(try self.dictionaryMeaning(at: to.legacyDictionary), "本机")
            XCTAssertEqual(to.defaults.string(forKey: "readerLayoutMode"), "vertical")
        }
    }

    private func makePersonalData(in root: URL) throws -> BackupService.PersonalData {
        let folder = root.appendingPathComponent("Dictionaries", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return BackupService.PersonalData(dictionaryDirectory: folder,
                                          legacyDictionary: root.appendingPathComponent("userdict.sqlite"),
                                          defaults: try XCTUnwrap(UserDefaults(suiteName: preferencesDomain(for: root))))
    }

    private func preferencesDomain(for root: URL) -> String {
        "backup-tests." + root.deletingLastPathComponent().lastPathComponent + "." + root.lastPathComponent
    }

    private func writeDictionary(at url: URL, meaning: String) throws {
        try DatabaseQueue(path: url.path).write { db in
            try db.execute(sql: """
                CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT);
                CREATE TABLE dict(word TEXT PRIMARY KEY, phonetic TEXT, translation TEXT, definition TEXT, pos TEXT,
                                  collins INTEGER, oxford INTEGER, tag TEXT, bnc INTEGER, frq INTEGER);
                CREATE TABLE form(form TEXT PRIMARY KEY, word TEXT);
                INSERT INTO dict(word, translation) VALUES ('energy', ?);
                """, arguments: [meaning])
        }
    }

    private func dictionaryMeaning(at url: URL) throws -> String? {
        var config = Configuration()
        config.readonly = true
        return try DatabaseQueue(path: url.path, configuration: config).read {
            try String.fetchOne($0, sql: "SELECT translation FROM dict WHERE word = 'energy'")
        }
    }

    @MainActor
    private func addBook(to database: AppDatabase, directory: URL) throws -> DocumentRecord {
        let original = directory.appendingPathComponent("source.pdf")
        let data = HumanReadingAuditFixture.nativePDF()
        try data.write(to: original)
        let sha = try DocumentStore.sha256(ofFileAt: original)
        let filename = sha + ".pdf"
        let asset = directory.appendingPathComponent(filename)
        try FileManager.default.moveItem(at: original, to: asset)
        let record = DocumentRecord(sha256: sha, title: "物理备份样本", fileName: filename, pageCount: 2,
                                    hasTextLayer: true, importedAt: Date(timeIntervalSince1970: 0),
                                    lastPage: 1, pageX: 0.12, pageY: 0.21, zoom: 2, zoomAuto: false)
        try database.dbQueue.write { try record.insert($0) }
        return record
    }

    private func withDatabases(_ test: (URL, AppDatabase, AppDatabase) throws -> Void) throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: directory) }
        try test(directory,
                 AppDatabase(url: directory.appendingPathComponent("live.sqlite")),
                 AppDatabase(url: directory.appendingPathComponent("source.sqlite")))
    }

    private func addFolder(_ id: String, to database: AppDatabase) throws {
        try database.dbQueue.write { db in
            try db.execute(sql: "INSERT INTO workspace_folder VALUES (?, ?, ?, ?)",
                           arguments: [id, id, "folder", Date()])
        }
    }

    private func folderIDs(in database: AppDatabase) throws -> [String] {
        try database.dbQueue.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM workspace_folder ORDER BY id")
        }
    }
}
