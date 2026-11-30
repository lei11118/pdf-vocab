import Foundation
import GRDB

struct DocumentOriginal: Decodable, FetchableRecord {
    let fileName: String
    let bookmark: Data?
}

enum DocumentOriginalError: LocalizedError {
    case needsAuthorization
    case differentContents
    case documentRemoved

    var errorDescription: String? {
        switch self {
        case .needsAuthorization: return "无法访问原件。请在「文件」中重新选择原件。"
        case .differentContents: return "原件内容与当前 PDF 不同。请重新选择对应版本，或把新版本作为另一份文档导入。"
        case .documentRemoved: return "这份文档已从工作区移除。"
        }
    }
}

extension DocumentStore {
    func original(for document: DocumentRecord) throws -> DocumentOriginal? {
        try db.dbQueue.read { connection in
            try DocumentOriginal.fetchOne(connection,
                sql: "SELECT fileName, bookmark FROM document_original WHERE docSha = ?",
                arguments: [document.sha256])
        }
    }

    /// Bind a Files selection to an established content identity.
    /// The authorized URL is read only, and the reader uses the sandbox copy.
    @discardableResult
    func linkOriginal(at url: URL, for document: DocumentRecord) throws -> Bool {
        try verifyOriginal(at: url, for: document)
    }

    /// The provider may move the original or change its contents while the app is closed.
    @discardableResult
    func verifyLinkedOriginal(for document: DocumentRecord) throws -> Bool {
        guard let bookmark = try original(for: document)?.bookmark else {
            throw DocumentOriginalError.needsAuthorization
        }
        var isStale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI],
                                 relativeTo: nil, bookmarkDataIsStale: &isStale) else {
            throw DocumentOriginalError.needsAuthorization
        }
        return try verifyOriginal(at: url, for: document, existingBookmark: bookmark, refreshBookmark: isStale)
    }

    func unlinkOriginal(for document: DocumentRecord) throws {
        try db.dbQueue.write { connection in
            try connection.execute(sql: "DELETE FROM document_original WHERE docSha = ?",
                                   arguments: [document.sha256])
        }
    }

    private func verifyOriginal(at url: URL, for document: DocumentRecord,
                                existingBookmark: Data? = nil, refreshBookmark: Bool = false) throws -> Bool {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let manager = FileManager.default
        let temporary = try scratchDirectory().appendingPathComponent(UUID().uuidString + ".pdf")
        defer { try? manager.removeItem(at: temporary) }

        var coordinationError: NSError?
        var readError: Error?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readable in
            do { try manager.copyItem(at: readable, to: temporary) }
            catch { readError = error }
        }
        guard coordinationError == nil, readError == nil,
              manager.fileExists(atPath: temporary.path) else { throw DocumentOriginalError.needsAuthorization }
        guard try Self.sha256(ofFileAt: temporary) == document.sha256 else { throw DocumentOriginalError.differentContents }
        let retainedBookmark = refreshBookmark ? nil : existingBookmark
        guard let bookmark = retainedBookmark ?? (try? url.bookmarkData(options: [.minimalBookmark],
                                                         includingResourceValuesForKeys: nil, relativeTo: nil)) else {
            throw DocumentOriginalError.needsAuthorization
        }
        return try db.dbQueue.write { connection in
            guard let current = try DocumentRecord.fetchOne(connection, key: document.sha256) else {
                throw DocumentOriginalError.documentRemoved
            }
            if let existingBookmark {
                let currentBookmark = try Data.fetchOne(connection,
                    sql: "SELECT bookmark FROM document_original WHERE docSha = ?", arguments: [current.sha256])
                guard currentBookmark == existingBookmark else { throw DocumentOriginalError.needsAuthorization }
            }
            try connection.execute(sql: """
                INSERT INTO document_original (docSha, fileName, bookmark) VALUES (?, ?, ?)
                ON CONFLICT(docSha) DO UPDATE SET fileName = excluded.fileName, bookmark = excluded.bookmark
                """, arguments: [current.sha256, url.lastPathComponent, bookmark])
            let local = try pdfURL(for: current)
            guard !manager.fileExists(atPath: local.path) else { return false }
            try manager.moveItem(at: temporary, to: local)
            return true
        }
    }
}
