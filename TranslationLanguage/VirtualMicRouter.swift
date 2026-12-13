import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import os

public nonisolated enum VirtualMicError: LocalizedError {
    case blackHoleNotInstalled
    case physicalMicNotFound
    case audioUnitSetupFailed(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .blackHoleNotInstalled:
            return "BlackHole 2ch не найден. Установите через 'brew install blackhole-2ch' и выполните 'sudo killall coreaudiod'."
        case .physicalMicNotFound:
            return "Не найден физический микрофон для режима Bypass."
        case .audioUnitSetupFailed(let status):
            return "Не удалось привязать аудиоустройство (OSStatus \(status))."
        }
    }
}

public nonisolated final class VirtualMicRouter: @unchecked Sendable {
    private let outputEngine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private var bypassSourceNode: AVAudioSourceNode?
    private var outputSampleRate: Double = 48_000

    private let inputEngine = AVAudioEngine()
    private let bypassRing = FloatRingBuffer(capacity: 48_000)
    private let bypassEnabledLock = OSAllocatedUnfairLock(initialState: false)
    private var isStarted = false
    private var isInputRunning = false

    public init() {}

    deinit {
        stop()
    }

    public func start() throws {
        if isStarted { return }

        guard let blackHoleID = AudioDeviceCatalog.findBlackHole2chOutputDevice() else {
            throw VirtualMicError.blackHoleNotInstalled
        }

        // Привязываем выходной AVAudioEngine строго к BlackHole 2ch
        let outputNode = outputEngine.outputNode
        guard let outputUnit = outputNode.audioUnit else {
            throw VirtualMicError.audioUnitSetupFailed(-1)
        }

        var deviceID = blackHoleID
        let status = AudioUnitSetProperty(
            outputUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &deviceID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        guard status == noErr else {
            throw VirtualMicError.audioUnitSetupFailed(status)
        }

        let hwFormat = outputNode.outputFormat(forBus: 0)
        outputSampleRate = hwFormat.sampleRate > 0 ? hwFormat.sampleRate : 48_000

        guard let monoFormat = AVAudioFormat(
            standardFormatWithSampleRate: outputSampleRate,
            channels: 1
        ) else {
            throw VirtualMicError.audioUnitSetupFailed(-2)
        }

        // SourceNode для мгновенного Bypass микрофона (тишина, когда Bypass выключен)
        let ring = self.bypassRing
        let flagLock = self.bypassEnabledLock
        let sourceNode = AVAudioSourceNode(format: monoFormat) { _, _, frameCount, audioBufferList -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            let enabled = flagLock.withLock { $0 }

            for buffer in abl {
                guard let mData = buffer.mData else { continue }
                let ptr = mData.assumingMemoryBound(to: Float.self)
                let count = Int(frameCount)
                if enabled {
                    let read = ring.read(into: ptr, count: count)
                    if read < count {
                        ptr.advanced(by: read).initialize(repeating: 0, count: count - read)
                    }
                } else {
                    ptr.initialize(repeating: 0, count: count)
                }
            }
            return noErr
        }
        bypassSourceNode = sourceNode

        outputEngine.attach(playerNode)
        outputEngine.attach(sourceNode)
        outputEngine.connect(playerNode, to: outputEngine.mainMixerNode, format: monoFormat)
        outputEngine.connect(sourceNode, to: outputEngine.mainMixerNode, format: monoFormat)

        outputEngine.prepare()
        try outputEngine.start()
        playerNode.play()
        isStarted = true
    }

    public func stop() {
        setLiveMicBypass(false)
        if isInputRunning {
            inputEngine.inputNode.removeTap(onBus: 0)
            inputEngine.stop()
            isInputRunning = false
        }
        if isStarted {
            playerNode.stop()
            outputEngine.stop()
            isStarted = false
        }
        bypassRing.reset()
    }

    /// Отправляет короткий тестовый тон 440 Гц в BlackHole 2ch (для проверки в настройках Slack/Teams)
    public func playTestChime() throws {
        if !isStarted { try start() }

        let duration = 0.6
        let frames = Int(outputSampleRate * duration)
        var samples = [Float](repeating: 0, count: frames)
        for i in 0..<frames {
            let t = Double(i) / outputSampleRate
            let envelope = Float(min(1.0, Double(i) / 400.0) * min(1.0, Double(frames - i) / 800.0))
            samples[i] = sin(Float(2.0 * Double.pi * 440.0 * t)) * 0.25 * envelope
        }
        playPCM(samples, sampleRate: outputSampleRate)
    }

    /// Универсальный вход для проигрывания PCM-аудио в виртуальный микрофон (используется и в Stage 4 TTS)
    public func playPCM(_ samples: [Float], sampleRate: Double) {
        guard isStarted, !samples.isEmpty else { return }

        guard let inFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let outFormat = AVAudioFormat(standardFormatWithSampleRate: outputSampleRate, channels: 1),
              let inBuffer = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(samples.count))
        else { return }

        inBuffer.frameLength = AVAudioFrameCount(samples.count)
        if let dst = inBuffer.floatChannelData?[0] {
            samples.withUnsafeBufferPointer { src in
                dst.update(from: src.baseAddress!, count: samples.count)
            }
        }

        if abs(sampleRate - outputSampleRate) < 1.0 {
            playerNode.scheduleBuffer(inBuffer)
            if !playerNode.isPlaying { playerNode.play() }
            return
        }

        // Ресемплинг (например, 24 кГц от Pocket/Kokoro TTS -> 48 кГц BlackHole)
        guard let converter = AVAudioConverter(from: inFormat, to: outFormat) else { return }
        let ratio = outputSampleRate / sampleRate
        let outCap = AVAudioFrameCount(ceil(Double(samples.count) * ratio)) + 16
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: outCap) else { return }

        var fed = false
        var err: NSError?
        converter.convert(to: outBuffer, error: &err) { _, status in
            if fed {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return inBuffer
        }

        if err == nil, outBuffer.frameLength > 0 {
            playerNode.scheduleBuffer(outBuffer)
            if !playerNode.isPlaying { playerNode.play() }
        }
    }

    /// Включает/выключает прямой проброс вашего физического микрофона в BlackHole 2ch
    public func setLiveMicBypass(_ enabled: Bool) {
        if enabled {
            do {
                if !isStarted { try start() }
                try startPhysicalMicIfNeeded()
                bypassRing.reset()
                bypassEnabledLock.withLock { $0 = true }
            } catch {
                bypassEnabledLock.withLock { $0 = false }
            }
        } else {
            bypassEnabledLock.withLock { $0 = false }
            bypassRing.reset()
        }
    }

    private func startPhysicalMicIfNeeded() throws {
        if isInputRunning { return }

        guard let micID = AudioDeviceCatalog.findPhysicalInputDevice() else {
            throw VirtualMicError.physicalMicNotFound
        }

        let inputNode = inputEngine.inputNode
        if let inputUnit = inputNode.audioUnit {
            var dev = micID
            AudioUnitSetProperty(
                inputUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &dev,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
        }

        let micFormat = inputNode.outputFormat(forBus: 0)
        guard let targetMono = AVAudioFormat(standardFormatWithSampleRate: outputSampleRate, channels: 1),
              let converter = AVAudioConverter(from: micFormat, to: targetMono)
        else { return }

        let ring = self.bypassRing
        let flagLock = self.bypassEnabledLock

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: micFormat) { buffer, _ in
            guard flagLock.withLock({ $0 }) else { return }

            let ratio = targetMono.sampleRate / micFormat.sampleRate
            let outCap = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 16
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetMono, frameCapacity: outCap) else { return }

            var fed = false
            var err: NSError?
            converter.convert(to: outBuf, error: &err) { _, status in
                if fed {
                    status.pointee = .noDataNow
                    return nil
                }
                fed = true
                status.pointee = .haveData
                return buffer
            }

            if err == nil, let ch = outBuf.floatChannelData?[0], outBuf.frameLength > 0 {
                ring.write(ch, count: Int(outBuf.frameLength))
            }
        }

        inputEngine.prepare()
        try inputEngine.start()
        isInputRunning = true
    }
}
