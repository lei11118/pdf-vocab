import Foundation
import GRDB
import XCTest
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
