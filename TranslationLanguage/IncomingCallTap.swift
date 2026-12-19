import AVFoundation
import CoreAudio
import Foundation
import os

public nonisolated enum TapCaptureMode: Sendable, Equatable {
    /// Точечный захват только процессов Slack и Microsoft Teams
    case slackAndTeamsOnly
    /// Захват всего системного звука кроме самого приложения (резерв, если звонок в браузере)
    case systemExcludingSelf
}

public nonisolated enum IncomingCallTapError: LocalizedError {
    case noTargetProcesses
    case noDefaultOutputDevice
    case coreAudioFailed(String, OSStatus)
    case invalidTapFormat

    public var errorDescription: String? {
        switch self {
        case .noTargetProcesses:
            return "Не найдены активные аудиопроцессы Slack или Teams. Начните звонок или переключитесь на системный захват."
        case .noDefaultOutputDevice:
            return "Не удалось определить системное устройство вывода."
        case .coreAudioFailed(let step, let status):
            return "Ошибка Core Audio на шаге \(step): OSStatus \(status)"
        case .invalidTapFormat:
            return "Не удалось инициализировать формат ресемплера 16 кГц."
        }
    }
}

/// Потокобезопасный кольцевой буфер для передачи PCM между IOProc и очередью обработки
public nonisolated final class FloatRingBuffer: @unchecked Sendable {
    private struct Storage {
        var buffer: [Float]
        var readIndex: Int = 0
        var writeIndex: Int = 0
        var available: Int = 0
        var droppedSamples: Int = 0
    }

    private let capacity: Int
    private let lock: OSAllocatedUnfairLock<Storage>

    public init(capacity: Int) {
        self.capacity = capacity
        self.lock = OSAllocatedUnfairLock(initialState: Storage(buffer: [Float](repeating: 0, count: capacity)))
    }

    public func write(_ ptr: UnsafePointer<Float>, count: Int) {
        guard count > 0 else { return }
        lock.withLock { s in
            for i in 0..<count {
                if s.available == capacity {
                    s.readIndex = (s.readIndex + 1) % capacity
                    s.available -= 1
                    s.droppedSamples += 1
                }
                s.buffer[s.writeIndex] = ptr[i]
                s.writeIndex = (s.writeIndex + 1) % capacity
                s.available += 1
            }
        }
    }

    public func readAll() -> [Float] {
        lock.withLock { s in
            guard s.available > 0 else { return [] }
            var out = [Float](repeating: 0, count: s.available)
            let firstChunk = min(s.available, capacity - s.readIndex)
            out.withUnsafeMutableBufferPointer { dst in
                s.buffer.withUnsafeBufferPointer { src in
                    dst.baseAddress!.update(from: src.baseAddress!.advanced(by: s.readIndex), count: firstChunk)
                    let remaining = s.available - firstChunk
                    if remaining > 0 {
                        dst.baseAddress!.advanced(by: firstChunk).update(from: src.baseAddress!, count: remaining)
                    }
                }
            }
            s.readIndex = (s.readIndex + s.available) % capacity
            s.available = 0
            return out
        }
    }

    public func read(into destination: UnsafeMutablePointer<Float>, count: Int) -> Int {
        lock.withLock { s in
            let toRead = min(count, s.available)
            for i in 0..<toRead {
                destination[i] = s.buffer[s.readIndex]
                s.readIndex = (s.readIndex + 1) % capacity
            }
            s.available -= toRead
            return toRead
        }
    }

    public func reset() {
        lock.withLock { s in
            s.readIndex = 0
            s.writeIndex = 0
            s.available = 0
            s.droppedSamples = 0
        }
    }
}

