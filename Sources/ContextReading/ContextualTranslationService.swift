import Foundation
import Translation

enum ContextualTranslationCacheHit: Equatable, Sendable {
    case candidate(ContextualTranslationCandidate)
    case noAlignedResult
}

/// A short-lived Translation adapter with an independent, bounded cache for
/// token-alignment candidates. The TranslationSession itself is never stored.
actor ContextualTranslationService {
    typealias Translator = @Sendable (_ request: ContextualTranslationRequest,
                                      _ source: AttributedString,
                                      _ sourceLanguageIdentifier: String,
                                      _ targetLanguageIdentifier: String) async throws -> ContextualTranslationPayload

    static let shared = ContextualTranslationService(
        payloadStore: AppDatabase.shared.map { ContextTranslationStore(db: $0) }
    )
    static let defaultMaximumCachedEntries = 32
    static let maximumOutputUTF16Units = 8_192
    static let contextAlgorithmVersion = "layout-block-v1"

    private struct CacheKey: Hashable {
        let documentSHA256: String
        let sentenceUTF8: [UInt8]
        let selectedSourceUTF8: [UInt8]
        let selectedTokenSpans: [UTF16Span]
        let phraseGroupSpan: UTF16Span?
        let isPhraseGroupSelection: Bool
        let sourceLanguageIdentifier: String
        let targetLanguageIdentifier: String
        let backendVersion: String
        let contextAlgorithmVersion: String
    }

    private struct TokenIdentity: Hashable {
        let id: String
        let sourceSpan: UTF16Span
    }

    /// Reuses a validated whole-block Translation payload across selections
    /// from the same source. Selection-specific extraction still runs per call.
    private struct PayloadCacheKey: Hashable {
        let documentSHA256: String
        let sourceUTF8: [UInt8]
        let tokens: [TokenIdentity]
        let phraseGroupID: String?
        let phraseGroupSpan: UTF16Span?
        let sourceLanguageIdentifier: String
        let targetLanguageIdentifier: String
        let backendVersion: String
        let contextAlgorithmVersion: String
    }

    private struct PayloadCacheIdentity {
        let key: PayloadCacheKey
        let persistentCacheKey: String?
    }

    private enum CandidateCacheValue {
        case candidate(ContextualTranslationCandidate)
        case noAlignedResult(ContextualTranslationError)
    }

    private let maximumCachedEntries: Int
    private let maximumCachedPayloadEntries: Int
    private let isEnabled: @Sendable () -> Bool
    private let payloadStore: ContextTranslationStore?
    private var cache: [CacheKey: CandidateCacheValue] = [:]
    private var cacheOrder: [CacheKey] = []
    private var payloadCache: [PayloadCacheKey: ContextualTranslationPayload] = [:]
    private var payloadCacheOrder: [PayloadCacheKey] = []
    private var cacheGeneration = 0
    private var requestGeneration = 0

    init(maximumCachedEntries: Int = ContextualTranslationService.defaultMaximumCachedEntries,
         isEnabled: @escaping @Sendable () -> Bool = { FeatureFlags.contextReadingEnabled() },
         payloadStore: ContextTranslationStore? = nil) {
        self.maximumCachedEntries = max(0, maximumCachedEntries)
        self.maximumCachedPayloadEntries = min(8, max(0, maximumCachedEntries))
        self.isEnabled = isEnabled
        self.payloadStore = payloadStore
    }

    func translate(_ request: ContextualTranslationRequest,
                   sourceLanguageIdentifier: String,
                   targetLanguageIdentifier: String,
                   backendVersion: String,
                   using translator: @escaping Translator) async throws -> ContextualTranslationCandidate {
        let requestGeneration = self.requestGeneration
        try Task.checkCancellation()
        guard isEnabled() else { throw ContextualTranslationError.disabled }
        let key = try candidateCacheKey(for: request,
                                        sourceLanguageIdentifier: sourceLanguageIdentifier,
                                        targetLanguageIdentifier: targetLanguageIdentifier,
                                        backendVersion: backendVersion)
        if let cached = cache[key] {
            touch(key)
            switch cached {
            case .candidate(let candidate): return candidate
            case .noAlignedResult(let error): throw error
            }
        }

        let generation = cacheGeneration
        let payloadIdentity = try payloadCacheIdentity(for: request,
                                                       sourceLanguageIdentifier: sourceLanguageIdentifier,
                                                       targetLanguageIdentifier: targetLanguageIdentifier,
                                                       backendVersion: backendVersion)
        let payloadKey = payloadIdentity.key
        let persistentCacheKey = payloadIdentity.persistentCacheKey
        let cachedPayloadResult = loadCachedPayload(for: payloadKey,
                                                    persistentCacheKey: persistentCacheKey,
                                                    documentSHA256: request.documentSHA256)
        let cachedPayload = cachedPayloadResult?.payload
        let loadedFromPersistentStore = cachedPayloadResult?.loadedFromPersistentStore ?? false
        try Task.checkCancellation()
        guard requestGeneration == self.requestGeneration else {
            throw ContextualTranslationError.staleRequest
        }
        guard isEnabled() else { throw ContextualTranslationError.disabled }
        var cachedCandidate: ContextualTranslationCandidate?
        var payloadToCache: ContextualTranslationPayload?
        var payloadToPersist: ContextualTranslationPayload?
        var preserveCachedPayloadOnMiss = false
        if let cachedPayload {
            do {
                switch try ContextualTranslationAlignment.decodeFresh(request: request, payload: cachedPayload) {
                case .candidate(let decoded):
                    cachedCandidate = decoded
                case .selectedAlignmentMissing(_, let hasUsefulOtherToken):
                    preserveCachedPayloadOnMiss = hasUsefulOtherToken
                }
            } catch {
                // A payload can be valid for one selected token and omit another.
                // Retry this selection, but preserve the payload for siblings if
                // translation fails or the response only adds this token.
            }
        }
        let outcome: ContextualTranslationFreshDecode
        if let cachedCandidate {
            outcome = .candidate(cachedCandidate)
            if loadedFromPersistentStore { payloadToCache = cachedPayload }
        } else {
            let payload = try await translatedPayload(request: request,
                                                      sourceLanguageIdentifier: sourceLanguageIdentifier,
                                                      targetLanguageIdentifier: targetLanguageIdentifier,
                                                      requestGeneration: requestGeneration,
                                                      using: translator)
            let decoded = try decodeFreshPayload(request: request,
                                                 payload: payload,
                                                 candidateKey: key,
                                                 cacheGeneration: generation,
                                                 requestGeneration: requestGeneration)
            outcome = decoded.outcome
            if decoded.payloadIsUseful,
               !(preserveCachedPayloadOnMiss && outcome.isSelectionMiss) {
                payloadToCache = payload
                payloadToPersist = payload
            }
        }
        try Task.checkCancellation()
        if generation == cacheGeneration,
           requestGeneration == self.requestGeneration,
           !Task.isCancelled,
           isEnabled() {
            if case .candidate(let candidate) = outcome, maximumCachedEntries > 0 {
                cache[key] = .candidate(candidate)
                touch(key)
                evictIfNeeded()
            }
            let hasReplacementPayload = payloadToCache != nil || payloadToPersist != nil
            let cachedSiblingPayloadWins = outcome.isSelectionMiss
                && hasReplacementPayload
                && (preserveCachedPayloadOnMiss
                    || payloadCache[payloadKey].map {
                        ContextualTranslationAlignment.hasUsefulOtherTokenAlignment(request: request, payload: $0)
                    } == true)
            if !cachedSiblingPayloadWins,
               maximumCachedPayloadEntries > 0, let payloadToCache {
                storePayload(payloadToCache, for: payloadKey)
            }
            if !cachedSiblingPayloadWins,
               let payloadToPersist,
               maximumCachedPayloadEntries > 0,
               let payloadStore,
               let persistentCacheKey {
                if let encodedSnapshot = ContextualTranslationPayloadSnapshot.encode(payloadToPersist) {
                    do {
                        _ = try payloadStore.save(cacheKey: persistentCacheKey,
                                                  documentSHA256: request.documentSHA256,
                                                  payload: encodedSnapshot)
                    } catch {
                        DiagLog.log("context translation: payload cache write failed key=\(persistentCacheKey.prefix(8)) error=\(error.localizedDescription)")
                    }
                } else {
                    DiagLog.log("context translation: payload snapshot exceeded validation bounds key=\(persistentCacheKey.prefix(8))")
                }
            }
        }
        switch outcome {
        case .candidate(let candidate): return candidate
        case .selectedAlignmentMissing(let error, _): throw error
        }
    }

    /// Looks up a previously validated candidate or whole-block payload without
    /// creating a TranslationSession or invoking a translation backend.
    func cachedResult(for request: ContextualTranslationRequest,
                      sourceLanguageIdentifier: String,
                      targetLanguageIdentifier: String,
                      backendVersion: String) throws -> ContextualTranslationCacheHit? {
        try Task.checkCancellation()
        guard isEnabled() else { throw ContextualTranslationError.disabled }
        let candidateKey = try candidateCacheKey(for: request,
                                                 sourceLanguageIdentifier: sourceLanguageIdentifier,
                                                 targetLanguageIdentifier: targetLanguageIdentifier,
                                                 backendVersion: backendVersion)
        if let cached = cache[candidateKey] {
            touch(candidateKey)
            switch cached {
            case .candidate(let candidate): return .candidate(candidate)
            case .noAlignedResult: return .noAlignedResult
            }
        }

        let payloadIdentity = try payloadCacheIdentity(for: request,
                                                       sourceLanguageIdentifier: sourceLanguageIdentifier,
                                                       targetLanguageIdentifier: targetLanguageIdentifier,
                                                       backendVersion: backendVersion)
        let persistentCacheKey = payloadIdentity.persistentCacheKey
        let cachedPayloadResult = loadCachedPayload(for: payloadIdentity.key,
                                                    persistentCacheKey: persistentCacheKey,
                                                    documentSHA256: request.documentSHA256)
        let payload = cachedPayloadResult?.payload
        let loadedFromPersistentStore = cachedPayloadResult?.loadedFromPersistentStore ?? false

        try Task.checkCancellation()
        guard isEnabled() else { throw ContextualTranslationError.disabled }
        guard let payload else { return nil }

        let candidate: ContextualTranslationCandidate
        do {
            candidate = try ContextualTranslationAlignment.decode(request: request, payload: payload)
        } catch {
            // A whole-block payload can lack one sibling token's marks while
            // remaining useful to other selections. Leave it for the backend
            // path to validate and repair if this selection is retried.
            return nil
        }

        try Task.checkCancellation()
        guard isEnabled() else { throw ContextualTranslationError.disabled }
        if maximumCachedEntries > 0 {
            cache[candidateKey] = .candidate(candidate)
            touch(candidateKey)
            evictIfNeeded()
        }
        if loadedFromPersistentStore, maximumCachedPayloadEntries > 0 {
            storePayload(payload, for: payloadIdentity.key)
        }
        return .candidate(candidate)
    }

    func clearCache() {
        cache.removeAll(keepingCapacity: false)
        cacheOrder.removeAll(keepingCapacity: false)
        payloadCache.removeAll(keepingCapacity: false)
        payloadCacheOrder.removeAll(keepingCapacity: false)
        cacheGeneration &+= 1
    }

    /// Clears both in-memory translation caches and the optional disk cache.
    func clearAllCaches() throws {
        clearCache()
        try payloadStore?.clearAll()
    }

    func invalidatePendingRequests() {
        requestGeneration &+= 1
    }

    var cachedEntryCount: Int { cache.count }
    var cachedPayloadEntryCount: Int { payloadCache.count }

    private func translatedPayload(request: ContextualTranslationRequest,
                                    sourceLanguageIdentifier: String,
                                    targetLanguageIdentifier: String,
                                    requestGeneration: Int,
                                    using translator: @escaping Translator) async throws -> ContextualTranslationPayload {
        let source = try request.attributedSourceText()
        let payload: ContextualTranslationPayload
        do {
            payload = try await translator(request,
                                           source,
                                           sourceLanguageIdentifier,
                                           targetLanguageIdentifier)
        } catch {
            guard requestGeneration == self.requestGeneration else {
                throw ContextualTranslationError.staleRequest
            }
            if Task.isCancelled { throw CancellationError() }
            guard isEnabled() else { throw ContextualTranslationError.disabled }
            throw error
        }
        guard requestGeneration == self.requestGeneration else {
            throw ContextualTranslationError.staleRequest
        }
        try Task.checkCancellation()
        guard isEnabled() else { throw ContextualTranslationError.disabled }
        guard (payload.targetText as NSString).length <= Self.maximumOutputUTF16Units else {
            throw ContextualTranslationError.outputTooLong(maximumUTF16Units: Self.maximumOutputUTF16Units)
        }
        return payload
    }

    private func isValidIdentityComponent(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (value as NSString).length <= 128
    }

    private func candidateCacheKey(for request: ContextualTranslationRequest,
                                   sourceLanguageIdentifier: String,
                                   targetLanguageIdentifier: String,
                                   backendVersion: String) throws -> CacheKey {
        guard isValidIdentityComponent(sourceLanguageIdentifier),
              isValidIdentityComponent(targetLanguageIdentifier),
              isValidIdentityComponent(backendVersion) else {
            throw ContextualTranslationError.invalidConfiguration
        }
        return CacheKey(documentSHA256: request.documentSHA256,
                        sentenceUTF8: Array(request.sentenceText.utf8),
                        selectedSourceUTF8: Array(request.selectedSourcePhrase.utf8),
                        selectedTokenSpans: request.selectedSourceSpans,
                        phraseGroupSpan: request.selectedPhraseGroup?.sourceSpan,
                        isPhraseGroupSelection: request.selectedPhraseGroup != nil,
                        sourceLanguageIdentifier: sourceLanguageIdentifier,
                        targetLanguageIdentifier: targetLanguageIdentifier,
                        backendVersion: backendVersion,
                        contextAlgorithmVersion: Self.contextAlgorithmVersion)
    }

    private func payloadCacheIdentity(for request: ContextualTranslationRequest,
                                      sourceLanguageIdentifier: String,
                                      targetLanguageIdentifier: String,
                                      backendVersion: String) throws -> PayloadCacheIdentity {
        let payload = PayloadCacheKey(documentSHA256: request.documentSHA256,
                                     sourceUTF8: Array(request.sentenceText.utf8),
                                     tokens: request.tokens.map {
                                         TokenIdentity(id: $0.id, sourceSpan: $0.sourceSpan)
                                     },
                                     phraseGroupID: request.selectedPhraseGroup?.id,
                                     phraseGroupSpan: request.selectedPhraseGroup?.sourceSpan,
                                     sourceLanguageIdentifier: sourceLanguageIdentifier,
                                     targetLanguageIdentifier: targetLanguageIdentifier,
                                     backendVersion: backendVersion,
                                     contextAlgorithmVersion: Self.contextAlgorithmVersion)
        let persistentCacheKey = ContextTranslationPayloadCacheIdentity.cacheKey(
            request: request,
            sourceLanguageIdentifier: sourceLanguageIdentifier,
            targetLanguageIdentifier: targetLanguageIdentifier,
            backendVersion: backendVersion,
            contextAlgorithmVersion: Self.contextAlgorithmVersion
        )
        return PayloadCacheIdentity(key: payload,
                                    persistentCacheKey: persistentCacheKey)
    }

    private func decodeFreshPayload(request: ContextualTranslationRequest,
                                    payload: ContextualTranslationPayload,
                                    candidateKey: CacheKey,
                                    cacheGeneration: Int,
                                    requestGeneration: Int) throws
        -> (outcome: ContextualTranslationFreshDecode, payloadIsUseful: Bool) {
        switch try ContextualTranslationAlignment.decodeFresh(request: request, payload: payload) {
        case .candidate(let candidate):
            return (.candidate(candidate), true)
        case .selectedAlignmentMissing(let error, let hasUsefulOtherToken):
            guard maximumCachedEntries > 0,
                  cacheGeneration == self.cacheGeneration,
                  requestGeneration == self.requestGeneration,
                  !Task.isCancelled,
                  isEnabled() else { throw error }
            if let cached = cache[candidateKey], case .candidate(let candidate) = cached {
                // A simultaneous successful result for this exact identity wins.
                return (.candidate(candidate), false)
            }
            cache[candidateKey] = .noAlignedResult(error)
            touch(candidateKey)
            evictIfNeeded()
            return (.selectedAlignmentMissing(error, hasUsefulOtherToken: hasUsefulOtherToken), hasUsefulOtherToken)
        }
    }

    private func loadCachedPayload(for key: PayloadCacheKey,
                                   persistentCacheKey: String?,
                                   documentSHA256: String) -> (payload: ContextualTranslationPayload,
                                                              loadedFromPersistentStore: Bool)? {
        if let payload = payloadCache[key] {
            touchPayload(key)
            return (payload, false)
        }
        guard maximumCachedPayloadEntries > 0,
              let payloadStore,
              let persistentCacheKey else { return nil }
        do {
            guard let encodedSnapshot = try payloadStore.load(cacheKey: persistentCacheKey,
                                                             documentSHA256: documentSHA256) else { return nil }
            guard let payload = ContextualTranslationPayloadSnapshot.decode(encodedSnapshot) else {
                try payloadStore.remove(cacheKey: persistentCacheKey,
                                        documentSHA256: documentSHA256)
                DiagLog.log("context translation: corrupt payload cache key=\(persistentCacheKey.prefix(8))")
                return nil
            }
            return (payload, true)
        } catch {
            DiagLog.log("context translation: payload cache read failed key=\(persistentCacheKey.prefix(8)) error=\(error.localizedDescription)")
            return nil
        }
    }

    private func touch(_ key: CacheKey) {
        cacheOrder.removeAll { $0 == key }
        cacheOrder.append(key)
    }

    private func evictIfNeeded() {
        while cacheOrder.count > maximumCachedEntries {
            let evicted = cacheOrder.removeFirst()
            cache.removeValue(forKey: evicted)
        }
    }

    private func touchPayload(_ key: PayloadCacheKey) {
        payloadCacheOrder.removeAll { $0 == key }
        payloadCacheOrder.append(key)
    }

    private func storePayload(_ payload: ContextualTranslationPayload, for key: PayloadCacheKey) {
        payloadCache[key] = payload
        touchPayload(key)
        while payloadCacheOrder.count > maximumCachedPayloadEntries {
            let evicted = payloadCacheOrder.removeFirst()
            payloadCache.removeValue(forKey: evicted)
        }
    }

}

