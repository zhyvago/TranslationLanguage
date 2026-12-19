import FluidAudio
import Foundation
import os

public nonisolated struct SubtitleEntry: Identifiable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let speakerLabel: String?
    public let speakerIndex: Int?
    public let sourceLanguageCode: String
    public let targetLanguageCode: String
    public let originalText: String
    public let translatedText: String
    public let asrMs: Int
    public let diarMs: Int
    public let mtMs: Int
    public let isStreaming: Bool

    public var detectedLanguage: DetectedLanguage {
        .fromCode(sourceLanguageCode)
    }

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        speakerLabel: String? = nil,
        speakerIndex: Int? = nil,
        sourceLanguageCode: String = "en",
        targetLanguageCode: String = "ru",
        originalText: String,
        translatedText: String,
        asrMs: Int,
        diarMs: Int = 0,
        mtMs: Int,
        isStreaming: Bool = false
    ) {
        self.id = id
        self.timestamp = timestamp
        self.speakerLabel = speakerLabel
        self.speakerIndex = speakerIndex
        self.sourceLanguageCode = sourceLanguageCode
        self.targetLanguageCode = targetLanguageCode
        self.originalText = originalText
        self.translatedText = translatedText
        self.asrMs = asrMs
        self.diarMs = diarMs
        self.mtMs = mtMs
        self.isStreaming = isStreaming
    }
}

public nonisolated struct DraftSubtitle: Sendable, Equatable {
    public let originalText: String
    public let draftTranslatedText: String?
    public let sourceLanguageCode: String
    public let asrMs: Int
    public let isTranslatingDraft: Bool

    public var detectedLanguage: DetectedLanguage {
        .fromCode(sourceLanguageCode)
    }

    public init(
        originalText: String,
        draftTranslatedText: String? = nil,
        sourceLanguageCode: String = "en",
        asrMs: Int,
        isTranslatingDraft: Bool = false
    ) {
        self.originalText = originalText
        self.draftTranslatedText = draftTranslatedText
        self.sourceLanguageCode = sourceLanguageCode
        self.asrMs = asrMs
        self.isTranslatingDraft = isTranslatingDraft
    }
}

public nonisolated enum LiveSpeechState: Sendable, Equatable {
    case idle
    case listening
    case speechDetected
    case processing
}

private nonisolated struct SpeakerMatch: Sendable {
    let label: String
    let index: Int
    let elapsedMs: Int
}

private nonisolated struct CommittedClause: Sendable {
    let id: UUID
    let text: String
    let audio: [Float]
    let asrMs: Int
}

