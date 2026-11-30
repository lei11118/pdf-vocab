import Foundation
import UniformTypeIdentifiers

/// A copy owned by the import batch. The item provider's URL is only valid during delivery.
struct PDFImportDelivery: Sendable {
    let name: String
    let file: Result<URL, any Error>
    let cleanupURL: URL?

    static func borrowedPDF(_ url: URL) -> AsyncStream<Self> {
        AsyncStream { continuation in
            continuation.yield(Self(name: url.lastPathComponent, file: .success(url), cleanupURL: nil))
            continuation.finish()
        }
    }

    static func pickedCopies(_ urls: [URL]) -> AsyncStream<Self> {
        AsyncStream { continuation in
            for url in urls {
                continuation.yield(Self(name: url.lastPathComponent, file: .success(url), cleanupURL: url))
            }
            continuation.finish()
        }
    }

    /// Register the reads before returning from the drop callback.
    static func droppedPDFs(_ providers: [NSItemProvider]) -> AsyncStream<Self> {
        AsyncStream { continuation in
            let pending = DispatchGroup()
            for provider in providers {
                pending.enter()
                let suggestedName = provider.suggestedName
                provider.loadFileRepresentation(forTypeIdentifier: UTType.pdf.identifier) { temporary, error in
                    defer { pending.leave() }
                    let name = fileName(suggestedName ?? temporary?.lastPathComponent ?? "")
                    guard let temporary else {
                        continuation.yield(Self(name: name, file: .failure(error ?? DeliveryError.missingFile),
                                                cleanupURL: nil))
                        return
                    }
                    let directory = FileManager.default.temporaryDirectory
                        .appendingPathComponent("PDFDrop-\(UUID().uuidString)", isDirectory: true)
                    do {
                        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                        let copy = directory.appendingPathComponent(name)
                        try FileManager.default.copyItem(at: temporary, to: copy)
                        continuation.yield(Self(name: name, file: .success(copy), cleanupURL: directory))
                    } catch {
                        try? FileManager.default.removeItem(at: directory)
                        continuation.yield(Self(name: name, file: .failure(error), cleanupURL: nil))
                    }
                }
            }
            pending.notify(queue: .global(qos: .utility)) { continuation.finish() }
        }
    }

    private static func fileName(_ suggested: String) -> String {
        let base = (suggested as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty, base != ".", base != "..", base != "/" else { return "拖入的文档.pdf" }
        return (base as NSString).pathExtension.lowercased() == "pdf" ? base : base + ".pdf"
    }

    private enum DeliveryError: LocalizedError {
        case missingFile
        var errorDescription: String? { "来源 App 没有交付 PDF 文件。" }
    }
}