private extension ContextualTranslationFreshDecode {
    var isSelectionMiss: Bool {
        if case .selectedAlignmentMissing = self { return true }
        return false
    }
}

/// Uses the caller's session for an interactive request or installed-language prefetch.
@available(iOS 26.4, *)
enum AppleContextualTranslationAdapter {
    static let backendVersion = "apple-attributed-token-alignment-v3-\(ProcessInfo.processInfo.operatingSystemVersionString)"

    @MainActor
    static func translate(_ request: ContextualTranslationRequest,
                          using session: TranslationSession,
                          cancelOwnedSession: Bool = false) async throws -> ContextualTranslationCandidate {
        let source = StandaloneSentenceTranslationCache.sourceLanguageIdentifier
        let target = StandaloneSentenceTranslationCache.targetLanguageIdentifier
        let reference = TranslationSessionReference(session: session)
        let translator = makeTranslator(using: reference, sourceLanguageIdentifier: source, targetLanguageIdentifier: target)
        return try await withTaskCancellationHandler {
            try await ContextualTranslationService.shared.translate(
                request, sourceLanguageIdentifier: source, targetLanguageIdentifier: target,
                backendVersion: backendVersion, using: translator
            )
        } onCancel: {
            // SwiftUI owns its foreground session. A standalone prefetch
            // session belongs to the cancelled task and can be stopped here.
            if cancelOwnedSession { Task { @MainActor in reference.cancel() } }
        }
    }

