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
    public struct Telemetry: Sendable {
        public let rmsLevel: Float       // 0.0 ... 1.0 для индикатора в UI
        public let isAllZeroStream: Bool // true -> тишина или отказано в разрешении macOS
        public let inputSampleRate: Double
        public let capturedProcessNames: [String]
    }

    /// Вызывается на фоновой очереди с готовыми сэмплами 16 kHz mono Float32 (для Stage 3 VAD/STT)
    public var onPCM16kChunk: (@Sendable ([Float]) -> Void)?
    /// Вызывается ~25 раз/сек с уровнем сигнала для UI
    public var onTelemetry: (@Sendable (Telemetry) -> Void)?

    private let controlQueue = DispatchQueue(label: "com.synctranslator.tap.control", qos: .userInitiated)
    private let ioQueue = DispatchQueue(label: "com.synctranslator.tap.io", qos: .userInteractive)
    private let drainQueue = DispatchQueue(label: "com.synctranslator.tap.drain", qos: .userInitiated)

    // ~2 секунды запаса на 48 кГц
    private let ringBuffer = FloatRingBuffer(capacity: 96_000)

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var drainTimer: DispatchSourceTimer?

    private var converter: AVAudioConverter?
    private var sourceFormat: AVAudioFormat?
    private let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private var capturedNames: [String] = []
    private var consecutiveZeroTicks = 0

    public init() {}

    deinit {
        stop()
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
            description.muteBehavior = .unmuted // Вы продолжаете слышать собеседников в наушниках
            description.isPrivate = true

            var newTapID = AudioObjectID(kAudioObjectUnknown)
            var status = AudioHardwareCreateProcessTap(description, &newTapID)
            guard status == noErr, newTapID != AudioObjectID(kAudioObjectUnknown) else {
                throw IncomingCallTapError.coreAudioFailed("AudioHardwareCreateProcessTap", status)
            }
            self.tapID = newTapID

            // Читаем фактический формат потока, который выдаст созданный tap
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
            ), let conv = AVAudioConverter(from: srcFormat, to: targetFormat) else {
                stopLocked()
                throw IncomingCallTapError.invalidTapFormat
            }
            self.sourceFormat = srcFormat
            self.converter = conv

            // Оборачиваем tap в приватный Aggregate Device (не виден в Audio MIDI Setup)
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

            // Регистрируем real-time IOProc: только быстрое копирование в кольцевой буфер
            let ring = self.ringBuffer
            var newProcID: AudioDeviceIOProcID?
            status = AudioDeviceCreateIOProcIDWithBlock(&newProcID, newAggregateID, ioQueue) { _, inInputData, _, _, _ in
                let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
                // Поток tap идёт последним входным потоком в Aggregate Device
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
                    // На случай если система отдала interleaved-стерео: берём среднее каналов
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
        controlQueue.sync {
            stopLocked()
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

        var sumSquares: Float = 0
        var hasNonZero = false
        for s in rawSamples {
            if s != 0 { hasNonZero = true }
            sumSquares += s * s
        }

        if hasNonZero {
            consecutiveZeroTicks = 0
        } else {
            consecutiveZeroTicks += 1
        }

        let rms = sqrt(sumSquares / Float(rawSamples.count))
        let normalizedLevel = min(1.0, rms * 6.0) // Удобный масштаб для визуального VU-метра

        onTelemetry?(Telemetry(
            rmsLevel: normalizedLevel,
            isAllZeroStream: consecutiveZeroTicks > 50, // > 2 сек строгих нулей
            inputSampleRate: inputSampleRate,
            capturedProcessNames: capturedNames
        ))

        if let pcm16k = resampleTo16k(rawSamples) {
            onPCM16kChunk?(pcm16k)
        }
    }

    private func resampleTo16k(_ samples: [Float]) -> [Float]? {
        guard let sourceFormat, let converter else { return nil }

        let inFrameCount = AVAudioFrameCount(samples.count)
        guard let inBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: inFrameCount) else {
            return nil
        }
        inBuffer.frameLength = inFrameCount
        if let channel = inBuffer.floatChannelData?[0] {
            samples.withUnsafeBufferPointer { src in
                channel.update(from: src.baseAddress!, count: samples.count)
            }
        }

        let ratio = targetFormat.sampleRate / sourceFormat.sampleRate
        let outCapacity = AVAudioFrameCount(ceil(Double(samples.count) * ratio)) + 16
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else {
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
        converter = nil
        sourceFormat = nil
    }
}
