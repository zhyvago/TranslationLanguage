import AVFoundation
import CoreAudio
import Foundation
import Synchronization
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

/// Lock-free SPSC кольцевой буфер для real-time IOProc (один писатель — один читатель, без блокировок и аллокаций).
public nonisolated final class FloatRingBuffer: @unchecked Sendable {
    private let storage: UnsafeMutablePointer<Float>
    private let capacity: Int
    private let mask: UInt64
    private let readPos = Atomic<UInt64>(0)
    private let writePos = Atomic<UInt64>(0)
    private let dropped = Atomic<UInt64>(0)

    public init(capacity requestedCapacity: Int) {
        let pow2 = Self.nextPowerOfTwo(max(64, requestedCapacity))
        self.capacity = pow2
        self.mask = UInt64(pow2 - 1)
        self.storage = UnsafeMutablePointer<Float>.allocate(capacity: pow2)
        self.storage.initialize(repeating: 0, count: pow2)
    }

    deinit {
        storage.deinitialize(count: capacity)
        storage.deallocate()
    }

    public func write(_ ptr: UnsafePointer<Float>, count: Int) {
        guard count > 0 else { return }

        let w = writePos.load(ordering: .relaxed)
        let r = readPos.load(ordering: .acquiring)
        let used = Int(w &- r)
        let free = max(0, capacity - used)
        let toWrite = min(count, free)
        if toWrite < count {
            dropped.wrappingAdd(UInt64(count - toWrite), ordering: .relaxed)
        }
        guard toWrite > 0 else { return }

        let startIdx = Int(w & mask)
        let firstChunk = min(toWrite, capacity - startIdx)
        storage.advanced(by: startIdx).update(from: ptr, count: firstChunk)
        let remaining = toWrite - firstChunk
        if remaining > 0 {
            storage.update(from: ptr.advanced(by: firstChunk), count: remaining)
        }

        writePos.store(w &+ UInt64(toWrite), ordering: .releasing)
    }

    /// Zero-allocation моно-даунмикс двух каналов (interleaved или non-interleaved) за один проход в IOProc.
    public func writeDownmixed(
        left: UnsafePointer<Float>,
        right: UnsafePointer<Float>,
        stride: Int,
        frames: Int
    ) {
        guard frames > 0 else { return }

        let w = writePos.load(ordering: .relaxed)
        let r = readPos.load(ordering: .acquiring)
        let free = max(0, capacity - Int(w &- r))
        let toWrite = min(frames, free)
        if toWrite < frames {
            dropped.wrappingAdd(UInt64(frames - toWrite), ordering: .relaxed)
        }
        guard toWrite > 0 else { return }

        var idx = Int(w & mask)
        let capMask = capacity - 1
        for f in 0..<toWrite {
            let offset = f * stride
            storage[idx] = (left[offset] + right[offset]) * 0.5
            idx = (idx + 1) & capMask
        }

        writePos.store(w &+ UInt64(toWrite), ordering: .releasing)
    }

    public func writeDownmixedInterleaved(_ ptr: UnsafePointer<Float>, frames: Int, channels: Int) {
        guard frames > 0, channels > 0 else { return }
        if channels == 1 {
            write(ptr, count: frames)
            return
        }

        let w = writePos.load(ordering: .relaxed)
        let r = readPos.load(ordering: .acquiring)
        let free = max(0, capacity - Int(w &- r))
        let toWrite = min(frames, free)
        if toWrite < frames {
            dropped.wrappingAdd(UInt64(frames - toWrite), ordering: .relaxed)
        }
        guard toWrite > 0 else { return }

        let inv = 1.0 / Float(channels)
        var idx = Int(w & mask)
        let capMask = capacity - 1
        for f in 0..<toWrite {
            var sum: Float = 0
            let base = f * channels
            for c in 0..<channels {
                sum += ptr[base + c]
            }
            storage[idx] = sum * inv
            idx = (idx + 1) & capMask
        }

        writePos.store(w &+ UInt64(toWrite), ordering: .releasing)
    }

    public func readAll() -> [Float] {
        let r = readPos.load(ordering: .relaxed)
        let w = writePos.load(ordering: .acquiring)
        let available = Int(w &- r)
        guard available > 0 else { return [] }

        var out = [Float](repeating: 0, count: available)
        let startIdx = Int(r & mask)
        let firstChunk = min(available, capacity - startIdx)
        out.withUnsafeMutableBufferPointer { dst in
            dst.baseAddress!.update(from: storage.advanced(by: startIdx), count: firstChunk)
            let remaining = available - firstChunk
            if remaining > 0 {
                dst.baseAddress!.advanced(by: firstChunk).update(from: storage, count: remaining)
            }
        }

        readPos.store(r &+ UInt64(available), ordering: .releasing)
        return out
    }

    public func read(into destination: UnsafeMutablePointer<Float>, count: Int) -> Int {
        guard count > 0 else { return 0 }

        let r = readPos.load(ordering: .relaxed)
        let w = writePos.load(ordering: .acquiring)
        let available = Int(w &- r)
        let toRead = min(count, available)
        guard toRead > 0 else { return 0 }

        let startIdx = Int(r & mask)
        let firstChunk = min(toRead, capacity - startIdx)
        destination.update(from: storage.advanced(by: startIdx), count: firstChunk)
        let remaining = toRead - firstChunk
        if remaining > 0 {
            destination.advanced(by: firstChunk).update(from: storage, count: remaining)
        }

        readPos.store(r &+ UInt64(toRead), ordering: .releasing)
        return toRead
    }

    public func reset() {
        let w = writePos.load(ordering: .acquiring)
        readPos.store(w, ordering: .releasing)
        dropped.store(0, ordering: .relaxed)
    }

    private static func nextPowerOfTwo(_ n: Int) -> Int {
        var value = 1
        while value < n { value <<= 1 }
        return value
    }
}