    @MainActor
    private static func makeTranslator(using reference: TranslationSessionReference,
                                       sourceLanguageIdentifier: String,
                                       targetLanguageIdentifier: String) -> ContextualTranslationService.Translator {
        let configuredSourceLanguageIdentifier = sourceLanguageIdentifier
        let configuredTargetLanguageIdentifier = targetLanguageIdentifier
        return { _, attributedSource, requestedSourceLanguageIdentifier, requestedTargetLanguageIdentifier in
            try Task.checkCancellation()
            guard requestedSourceLanguageIdentifier == configuredSourceLanguageIdentifier,
                  requestedTargetLanguageIdentifier == configuredTargetLanguageIdentifier else {
                throw ContextualTranslationError.invalidConfiguration
            }
            let payload = try await reference.translate(attributedSource)
            try Task.checkCancellation()
            return payload
        }
    }

    @MainActor
    private final class TranslationSessionReference {
        private let session: TranslationSession

        init(session: TranslationSession) {
            self.session = session
        }

        func cancel() { session.cancel() }

        func translate(_ attributedSource: AttributedString) async throws -> ContextualTranslationPayload {
            let response = try await session.translate(attributedSource)
            return ContextualTranslationPayload(sourceText: response.sourceText,
                                                attributedSourceText: response.attributedSourceText,
                                                targetText: response.targetText,
                                                attributedTargetText: response.attributedTargetText)
        }
    }
}
