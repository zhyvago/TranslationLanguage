import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import os

public nonisolated struct TTSPlaybackTelemetry: Sendable, Equatable {
    public let isActive: Bool
    public let isSpeaking: Bool
    public let currentRate: Float
    public let backlogSeconds: Double
    public let queuedCount: Int
    public let droppedCount: Int
    public let voiceName: String

    public static let inactive = TTSPlaybackTelemetry(
        isActive: false,
        isSpeaking: false,
        currentRate: 1.0,
        backlogSeconds: 0,
        queuedCount: 0,
        droppedCount: 0,
        voiceName: ""
    )
}

/// Synchronous TTS playback queue with adaptive time-stretching (AVAudioUnitTimePitch without pitch shift),
/// snowball-backlog protection, and an audio ducking control signal.
/// Reusable for both incoming headphones (Block 2) and outgoing virtual microphone (Stage 4).
public nonisolated final class AdaptiveTTSPlayer: @unchecked Sendable {
    public struct Config: Sendable {
        /// Queue backlog threshold (seconds) below which playback speed stays at 1.0x
        public let speedupThresholdSeconds: Double
        /// Queue backlog threshold (seconds) at which maximum acceleration is reached
        public let maxSpeedupBacklogSeconds: Double
        /// Maximum playback acceleration without pitch distortion
        public let maxRate: Float
        /// Maximum rate change per tick (150 ms) for smooth transitions
        public let maxRateStep: Float
        /// Unsynthesized queue limit (seconds): older utterances are dropped (they remain visible in subtitles)
        public let stalenessDropThresholdSeconds: Double
        /// Maximum number of utterances waiting to be synthesized
        public let maxPendingItems: Int

        public static let `default` = Config(
            speedupThresholdSeconds: 1.4,
            maxSpeedupBacklogSeconds: 3.6,
            maxRate: 1.30,
            maxRateStep: 0.04,
            stalenessDropThresholdSeconds: 6.5,
            maxPendingItems: 4
        )
    }

    private struct QueuedUtterance: Sendable {
        let text: String
        let languageCode: String
        let estimatedSeconds: Double
    }

    private struct QueueState {
        var isRunning = false
        var generation: UInt64 = 0
        var pending: [QueuedUtterance] = []
        var isSynthesizing = false
        var synthesizingSeconds: Double = 0
        var scheduledSeconds: Double = 0
        var scheduledBuffers: Int = 0
        var droppedCount: Int = 0
        var currentRate: Float = 1.0
        var lastSpeakingFlag = false
        var waiter: CheckedContinuation<QueuedUtterance?, Never>?
    }

    public var onSpeakingStateChanged: (@Sendable (Bool) -> Void)?
    public var onTelemetry: (@Sendable (TTSPlaybackTelemetry) -> Void)?
    public var onError: (@Sendable (String) -> Void)?

    private let synthesizer: any SpeechSynthesizer
    private let config: Config
    private let outputDeviceID: AudioDeviceID?

    private static let audioQueueKey = DispatchSpecificKey<UInt8>()

    private let lock = OSAllocatedUnfairLock(initialState: QueueState())
    private let audioQueue = DispatchQueue(label: "com.synctranslator.tts.audio", qos: .userInitiated)

    private var engine = AVAudioEngine()
    private var playerNode = AVAudioPlayerNode()
    private var timePitch = AVAudioUnitTimePitch()
    private var engineSampleRate: Double = 48_000
    private var engineStarted = false
    private var rateTimer: DispatchSourceTimer?
    private var workerTask: Task<Void, Never>?

    public init(
        synthesizer: any SpeechSynthesizer = SystemSpeechSynthesizer(),
        outputDeviceID: AudioDeviceID? = nil,
        config: Config = .default
    ) {
        self.synthesizer = synthesizer
        self.outputDeviceID = outputDeviceID
        self.config = config
        audioQueue.setSpecific(key: Self.audioQueueKey, value: 1)
    }

    deinit {
        stopAudioGraphSync()
    }

    public var isRunning: Bool {
        lock.withLock { $0.isRunning }
    }

    /// Lazily loads the TTS engine and starts AVAudioEngine with AVAudioUnitTimePitch.
    /// IMPORTANT: Start BEFORE recreating the Core Audio Process Tap in systemExcludingSelf mode
    /// so macOS registers this app's audio process and avoids a feedback loop.
    public func start(onStatus: (@Sendable (String) -> Void)? = nil) async throws {
        if isRunning { return }

        try await synthesizer.load(onStatus: onStatus)

        do {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                audioQueue.async { [weak self] in
                    guard let self else {
                        cont.resume()
                        return
                    }
                    do {
                        try self.setupAndStartEngineLocked()
                        self.startRateTimerLocked()
                        cont.resume()
                    } catch {
                        cont.resume(throwing: error)
                    }
                }
            }
        } catch {
            await synthesizer.unload()
            throw error
        }

        let gen = lock.withLock { s -> UInt64 in
            s.generation &+= 1
            s.isRunning = true
            s.pending.removeAll()
            s.isSynthesizing = false
            s.synthesizingSeconds = 0
            s.scheduledSeconds = 0
            s.scheduledBuffers = 0
            s.droppedCount = 0
            s.currentRate = 1.0
            s.lastSpeakingFlag = false
            return s.generation
        }

        workerTask?.cancel()
        workerTask = Task.detached(priority: .userInitiated) { [weak self] in
            await self?.runSynthesisLoop(generation: gen)
        }

        emitTelemetry()
    }

    /// Stops playback, clears the queue, and completely unloads the TTS engine from memory.
    public func stopAndUnload() async {
        let (waiter, wasSpeaking) = lock.withLock { s -> (CheckedContinuation<QueuedUtterance?, Never>?, Bool) in
            s.isRunning = false
            s.generation &+= 1
            s.pending.removeAll()
            s.isSynthesizing = false
            s.synthesizingSeconds = 0
            s.scheduledSeconds = 0
            s.scheduledBuffers = 0
            s.currentRate = 1.0
            let prevSpeak = s.lastSpeakingFlag
            s.lastSpeakingFlag = false
            let w = s.waiter
            s.waiter = nil
            return (w, prevSpeak)
        }

        waiter?.resume(returning: nil)
        workerTask?.cancel()
        workerTask = nil

        if wasSpeaking {
            onSpeakingStateChanged?(false)
        }

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            audioQueue.async { [weak self] in
                self?.stopEngineLocked()
                cont.resume()
            }
        }

        await synthesizer.unload()
        onTelemetry?(.inactive)
    }

    /// Appends a finalized phrase to the FIFO voiceover queue (with snowball-backlog protection).
    public func enqueue(_ rawText: String, languageCode: String = "ru") {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 2 else { return }

        let code = languageCode.lowercased()
        let charsPerSec: Double
        switch code {
        case "ja", "zh", "ko":
            charsPerSec = 6.5
        case "ru", "uk", "bg", "de":
            charsPerSec = 14.5
        default:
            charsPerSec = 16.5
        }
        let estSec = max(0.55, Double(text.count) / charsPerSec)
        let item = QueuedUtterance(text: text, languageCode: code, estimatedSeconds: estSec)

        let waiterToResume: CheckedContinuation<QueuedUtterance?, Never>? = lock.withLock { s in
            guard s.isRunning else { return nil }

            // Snowball protection: if the unsynthesized queue grows too long,
            // drop the oldest phrases (the user already sees them in the subtitles window)
            while s.pending.count >= config.maxPendingItems
                    || pendingSecondsLocked(s) > config.stalenessDropThresholdSeconds {
                guard !s.pending.isEmpty else { break }
                s.pending.removeFirst()
                s.droppedCount += 1
            }

            if let waiter = s.waiter {
                s.waiter = nil
                s.isSynthesizing = true
                s.synthesizingSeconds = item.estimatedSeconds
                return waiter
            }

            s.pending.append(item)
            return nil
        }

        waiterToResume?.resume(returning: item)
        emitTelemetry()
    }

    /// Restarts AVAudioEngine when the system output device changes (headphones / AirPods).
    public func restartAudioEngine() {
        guard isRunning else { return }
        audioQueue.async { [weak self] in
            guard let self, self.isRunning else { return }
            self.stopEngineLocked()
            let wasSpeaking = self.lock.withLock { s -> Bool in
                s.scheduledBuffers = 0
                s.scheduledSeconds = 0
                let prev = s.lastSpeakingFlag
                s.lastSpeakingFlag = false
                return prev
            }
            if wasSpeaking {
                self.onSpeakingStateChanged?(false)
            }
            do {
                try self.setupAndStartEngineLocked()
                self.startRateTimerLocked()
            } catch {
                self.onError?("Failed to restart TTS output: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Synthesis Worker

    private func runSynthesisLoop(generation: UInt64) async {
        while !Task.isCancelled {
            guard let item = await nextUtterance(for: generation) else {
                break
            }

            do {
                let audio = try await synthesizer.synthesize(item.text, languageCode: item.languageCode)
                let stillValid = lock.withLock { s -> Bool in
                    s.isSynthesizing = false
                    s.synthesizingSeconds = 0
                    return s.isRunning && s.generation == generation
                }
                guard stillValid, !Task.isCancelled else { break }

                scheduleAudio(audio, generation: generation)
            } catch is CancellationError {
                break
            } catch {
                lock.withLock { s in
                    s.isSynthesizing = false
                    s.synthesizingSeconds = 0
                }
                if case SpeechSynthesizerError.emptyAudio = error {
                    continue
                }
                onError?("TTS error: \(error.localizedDescription)")
            }

            emitTelemetry()
        }
    }

    private enum NextUtteranceAction {
        case immediate(QueuedUtterance)
        case stopped
        case parked
    }

    private func nextUtterance(for generation: UInt64) async -> QueuedUtterance? {
        await withCheckedContinuation { continuation in
            let action: NextUtteranceAction = lock.withLock { s in
                guard s.isRunning && s.generation == generation else {
                    return .stopped
                }
                if !s.pending.isEmpty {
                    let first = s.pending.removeFirst()
                    s.isSynthesizing = true
                    s.synthesizingSeconds = first.estimatedSeconds
                    return .immediate(first)
                }
                s.waiter = continuation
                return .parked
            }

            switch action {
            case .immediate(let item):
                continuation.resume(returning: item)
            case .stopped:
                continuation.resume(returning: nil)
            case .parked:
                break
            }
        }
    }

    // MARK: - Audio Scheduling & Adaptive TimePitch

    private func scheduleAudio(_ audio: SynthesizedAudio, generation: UInt64) {
        guard !audio.samples.isEmpty, audio.sampleRate > 0 else { return }

        audioQueue.async { [weak self] in
            guard let self, self.engineStarted else { return }
            guard let pcmBuffer = self.convertToEngineBufferLocked(audio) else { return }

            let durationSec = Double(pcmBuffer.frameLength) / self.engineSampleRate
            let stateUpdate = self.lock.withLock { s -> (isValid: Bool, becameSpeaking: Bool) in
                guard s.isRunning && s.generation == generation else {
                    return (false, false)
                }
                s.scheduledBuffers += 1
                s.scheduledSeconds += durationSec
                if !s.lastSpeakingFlag {
                    s.lastSpeakingFlag = true
                    return (true, true)
                }
                return (true, false)
            }

            guard stateUpdate.isValid else { return }

            if stateUpdate.becameSpeaking {
                self.onSpeakingStateChanged?(true)
            }

            if !self.playerNode.isPlaying {
                self.playerNode.play()
            }

            self.playerNode.scheduleBuffer(pcmBuffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                guard let self else { return }
                let stoppedSpeaking = self.lock.withLock { s -> Bool in
                    guard s.generation == generation else { return false }
                    s.scheduledBuffers = max(0, s.scheduledBuffers - 1)
                    s.scheduledSeconds = max(0, s.scheduledSeconds - durationSec)
                    if s.scheduledBuffers == 0 && s.lastSpeakingFlag {
                        s.lastSpeakingFlag = false
                        return true
                    }
                    return false
                }
                if stoppedSpeaking {
                    self.onSpeakingStateChanged?(false)
                }
                self.emitTelemetry()
            }

            self.updateAdaptiveRateLocked()
            self.emitTelemetry()
        }
    }

    private func setupAndStartEngineLocked() throws {
        stopEngineLocked()

        let newEngine = AVAudioEngine()
        let newPlayer = AVAudioPlayerNode()
        let newTimePitch = AVAudioUnitTimePitch()
        newTimePitch.pitch = 0.0
        newTimePitch.overlap = 8.0
        newTimePitch.rate = 1.0

        if let explicitDeviceID = outputDeviceID,
           let outputUnit = newEngine.outputNode.audioUnit {
            var devID = explicitDeviceID
            let status = AudioUnitSetProperty(
                outputUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &devID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            if status != noErr {
                throw NSError(
                    domain: NSOSStatusErrorDomain,
                    code: Int(status),
                    userInfo: [NSLocalizedDescriptionKey: "Failed to bind TTS to audio device (OSStatus \(status))"]
                )
            }
        }

        let hwFormat = newEngine.outputNode.outputFormat(forBus: 0)
        let rate = hwFormat.sampleRate > 0 ? hwFormat.sampleRate : 48_000
        guard let monoFormat = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1) else {
            throw SpeechSynthesizerError.emptyAudio
        }

        newEngine.attach(newPlayer)
        newEngine.attach(newTimePitch)
        newEngine.connect(newPlayer, to: newTimePitch, format: monoFormat)
        newEngine.connect(newTimePitch, to: newEngine.mainMixerNode, format: monoFormat)

        newEngine.prepare()
        try newEngine.start()
        newPlayer.play()

        self.engine = newEngine
        self.playerNode = newPlayer
        self.timePitch = newTimePitch
        self.engineSampleRate = rate
        self.engineStarted = true
    }

    private func stopEngineLocked() {
        rateTimer?.cancel()
        rateTimer = nil
        if engineStarted {
            playerNode.stop()
            engine.stop()
            engine.reset()
            engineStarted = false
        }
    }

    private func stopAudioGraphSync() {
        if DispatchQueue.getSpecific(key: Self.audioQueueKey) != nil {
            stopEngineLocked()
        } else {
            audioQueue.sync {
                stopEngineLocked()
            }
        }
    }

    private func startRateTimerLocked() {
        rateTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: audioQueue)
        timer.schedule(deadline: .now() + .milliseconds(150), repeating: .milliseconds(150))
        timer.setEventHandler { [weak self] in
            self?.updateAdaptiveRateLocked()
        }
        rateTimer = timer
        timer.resume()
    }

    private func updateAdaptiveRateLocked() {
        guard engineStarted else { return }

        let (newRate, changed) = lock.withLock { s -> (Float, Bool) in
            let backlog = pendingSecondsLocked(s) + s.synthesizingSeconds + s.scheduledSeconds
            let target: Float
            if backlog <= config.speedupThresholdSeconds {
                target = 1.0
            } else if backlog >= config.maxSpeedupBacklogSeconds {
                target = config.maxRate
            } else {
                let span = max(0.1, config.maxSpeedupBacklogSeconds - config.speedupThresholdSeconds)
                let t = Float((backlog - config.speedupThresholdSeconds) / span)
                target = 1.0 + t * (config.maxRate - 1.0)
            }

            let delta = target - s.currentRate
            if abs(delta) < 0.005 {
                return (s.currentRate, false)
            }
            let clampedStep = max(-config.maxRateStep, min(config.maxRateStep, delta))
            s.currentRate = max(1.0, min(config.maxRate, s.currentRate + clampedStep))
            return (s.currentRate, true)
        }

        if changed {
            timePitch.rate = newRate
            emitTelemetry()
        }
    }

    private func convertToEngineBufferLocked(_ audio: SynthesizedAudio) -> AVAudioPCMBuffer? {
        guard let inFormat = AVAudioFormat(standardFormatWithSampleRate: audio.sampleRate, channels: 1),
              let outFormat = AVAudioFormat(standardFormatWithSampleRate: engineSampleRate, channels: 1),
              let inBuffer = AVAudioPCMBuffer(
                  pcmFormat: inFormat,
                  frameCapacity: AVAudioFrameCount(audio.samples.count)
              )
        else { return nil }

        inBuffer.frameLength = AVAudioFrameCount(audio.samples.count)
        if let dst = inBuffer.floatChannelData?[0] {
            audio.samples.withUnsafeBufferPointer { src in
                dst.update(from: src.baseAddress!, count: audio.samples.count)
            }
        }

        if abs(audio.sampleRate - engineSampleRate) < 1.0 {
            return inBuffer
        }

        guard let converter = AVAudioConverter(from: inFormat, to: outFormat) else { return nil }
        let ratio = engineSampleRate / audio.sampleRate
        let outCap = AVAudioFrameCount(ceil(Double(audio.samples.count) * ratio)) + 32
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: outCap) else {
            return nil
        }

        var fed = false
        var err: NSError?
        let status = converter.convert(to: outBuffer, error: &err) { _, outStatus in
            if fed {
                outStatus.pointee = .noDataNow
                return nil
            }
            fed = true
            outStatus.pointee = .haveData
            return inBuffer
        }

        guard status != .error, err == nil, outBuffer.frameLength > 0 else { return nil }
        return outBuffer
    }

    private func pendingSecondsLocked(_ s: QueueState) -> Double {
        s.pending.reduce(0) { $0 + $1.estimatedSeconds }
    }

    private func emitTelemetry() {
        let voice = synthesizer.displayName
        let telemetry = lock.withLock { s -> TTSPlaybackTelemetry in
            let backlog = pendingSecondsLocked(s) + s.synthesizingSeconds + s.scheduledSeconds
            return TTSPlaybackTelemetry(
                isActive: s.isRunning,
                isSpeaking: s.lastSpeakingFlag,
                currentRate: s.currentRate,
                backlogSeconds: backlog,
                queuedCount: s.pending.count + (s.isSynthesizing ? 1 : 0) + s.scheduledBuffers,
                droppedCount: s.droppedCount,
                voiceName: voice
            )
        }
        onTelemetry?(telemetry)
    }
}