/// Tracks the last confidently detected language per speaker and across the call
/// so short interjections ("Okay", "Yes") do not cause spurious language switches.
private nonisolated final class LanguageMemory: @unchecked Sendable {
    private struct State {
        var lastCallLanguage: String = "en"
        var bySpeaker: [Int: String] = [:]
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func resolve(for text: String, speakerIndex: Int?) -> DetectedLanguage {
        let fallback = lock.withLock { s -> String in
            if let idx = speakerIndex, let spLang = s.bySpeaker[idx] {
                return spLang
            }
            return s.lastCallLanguage
        }
        let detected = LanguageDetector.detect(for: text, fallbackCode: fallback)
        if detected.confidence >= 0.55 {
            lock.withLock { s in
                s.lastCallLanguage = detected.code
                if let idx = speakerIndex {
                    s.bySpeaker[idx] = detected.code
                }
            }
        }
        return detected
    }

    func detectForDraft(_ text: String) -> DetectedLanguage {
        let fallback = lock.withLock { $0.lastCallLanguage }
        return LanguageDetector.detect(for: text, fallbackCode: fallback)
    }

    func reset() {
        lock.withLock { s in
            s.lastCallLanguage = "en"
            s.bySpeaker.removeAll()
        }
    }
}

/// Coordinates live draft updates and optional draft target-language translation.
/// Draft translation only runs while Metal GPU is idle and is immediately cancelled on clause commit.
private nonisolated final class DraftTranslationCoordinator: @unchecked Sendable {
    private struct State {
        var enabled: Bool = false
        var targetLanguageCode: String = "ru"
        var pendingCommitCount: Int = 0
        var generation: UInt64 = 0
        var currentDraftText: String = ""
        var currentDraftLangCode: String = "en"
        var currentDraftAsrMs: Int = 0
        var lastDraftTranslation: String?
        var lastDraftSourceForTranslation: String?
        var activeTask: Task<Void, Never>?
        var onDraftUpdate: (@Sendable (DraftSubtitle?) -> Void)?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func configure(
        enabled: Bool,
        targetLanguageCode: String,
        onDraftUpdate: @escaping @Sendable (DraftSubtitle?) -> Void
    ) {
        let normalizedTarget = targetLanguageCode.lowercased()
        let oldTask = lock.withLock { s -> Task<Void, Never>? in
            let old = s.activeTask
            s.activeTask = nil
            s.enabled = enabled
            s.targetLanguageCode = normalizedTarget
            s.pendingCommitCount = 0
            s.generation &+= 1
            s.currentDraftText = ""
            s.currentDraftLangCode = "en"
            s.currentDraftAsrMs = 0
            s.lastDraftTranslation = nil
            s.lastDraftSourceForTranslation = nil
            s.onDraftUpdate = onDraftUpdate
            return old
        }
        oldTask?.cancel()
    }

    func setTargetLanguageCode(_ code: String) {
        let normalized = code.lowercased()
        let action = lock.withLock { s -> (Task<Void, Never>?, (@Sendable (DraftSubtitle?) -> Void)?, DraftSubtitle?) in
            guard s.targetLanguageCode != normalized else { return (nil, nil, nil) }
            s.targetLanguageCode = normalized
            let task = s.activeTask
            s.activeTask = nil
            s.generation &+= 1
            s.lastDraftTranslation = nil
            s.lastDraftSourceForTranslation = nil
            let draft: DraftSubtitle? = s.currentDraftText.isEmpty
                ? nil
                : DraftSubtitle(
                    originalText: s.currentDraftText,
                    draftTranslatedText: s.currentDraftLangCode == normalized ? s.currentDraftText : nil,
                    sourceLanguageCode: s.currentDraftLangCode,
                    asrMs: s.currentDraftAsrMs,
                    isTranslatingDraft: false
                )
            return (task, s.onDraftUpdate, draft)
        }
        action.0?.cancel()
        if let callback = action.1, let draft = action.2 {
            callback(draft)
        }
    }

    func setEnabled(_ enabled: Bool) {
        let action = lock.withLock { s -> (Task<Void, Never>?, (@Sendable (DraftSubtitle?) -> Void)?, DraftSubtitle?) in
            guard s.enabled != enabled else { return (nil, nil, nil) }
            s.enabled = enabled
            if !enabled {
                let task = s.activeTask
                s.activeTask = nil
                s.generation &+= 1
                s.lastDraftTranslation = nil
                s.lastDraftSourceForTranslation = nil
                let draft: DraftSubtitle? = s.currentDraftText.isEmpty
                    ? nil
                    : DraftSubtitle(
                        originalText: s.currentDraftText,
                        draftTranslatedText: nil,
                        sourceLanguageCode: s.currentDraftLangCode,
                        asrMs: s.currentDraftAsrMs,
                        isTranslatingDraft: false
                    )
                return (task, s.onDraftUpdate, draft)
            }
            return (nil, nil, nil)
        }
        action.0?.cancel()
        if let callback = action.1 {
            callback(action.2)
        }
    }

    func noteCommitQueued() {
        let taskToCancel = lock.withLock { s -> Task<Void, Never>? in
            s.pendingCommitCount += 1
            s.generation &+= 1
            let task = s.activeTask
            s.activeTask = nil
            return task
        }
        taskToCancel?.cancel()
    }

    func noteCommitFinished() -> Bool {
        lock.withLock { s in
            s.pendingCommitCount = max(0, s.pendingCommitCount - 1)
            return s.pendingCommitCount == 0
        }
    }

    func clear() {
        let (taskToCancel, callback) = lock.withLock { s -> (Task<Void, Never>?, (@Sendable (DraftSubtitle?) -> Void)?) in
            let task = s.activeTask
            s.activeTask = nil
            s.generation &+= 1
            s.currentDraftText = ""
            s.currentDraftLangCode = "en"
            s.currentDraftAsrMs = 0
            s.lastDraftTranslation = nil
            s.lastDraftSourceForTranslation = nil
            return (task, s.onDraftUpdate)
        }
        taskToCancel?.cancel()
        callback?(nil)
    }

    func updateDraft(
        text rawText: String,
        sourceLanguageCode: String,
        asrMs: Int,
        engine: TranslationEngine
    ) {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            clear()
            return
        }

        let plan = lock.withLock { s -> (
            callback: (@Sendable (DraftSubtitle?) -> Void)?,
            immediateDraft: DraftSubtitle,
            taskToCancel: Task<Void, Never>?,
            shouldTranslate: Bool,
            targetLanguageCode: String,
            myGen: UInt64
        ) in
            let isUnchanged = (text == s.currentDraftText)
            let isGrowingPrefix: Bool
            if let prevSrc = s.lastDraftSourceForTranslation, !prevSrc.isEmpty {
                let a = prevSrc.lowercased()
                let b = text.lowercased()
                isGrowingPrefix = b.hasPrefix(a) || a.hasPrefix(b)
            } else {
                isGrowingPrefix = false
            }

            if !isGrowingPrefix {
                s.lastDraftTranslation = nil
                s.lastDraftSourceForTranslation = nil
            }

            s.currentDraftText = text
            s.currentDraftLangCode = sourceLanguageCode
            s.currentDraftAsrMs = asrMs

            let targetCode = s.targetLanguageCode
            let wordCount = text.split(whereSeparator: \.isWhitespace).count
            let isSameLanguage = (sourceLanguageCode == targetCode)
            let canTranslate = s.enabled
                && !isSameLanguage
                && s.pendingCommitCount == 0
                && wordCount >= 2
                && text.count >= 6
                && (!isUnchanged || s.lastDraftTranslation == nil)

            let oldTask: Task<Void, Never>?
            if canTranslate {
                oldTask = s.activeTask
                s.activeTask = nil
                s.generation &+= 1
            } else {
                oldTask = nil
            }

            let draftTranslated: String? = isSameLanguage ? text : (s.enabled ? s.lastDraftTranslation : nil)
            let draft = DraftSubtitle(
                originalText: text,
                draftTranslatedText: draftTranslated,
                sourceLanguageCode: sourceLanguageCode,
                asrMs: asrMs,
                isTranslatingDraft: canTranslate
            )
            return (s.onDraftUpdate, draft, oldTask, canTranslate, targetCode, s.generation)
        }

        plan.taskToCancel?.cancel()
        plan.callback?(plan.immediateDraft)

        guard plan.shouldTranslate else { return }

        let task = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            do {
                let result = try await engine.translate(
                    text,
                    sourceLanguageCode: sourceLanguageCode,
                    targetLanguageCode: plan.targetLanguageCode,
                    maxTokens: 96
                )
                guard !Task.isCancelled, !result.text.isEmpty else { return }

                let emit = self.lock.withLock { s -> ((@Sendable (DraftSubtitle?) -> Void)?, DraftSubtitle?) in
                    guard s.generation == plan.myGen,
                          s.enabled,
                          s.pendingCommitCount == 0,
                          s.currentDraftText == text
                    else {
                        return (nil, nil)
                    }
                    s.lastDraftTranslation = result.text
                    s.lastDraftSourceForTranslation = text
                    let updated = DraftSubtitle(
                        originalText: text,
                        draftTranslatedText: result.text,
                        sourceLanguageCode: sourceLanguageCode,
                        asrMs: s.currentDraftAsrMs,
                        isTranslatingDraft: false
                    )
                    return (s.onDraftUpdate, updated)
                }
                if let cb = emit.0, let draft = emit.1 {
                    cb(draft)
                }
            } catch {
                // CancellationError or transient draft errors must not interrupt the main stream
                let emit = self.lock.withLock { s -> ((@Sendable (DraftSubtitle?) -> Void)?, DraftSubtitle?) in
                    guard s.generation == plan.myGen, s.currentDraftText == text else {
                        return (nil, nil)
                    }
                    let updated = DraftSubtitle(
                        originalText: text,
                        draftTranslatedText: s.enabled ? s.lastDraftTranslation : nil,
                        sourceLanguageCode: sourceLanguageCode,
                        asrMs: s.currentDraftAsrMs,
                        isTranslatingDraft: false
                    )
                    return (s.onDraftUpdate, updated)
                }
                if let cb = emit.0, let draft = emit.1 {
                    cb(draft)
                }
            }
        }

        let cancelledImmediately = lock.withLock { s -> Bool in
            guard s.generation == plan.myGen else { return true }
            s.activeTask = task
            return false
        }
        if cancelledImmediately {
            task.cancel()
        }
    }

    func reset() {
        let taskToCancel = lock.withLock { s -> Task<Void, Never>? in
            let task = s.activeTask
            s.activeTask = nil
            s.pendingCommitCount = 0
            s.generation &+= 1
            s.currentDraftText = ""
            s.currentDraftLangCode = "en"
            s.currentDraftAsrMs = 0
            s.lastDraftTranslation = nil
            s.lastDraftSourceForTranslation = nil
            s.onDraftUpdate = nil
            return task
        }
        taskToCancel?.cancel()
    }
}

