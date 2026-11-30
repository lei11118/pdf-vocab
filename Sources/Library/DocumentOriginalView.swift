import SwiftUI

struct DocumentOriginalView: View {
    let document: DocumentRecord
    let store: DocumentStore
    var onRepair: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var original: DocumentOriginal?
    @State private var choosing = false
    @State private var checking = false
    @State private var message: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("原件", value: original?.fileName ?? "未关联")
                    if let original, original.bookmark == nil {
                        Text("请在本设备重新授权访问原件。")
                            .foregroundStyle(.secondary)
                    }
                    if let message {
                        Text(message)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text(document.title)
                } footer: {
                    Text("阅读使用本地副本。关联原件后，可以检查来源并在副本缺失时恢复。")
                }

                Section {
                    Button(original == nil ? "在「文件」中选择原件" : "重新选择原件", systemImage: "folder") {
                        choosing = true
                    }
                    if original?.bookmark != nil {
                        Button("检查原件并恢复缺失的副本", systemImage: "arrow.clockwise") {
                            check()
                        }
                    }
                    if original != nil {
                        Button("解除关联", systemImage: "link.slash", role: .destructive) {
                            do {
                                try store.unlinkOriginal(for: document)
                                original = nil
                                message = nil
                            } catch {
                                message = error.localizedDescription
                            }
                        }
                    }
                    if checking {
                        ProgressView("正在核对原件…")
                    }
                }
                .disabled(checking)
            }
            .navigationTitle("管理原件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.disabled(checking)
                }
            }
        }
        .interactiveDismissDisabled(checking)
        .sheet(isPresented: $choosing) {
            PDFDocumentPicker(asCopy: false, allowsMultipleSelection: false, onPick: { urls in
                choosing = false
                if let url = urls.first { check(url) }
            }, onCancel: { choosing = false })
        }
        .task {
            do { original = try store.original(for: document) }
            catch { message = error.localizedDescription }
        }
    }

    private func check(_ url: URL? = nil) {
        checking = true
        message = nil
        let store = self.store
        let document = self.document
        Task { @MainActor in
            defer { checking = false }
            do {
                let repaired = try await Task.detached(priority: .userInitiated) {
                    if let url { return try store.linkOriginal(at: url, for: document) }
                    return try store.verifyLinkedOriginal(for: document)
                }.value
                original = try store.original(for: document)
                message = repaired ? "已恢复本地副本。" : "已核对原件，内容匹配。"
                if repaired { onRepair() }
            } catch {
                message = error.localizedDescription
            }
        }
    }
}
