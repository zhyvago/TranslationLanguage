import Foundation
import HuggingFace
import MLX
import MLXHuggingFace
import MLXLLM
import MLXLMCommon
import Tokenizers

public nonisolated enum TranslationLanguage: String, Sendable, CaseIterable {
    case en
    case ru

    public var opposite: TranslationLanguage {
        self == .en ? .ru : .en
    }
}

public nonisolated struct TranslationDirection: Sendable, Equatable {
    public let source: TranslationLanguage
    public let target: TranslationLanguage

    public static let enToRu = TranslationDirection(source: .en, target: .ru)
    public static let ruToEn = TranslationDirection(source: .ru, target: .en)
}

public nonisolated enum TranslationModelPreset: String, Sendable, CaseIterable {
    /// ~2.6 GB RAM — minimal footprint, optimal for running alongside live calls
    case fast4Bit
    /// ~4.2 GB RAM — higher EN ⇄ RU nuance accuracy, comfortable on 24 GB Macs
    case quality8Bit

    var configuration: ModelConfiguration {
        switch self {
        case .fast4Bit:
            return LLMRegistry.translategemma_4b_it_4bit
        case .quality8Bit:
            return LLMRegistry.translategemma_4b_it_8bit
        }
    }
}

public nonisolated struct TranslationMetrics: Sendable {
    public let direction: TranslationDirection
    public let sourceLanguageCode: String
    public let targetLanguageCode: String
    public let timeToFirstTokenMs: Int
    public let totalTimeMs: Int
    public let tokensPerSecond: Double
    public let activeMemoryMB: Int
    public let cacheMemoryMB: Int
}

public nonisolated enum TranslationEngineError: LocalizedError {
    case modelNotLoaded
    case emptyInput

    public var errorDescription: String? {
        switch self {
        case .modelNotLoaded: return "Translation model is not loaded yet."
        case .emptyInput: return "Input text is empty."
        }
    }
}

