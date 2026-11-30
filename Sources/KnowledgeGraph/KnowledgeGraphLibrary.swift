import SwiftUI

/// The library graph is independent of every document graph in the same database.
struct KnowledgeGraphLibrary: View {
    let store: DocumentStore
    @State private var documents: [DocumentRecord]?
    @State private var chosen: DocumentRecord?
    @State private var sourcePreview: SourcePreview?
    @State private var showMissingSource = false
    @StateObject private var tools = PencilToolSession()

    private struct SourcePreview: Identifiable {
        let document: DocumentRecord
        let location: ReaderSourceLocation
        var id: ReaderSourceLocation { location }
    }

    var body: some View {
        Group {
            if let documents {
                KnowledgeGraphView(docId:KnowledgeGraph.libraryID,db:store.db,tools:tools,
                                   libraryDocuments:documents,onOpenDocument:{ id in
                    chosen = documents.first { $0.sha256 == id }
                })
            } else { ProgressView("正在加载知识图谱…") }
        }
        .task { documents = (try? store.allDocuments()) ?? [] }
        .fullScreenCover(item:$chosen) { doc in
            KnowledgeGraphView(docId: doc.sha256, db: store.db, tools: tools,
                               onSource: openSource, closesOnSource: false)
                .environment(\.readerPanelClose, nil)
                .fullScreenCover(item: $sourcePreview) { preview in
                    ReaderView(doc: preview.document, store: store, jumpTarget: preview.location)
                }
                .alert("无法打开来源", isPresented: $showMissingSource) {
                    Button("好", role: .cancel) {}
                } message: {
                    Text("找不到截图对应的文档或页面。")
                }
        }
    }

    private func openSource(_ screenshot: GraphScreenshot) {
        let location = screenshot.sourceLocation
        guard let document = try? store.document(sha256: location.docSha),
              location.matches(documentSHA: document.sha256, pageCount: document.pageCount),
              let url = try? store.pdfURL(for: document),
              FileManager.default.fileExists(atPath: url.path) else {
            showMissingSource = true
            return
        }
        sourcePreview = SourcePreview(document: document, location: location)
    }
}
