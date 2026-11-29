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
            let image = Data([137, 80, 78, 71])
            try image.write(to: from.appendingPathComponent("saved.png"))

            let zip = try BackupService.exportBackup(db: source, pdfDirectory: from, graphDirectory: from)
            defer { try? FileManager.default.removeItem(at: zip) }
            try BackupService.restoreBackup(from: zip, to: live, pdfDirectory: to, graphDirectory: to)

            XCTAssertEqual(try live.dbQueue.read { try DocumentRecord.fetchOne($0, key: record.id) }, record)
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