/// Lock-free контроллер плавной огибающей audio ducking для real-time IOProc.
private nonisolated final class DuckingEnvelopeController: @unchecked Sendable {
    private let activeFlag = Atomic<Bool>(false)
    private let duckGainBits = Atomic<UInt32>(Float(0.1778).bitPattern) // ~ -15 дБ по умолчанию

    // Мутируется строго внутри одного real-time потока IOProc
    private var currentGain: Float = 1.0
    private var attackAlpha: Float = 0.0006
    private var releaseAlpha: Float = 0.00006

    func configure(sampleRate: Double) {
        let sr = max(8_000.0, sampleRate)
        // Быстрая мягкая атака ~35 мс (уступаем TTS), плавное восстановление ~350 мс (без «пампинга» между клаузами)
        attackAlpha = Float(1.0 - exp(-1.0 / (0.035 * sr)))
        releaseAlpha = Float(1.0 - exp(-1.0 / (0.350 * sr)))
        currentGain = 1.0
    }

    func setActive(_ active: Bool) {
        activeFlag.store(active, ordering: .releasing)
    }

    func setAttenuationDb(_ db: Float) {
        let clampedDb = min(-3.0, max(-30.0, -abs(db)))
        let linear = pow(10.0, clampedDb / 20.0)
        duckGainBits.store(linear.bitPattern, ordering: .releasing)
    }

    @inline(__always)
    func loadTargetGain() -> Float {
        if activeFlag.load(ordering: .acquiring) {
            return Float(bitPattern: duckGainBits.load(ordering: .acquiring))
        }
        return 1.0
    }

    @inline(__always)
    func nextSmoothedGain(target: Float) -> Float {
        let alpha = (target < currentGain) ? attackAlpha : releaseAlpha
        currentGain += (target - currentGain) * alpha
        return currentGain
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
        public let isDuckingPassThrough: Bool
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
    /// Вызывается при смене системного устройства вывода (наушники / AirPods), чтобы перезапустить и TTS-выход
    public var onOutputDeviceChanged: (@Sendable () -> Void)?

    private static let controlQueueKey = DispatchSpecificKey<UInt8>()
    private static let drainQueueKey = DispatchSpecificKey<UInt8>()

    private let controlQueue = DispatchQueue(label: "com.synctranslator.tap.control", qos: .userInitiated)
    private let ioQueue = DispatchQueue(label: "com.synctranslator.tap.io", qos: .userInteractive)
    private let drainQueue = DispatchQueue(label: "com.synctranslator.tap.drain", qos: .userInitiated)

    // ~2.7 сек запаса на 48 кГц (степень двойки для lock-free SPSC)
    private let ringBuffer = FloatRingBuffer(capacity: 131_072)
    private let denoiserLock = OSAllocatedUnfairLock(initialState: DenoiserSlot())
    private let duckingEnvelope = DuckingEnvelopeController()

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var drainTimer: DispatchSourceTimer?
    private var outputDeviceListenerBlock: AudioObjectPropertyListenerBlock?

    private var activeMode: TapCaptureMode?
    private var activeOutputUID: String?
    private var duckingPassThroughEnabled = false
    private var lifecycleGeneration: UInt64 = 0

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
        duckingEnvelope.setAttenuationDb(15.0)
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

    /// Включает/выключает приглушение оригинала во время реплики TTS (lock-free, безопасно из любого потока).
    public func setDuckingActive(_ active: Bool) {
        duckingEnvelope.setActive(active)
    }

    /// Сила приглушения оригинального звонка в дБ (например, 12, 15 или 18 дБ).
    public func setDuckingAttenuationDb(_ db: Float) {
        duckingEnvelope.setAttenuationDb(db)
    }

    /// Переключает режим маршрутизации Core Audio Process Tap:
    /// - false: muteBehavior = .unmuted (безопасный режим без озвучки)
    /// - true: muteBehavior = .mutedWhenTapped + стерео pass-through в наушники с плавным ducking
    public func setDuckingPassThroughEnabled(_ enabled: Bool) throws {
        try controlQueue.sync {
            guard duckingPassThroughEnabled != enabled else { return }
            let previous = duckingPassThroughEnabled
            duckingPassThroughEnabled = enabled
            if !enabled {
                duckingEnvelope.setActive(false)
            }
            if let mode = activeMode {
                do {
                    try startLocked(mode: mode, enableDuckingPassThrough: enabled)
                } catch {
                    duckingPassThroughEnabled = previous
                    throw error
                }
            }
        }
    }

    public func start(mode: TapCaptureMode, enableDuckingPassThrough: Bool? = nil) throws {
        try controlQueue.sync {
            let passThrough = enableDuckingPassThrough ?? duckingPassThroughEnabled
            duckingPassThroughEnabled = passThrough
            try startLocked(mode: mode, enableDuckingPassThrough: passThrough)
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

    // MARK: - Private Core Audio Lifecycle (вызываются строго на controlQueue)

    private func startLocked(mode: TapCaptureMode, enableDuckingPassThrough: Bool) throws {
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
            if enableDuckingPassThrough {
                description = CATapDescription(stereoMixdownOfProcesses: targets.map(\.id))
            } else {
                description = CATapDescription(monoMixdownOfProcesses: targets.map(\.id))
            }

        case .systemExcludingSelf:
            let exclude = AudioDeviceCatalog.selfProcessObjectID().map { [$0] } ?? []
            capturedNames = ["System Audio (кроме нас)"]
            if enableDuckingPassThrough {
                description = CATapDescription(stereoGlobalTapButExcludeProcesses: exclude)
            } else {
                description = CATapDescription(monoGlobalTapButExcludeProcesses: exclude)
            }
        }

        let tapUUID = UUID()
        description.uuid = tapUUID
        description.name = "SyncTranslator Incoming Tap"
        description.muteBehavior = enableDuckingPassThrough ? .mutedWhenTapped : .unmuted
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
        let tapChannels = max(1, Int(asbd.mChannelsPerFrame))
        let tapIsNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0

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
        duckingEnvelope.configure(sampleRate: tapSampleRate)

        let (activeDenoiser, denoiserEnabled) = denoiserLock.withLock { ($0.denoiser, $0.enabled) }
        if denoiserEnabled {
            activeDenoiser?.prepareAsync()
        }

        let ring = self.ringBuffer
        let duck = self.duckingEnvelope
        let passThrough = enableDuckingPassThrough

        var newProcID: AudioDeviceIOProcID?
        status = AudioDeviceCreateIOProcIDWithBlock(&newProcID, newAggregateID, ioQueue) { _, inInputData, _, outOutputData, _ in
            Self.handleAudioIO(
                inInputData: inInputData,
                outOutputData: outOutputData,
                tapChannels: tapChannels,
                tapIsNonInterleaved: tapIsNonInterleaved,
                ring: ring,
                duck: duck,
                passThroughEnabled: passThrough
            )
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

        self.activeMode = mode
        self.activeOutputUID = outputUID
        installOutputDeviceListenerLocked()
        startDrainTimer(sampleRate: tapSampleRate, passThroughEnabled: enableDuckingPassThrough)
    }

    private static func handleAudioIO(
        inInputData: UnsafePointer<AudioBufferList>,
        outOutputData: UnsafeMutablePointer<AudioBufferList>,
        tapChannels: Int,
        tapIsNonInterleaved: Bool,
        ring: FloatRingBuffer,
        duck: DuckingEnvelopeController,
        passThroughEnabled: Bool
    ) {
        let inBuffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
        guard !inBuffers.isEmpty else { return }

        let inLeft: UnsafePointer<Float>
        let inRight: UnsafePointer<Float>?
        let inStride: Int
        let inFrames: Int

        if tapIsNonInterleaved && tapChannels >= 2 && inBuffers.count >= 2 {
            let bufL = inBuffers[inBuffers.count - 2]
            let bufR = inBuffers[inBuffers.count - 1]
            guard let ptrL = bufL.mData, let ptrR = bufR.mData else { return }
            let framesL = Int(bufL.mDataByteSize) / MemoryLayout<Float>.size
            let framesR = Int(bufR.mDataByteSize) / MemoryLayout<Float>.size
            inFrames = min(framesL, framesR)
            guard inFrames > 0 else { return }
            inLeft = UnsafePointer(ptrL.assumingMemoryBound(to: Float.self))
            inRight = UnsafePointer(ptrR.assumingMemoryBound(to: Float.self))
            inStride = 1
        } else {
            guard let tapBuffer = inBuffers.last,
                  let rawPtr = tapBuffer.mData,
                  tapBuffer.mDataByteSize > 0
            else { return }

            let floatCount = Int(tapBuffer.mDataByteSize) / MemoryLayout<Float>.size
            let channels = max(1, Int(tapBuffer.mNumberChannels))
            inFrames = floatCount / channels
            guard inFrames > 0 else { return }

            let floats = UnsafePointer(rawPtr.assumingMemoryBound(to: Float.self))
            inLeft = floats
            inRight = (channels >= 2) ? floats.advanced(by: 1) : nil
            inStride = channels
        }

        // 1. Всегда отправляем НЕприглушённый моно-сигнал в ringBuffer (для DeepFilterNet / VAD / Parakeet)
        if inRight == nil && inStride == 1 {
            ring.write(inLeft, count: inFrames)
        } else if let right = inRight, inStride <= 2 {
            ring.writeDownmixed(left: inLeft, right: right, stride: inStride, frames: inFrames)
        } else {
            ring.writeDownmixedInterleaved(inLeft, frames: inFrames, channels: inStride)
        }

        // 2. В режиме озвучки (muteBehavior = .mutedWhenTapped) пробрасываем приглушённый оригинал в наушники
        guard passThroughEnabled else { return }

        let outBuffers = UnsafeMutableAudioBufferListPointer(outOutputData)
        guard !outBuffers.isEmpty else { return }

        let targetGain = duck.loadTargetGain()

        if outBuffers.count == 1 {
            let outBuf = outBuffers[0]
            guard let rawOut = outBuf.mData, outBuf.mDataByteSize > 0 else { return }
            let outCh = max(1, Int(outBuf.mNumberChannels))
            let outPtr = rawOut.assumingMemoryBound(to: Float.self)
            let totalOutFloats = Int(outBuf.mDataByteSize) / MemoryLayout<Float>.size
            let outFrames = totalOutFloats / outCh
            let frames = min(inFrames, outFrames)

            if outCh == 1 {
                for f in 0..<frames {
                    let g = duck.nextSmoothedGain(target: targetGain)
                    let idx = f * inStride
                    let mono = (inRight != nil) ? ((inLeft[idx] + inRight![idx]) * 0.5) : inLeft[idx]
                    outPtr[f] = mono * g
                }
            } else {
                for f in 0..<frames {
                    let g = duck.nextSmoothedGain(target: targetGain)
                    let idx = f * inStride
                    let l = inLeft[idx] * g
                    let r = (inRight != nil ? inRight![idx] : inLeft[idx]) * g
                    let base = f * outCh
                    outPtr[base] = l
                    outPtr[base + 1] = r
                    if outCh > 2 {
                        for c in 2..<outCh { outPtr[base + c] = 0 }
                    }
                }
            }

            if frames < outFrames {
                let tailFloats = (outFrames - frames) * outCh
                outPtr.advanced(by: frames * outCh).initialize(repeating: 0, count: tailFloats)
            }
        } else {
            // Non-interleaved выходной буфер (по каналу на AudioBuffer)
            guard let rawL = outBuffers[0].mData, let rawR = outBuffers[1].mData else { return }
            let outL = rawL.assumingMemoryBound(to: Float.self)
            let outR = rawR.assumingMemoryBound(to: Float.self)
            let framesL = Int(outBuffers[0].mDataByteSize) / MemoryLayout<Float>.size
            let framesR = Int(outBuffers[1].mDataByteSize) / MemoryLayout<Float>.size
            let outFrames = min(framesL, framesR)
            let frames = min(inFrames, outFrames)

            for f in 0..<frames {
                let g = duck.nextSmoothedGain(target: targetGain)
                let idx = f * inStride
                outL[f] = inLeft[idx] * g
                outR[f] = (inRight != nil ? inRight![idx] : inLeft[idx]) * g
            }

            if frames < outFrames {
                outL.advanced(by: frames).initialize(repeating: 0, count: outFrames - frames)
                outR.advanced(by: frames).initialize(repeating: 0, count: outFrames - frames)
            }
            if outBuffers.count > 2 {
                for bIdx in 2..<outBuffers.count {
                    if let extraPtr = outBuffers[bIdx].mData {
                        let extraCount = Int(outBuffers[bIdx].mDataByteSize) / MemoryLayout<Float>.size
                        extraPtr.assumingMemoryBound(to: Float.self).initialize(repeating: 0, count: extraCount)
                    }
                }
            }
        }
    }

    private func installOutputDeviceListenerLocked() {
        removeOutputDeviceListenerLocked()

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, let mode = self.activeMode else { return }
            let newUID = AudioDeviceCatalog.defaultOutputDeviceUID()
            guard newUID != self.activeOutputUID else { return }

            let passThrough = self.duckingPassThroughEnabled
            do {
                try self.startLocked(mode: mode, enableDuckingPassThrough: passThrough)
                let cb = self.onOutputDeviceChanged
                DispatchQueue.global(qos: .userInitiated).async {
                    cb?()
                }
            } catch {
                // При переключении AirPods новое устройство может инициализироваться с задержкой —
                // делаем отложенную повторную попытку, если пользователь сам не остановил захват
                let retryGen = self.lifecycleGeneration
                self.controlQueue.asyncAfter(deadline: .now() + .milliseconds(450)) { [weak self] in
                    guard let self,
                          self.lifecycleGeneration == retryGen,
                          self.activeMode == nil
                    else { return }
                    do {
                        try self.startLocked(mode: mode, enableDuckingPassThrough: passThrough)
                        let cb = self.onOutputDeviceChanged
                        DispatchQueue.global(qos: .userInitiated).async {
                            cb?()
                        }
                    } catch {
                        // Устройство так и не стало доступным — остаёмся в безопасном остановленном состоянии
                    }
                }
            }
        }

        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            controlQueue,
            block
        )
        if status == noErr {
            outputDeviceListenerBlock = block
        }
    }

    private func removeOutputDeviceListenerLocked() {
        guard let block = outputDeviceListenerBlock else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            controlQueue,
            block
        )
        outputDeviceListenerBlock = nil
    }

    // MARK: - Drain & Resample

    private func startDrainTimer(sampleRate: Double, passThroughEnabled: Bool) {
        let timer = DispatchSource.makeTimerSource(queue: drainQueue)
        timer.schedule(deadline: .now() + .milliseconds(40), repeating: .milliseconds(40))
        timer.setEventHandler { [weak self] in
            self?.drainAndConvert(inputSampleRate: sampleRate, passThroughEnabled: passThroughEnabled)
        }
        drainTimer = timer
        timer.resume()
    }

    private func drainAndConvert(inputSampleRate: Double, passThroughEnabled: Bool) {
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
            denoiserState: denoiserState,
            isDuckingPassThrough: passThroughEnabled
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
        lifecycleGeneration &+= 1
        removeOutputDeviceListenerLocked()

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

        activeMode = nil
        activeOutputUID = nil
        duckingEnvelope.setActive(false)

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