@available(macOS 14.2, *)
public nonisolated final class IncomingCallTap: @unchecked Sendable {
    public nonisolated enum DenoiserTelemetry: Sendable, Equatable {
        case off
        case warmingUp
        case active(ms: Double)
        case failed
    }

    public struct Telemetry: Sendable {
        public let rmsLevel: Float       // 0.0 ... 1.0 для индикатора в UI
        public let isAllZeroStream: Bool // true -> тишина или отказано в разрешении macOS
        public let inputSampleRate: Double
        public let capturedProcessNames: [String]
        public let denoiserState: DenoiserTelemetry
    }

    private nonisolated struct DenoiserSlot: Sendable {
        var denoiser: (any AudioDenoiser)?
        var enabled: Bool = false
        var needsConverterReset: Bool = false
    }

    /// Вызывается на фоновой очереди с готовыми сэмплами 16 kHz mono Float32 (для Stage 3 VAD/STT)
    public var onPCM16kChunk: (@Sendable ([Float]) -> Void)?
    /// Вызывается ~25 раз/сек с уровнем сигнала для UI
    public var onTelemetry: (@Sendable (Telemetry) -> Void)?

    private static let controlQueueKey = DispatchSpecificKey<UInt8>()
    private static let drainQueueKey = DispatchSpecificKey<UInt8>()

    private let controlQueue = DispatchQueue(label: "com.synctranslator.tap.control", qos: .userInitiated)
    private let ioQueue = DispatchQueue(label: "com.synctranslator.tap.io", qos: .userInteractive)
    private let drainQueue = DispatchQueue(label: "com.synctranslator.tap.drain", qos: .userInitiated)

    // ~2 секунды запаса на 48 кГц
    private let ringBuffer = FloatRingBuffer(capacity: 96_000)
    private let denoiserLock = OSAllocatedUnfairLock(initialState: DenoiserSlot())

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var drainTimer: DispatchSourceTimer?

    private var converterTo16k: AVAudioConverter?
    private var converterTo48k: AVAudioConverter?
    private var converter48kTo16k: AVAudioConverter?
    private var sourceFormat: AVAudioFormat?
    private let format48k = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
    private let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private var capturedNames: [String] = []
    private var consecutiveZeroTicks = 0
    private var lastNormalizedLevel: Float = 0

    public init() {
        controlQueue.setSpecific(key: Self.controlQueueKey, value: 1)
        drainQueue.setSpecific(key: Self.drainQueueKey, value: 1)
    }

    deinit {
        stop()
    }

    public func setDenoiser(_ denoiser: (any AudioDenoiser)?) {
        let (previous, shouldWarmUp) = denoiserLock.withLock { slot -> ((any AudioDenoiser)?, Bool) in
            let old = slot.denoiser
            slot.denoiser = denoiser
            slot.needsConverterReset = true
            return (old, slot.enabled)
        }
        previous?.reset()
        if shouldWarmUp {
            denoiser?.prepareAsync()
        }
    }

    public func setDenoiserEnabled(_ enabled: Bool) {
        let denoiser = denoiserLock.withLock { slot -> (any AudioDenoiser)? in
            if slot.enabled != enabled {
                slot.enabled = enabled
                slot.needsConverterReset = true
            }
            return slot.denoiser
        }
        if enabled {
            denoiser?.prepareAsync()
        } else {
            denoiser?.reset()
        }
    }

    public func start(mode: TapCaptureMode) throws {
        try controlQueue.sync {
            stopLocked()

            guard let outputUID = AudioDeviceCatalog.defaultOutputDeviceUID() else {
                throw IncomingCallTapError.noDefaultOutputDevice
            }

            let description: CATapDescription
            switch mode {
            case .slackAndTeamsOnly:
                let targets = AudioDeviceCatalog.slackAndTeamsProcesses()
                guard !targets.isEmpty else {
                    throw IncomingCallTapError.noTargetProcesses
                }
                capturedNames = Array(Set(targets.map(\.displayName))).sorted()
                description = CATapDescription(monoMixdownOfProcesses: targets.map(\.id))

            case .systemExcludingSelf:
                let exclude = AudioDeviceCatalog.selfProcessObjectID().map { [$0] } ?? []
                capturedNames = ["System Audio (кроме нас)"]
                description = CATapDescription(monoGlobalTapButExcludeProcesses: exclude)
            }

            let tapUUID = UUID()
            description.uuid = tapUUID
            description.name = "SyncTranslator Incoming Tap"
            description.muteBehavior = .unmuted
            description.isPrivate = true

            var newTapID = AudioObjectID(kAudioObjectUnknown)
            var status = AudioHardwareCreateProcessTap(description, &newTapID)
            guard status == noErr, newTapID != AudioObjectID(kAudioObjectUnknown) else {
                throw IncomingCallTapError.coreAudioFailed("AudioHardwareCreateProcessTap", status)
            }
            self.tapID = newTapID

            var asbd = AudioStreamBasicDescription()
            var asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            var formatAddress = AudioObjectPropertyAddress(
                mSelector: kAudioTapPropertyFormat,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            status = AudioObjectGetPropertyData(newTapID, &formatAddress, 0, nil, &asbdSize, &asbd)
            guard status == noErr else {
                stopLocked()
                throw IncomingCallTapError.coreAudioFailed("kAudioTapPropertyFormat", status)
            }

            let tapSampleRate = asbd.mSampleRate > 0 ? asbd.mSampleRate : 48_000
            guard let srcFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: tapSampleRate,
                channels: 1,
                interleaved: false
            ),
            let conv16 = AVAudioConverter(from: srcFormat, to: targetFormat),
            let conv48To16 = AVAudioConverter(from: format48k, to: targetFormat)
            else {
                stopLocked()
                throw IncomingCallTapError.invalidTapFormat
            }
            let needs48kResample = abs(tapSampleRate - 48_000) > 1.0
            let convTo48: AVAudioConverter?
            if needs48kResample {
                guard let c = AVAudioConverter(from: srcFormat, to: format48k) else {
                    stopLocked()
                    throw IncomingCallTapError.invalidTapFormat
                }
                convTo48 = c
            } else {
                convTo48 = nil
            }
            self.sourceFormat = srcFormat
            self.converterTo16k = conv16
            self.converter48kTo16k = conv48To16
            self.converterTo48k = convTo48

            let aggregateDescription: [String: Any] = [
                kAudioAggregateDeviceNameKey: "SyncTranslator Tap Aggregate",
                kAudioAggregateDeviceUIDKey: UUID().uuidString,
                kAudioAggregateDeviceMainSubDeviceKey: outputUID,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceSubDeviceListKey: [
                    [kAudioSubDeviceUIDKey: outputUID],
                ],
                kAudioAggregateDeviceTapListKey: [
                    [
                        kAudioSubTapDriftCompensationKey: true,
                        kAudioSubTapUIDKey: tapUUID.uuidString,
                    ],
                ],
            ]

            var newAggregateID = AudioObjectID(kAudioObjectUnknown)
            status = AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &newAggregateID)
            guard status == noErr, newAggregateID != AudioObjectID(kAudioObjectUnknown) else {
                stopLocked()
                throw IncomingCallTapError.coreAudioFailed("AudioHardwareCreateAggregateDevice", status)
            }
            self.aggregateDeviceID = newAggregateID

            ringBuffer.reset()
            consecutiveZeroTicks = 0
            lastNormalizedLevel = 0

            let (activeDenoiser, denoiserEnabled) = denoiserLock.withLock { ($0.denoiser, $0.enabled) }
            if denoiserEnabled {
                activeDenoiser?.prepareAsync()
            }

            let ring = self.ringBuffer
            var newProcID: AudioDeviceIOProcID?
            status = AudioDeviceCreateIOProcIDWithBlock(&newProcID, newAggregateID, ioQueue) { _, inInputData, _, _, _ in
                let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
                guard let tapBuffer = buffers.last,
                      let rawPtr = tapBuffer.mData,
                      tapBuffer.mDataByteSize > 0
                else { return }

                let floatCount = Int(tapBuffer.mDataByteSize) / MemoryLayout<Float>.size
                let channels = max(1, Int(tapBuffer.mNumberChannels))
                let floats = rawPtr.assumingMemoryBound(to: Float.self)

                if channels == 1 {
                    ring.write(floats, count: floatCount)
                } else {
                    let frames = floatCount / channels
                    for f in 0..<frames {
                        var sum: Float = 0
                        for c in 0..<channels { sum += floats[f * channels + c] }
                        var mono = sum / Float(channels)
                        ring.write(&mono, count: 1)
                    }
                }
            }

            guard status == noErr, let validProcID = newProcID else {
                stopLocked()
                throw IncomingCallTapError.coreAudioFailed("AudioDeviceCreateIOProcIDWithBlock", status)
            }
            self.ioProcID = validProcID

            status = AudioDeviceStart(newAggregateID, validProcID)
            guard status == noErr else {
                stopLocked()
                throw IncomingCallTapError.coreAudioFailed("AudioDeviceStart", status)
            }

            startDrainTimer(sampleRate: tapSampleRate)
        }
    }

    public func stop() {
        if DispatchQueue.getSpecific(key: Self.controlQueueKey) != nil {
            stopLocked()
        } else {
            controlQueue.sync {
                stopLocked()
            }
        }
    }

    // MARK: - Private

    private func startDrainTimer(sampleRate: Double) {
        let timer = DispatchSource.makeTimerSource(queue: drainQueue)
        timer.schedule(deadline: .now() + .milliseconds(40), repeating: .milliseconds(40))
        timer.setEventHandler { [weak self] in
            self?.drainAndConvert(inputSampleRate: sampleRate)
        }
        drainTimer = timer
        timer.resume()
    }

    private func drainAndConvert(inputSampleRate: Double) {
        let rawSamples = ringBuffer.readAll()
        guard !rawSamples.isEmpty else { return }

        var hasNonZero = false
        for s in rawSamples {
            if s != 0 {
                hasNonZero = true
                break
            }
        }
        consecutiveZeroTicks = hasNonZero ? 0 : (consecutiveZeroTicks + 1)

        let (denoiser, denoiserEnabled, shouldResetConverters) = denoiserLock.withLock { slot -> ((any AudioDenoiser)?, Bool, Bool) in
            let resetFlag = slot.needsConverterReset
            slot.needsConverterReset = false
            return (slot.denoiser, slot.enabled, resetFlag)
        }

        if shouldResetConverters {
            converterTo16k?.reset()
            converterTo48k?.reset()
            converter48kTo16k?.reset()
        }

        let denoiserState: DenoiserTelemetry
        let meterSamples: [Float]?
        let pcm16k: [Float]?

        if denoiserEnabled, let denoiser {
            let input48k: [Float]
            if let convTo48 = converterTo48k, let srcFmt = sourceFormat {
                input48k = resample(rawSamples, from: srcFmt, to: format48k, using: convTo48) ?? []
            } else {
                input48k = rawSamples
            }

            let t0 = ContinuousClock.now
            let result = denoiser.process48k(input48k)
            let dt = ContinuousClock.now - t0
            let elapsedMs = (Double(dt.components.seconds) + Double(dt.components.attoseconds) / 1e18) * 1000.0

            switch result {
            case .warmingUp:
                denoiserState = .warmingUp
                meterSamples = rawSamples
                pcm16k = resampleRawTo16k(rawSamples)

            case .failed:
                denoiserState = .failed
                meterSamples = rawSamples
                pcm16k = resampleRawTo16k(rawSamples)

            case .processed(let cleaned48k):
                denoiserState = .active(ms: elapsedMs)
                if !cleaned48k.isEmpty {
                    meterSamples = cleaned48k
                    pcm16k = converter48kTo16k.flatMap {
                        resample(cleaned48k, from: format48k, to: targetFormat, using: $0)
                    }
                } else {
                    // Накоплено < 480 сэмплов (< 10 мс): не прыгаем индикатором на сырой шум
                    meterSamples = nil
                    pcm16k = nil
                }
            }
        } else {
            denoiserState = .off
            meterSamples = rawSamples
            pcm16k = resampleRawTo16k(rawSamples)
        }

        let normalizedLevel: Float
        if let meterSamples, !meterSamples.isEmpty {
            var sumSquares: Float = 0
            for s in meterSamples { sumSquares += s * s }
            let rms = sqrt(sumSquares / Float(meterSamples.count))
            normalizedLevel = min(1.0, rms * 6.0)
            lastNormalizedLevel = normalizedLevel
        } else {
            normalizedLevel = lastNormalizedLevel
        }

        onTelemetry?(Telemetry(
            rmsLevel: normalizedLevel,
            isAllZeroStream: consecutiveZeroTicks > 50,
            inputSampleRate: inputSampleRate,
            capturedProcessNames: capturedNames,
            denoiserState: denoiserState
        ))

        if let pcm16k, !pcm16k.isEmpty {
            onPCM16kChunk?(pcm16k)
        }
    }

    private func resampleRawTo16k(_ rawSamples: [Float]) -> [Float]? {
        guard let srcFmt = sourceFormat, let conv16 = converterTo16k else { return nil }
        return resample(rawSamples, from: srcFmt, to: targetFormat, using: conv16)
    }

    private func resample(
        _ samples: [Float],
        from inFormat: AVAudioFormat,
        to outFormat: AVAudioFormat,
        using converter: AVAudioConverter
    ) -> [Float]? {
        guard !samples.isEmpty else { return nil }

        let inFrameCount = AVAudioFrameCount(samples.count)
        guard let inBuffer = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: inFrameCount) else {
            return nil
        }
        inBuffer.frameLength = inFrameCount
        if let channel = inBuffer.floatChannelData?[0] {
            samples.withUnsafeBufferPointer { src in
                channel.update(from: src.baseAddress!, count: samples.count)
            }
        }

        let ratio = outFormat.sampleRate / inFormat.sampleRate
        let outCapacity = AVAudioFrameCount(ceil(Double(samples.count) * ratio)) + 16
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: outCapacity) else {
            return nil
        }

        var provided = false
        var error: NSError?
        let status = converter.convert(to: outBuffer, error: &error) { _, outStatus in
            if provided {
                outStatus.pointee = .noDataNow
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return inBuffer
        }

        guard status != .error, error == nil,
              let outChannel = outBuffer.floatChannelData?[0],
              outBuffer.frameLength > 0
        else {
            return nil
        }

        return Array(UnsafeBufferPointer(start: outChannel, count: Int(outBuffer.frameLength)))
    }

    private func stopLocked() {
        drainTimer?.cancel()
        drainTimer = nil
        if DispatchQueue.getSpecific(key: Self.drainQueueKey) == nil {
            drainQueue.sync {}
        }

        if aggregateDeviceID != AudioObjectID(kAudioObjectUnknown), let procID = ioProcID {
            AudioDeviceStop(aggregateDeviceID, procID)
            AudioDeviceDestroyIOProcID(aggregateDeviceID, procID)
        }
        ioProcID = nil

        if aggregateDeviceID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
        }

        if tapID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }

        ringBuffer.reset()
        lastNormalizedLevel = 0
        converterTo16k = nil
        converterTo48k = nil
        converter48kTo16k = nil
        sourceFormat = nil

        let denoiser = denoiserLock.withLock { $0.denoiser }
        denoiser?.reset()
    }
}