/// Thread-safe wrapper around DiarizerManager with a serial queue,
/// unified WeSpeaker embedding space, hysteresis, and phantom-speaker protection.
private nonisolated final class SpeakerDiarizerWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.synctranslator.diarizer", qos: .userInitiated)
    private var diarizer: DiarizerManager?
    private var rawIdToIndex: [String: Int] = [:]
    private var nextSpeakerIndex = 1
    private var lastSpeaker: (rawId: String, label: String, index: Int)?
    private var lastSpeakerAt: Date = .distantPast

    // Candidate for a new speaker in the borderline cosine-distance zone (0.66...0.78):
    // confirmed only when repeated on the next clause so expressive intonation doesn't spawn phantom speakers
    private var pendingCandidate: (embedding: [Float], createdAt: Date)?

    // 16 kHz parameters (after trimming edge silence)
    private let minDiarizationSamples = 12_800      // 0.80 sec — minimum for embedding extraction
    private let minNewSpeakerSamples = 24_000       // 1.50 sec — minimum for immediate new-speaker creation
    private let minCandidateSamples = 19_200        // 1.20 sec — minimum for a borderline candidate
    private let maxEmbeddingSamples = 160_000       // 10.0 sec — WeSpeaker window limit
    private let inheritWindowSeconds: TimeInterval = 3.5
    private let hysteresisWindowSeconds: TimeInterval = 4.0
    private let candidateExpirySeconds: TimeInterval = 10.0

    // Cosine distance thresholds (0.0 = identical, 1.0 = orthogonal)
    private let matchThreshold: Float = 0.66
    private let hysteresisThreshold: Float = 0.72
    private let hysteresisMargin: Float = 0.08
    private let strongNewSpeakerThreshold: Float = 0.78
    private let candidateConfirmDistance: Float = 0.56
    private let centroidUpdateThreshold: Float = 0.48

    var isLoaded: Bool {
        queue.sync { diarizer != nil }
    }

    func loadIfNeeded() async throws {
        if isLoaded { return }
        let models = try await DiarizerModels.downloadIfNeeded()
        queue.sync {
            if self.diarizer == nil {
                let config = DiarizerConfig(
                    clusteringThreshold: 0.55,
                    minSpeechDuration: 0.8,
                    minEmbeddingUpdateDuration: 1.2,
                    minSilenceGap: 0.4,
                    minActiveFramesCount: 8.0
                )
                let manager = DiarizerManager(config: config)
                manager.initialize(models: models)
                self.diarizer = manager
            }
        }
    }

    func resetSpeakers() {
        queue.sync {
            diarizer?.speakerManager.reset()
            rawIdToIndex.removeAll()
            nextSpeakerIndex = 1
            lastSpeaker = nil
            lastSpeakerAt = .distantPast
            pendingCandidate = nil
        }
    }

    func unload() {
        queue.sync {
            diarizer?.cleanup()
            diarizer = nil
            rawIdToIndex.removeAll()
            nextSpeakerIndex = 1
            lastSpeaker = nil
            lastSpeakerAt = .distantPast
            pendingCandidate = nil
        }
    }

    func identifySpeaker(in segment: [Float]) async -> SpeakerMatch? {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: self.identifySpeakerSync(in: segment))
            }
        }
    }

    private func identifySpeakerSync(in segment: [Float]) -> SpeakerMatch? {
        guard let diarizer else { return nil }

        let now = Date()
        let voiced = Self.trimEdgeSilence(segment)

        // Short interjection ("Okay", "Yes") -> avoid creating noisy speakers; inherit active speaker
        if voiced.count < minDiarizationSamples {
            if let last = lastSpeaker, now.timeIntervalSince(lastSpeakerAt) <= inheritWindowSeconds {
                return SpeakerMatch(label: last.label, index: last.index, elapsedMs: 0)
            }
            return nil
        }

        let start = ContinuousClock.now
        do {
            // Unified loop-padded WeSpeaker embedding path for all clauses —
            // avoids embedding-space shift between short (<3s) and long (>3s) phrases.
            let clip = voiced.count > maxEmbeddingSamples ? Array(voiced.prefix(maxEmbeddingSamples)) : voiced
            let rawEmbedding = try diarizer.extractSpeakerEmbedding(from: clip)
            guard diarizer.validateEmbedding(rawEmbedding) else {
                return fallbackToLastSpeaker(now: now, elapsedMs: Self.elapsedMs(since: start))
            }

            let normEmb = Self.l2Normalize(rawEmbedding)
            let durationSec = Float(clip.count) / 16_000.0
            let matches = diarizer.speakerManager.findMatchingSpeakers(with: normEmb, speakerThreshold: 2.0)

            let resolvedRawId: String?

            if matches.isEmpty {
                // First speaker in the conversation
                pendingCandidate = nil
                resolvedRawId = diarizer.speakerManager.assignSpeaker(
                    normEmb,
                    speechDuration: max(durationSec, 0.85),
                    speakerThreshold: 0.01
                )?.id
            } else {
                let best = matches[0]
                let lastRecent: (rawId: String, dist: Float)? = {
                    guard let last = lastSpeaker,
                          now.timeIntervalSince(lastSpeakerAt) <= hysteresisWindowSeconds,
                          let match = matches.first(where: { $0.id == last.rawId })
                    else { return nil }
                    return (last.rawId, match.distance)
                }()

                // 1. Active speaker hysteresis: avoid flipping to a similar speaker due to casual intonation
                if let recent = lastRecent,
                   recent.dist <= hysteresisThreshold,
                   (recent.dist - best.distance) < hysteresisMargin {
                    pendingCandidate = nil
                    if recent.dist < centroidUpdateThreshold && durationSec >= 1.2 {
                        _ = diarizer.speakerManager.assignSpeaker(
                            normEmb,
                            speechDuration: durationSec,
                            speakerThreshold: max(matchThreshold, recent.dist + 0.01)
                        )
                    }
                    resolvedRawId = recent.rawId
                } else if best.distance < matchThreshold {
                    // 2. Confident match with an existing speaker
                    pendingCandidate = nil
                    if best.distance < centroidUpdateThreshold && durationSec >= 1.2 {
                        _ = diarizer.speakerManager.assignSpeaker(
                            normEmb,
                            speechDuration: durationSec,
                            speakerThreshold: matchThreshold
                        )
                    }
                    resolvedRawId = best.id
                } else if clip.count >= minNewSpeakerSamples && best.distance >= strongNewSpeakerThreshold {
                    // 3. Clearly different voice on a sufficiently long phrase (>= 1.5 sec) -> create immediately
                    pendingCandidate = nil
                    resolvedRawId = diarizer.speakerManager.assignSpeaker(
                        normEmb,
                        speechDuration: max(durationSec, 1.0),
                        speakerThreshold: 0.01
                    )?.id
                } else if clip.count >= minCandidateSamples {
                    // 4. Borderline zone (0.66...0.78): require confirmation on a second clause
                    //    so an expressive utterance from one speaker doesn't spawn phantom speakers
                    if let cand = pendingCandidate,
                       now.timeIntervalSince(cand.createdAt) <= candidateExpirySeconds,
                       Self.cosineDistance(normEmb, cand.embedding) < candidateConfirmDistance {
                        let merged = Self.l2Normalize(zip(cand.embedding, normEmb).map { ($0 + $1) * 0.5 })
                        pendingCandidate = nil
                        resolvedRawId = diarizer.speakerManager.assignSpeaker(
                            merged,
                            speechDuration: max(durationSec, 1.2),
                            speakerThreshold: 0.01
                        )?.id
                    } else {
                        pendingCandidate = (normEmb, now)
                        if let recent = lastRecent {
                            resolvedRawId = recent.rawId
                        } else if best.distance < 0.82 {
                            resolvedRawId = best.id
                        } else {
                            resolvedRawId = nil
                        }
                    }
                } else {
                    // Short noisy clip (0.8–1.2 sec) with high distance — do not spawn a new speaker
                    if let recent = lastRecent {
                        resolvedRawId = recent.rawId
                    } else if best.distance < 0.80 {
                        resolvedRawId = best.id
                    } else {
                        resolvedRawId = nil
                    }
                }
            }

            let elapsedMs = Self.elapsedMs(since: start)

            guard let rawId = resolvedRawId, !rawId.isEmpty else {
                return fallbackToLastSpeaker(now: now, elapsedMs: elapsedMs)
            }

            let index: Int
            if let existing = rawIdToIndex[rawId] {
                index = existing
            } else {
                index = nextSpeakerIndex
                rawIdToIndex[rawId] = index
                nextSpeakerIndex += 1
            }

            let label = "Speaker \(index)"
            lastSpeaker = (rawId, label, index)
            lastSpeakerAt = now
            return SpeakerMatch(label: label, index: index, elapsedMs: elapsedMs)
        } catch {
            // Diarization failure on a single segment must not break subtitles
            return nil
        }
    }

    private func fallbackToLastSpeaker(now: Date, elapsedMs: Int) -> SpeakerMatch? {
        if let last = lastSpeaker, now.timeIntervalSince(lastSpeakerAt) <= inheritWindowSeconds {
            return SpeakerMatch(label: last.label, index: last.index, elapsedMs: elapsedMs)
        }
        return nil
    }

    private static func l2Normalize(_ v: [Float]) -> [Float] {
        var sumSq: Float = 0
        for x in v { sumSq += x * x }
        let norm = sqrt(sumSq)
        guard norm > 1e-8 else { return v }
        let inv = 1.0 / norm
        return v.map { $0 * inv }
    }

    private static func cosineDistance(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 2.0 }
        var dot: Float = 0
        for i in 0..<a.count { dot += a[i] * b[i] }
        return max(0, min(2.0, 1.0 - dot))
    }

    private static func trimEdgeSilence(_ samples: [Float]) -> [Float] {
        guard !samples.isEmpty else { return [] }
        let threshold: Float = 0.004
        let margin = 480 // 30 ms @ 16 kHz

        var first = 0
        while first < samples.count && abs(samples[first]) < threshold {
            first += 1
        }
        guard first < samples.count else { return [] }

        var last = samples.count - 1
        while last > first && abs(samples[last]) < threshold {
            last -= 1
        }

        let start = max(0, first - margin)
        let end = min(samples.count - 1, last + margin)
        return Array(samples[start...end])
    }

    private static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        let d = ContinuousClock.now - start
        let sec = Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
        return Int(sec * 1000.0)
    }
}

