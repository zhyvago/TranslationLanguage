import AVFoundation
import Foundation
import os

public nonisolated struct SynthesizedAudio: Sendable {
    public let samples: [Float]
    public let sampleRate: Double

    public var durationSeconds: Double {
        guard sampleRate > 0 else { return 0 }
        return Double(samples.count) / sampleRate
    }

    public init(samples: [Float], sampleRate: Double) {
        self.samples = samples
        self.sampleRate = sampleRate
    }
}

public nonisolated enum SpeechSynthesizerError: LocalizedError {
    case notLoaded
    case voiceUnavailable(String)
    case emptyAudio

    public var errorDescription: String? {
        switch self {
        case .notLoaded:
            return "TTS engine is not loaded."
        case .voiceUnavailable(let code):
            return "No system voice found for language \(code.uppercased())."
        case .emptyAudio:
            return "TTS returned an empty audio buffer."
        }
    }
}

/// Abstraction for a local TTS engine with lazy load/unload lifecycle.
/// Allows swapping backends (System AVSpeechSynthesizer, Piper ONNX, Qwen3-TTS)
/// without changing the playback queue, AVAudioUnitTimePitch, or ducking routing.
public nonisolated protocol SpeechSynthesizer: Sendable {
    var displayName: String { get }
    var isLoaded: Bool { get }
    func load(onStatus: (@Sendable (String) -> Void)?) async throws
    func unload() async
    func synthesize(_ text: String, languageCode: String) async throws -> SynthesizedAudio
}