public actor TranslationEngine {
    private var container: ModelContainer?
    private let preset: TranslationModelPreset
    private let cacheLimitBytes: Int

    /// 256 MB MLX cache is enough for activations without bloating resident GPU memory
    public init(
        preset: TranslationModelPreset = .fast4Bit,
        cacheLimitMB: Int = 256
    ) {
        self.preset = preset
        self.cacheLimitBytes = cacheLimitMB * 1024 * 1024
        Memory.cacheLimit = self.cacheLimitBytes
    }

    public var isLoaded: Bool {
        container != nil
    }

    /// Downloads (on first run) and loads TranslateGemma weights into unified memory
    public func loadModel(
        progressHandler: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        if container != nil { return }

        Memory.cacheLimit = cacheLimitBytes

        container = try await LLMModelFactory.shared.loadContainer(
            from: #hubDownloader(),
            using: #huggingFaceTokenizerLoader(),
            configuration: preset.configuration,
            progress: .download { progress in
                progressHandler?(progress.fractionCompleted)
            }
        )
    }

    /// Completely unloads the model (for idle mode or switching presets)
    public func unloadModel() {
        container = nil
        Memory.clearCache()
    }

    /// Heuristic for workplace chats: treat text as Russian when Cyrillic makes up >= 15% of letters
    public nonisolated static func detectDirection(for text: String) -> TranslationDirection {
        var cyrillicCount = 0
        var latinCount = 0

        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x0400...0x04FF).contains(v) || (0x0500...0x052F).contains(v) {
                cyrillicCount += 1
            } else if (0x0041...0x005A).contains(v) || (0x0061...0x007A).contains(v) {
                latinCount += 1
            }
        }

        let totalLetters = cyrillicCount + latinCount
        guard totalLetters > 0 else { return .enToRu }

        let cyrillicRatio = Double(cyrillicCount) / Double(totalLetters)
        return cyrillicRatio >= 0.15 ? .ruToEn : .enToRu
    }

    /// Streaming translation with speed and memory metrics (EN ⇄ RU)
    public func translate(
        _ rawText: String,
        direction: TranslationDirection? = nil,
        maxTokens: Int = 512,
        onChunk: (@Sendable (String) -> Void)? = nil
    ) async throws -> (text: String, metrics: TranslationMetrics) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw TranslationEngineError.emptyInput
        }
        let resolvedDirection = direction ?? Self.detectDirection(for: trimmed)
        return try await translate(
            trimmed,
            sourceLanguageCode: resolvedDirection.source.rawValue,
            targetLanguageCode: resolvedDirection.target.rawValue,
            maxTokens: maxTokens,
            onChunk: onChunk
        )
    }

    /// Streaming translation for any ISO 639-1 language pair supported by TranslateGemma
    public func translate(
        _ rawText: String,
        sourceLanguageCode: String,
        targetLanguageCode: String,
        maxTokens: Int = 512,
        onChunk: (@Sendable (String) -> Void)? = nil
    ) async throws -> (text: String, metrics: TranslationMetrics) {
        guard let container else {
            throw TranslationEngineError.modelNotLoaded
        }

        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw TranslationEngineError.emptyInput
        }

        let srcCode = sourceLanguageCode.lowercased()
        let tgtCode = targetLanguageCode.lowercased()
        let resolvedDirection = TranslationDirection(
            source: TranslationLanguage(rawValue: srcCode) ?? .en,
            target: TranslationLanguage(rawValue: tgtCode) ?? .ru
        )

        // TranslateGemma3MessageGenerator expects source_lang_code and target_lang_code in additionalContext
        let userInput = UserInput(
            chat: [.user(trimmed)],
            additionalContext: [
                "source_lang_code": srcCode,
                "target_lang_code": tgtCode,
            ]
        )

        // Low temperature for faithful translation without creative additions
        let parameters = GenerateParameters(
            maxTokens: maxTokens,
            temperature: 0.1
        )

        let startTime = ContinuousClock.now
        var firstTokenMs: Int?
        var tokensPerSecond = 0.0
        var output = ""

        let lmInput = try await container.prepare(input: userInput)
        try Task.checkCancellation()
        let stream = try await container.generate(input: lmInput, parameters: parameters)

        for await event in stream {
            if Task.isCancelled {
                Memory.clearCache()
                throw CancellationError()
            }
            switch event {
            case .chunk(let chunk):
                if firstTokenMs == nil {
                    firstTokenMs = elapsedMilliseconds(since: startTime)
                }
                output += chunk
                onChunk?(chunk)

            case .info(let info):
                tokensPerSecond = info.tokensPerSecond

            default:
                break
            }
        }

        // Clear temporary buffers after each request so KV cache doesn't grow across translations
        Memory.clearCache()
        try Task.checkCancellation()

        let totalMs = elapsedMilliseconds(since: startTime)
        let snapshot = Memory.snapshot()
        let metrics = TranslationMetrics(
            direction: resolvedDirection,
            sourceLanguageCode: srcCode,
            targetLanguageCode: tgtCode,
            timeToFirstTokenMs: firstTokenMs ?? totalMs,
            totalTimeMs: totalMs,
            tokensPerSecond: tokensPerSecond,
            activeMemoryMB: snapshot.activeMemory / (1024 * 1024),
            cacheMemoryMB: snapshot.cacheMemory / (1024 * 1024)
        )

        return (output.trimmingCharacters(in: .whitespacesAndNewlines), metrics)
    }

    public func memorySnapshotMB() -> (active: Int, cache: Int, peak: Int) {
        let s = Memory.snapshot()
        return (
            active: s.activeMemory / (1024 * 1024),
            cache: s.cacheMemory / (1024 * 1024),
            peak: s.peakMemory / (1024 * 1024)
        )
    }

    private func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Int {
        let duration = ContinuousClock.now - start
        let seconds = Double(duration.components.seconds)
        let attoseconds = Double(duration.components.attoseconds) / 1e18
        return Int((seconds + attoseconds) * 1000.0)
    }
}
