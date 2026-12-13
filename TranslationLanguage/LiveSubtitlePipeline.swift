import FluidAudio
import Foundation
import os

public nonisolated struct SubtitleEntry: Identifiable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let speakerLabel: String?
    public let speakerIndex: Int?
    public let originalText: String
    public let translatedText: String
    public let asrMs: Int
    public let diarMs: Int
    public let mtMs: Int

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        speakerLabel: String? = nil,
        speakerIndex: Int? = nil,
        originalText: String,
        translatedText: String,
        asrMs: Int,
        diarMs: Int = 0,
        mtMs: Int
    ) {
        self.id = id
        self.timestamp = timestamp
        self.speakerLabel = speakerLabel
        self.speakerIndex = speakerIndex
        self.originalText = originalText
        self.translatedText = translatedText
        self.asrMs = asrMs
        self.diarMs = diarMs
        self.mtMs = mtMs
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

/// Потокобезопасная обёртка над DiarizerManager с последовательной очередью и стабильной нумерацией Speaker 1, 2...
private nonisolated final class SpeakerDiarizerWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.synctranslator.diarizer", qos: .userInitiated)
    private var diarizer: DiarizerManager?
    private var rawIdToIndex: [String: Int] = [:]
    private var nextSpeakerIndex = 1
    private var lastSpeaker: (label: String, index: Int)?
    private var lastSpeakerAt: Date = .distantPast

    // Короче 1.0 сек (16_000 сэмплов @ 16 кГц) эмбеддинги шумные — наследуем последнего спикера
    private let minDiarizationSamples = 16_000
    private let inheritWindowSeconds: TimeInterval = 5.0

    var isLoaded: Bool {
        queue.sync { diarizer != nil }
    }

    func loadIfNeeded() async throws {
        if isLoaded { return }
        nonisolated(unsafe) let models = try await DiarizerModels.downloadIfNeeded()
        queue.sync {
            if self.diarizer == nil {
                // Дефолтный порог clusteringThreshold = 0.7 (оптимальный баланс для звонков)
                let manager = DiarizerManager()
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

        // Короткая реплика ("Okay", "Yes") -> не засоряем базу спикеров, наследуем активного
        if segment.count < minDiarizationSamples {
            if let last = lastSpeaker, Date().timeIntervalSince(lastSpeakerAt) <= inheritWindowSeconds {
                return SpeakerMatch(label: last.label, index: last.index, elapsedMs: 0)
            }
            return nil
        }

        let start = ContinuousClock.now
        do {
            let result = try diarizer.performCompleteDiarization(segment)
            let elapsedMs = Self.elapsedMs(since: start)

            // Выбираем доминирующего спикера по суммарной длительности внутри сегмента
            var durationByRawId: [String: Float] = [:]
            for seg in result.segments {
                let dur = max(0, seg.endTimeSeconds - seg.startTimeSeconds)
                durationByRawId[seg.speakerId, default: 0] += dur
            }

            guard let dominantRawId = durationByRawId.max(by: { $0.value < $1.value })?.key else {
                if let last = lastSpeaker, Date().timeIntervalSince(lastSpeakerAt) <= inheritWindowSeconds {
                    return SpeakerMatch(label: last.label, index: last.index, elapsedMs: elapsedMs)
                }
                return nil
            }

            let index: Int
            if let existing = rawIdToIndex[dominantRawId] {
                index = existing
            } else {
                index = nextSpeakerIndex
                rawIdToIndex[dominantRawId] = index
                nextSpeakerIndex += 1
            }

            let label = "Speaker \(index)"
            lastSpeaker = (label, index)
            lastSpeakerAt = Date()
            return SpeakerMatch(label: label, index: index, elapsedMs: elapsedMs)
        } catch {
            // Ошибка диаризации на отдельном куске не должна ломать субтитры
            return nil
        }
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

    public private(set) var isRunning = false
    private let pcmContinuationLock = OSAllocatedUnfairLock<AsyncStream<[Float]>.Continuation?>(initialState: nil)
    private var vadWorkerTask: Task<Void, Never>?
    private var transcriptionWorkerTask: Task<Void, Never>?
    private var utteranceContinuation: AsyncStream<[Float]>.Continuation?

    // Параметры нарезки 16 кГц моно: 256 мс кадр VAD, 300 мс pre-roll, лимит фразы 9 сек
    private let vadFrameSize = 4096
    private let preRollMaxSamples = 4800
    private let minSpeechSamples = 5600       // ~0.35 сек — отсекает щелчки и кашель
    private let maxUtteranceSamples = 144_000 // 9.0 сек — не ждём конца длинного монолога

    public init(translationEngine: TranslationEngine) {
        self.translationEngine = translationEngine
    }

    public var isAudioModelsLoaded: Bool {
        vadManager != nil && asrManager != nil
    }

    /// Скачивает и компилирует CoreML-модели Silero VAD, Parakeet TDT v3 и (опционально) DiarizerManager
    public func loadAudioModels(
        includeDiarizer: Bool = true,
        onStatus: (@Sendable (String) -> Void)? = nil
    ) async throws {
        if vadManager == nil {
            onStatus?("Загрузка Silero VAD (CoreML)...")
            vadManager = try await VadManager()
        }

        if asrManager == nil {
            onStatus?("Загрузка Parakeet TDT v3 (CoreML, ~500 МБ)...")
            let models = try await AsrModels.downloadAndLoad(version: .v3)
            let manager = AsrManager(config: .default)
            try await manager.loadModels(models)
            asrManager = manager
        }

        if includeDiarizer && !diarizerWorker.isLoaded {
            onStatus?("Загрузка Diarizer Pyannote + WeSpeaker (~100 МБ)...")
            try await diarizerWorker.loadIfNeeded()
        }
    }

    public func resetSpeakers() {
        diarizerWorker.resetSpeakers()
    }

    public func unloadAudioModels() {
        stop()
        vadManager = nil
        asrManager = nil
        diarizerWorker.unload()
    }

    /// Потокобезопасный nonisolated-вход для IncomingCallTap.onPCM16kChunk (строгий FIFO)
    public nonisolated func enqueuePCM16k(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        pcmContinuationLock.withLock { continuation in
            _ = continuation?.yield(samples)
        }
    }

    public func start(
        enableDiarization: Bool = true,
        onStateChange: @escaping @Sendable (LiveSpeechState) -> Void,
        onEntry: @escaping @Sendable (SubtitleEntry) -> Void,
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

        // 1. Поток готовых речевых сегментов -> параллельно ASR + Diarizer -> TranslateGemma
        let (utteranceStream, uttContinuation) = AsyncStream<[Float]>.makeStream(
            bufferingPolicy: .bufferingNewest(8)
        )
        utteranceContinuation = uttContinuation

        let engine = self.translationEngine
        let diarizer = self.diarizerWorker
        let useDiarization = enableDiarization

        transcriptionWorkerTask = Task.detached(priority: .userInitiated) {
            for await segment in utteranceStream {
                if Task.isCancelled { break }
                onStateChange(.processing)

                do {
                    // Запускаем определение спикера параллельно с распознаванием речи
                    async let speakerTask: SpeakerMatch? = useDiarization
                        ? diarizer.identifySpeaker(in: segment)
                        : nil

                    var decoderState = try TdtDecoderState.make()
                    let asrStart = ContinuousClock.now
                    let asrResult = try await asrManager.transcribe(
                        segment,
                        decoderState: &decoderState
                    )
                    let asrMs = Self.elapsedMs(since: asrStart)
                    let speaker = await speakerTask

                    let recognized = asrResult.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard recognized.count >= 2 else {
                        onStateChange(.listening)
                        continue
                    }

                    // Если собеседник заговорил по-русски — не гоняем фразу через TranslateGemma (EN→RU)
                    if TranslationEngine.detectDirection(for: recognized) == .ruToEn {
                        onEntry(SubtitleEntry(
                            speakerLabel: speaker?.label,
                            speakerIndex: speaker?.index,
                            originalText: "[RU] \(recognized)",
                            translatedText: recognized,
                            asrMs: asrMs,
                            diarMs: speaker?.elapsedMs ?? 0,
                            mtMs: 0
                        ))
                        onStateChange(.listening)
                        continue
                    }

                    let mtResult = try await engine.translate(
                        recognized,
                        direction: .enToRu,
                        maxTokens: 256
                    )
                    guard !mtResult.text.isEmpty else {
                        onStateChange(.listening)
                        continue
                    }

                    onEntry(SubtitleEntry(
                        speakerLabel: speaker?.label,
                        speakerIndex: speaker?.index,
                        originalText: recognized,
                        translatedText: mtResult.text,
                        asrMs: asrMs,
                        diarMs: speaker?.elapsedMs ?? 0,
                        mtMs: mtResult.metrics.totalTimeMs
                    ))
                } catch {
                    onError("Ошибка распознавания/перевода: \(error.localizedDescription)")
                }

                onStateChange(.listening)
            }
        }

        // 2. Входной PCM-поток -> воркер Silero VAD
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
        let maxSamples = self.maxUtteranceSamples
        let initialState = await vadManager.makeStreamState()

        isRunning = true
        onStateChange(.listening)

        vadWorkerTask = Task.detached(priority: .userInitiated) {
            var state = initialState
            var pending: [Float] = []
            var preRoll: [Float] = []
            var speechBuffer: [Float] = []
            var inSpeech = false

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
                                speechBuffer = preRoll
                                speechBuffer.append(contentsOf: chunk)
                                preRoll.removeAll(keepingCapacity: true)
                                onStateChange(.speechDetected)

                            case .speechEnd:
                                if inSpeech {
                                    speechBuffer.append(contentsOf: chunk)
                                    if speechBuffer.count >= minSamples {
                                        uttContinuation.yield(speechBuffer)
                                    }
                                    speechBuffer.removeAll(keepingCapacity: true)
                                    inSpeech = false
                                    onStateChange(.listening)
                                }
                            }
                        } else if inSpeech {
                            speechBuffer.append(contentsOf: chunk)
                            // Принудительный сброс длинного монолога с небольшим перекрытием 150 мс
                            if speechBuffer.count >= maxSamples {
                                uttContinuation.yield(speechBuffer)
                                speechBuffer = Array(chunk.suffix(2400))
                            }
                        } else {
                            preRoll.append(contentsOf: chunk)
                            if preRoll.count > preRollMax {
                                preRoll.removeFirst(preRoll.count - preRollMax)
                            }
                        }
                    } catch {
                        onError("Ошибка VAD: \(error.localizedDescription)")
                    }
                }
            }

            if inSpeech, speechBuffer.count >= minSamples {
                uttContinuation.yield(speechBuffer)
            }
        }
    }

    public func stop() {
        isRunning = false

        let pcmCont = pcmContinuationLock.withLock { cont -> AsyncStream<[Float]>.Continuation? in
            let current = cont
            cont = nil
            return current
        }
        pcmCont?.finish()

        utteranceContinuation?.finish()
        utteranceContinuation = nil

        vadWorkerTask?.cancel()
        vadWorkerTask = nil

        transcriptionWorkerTask?.cancel()
        transcriptionWorkerTask = nil
    }

    private nonisolated static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        let d = ContinuousClock.now - start
        let sec = Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
        return Int(sec * 1000.0)
    }
}