/// Built-in TTS powered by AVSpeechSynthesizer.write(_:toBufferCallback:).
/// Returns raw mono Float32 PCM for playback through AVAudioUnitTimePitch.
/// Automatically selects the highest-quality installed macOS voice (Premium -> Enhanced -> Default).
public nonisolated final class SystemSpeechSynthesizer: SpeechSynthesizer, @unchecked Sendable {
    private nonisolated final class SynthesisJob: @unchecked Sendable {
        let lock = OSAllocatedUnfairLock(initialState: JobState())
        var continuation: CheckedContinuation<SynthesizedAudio, Error>?

        struct JobState {
            var samples: [Float] = []
            var sampleRate: Double = 22_050
            var finished = false
        }

        func append(_ buffer: AVAudioPCMBuffer) -> Bool {
            let frameLength = Int(buffer.frameLength)
            if frameLength == 0 {
                return true
            }

            let extracted = Self.extractMonoFloat32(from: buffer)
            let rate = buffer.format.sampleRate > 0 ? buffer.format.sampleRate : 22_050

            lock.withLock { s in
                guard !s.finished else { return }
                s.sampleRate = rate
                s.samples.append(contentsOf: extracted)
            }
            return false
        }

        func finishSuccess() {
            let result: (CheckedContinuation<SynthesizedAudio, Error>?, SynthesizedAudio)? = lock.withLock { s in
                guard !s.finished else { return nil }
                s.finished = true
                let trimmed = Self.trimSilence(s.samples, sampleRate: s.sampleRate)
                let audio = SynthesizedAudio(samples: trimmed, sampleRate: s.sampleRate)
                let cont = continuation
                continuation = nil
                return (cont, audio)
            }
            if let (cont, audio) = result {
                if audio.samples.isEmpty {
                    cont?.resume(throwing: SpeechSynthesizerError.emptyAudio)
                } else {
                    cont?.resume(returning: audio)
                }
            }
        }

        func finishError(_ error: Error) {
            let cont: CheckedContinuation<SynthesizedAudio, Error>? = lock.withLock { s in
                guard !s.finished else { return nil }
                s.finished = true
                let c = continuation
                continuation = nil
                return c
            }
            cont?.resume(throwing: error)
        }

        private static func extractMonoFloat32(from buffer: AVAudioPCMBuffer) -> [Float] {
            let frames = Int(buffer.frameLength)
            let channels = max(1, Int(buffer.format.channelCount))
            guard frames > 0 else { return [] }

            var out = [Float](repeating: 0, count: frames)

            switch buffer.format.commonFormat {
            case .pcmFormatFloat32:
                if buffer.format.isInterleaved {
                    guard let data = buffer.floatChannelData?[0] else { return [] }
                    if channels == 1 {
                        out.withUnsafeMutableBufferPointer { dst in
                            dst.baseAddress!.update(from: data, count: frames)
                        }
                    } else {
                        let inv = 1.0 / Float(channels)
                        for f in 0..<frames {
                            var sum: Float = 0
                            for c in 0..<channels { sum += data[f * channels + c] }
                            out[f] = sum * inv
                        }
                    }
                } else {
                    guard let channelData = buffer.floatChannelData else { return [] }
                    if channels == 1 {
                        out.withUnsafeMutableBufferPointer { dst in
                            dst.baseAddress!.update(from: channelData[0], count: frames)
                        }
                    } else {
                        let inv = 1.0 / Float(channels)
                        for f in 0..<frames {
                            var sum: Float = 0
                            for c in 0..<channels { sum += channelData[c][f] }
                            out[f] = sum * inv
                        }
                    }
                }

            case .pcmFormatInt16:
                let scale: Float = 1.0 / 32_768.0
                if buffer.format.isInterleaved {
                    guard let data = buffer.int16ChannelData?[0] else { return [] }
                    let inv = scale / Float(channels)
                    for f in 0..<frames {
                        var sum: Float = 0
                        for c in 0..<channels { sum += Float(data[f * channels + c]) }
                        out[f] = sum * inv
                    }
                } else {
                    guard let channelData = buffer.int16ChannelData else { return [] }
                    let inv = scale / Float(channels)
                    for f in 0..<frames {
                        var sum: Float = 0
                        for c in 0..<channels { sum += Float(channelData[c][f]) }
                        out[f] = sum * inv
                    }
                }

            case .pcmFormatInt32:
                let scale: Float = 1.0 / 2_147_483_648.0
                if buffer.format.isInterleaved {
                    guard let data = buffer.int32ChannelData?[0] else { return [] }
                    let inv = scale / Float(channels)
                    for f in 0..<frames {
                        var sum: Float = 0
                        for c in 0..<channels { sum += Float(data[f * channels + c]) }
                        out[f] = sum * inv
                    }
                } else {
                    guard let channelData = buffer.int32ChannelData else { return [] }
                    let inv = scale / Float(channels)
                    for f in 0..<frames {
                        var sum: Float = 0
                        for c in 0..<channels { sum += Float(channelData[c][f]) }
                        out[f] = sum * inv
                    }
                }

            default:
                return []
            }

            return out
        }

        /// Trims leading and trailing silence so consecutive clauses flow tightly
        private static func trimSilence(_ samples: [Float], sampleRate: Double) -> [Float] {
            guard !samples.isEmpty else { return [] }
            let threshold: Float = 0.0025
            let margin = Int(sampleRate * 0.025) // 25 ms soft padding

            var firstNonSilent = 0
            while firstNonSilent < samples.count && abs(samples[firstNonSilent]) < threshold {
                firstNonSilent += 1
            }
            if firstNonSilent >= samples.count {
                return []
            }

            var lastNonSilent = samples.count - 1
            while lastNonSilent > firstNonSilent && abs(samples[lastNonSilent]) < threshold {
                lastNonSilent -= 1
            }

            let start = max(0, firstNonSilent - margin)
            let end = min(samples.count - 1, lastNonSilent + margin)
            return Array(samples[start...end])
        }
    }

    /// Thread-safe delegate keyed by specific AVSpeechUtterance identity
    /// so a delayed didFinish from a previous utterance can never abort the next one.
    private nonisolated final class DelegateProxy: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
        private struct Handlers {
            var finish: (@Sendable () -> Void)?
            var cancel: (@Sendable () -> Void)?
        }

        private let lock = OSAllocatedUnfairLock(initialState: [ObjectIdentifier: Handlers]())

        func register(
            utterance: AVSpeechUtterance,
            onFinish: @escaping @Sendable () -> Void,
            onCancel: @escaping @Sendable () -> Void
        ) {
            let key = ObjectIdentifier(utterance)
            lock.withLock { $0[key] = Handlers(finish: onFinish, cancel: onCancel) }
        }

        func unregister(utterance: AVSpeechUtterance) {
            let key = ObjectIdentifier(utterance)
            lock.withLock { _ = $0.removeValue(forKey: key) }
        }

        func clearAll() {
            lock.withLock { $0.removeAll() }
        }

        func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
            let key = ObjectIdentifier(utterance)
            let handler = lock.withLock { $0.removeValue(forKey: key)?.finish }
            handler?()
        }

        func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
            let key = ObjectIdentifier(utterance)
            let handler = lock.withLock { $0.removeValue(forKey: key)?.cancel }
            handler?()
        }
    }

    private struct CachedVoice {
        let identifier: String
        let label: String
    }

    private struct State {
        var loaded = false
        var cachedVoices: [String: CachedVoice] = [:]
        var activeVoiceLabel: String = "macOS System"
        var activeJob: SynthesisJob?
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: State())
    private let synthQueue = DispatchQueue(label: "com.synctranslator.tts.system", qos: .userInitiated)
    private var synthesizer: AVSpeechSynthesizer?
    private let delegateProxy = DelegateProxy()

    public init() {}

    public var isLoaded: Bool {
        stateLock.withLock { $0.loaded }
    }

    public var displayName: String {
        stateLock.withLock { "macOS TTS (\($0.activeVoiceLabel))" }
    }

    public func load(onStatus: (@Sendable (String) -> Void)?) async throws {
        if isLoaded { return }
        onStatus?("Preparing TTS voice...")

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            synthQueue.async { [weak self] in
                guard let self else {
                    continuation.resume()
                    return
                }

                let synth = AVSpeechSynthesizer()
                synth.delegate = self.delegateProxy
                self.synthesizer = synth

                self.stateLock.withLock { s in
                    s.cachedVoices.removeAll()
                    s.activeVoiceLabel = "System Voice"
                    s.loaded = true
                }
                continuation.resume()
            }
        }
    }

    public func unload() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            synthQueue.async { [weak self] in
                guard let self else {
                    continuation.resume()
                    return
                }
                self.synthesizer?.stopSpeaking(at: .immediate)
                self.synthesizer?.delegate = nil
                self.synthesizer = nil
                self.delegateProxy.clearAll()

                let pendingJob = self.stateLock.withLock { s -> SynthesisJob? in
                    s.loaded = false
                    s.cachedVoices.removeAll()
                    let job = s.activeJob
                    s.activeJob = nil
                    return job
                }
                pendingJob?.finishError(CancellationError())
                continuation.resume()
            }
        }
    }

    public func synthesize(_ text: String, languageCode: String) async throws -> SynthesizedAudio {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SpeechSynthesizerError.emptyAudio
        }

        let code = languageCode.lowercased()
        let (loaded, cachedVoice) = stateLock.withLock { s -> (Bool, CachedVoice?) in
            (s.loaded, s.cachedVoices[code])
        }
        guard loaded else {
            throw SpeechSynthesizerError.notLoaded
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                synthQueue.async { [weak self] in
                    guard let self, let synth = self.synthesizer else {
                        continuation.resume(throwing: SpeechSynthesizerError.notLoaded)
                        return
                    }

                    let resolvedVoice: AVSpeechSynthesisVoice?
                    if let cachedVoice, let voice = AVSpeechSynthesisVoice(identifier: cachedVoice.identifier) {
                        resolvedVoice = voice
                        self.stateLock.withLock { $0.activeVoiceLabel = cachedVoice.label }
                    } else if let best = Self.pickBestVoice(for: code) {
                        resolvedVoice = best
                        let label = Self.formatVoiceLabel(best)
                        self.stateLock.withLock { s in
                            s.cachedVoices[code] = CachedVoice(identifier: best.identifier, label: label)
                            s.activeVoiceLabel = label
                        }
                    } else if let fallback = AVSpeechSynthesisVoice(language: Self.defaultLocale(for: code)) {
                        resolvedVoice = fallback
                        self.stateLock.withLock { $0.activeVoiceLabel = "\(code.uppercased()) Default" }
                    } else {
                        resolvedVoice = nil
                    }

                    guard let resolvedVoice else {
                        continuation.resume(throwing: SpeechSynthesizerError.voiceUnavailable(code))
                        return
                    }

                    let utterance = AVSpeechUtterance(string: trimmed)
                    utterance.voice = resolvedVoice
                    utterance.rate = AVSpeechUtteranceDefaultSpeechRate
                    utterance.preUtteranceDelay = 0
                    utterance.postUtteranceDelay = 0

                    let job = SynthesisJob()
                    job.continuation = continuation
                    self.stateLock.withLock { $0.activeJob = job }

                    self.delegateProxy.register(
                        utterance: utterance,
                        onFinish: { [weak self] in
                            job.finishSuccess()
                            self?.stateLock.withLock { s in
                                if s.activeJob === job { s.activeJob = nil }
                            }
                        },
                        onCancel: { [weak self] in
                            job.finishError(CancellationError())
                            self?.stateLock.withLock { s in
                                if s.activeJob === job { s.activeJob = nil }
                            }
                        }
                    )

                    synth.write(utterance) { [weak self] buffer in
                        guard let pcm = buffer as? AVAudioPCMBuffer else { return }
                        let isDone = job.append(pcm)
                        if isDone {
                            self?.delegateProxy.unregister(utterance: utterance)
                            job.finishSuccess()
                            self?.stateLock.withLock { s in
                                if s.activeJob === job { s.activeJob = nil }
                            }
                        }
                    }
                }
            }
        } onCancel: { [weak self] in
            self?.synthQueue.async { [weak self] in
                self?.synthesizer?.stopSpeaking(at: .immediate)
                let job = self?.stateLock.withLock { s -> SynthesisJob? in
                    let j = s.activeJob
                    s.activeJob = nil
                    return j
                }
                job?.finishError(CancellationError())
            }
        }
    }

    // MARK: - Voice Selection

    private static func defaultLocale(for code: String) -> String {
        switch code {
        case "en": return "en-US"
        case "zh": return "zh-CN"
        case "pt": return "pt-BR"
        case "uk": return "uk-UA"
        case "cs": return "cs-CZ"
        case "da": return "da-DK"
        case "sv": return "sv-SE"
        case "el": return "el-GR"
        case "et": return "et-EE"
        case "sl": return "sl-SI"
        case "ja": return "ja-JP"
        case "ko": return "ko-KR"
        default: return "\(code)-\(code.uppercased())"
        }
    }

    private static func pickBestVoice(for languageCode: String) -> AVSpeechSynthesisVoice? {
        let code = languageCode.lowercased()
        let all = AVSpeechSynthesisVoice.speechVoices()
        let matching = all.filter { voice in
            let vLang = voice.language.lowercased()
            return vLang == code || vLang.hasPrefix("\(code)-") || vLang.hasPrefix("\(code)_")
        }
        guard !matching.isEmpty else {
            return AVSpeechSynthesisVoice(language: defaultLocale(for: code))
        }

        // Prefer Premium > Enhanced > Default; prioritize natural non-novelty voices
        return matching.max { lhs, rhs in
            voiceScore(lhs, languageCode: code) < voiceScore(rhs, languageCode: code)
        }
    }

    private static func voiceScore(_ voice: AVSpeechSynthesisVoice, languageCode: String) -> Int {
        var score = 0
        switch voice.quality {
        case .premium: score += 300
        case .enhanced: score += 200
        default: score += 100
        }
        if voice.voiceTraits.contains(.isNoveltyVoice) {
            score -= 200
        }
        // Match against identifier (always ASCII across all macOS UI locales) as well as display name
        let voiceKey = "\(voice.identifier) \(voice.name)".lowercased()
        let lowerLang = voice.language.lowercased()
        switch languageCode {
        case "ru":
            if voiceKey.contains("milena") { score += 30 }
            if voiceKey.contains("yuri") { score += 25 }
        case "en":
            if lowerLang == "en-us" { score += 20 }
            if voiceKey.contains("samantha") || voiceKey.contains("ava") || voiceKey.contains("zoe") { score += 30 }
        case "de":
            if lowerLang == "de-de" { score += 20 }
            if voiceKey.contains("anna") || voiceKey.contains("markus") { score += 25 }
        case "fr":
            if lowerLang == "fr-fr" { score += 20 }
            if voiceKey.contains("thomas") || voiceKey.contains("audrey") { score += 25 }
        case "es":
            if voiceKey.contains("monica") || voiceKey.contains("paulina") { score += 25 }
        default:
            break
        }
        return score
    }

    private static func formatVoiceLabel(_ voice: AVSpeechSynthesisVoice) -> String {
        switch voice.quality {
        case .premium: return "\(voice.name) Premium"
        case .enhanced: return "\(voice.name) Enhanced"
        default: return voice.name
        }
    }
}
