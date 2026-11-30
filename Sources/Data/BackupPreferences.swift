import CoreFoundation
import Foundation

/// Only portable reading and writing preferences are serialized.
enum BackupPreferences {
    private enum Kind { case bool, text, number, textList, pencilState }

    private static func keys(for records: [DocumentRecord]) -> [String: Kind] {
        var keys: [String: Kind] = [:]
        for key in ["autoSpeakOnSelect", "autoCollectOnSelect", "autoHighlightCollected",
                    "pencilHoverPreview", "pencilHaptics", "metalInk", "writingAutoScroll",
                    "pencilLineSnap", "restoreWritingState", "toolArc.leftHanded", "readerNightMode",
                    "vocabCompactLayout", FeatureFlags.contextReadingEnabledKey, FeatureFlags.prefetchEnabledKey] {
            keys[key] = .bool
        }
        for key in ["pencilDoubleTapAction", "pencilSqueezeAction", "pencilHiddenTools",
                    "pencil.arcTools.v1", "readerLayoutMode", "vocabSortMode", "ankiLastDeckName",
                    TranslationModel.preferenceKey, TranslationModel.labBackendKey] {
            keys[key] = .text
        }
        for axis in ["X", "Y", "W", "H"] { keys["readerCard" + axis] = .number }
        keys["dictionary.disabled.v1"] = .textList
        keys[PencilToolStateStore.globalKey] = .pencilState
        for record in records {
            let sha = record.sha256
            keys[PencilToolStateStore.docKey(sha)] = .pencilState
            keys["pencil.doc.\(sha).mark"] = .bool
            keys["pencil.doc.\(sha).dockX"] = .number
            keys["pencil.doc.\(sha).dockY"] = .number
        }
        return keys
    }

    static func export(from defaults: UserDefaults, records: [DocumentRecord]) throws -> Data {
        var values: [String: Any] = [:]
        for (key, kind) in keys(for: records) {
            if let value = defaults.object(forKey: key), accepts(value, kind: kind) {
                values[key] = value
            }
        }
        return try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
    }

    static func validated(_ data: Data, records: [DocumentRecord]) throws -> [String: Any] {
        let keyKinds = keys(for: records)
        guard let values = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              values.allSatisfy({ key, value in keyKinds[key].map { accepts(value, kind: $0) } ?? false })
        else { throw CocoaError(.fileReadCorruptFile) }
        return values
    }

    private static func accepts(_ value: Any, kind: Kind) -> Bool {
        switch kind {
        case .bool:
            guard let number = value as? NSNumber else { return false }
            return CFGetTypeID(number) == CFBooleanGetTypeID()
        case .number:
            guard let number = value as? NSNumber else { return false }
            return CFGetTypeID(number) != CFBooleanGetTypeID() && number.doubleValue.isFinite
        case .text:
            return (value as? String).map { $0.utf8.count <= 8_192 } ?? false
        case .textList:
            return (value as? [String]).map { $0.count <= 10_000 && $0.allSatisfy { $0.utf8.count <= 256 } } ?? false
        case .pencilState:
            guard let data = value as? Data, data.count <= 256 * 1024 else { return false }
            return PencilToolStateStore.decode(data) != nil
        }
    }
}
