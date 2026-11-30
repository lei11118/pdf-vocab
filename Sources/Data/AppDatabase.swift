import Foundation
import GRDB

/// 应用数据库(GRDB)。位置:Application Support/readword.sqlite
final class AppDatabase: @unchecked Sendable {
    static let shared: AppDatabase? = try? AppDatabase(url: databaseURL())

    let dbQueue: DatabaseQueue

    init(url: URL) throws {
        dbQueue = try DatabaseQueue(path: url.path)
        try Self.migrator.migrate(dbQueue)
    }

    /// 数据库文件位置(v0.12.0:备份/恢复用)。
    static func databaseURL() throws -> URL {
        let fm = FileManager.default
        let dir = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return dir.appendingPathComponent("readword.sqlite")
    }

    /// 生成一致性整库快照(VACUUM INTO;不能跑在事务里 → writeWithoutTransaction)。
    func snapshotTo(url: URL) throws {
        try? FileManager.default.removeItem(at: url)
        try dbQueue.writeWithoutTransaction { db in
            try db.execute(sql: "VACUUM INTO ?", arguments: [url.path])
        }
        do {
            let snapshot = try DatabaseQueue(path: url.path)
            try Self.removeDocumentAuthorizations(from: snapshot)
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    /// Validate and migrate an isolated copy before touching the live queue.
    func replaceDatabase(withFileAt source: URL,
                         prepareAssets: (([DocumentRecord]) throws -> Void)? = nil) throws {
        let fm = FileManager.default
        let stage = fm.temporaryDirectory.appendingPathComponent("restore-db-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: stage) }
        let candidateURL = stage.appendingPathComponent("snapshot.sqlite")
        try fm.copyItem(at: source, to: candidateURL)
        let candidate = try DatabaseQueue(path: candidateURL.path)
        let migrator = Self.migrator
        try candidate.read { db in
            let identifiers = try migrator.appliedIdentifiers(db)
            guard !identifiers.isEmpty,
                  identifiers == Set(migrator.migrations.prefix(identifiers.count)),
                  try String.fetchAll(db, sql: "PRAGMA integrity_check") == ["ok"]
            else { throw RestoreError.unsupportedSnapshot }
        }
        try migrator.migrate(candidate)
        try Self.removeDocumentAuthorizations(from: candidate)
        try candidate.read { db in
            // An applied-migration list alone cannot prove the document table is present.
            _ = try DocumentRecord.fetchCount(db)
            guard try Row.fetchOne(db, sql: "PRAGMA foreign_key_check") == nil else {
                throw RestoreError.invalidReferences
            }
        }
        if let prepareAssets {
            try prepareAssets(candidate.read { try DocumentRecord.fetchAll($0) })
        }
        // GRDB serializes the destination write. SQLite replaces its contents
        // inside the backup transaction and rolls back incomplete steps.
        try candidate.backup(to: dbQueue)
        DiagLog.log("backup: database restored")
    }

    private static func removeDocumentAuthorizations(from queue: DatabaseQueue) throws {
        try queue.writeWithoutTransaction { db in
            guard try db.tableExists("document_original"),
                  try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM document_original WHERE bookmark IS NOT NULL)") == true
            else { return }
            try db.execute(sql: "PRAGMA secure_delete = ON")
            try db.execute(sql: "UPDATE document_original SET bookmark = NULL")
            try db.execute(sql: "VACUUM")
        }
    }

    private enum RestoreError: LocalizedError {
        case unsupportedSnapshot
        case invalidReferences

        var errorDescription: String? {
            switch self {
            case .unsupportedSnapshot: return "备份数据库损坏或与当前版本不兼容。"
            case .invalidReferences: return "备份数据库中的关联记录不完整。"
            }
        }
    }

    private static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1.documents") { db in
            try db.create(table: "document") { t in
                t.primaryKey("sha256", .text)
                t.column("title", .text).notNull()
                t.column("fileName", .text).notNull()
                t.column("pageCount", .integer).notNull()
                t.column("hasTextLayer", .boolean).notNull()
                t.column("importedAt", .datetime).notNull()
                t.column("lastPage", .integer).notNull().defaults(to: 0)
            }
        }
        migrator.registerMigration("v2.readingProgress") { db in
            try db.alter(table: "document") { t in
                t.add(column: "pageX", .double).notNull().defaults(to: 0)
                t.add(column: "pageY", .double).notNull().defaults(to: 0)
                t.add(column: "zoom", .double).notNull().defaults(to: 1)
                t.add(column: "zoomAuto", .boolean).notNull().defaults(to: true)
            }
        }
        migrator.registerMigration("v3.vocab") { db in
            // 生词本词条(键 = 归一化词元,went→go;surface = 最近选中的原形)
            try db.create(table: "vocab_word") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("lemma", .text).notNull().unique()
                t.column("surface", .text).notNull()
                t.column("status", .text).notNull().defaults(to: "new")   // new / mastered
                t.column("createdAt", .datetime).notNull()
                t.column("updatedAt", .datetime).notNull()
            }
            // 语境(同一词在不同位置/文档出现;重复位置不重复记)
            try db.create(table: "vocab_occurrence") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("wordId", .integer).notNull().references("vocab_word", onDelete: .cascade)
                t.column("docSha", .text).notNull()
                t.column("page", .integer).notNull()
                t.column("context", .text).notNull().defaults(to: "")
                t.column("createdAt", .datetime).notNull()
                t.uniqueKey(["wordId", "docSha", "page", "context"])
            }
            // 永久加亮(按 PDF 哈希关联;rects = 页坐标矩形 JSON 数组)
            try db.create(table: "vocab_highlight") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("wordId", .integer).notNull().references("vocab_word", onDelete: .cascade)
                t.column("docSha", .text).notNull()
                t.column("page", .integer).notNull()
                t.column("rects", .text).notNull()
                t.column("createdAt", .datetime).notNull()
            }
            try db.create(index: "idx_vocab_highlight_doc", on: "vocab_highlight", columns: ["docSha", "page"])
            try db.create(index: "idx_vocab_occurrence_word", on: "vocab_occurrence", columns: ["wordId"])
        }
        migrator.registerMigration("v4.highlightColorAndGroups") { db in
            // 高亮颜色(v0.8.0;默认蓝)
            try db.alter(table: "vocab_highlight") { t in
                t.add(column: "color", .text).notNull().defaults(to: "blue")
            }
            // 分组(v0.8.0,M3-B)
            try db.create(table: "vocab_group") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("name", .text).notNull().unique()
                t.column("createdAt", .datetime).notNull()
            }
            try db.create(table: "vocab_word_group") { t in
                t.column("wordId", .integer).notNull().references("vocab_word", onDelete: .cascade)
                t.column("groupId", .integer).notNull().references("vocab_group", onDelete: .cascade)
                t.column("addedAt", .datetime).notNull()
                t.primaryKey(["wordId", "groupId"])
            }
        }
        migrator.registerMigration("v5.pencilInk") { db in
            // Pencil 手写标记(v0.9.0,M4):按 (docSha, page) 存 PKDrawing 数据;不改动原 PDF
            try db.create(table: "pencil_ink") { t in
                t.column("docSha", .text).notNull()
                t.column("page", .integer).notNull()
                t.column("data", .blob).notNull()
                t.column("updatedAt", .datetime).notNull()
                t.primaryKey(["docSha", "page"])
            }
        }
        migrator.registerMigration("v6.vocabNote") { db in
            // 生词备注(v0.10.0,Task 2.2)
            try db.alter(table: "vocab_word") { t in
                t.add(column: "note", .text).notNull().defaults(to: "")
            }
        }
        migrator.registerMigration("v7.ocr") { db in
            // 扫描版 OCR 词框与整本识别状态(v0.11.0,M6)
            try db.create(table: "ocr_word") { t in
                t.column("docSha", .text).notNull()
                t.column("page", .integer).notNull()
                t.column("idx", .integer).notNull()
                t.column("text", .text).notNull()
                t.column("x", .double).notNull()
                t.column("y", .double).notNull()
                t.column("w", .double).notNull()
                t.column("h", .double).notNull()
                t.column("line", .integer).notNull()
                t.primaryKey(["docSha", "page", "idx"])
            }
            try db.create(table: "ocr_status") { t in
                t.column("docSha", .text).primaryKey()
                t.column("done", .integer).notNull().defaults(to: 0)
                t.column("updatedAt", .datetime).notNull()
            }
        }
        migrator.registerMigration("v8.bookmark") { db in
            // 书签(v0.12.0,M7):每文档每页一条
            try db.create(table: "bookmark") { t in
                t.column("docSha", .text).notNull()
                t.column("page", .integer).notNull()
                t.column("label", .text).notNull().defaults(to: "")
                t.column("createdAt", .datetime).notNull()
                t.primaryKey(["docSha", "page"])
            }
        }
        migrator.registerMigration("v9.vocabSense") { db in
            // 义项勾选(v0.13.0):只存「被排除」的义项
            try db.create(table: "vocab_sense") { t in
                t.column("wordId", .integer).notNull().references("vocab_word", onDelete: .cascade)
                t.column("idx", .integer).notNull()
                t.column("selected", .integer).notNull().defaults(to: 1)
                t.primaryKey(["wordId", "idx"])
            }
        }
        migrator.registerMigration("v10.inkScale") { db in
            // v0.17.0:高清书写 —— 画布按页面 ×K 超采样,笔迹坐标随之放大;
            // 老数据的坐标是 1×,按 scale=1 记录,加载时自动放大迁移。
            try db.alter(table: "pencil_ink") { t in
                t.add(column: "scale", .double).notNull().defaults(to: 1)
            }
        }
        migrator.registerMigration("v11.vocabSortOrder") { db in
            // v0.24.0:手动排序 —— sortOrder 越小越靠前;首次迁移按「新→旧」回填,
            // 使新词自然落在最前(与老版 ORDER BY updatedAt DESC 一致)。
            try db.alter(table: "vocab_word") { t in
                t.add(column: "sortOrder", .integer).notNull().defaults(to: 0)
            }
            try db.execute(sql: """
                UPDATE vocab_word
                SET sortOrder = (
                    SELECT COUNT(*) FROM vocab_word AS w2
                    WHERE w2.updatedAt > vocab_word.updatedAt
                       OR (w2.updatedAt = vocab_word.updatedAt AND w2.id > vocab_word.id)
                )
                """)
        }
        migrator.registerMigration("v12.vocabGraphPosition") { db in
            try db.create(table:"vocab_graph_position") { t in
                t.column("wordId",.integer).notNull().references("vocab_word",onDelete:.cascade)
                t.column("mode",.text).notNull()
                t.column("x",.double).notNull();t.column("y",.double).notNull()
                t.primaryKey(["wordId","mode"])
            }
        }
        migrator.registerMigration("v13.workspaceFolders") { db in
            try db.create(table: "workspace_folder") { t in
                t.column("id", .text).primaryKey()
                t.column("name", .text).notNull()
                t.column("icon", .text).notNull()
                t.column("createdAt", .datetime).notNull()
            }
            try db.create(table: "workspace_document") { t in
                t.column("docSha", .text).primaryKey().references("document", column: "sha256", onDelete: .cascade)
                t.column("folderId", .text).notNull().references("workspace_folder", onDelete: .cascade)
            }
        }
        migrator.registerMigration("v14.contextOCRPages") { db in
            try db.create(table: "context_ocr_page") { t in
                t.column("docSha", .text).notNull()
                    .references("document", column: "sha256", onDelete: .cascade)
                t.column("page", .integer).notNull()
                t.column("revision", .integer).notNull()
                t.column("payload", .blob).notNull()
                t.primaryKey(["docSha", "page"])
            }
        }
        migrator.registerMigration("v15.contextOCRCharacterGeometry") { db in
            try db.create(table: "ocr_character_geometry") { t in
                t.column("cacheKey", .text).primaryKey()
                t.column("docSha", .text).notNull()
                    .references("document", column: "sha256", onDelete: .cascade)
                t.column("page", .integer).notNull()
                t.column("blockID", .text).notNull()
                t.column("sourceRevision", .integer).notNull()
                t.column("geometryRevision", .integer).notNull()
                t.column("engineVersion", .text).notNull()
                t.column("payload", .blob).notNull()
                t.column("lastAccess", .double).notNull()
            }
            try db.create(index: "idx_ocr_character_geometry_doc_page_block",
                          on: "ocr_character_geometry",
                          columns: ["docSha", "page", "blockID"])
            try db.create(index: "idx_ocr_character_geometry_last_access",
                          on: "ocr_character_geometry",
                          columns: ["lastAccess"])
        }
        migrator.registerMigration("v16.contextTranslationPayloads") { db in
            try db.create(table: "context_translation_payload") { t in
                t.column("cacheKey", .text).primaryKey()
                t.column("docSha", .text).notNull()
                    .references("document", column: "sha256", onDelete: .cascade)
                t.column("payload", .blob).notNull()
                t.column("lastAccess", .double).notNull()
            }
            try db.create(index: "idx_context_translation_payload_last_access",
                          on: "context_translation_payload",
                          columns: ["lastAccess"])
        }
        migrator.registerMigration("v17.documentOriginal") { db in
            try db.create(table: "document_original") { t in
                t.column("docSha", .text).primaryKey()
                    .references("document", column: "sha256", onDelete: .cascade)
                t.column("fileName", .text).notNull()
                t.column("bookmark", .blob)
            }
        }
        return migrator
    }
}