public actor LiveSubtitlePipeline {
    private let translationEngine: TranslationEngine
    private var vadManager: VadManager?
    private var asrManager: AsrManager?
    private let diarizerWorker = SpeakerDiarizerWorker()
    private let languageMemory = LanguageMemory()
    private let draftCoordinator = DraftTranslationCoordinator()
    private let targetLanguageLock = OSAllocatedUnfairLock<String>(initialState: "ru")
    private let speechActiveLock = OSAllocatedUnfairLock<Bool>(initialState: false)

    public private(set) var isRunning = false
    private let pcmContinuationLock = OSAllocatedUnfairLock<AsyncStream<[Float]>.Continuation?>(initialState: nil)
    private var vadAsrWorkerTask: Task<Void, Never>?
    private var translationWorkerTask: Task<Void, Never>?
    private var commitContinuation: AsyncStream<CommittedClause>.Continuation?

    // 16 kHz mono parameters for two-phase "Draft + Commit" mode
    private let vadFrameSize = 4_096          // 256 ms VAD frame
    private let preRollMaxSamples = 4_800     // 300 ms pre-roll
    private let minSpeechSamples = 5_600      // ~0.35 sec — filters out clicks and coughs
    private let minDraftSamples = 9_600       // ~0.60 sec — minimum audio for first Parakeet draft
    private let draftIntervalSamples = 14_400 // ~0.90 sec — ANE draft refresh interval

    public init(translationEngine: TranslationEngine) {
        self.translationEngine = translationEngine
    }

    public var isAudioModelsLoaded: Bool {
        vadManager != nil && asrManager != nil
    }

    /// Toggles experimental draft translation on the fly without restarting subtitles
    public nonisolated func setDraftTranslationEnabled(_ enabled: Bool) {
        draftCoordinator.setEnabled(enabled)
    }

    /// Updates the target translation language on the fly without restarting subtitles
    public nonisolated func setTargetLanguageCode(_ code: String) {
        let normalized = code.lowercased()
        targetLanguageLock.withLock { $0 = normalized }
        draftCoordinator.setTargetLanguageCode(normalized)
    }

    /// Downloads and compiles CoreML models for Silero VAD, Parakeet TDT v3, and optionally DiarizerManager
    public func loadAudioModels(
        includeDiarizer: Bool = true,
        onStatus: (@Sendable (String) -> Void)? = nil
    ) async throws {
        if vadManager == nil {
            onStatus?("Loading Silero VAD (CoreML)...")
            vadManager = try await VadManager()
        }

        if asrManager == nil {
            onStatus?("Loading Parakeet TDT v3 (CoreML, ~500 MB)...")
            let models = try await AsrModels.downloadAndLoad(version: .v3)
            let manager = AsrManager(config: .default)
            try await manager.loadModels(models)
            asrManager = manager
        }

        if includeDiarizer && !diarizerWorker.isLoaded {
            onStatus?("Loading Diarizer Pyannote + WeSpeaker (~100 MB)...")
            try await diarizerWorker.loadIfNeeded()
        }
    }

    public func resetSpeakers() {
        diarizerWorker.resetSpeakers()
        languageMemory.reset()
    }

    public func unloadAudioModels() {
        stop()
        vadManager = nil
        asrManager = nil
        diarizerWorker.unload()
    }

    /// Thread-safe nonisolated entry point for IncomingCallTap.onPCM16kChunk (strict FIFO)
    public nonisolated func enqueuePCM16k(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        pcmContinuationLock.withLock { continuation in
            _ = continuation?.yield(samples)
        }
    }

    public func start(
        targetLanguageCode: String = "ru",
        enableDiarization: Bool = true,
        enableDraftTranslation: Bool = false,
        onStateChange: @escaping @Sendable (LiveSpeechState) -> Void,
        onDraftUpdate: @escaping @Sendable (DraftSubtitle?) -> Void,
        onEntryUpsert: @escaping @Sendable (SubtitleEntry) -> Void,
        onError: @escaping @Sendable (String) -> Void
    ) async throws {
        stop()

        if !isAudioModelsLoaded || (enableDiarization && !diarizerWorker.isLoaded) {
            try await loadAudioModels(includeDiarizer: enableDiarization)
        }
        if await !translationEngine.isLoaded {
            try await translationEngine.loadModel()
        }

        guard let vadManager, let asrManager else { return }

        if enableDiarization {
            diarizerWorker.resetSpeakers()
        }
        languageMemory.reset()

        let normalizedTarget = targetLanguageCode.lowercased()
        targetLanguageLock.withLock { $0 = normalizedTarget }
        speechActiveLock.withLock { $0 = false }
        draftCoordinator.configure(
            enabled: enableDraftTranslation,
            targetLanguageCode: normalizedTarget,
            onDraftUpdate: onDraftUpdate
        )

        // 1. Translation worker (Metal GPU) + diarization: fully decoupled from ANE/VAD
        let (commitStream, commitCont) = AsyncStream<CommittedClause>.makeStream(
            bufferingPolicy: .bufferingNewest(16)
        )
        commitContinuation = commitCont

        let engine = self.translationEngine
        let diarizer = self.diarizerWorker
        let langMemory = self.languageMemory
        let coordinator = self.draftCoordinator
        let targetLangLock = self.targetLanguageLock
        let speechActive = self.speechActiveLock
        let useDiarization = enableDiarization

        translationWorkerTask = Task.detached(priority: .userInitiated) {
            for await clause in commitStream {
                if Task.isCancelled { break }
                onStateChange(.processing)

                do {
                    // WeSpeaker diarization takes ~15–25 ms — identify speaker BEFORE rendering the row
                    // so the Speaker + Language badge appears immediately without a subsequent height jump
                    let speaker: SpeakerMatch? = useDiarization
                        ? await diarizer.identifySpeaker(in: clause.audio)
                        : nil

                    let detectedLang = langMemory.resolve(for: clause.text, speakerIndex: speaker?.index)
                    let targetCode = targetLangLock.withLock { $0 }

                    // Skip TranslateGemma when the speaker is already speaking the target language
                    if detectedLang.code == targetCode {
                        onEntryUpsert(SubtitleEntry(
                            id: clause.id,
                            speakerLabel: speaker?.label,
                            speakerIndex: speaker?.index,
                            sourceLanguageCode: detectedLang.code,
                            targetLanguageCode: targetCode,
                            originalText: clause.text,
                            translatedText: clause.text,
                            asrMs: clause.asrMs,
                            diarMs: speaker?.elapsedMs ?? 0,
                            mtMs: 0,
                            isStreaming: false
                        ))
                    } else {
                        // Immediately place the committed original in the feed with speaker and language resolved
                        let createdAt = Date()
                        onEntryUpsert(SubtitleEntry(
                            id: clause.id,
                            timestamp: createdAt,
                            speakerLabel: speaker?.label,
                            speakerIndex: speaker?.index,
                            sourceLanguageCode: detectedLang.code,
                            targetLanguageCode: targetCode,
                            originalText: clause.text,
                            translatedText: "",
                            asrMs: clause.asrMs,
                            diarMs: speaker?.elapsedMs ?? 0,
                            mtMs: 0,
                            isStreaming: true
                        ))

                        // Coalesce frequent sub-token chunks (~50 ms) so text reveals smoothly by words
                        let streamStateLock = OSAllocatedUnfairLock(initialState: (text: "", lastEmit: ContinuousClock.now))
                        do {
                            let mtResult = try await engine.translate(
                                clause.text,
                                sourceLanguageCode: detectedLang.code,
                                targetLanguageCode: targetCode,
                                maxTokens: 256
                            ) { chunk in
                                let textToEmit: String? = streamStateLock.withLock { s in
                                    s.text += chunk
                                    let now = ContinuousClock.now
                                    let elapsed = now - s.lastEmit
                                    let ms = Double(elapsed.components.seconds) * 1000.0
                                        + Double(elapsed.components.attoseconds) / 1e15
                                    if ms >= 50.0 || chunk.contains(" ") || chunk.contains("\n") {
                                        s.lastEmit = now
                                        return s.text
                                    }
                                    return nil
                                }
                                if let currentText = textToEmit {
                                    onEntryUpsert(SubtitleEntry(
                                        id: clause.id,
                                        timestamp: createdAt,
                                        speakerLabel: speaker?.label,
                                        speakerIndex: speaker?.index,
                                        sourceLanguageCode: detectedLang.code,
                                        targetLanguageCode: targetCode,
                                        originalText: clause.text,
                                        translatedText: currentText,
                                        asrMs: clause.asrMs,
                                        diarMs: speaker?.elapsedMs ?? 0,
                                        mtMs: 0,
                                        isStreaming: true
                                    ))
                                }
                            }

                            let streamedFallback = streamStateLock.withLock { $0.text }
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                            let finalText = mtResult.text.isEmpty
                                ? (streamedFallback.isEmpty ? clause.text : streamedFallback)
                                : mtResult.text

                            onEntryUpsert(SubtitleEntry(
                                id: clause.id,
                                timestamp: createdAt,
                                speakerLabel: speaker?.label,
                                speakerIndex: speaker?.index,
                                sourceLanguageCode: detectedLang.code,
                                targetLanguageCode: targetCode,
                                originalText: clause.text,
                                translatedText: finalText,
                                asrMs: clause.asrMs,
                                diarMs: speaker?.elapsedMs ?? 0,
                                mtMs: mtResult.metrics.totalTimeMs,
                                isStreaming: false
                            ))
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            // Finalize the streaming row so a blinking "… ▍" cursor never gets stuck in the feed
                            let partial = streamStateLock.withLock { $0.text }
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                            onEntryUpsert(SubtitleEntry(
                                id: clause.id,
                                timestamp: createdAt,
                                speakerLabel: speaker?.label,
                                speakerIndex: speaker?.index,
                                sourceLanguageCode: detectedLang.code,
                                targetLanguageCode: targetCode,
                                originalText: clause.text,
                                translatedText: partial.isEmpty ? clause.text : partial,
                                asrMs: clause.asrMs,
                                diarMs: speaker?.elapsedMs ?? 0,
                                mtMs: 0,
                                isStreaming: false
                            ))
                            throw error
                        }
                    }
                } catch is CancellationError {
                    break
                } catch {
                    onError("Translation error: \(error.localizedDescription)")
                }

                let queueEmpty = coordinator.noteCommitFinished()
                if queueEmpty {
                    let speaking = speechActive.withLock { $0 }
                    onStateChange(speaking ? .speechDetected : .listening)
                }
            }
        }

        // 2. VAD + rolling ASR worker (ANE): refreshes draft every ~0.9 sec and commits completed clauses
        let (pcmStream, pcmCont) = AsyncStream<[Float]>.makeStream(
            bufferingPolicy: .bufferingNewest(128)
        )
        pcmContinuationLock.withLock { $0 = pcmCont }

        var vadConfig = VadSegmentationConfig.default
        vadConfig.minSpeechDuration = 0.25
        vadConfig.minSilenceDuration = 0.45
        vadConfig.speechPadding = 0.12

        let frameSize = self.vadFrameSize
        let preRollMax = self.preRollMaxSamples
        let minSamples = self.minSpeechSamples
        let minDraft = self.minDraftSamples
        let draftStep = self.draftIntervalSamples
        let initialState = await vadManager.makeStreamState()

        isRunning = true
        onStateChange(.listening)

        vadAsrWorkerTask = Task.detached(priority: .userInitiated) {
            var state = initialState
            var pending: [Float] = []
            var preRoll: [Float] = []
            var speechBuffer: [Float] = []
            var inSpeech = false
            var samplesSinceLastDraft = 0

            func runASRPass(isFinalFlush: Bool) async {
                let minRequired = isFinalFlush ? minSamples : minDraft
                guard speechBuffer.count >= minRequired else {
                    if isFinalFlush {
                        speechBuffer.removeAll(keepingCapacity: true)
                        samplesSinceLastDraft = 0
                        coordinator.clear()
                    }
                    return
                }

                do {
                    var decoderState = TdtDecoderState.make()
                    let asrStart = ContinuousClock.now
                    let asrResult = try await asrManager.transcribe(
                        speechBuffer,
                        decoderState: &decoderState
                    )
                    let asrMs = Self.elapsedMs(since: asrStart)

                    let decision = ClauseCommitAnalyzer.analyze(
                        text: asrResult.text,
                        tokenTimings: asrResult.tokenTimings,
                        bufferSampleCount: speechBuffer.count,
                        isFinalFlush: isFinalFlush
                    )

                    if let committed = decision.committedText, committed.count >= 2 {
                        let cut = min(max(0, decision.cutSampleIndex), speechBuffer.count)
                        let audioSlice = Array(speechBuffer.prefix(cut))
                        if cut > 0 {
                            speechBuffer.removeFirst(cut)
                        }
                        samplesSinceLastDraft = 0

                        coordinator.noteCommitQueued()
                        let yieldResult = commitCont.yield(CommittedClause(
                            id: UUID(),
                            text: committed,
                            audio: audioSlice,
                            asrMs: asrMs
                        ))
                        switch yieldResult {
                        case .enqueued:
                            break
                        case .dropped, .terminated:
                            // Buffer overflowed (oldest item dropped) or stream closed —
                            // keep pendingCommitCount in sync so draft translation isn't blocked
                            _ = coordinator.noteCommitFinished()
                        @unknown default:
                            break
                        }

                        if isFinalFlush || decision.remainingDraftText.isEmpty {
                            coordinator.clear()
                        } else {
                            let draftLang = langMemory.detectForDraft(decision.remainingDraftText)
                            coordinator.updateDraft(
                                text: decision.remainingDraftText,
                                sourceLanguageCode: draftLang.code,
                                asrMs: asrMs,
                                engine: engine
                            )
                        }
                    } else if isFinalFlush {
                        speechBuffer.removeAll(keepingCapacity: true)
                        samplesSinceLastDraft = 0
                        coordinator.clear()
                    } else if decision.remainingDraftText.count >= 2 {
                        let draftLang = langMemory.detectForDraft(decision.remainingDraftText)
                        coordinator.updateDraft(
                            text: decision.remainingDraftText,
                            sourceLanguageCode: draftLang.code,
                            asrMs: asrMs,
                            engine: engine
                        )
                    }
                } catch {
                    onError("ASR error: \(error.localizedDescription)")
                    if isFinalFlush {
                        speechBuffer.removeAll(keepingCapacity: true)
                        samplesSinceLastDraft = 0
                        coordinator.clear()
                    }
                }
            }

            for await incoming in pcmStream {
                if Task.isCancelled { break }
                pending.append(contentsOf: incoming)

                while pending.count >= frameSize {
                    let chunk = Array(pending.prefix(frameSize))
                    pending.removeFirst(frameSize)

                    do {
                        let result = try await vadManager.processStreamingChunk(
                            chunk,
                            state: state,
                            config: vadConfig,
                            returnSeconds: true,
                            timeResolution: 2
                        )
                        state = result.state

                        if let event = result.event {
                            switch event.kind {
                            case .speechStart:
                                inSpeech = true
                                speechActive.withLock { $0 = true }
                                speechBuffer = preRoll
                                speechBuffer.append(contentsOf: chunk)
                                preRoll.removeAll(keepingCapacity: true)
                                samplesSinceLastDraft = speechBuffer.count
                                onStateChange(.speechDetected)

                            case .speechEnd:
                                if inSpeech {
                                    speechBuffer.append(contentsOf: chunk)
                                    inSpeech = false
                                    speechActive.withLock { $0 = false }
                                    await runASRPass(isFinalFlush: true)
                                    speechBuffer.removeAll(keepingCapacity: true)
                                    samplesSinceLastDraft = 0
                                    onStateChange(.listening)
                                }
                            }
                        } else if inSpeech {
                            speechBuffer.append(contentsOf: chunk)
                            samplesSinceLastDraft += chunk.count

                            if speechBuffer.count >= minDraft && samplesSinceLastDraft >= draftStep {
                                samplesSinceLastDraft = 0
                                await runASRPass(isFinalFlush: false)
                            }
                        } else {
                            preRoll.append(contentsOf: chunk)
                            if preRoll.count > preRollMax {
                                preRoll.removeFirst(preRoll.count - preRollMax)
                            }
                        }
                    } catch {
                        onError("VAD error: \(error.localizedDescription)")
                    }
                }
            }

            if inSpeech, speechBuffer.count >= minSamples {
                await runASRPass(isFinalFlush: true)
            }
            coordinator.clear()
        }
    }

    public func stop() {
        isRunning = false
        speechActiveLock.withLock { $0 = false }

        let pcmCont = pcmContinuationLock.withLock { cont -> AsyncStream<[Float]>.Continuation? in
            let current = cont
            cont = nil
            return current
        }
        pcmCont?.finish()

        commitContinuation?.finish()
        commitContinuation = nil

        vadAsrWorkerTask?.cancel()
        vadAsrWorkerTask = nil

        translationWorkerTask?.cancel()
        translationWorkerTask = nil

        draftCoordinator.reset()
    }

    private nonisolated static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        let d = ContinuousClock.now - start
        let sec = Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
        return Int(sec * 1000.0)
    }
}
