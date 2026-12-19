import Foundation
import os

public nonisolated enum DenoiserProcessResult: Sendable {
    /// Модель загружается в фоне — аудио можно пропустить без обработки
    case warmingUp
    /// Не удалось загрузить модель — аудио пропущено без обработки
    case failed
    /// Модель активна; массив может быть пустым, если накоплено меньше одного кадра (480 сэмплов)
    case processed([Float])
}

public nonisolated protocol AudioDenoiser: Sendable {
    /// Запускает асинхронную инициализацию модели в фоне (идемпотентно, не блокирует вызывающий поток)
    func prepareAsync()
    /// Принимает моно PCM 48 кГц Float32 и возвращает результат обработки (не блокирует на загрузке)
    func process48k(_ samples: [Float]) -> DenoiserProcessResult
    /// Порог подавления в дБ (100 = максимум, 15–20 = мягкий режим)
    func setAttenuationLimit(_ limitDb: Float)
    /// Сбрасывает накопленный буфер и асинхронно освобождает внутреннее состояние модели
    func reset()
}

public nonisolated final class DeepFilterNetDenoiser: AudioDenoiser, @unchecked Sendable {
    private nonisolated enum Lifecycle: Equatable {
        case idle
        case loading(UInt64)
        case ready
        case failed
    }

    private nonisolated struct UncheckedPointerBox: @unchecked Sendable {
        let ptr: OpaquePointer
    }

    private nonisolated struct CreatedState: @unchecked Sendable {
        let ptr: OpaquePointer
        let generation: UInt64
        let initialAttenLimDb: Float
    }

    /// Быстрое управляющее состояние (лок держится наносекунды, никогда во время C-обработки)
    private nonisolated struct ControlState: @unchecked Sendable {
        var generation: UInt64 = 0
        var attenLimDb: Float
        var lifecycle: Lifecycle = .idle
        var freshlyCreated: CreatedState?
    }

    /// Рабочее состояние C-движка (захватывается только на фоновых потоках, никогда на MainActor)
    private nonisolated struct EngineState: @unchecked Sendable {
        var dfState: OpaquePointer?
        var stateGeneration: UInt64 = 0
        var appliedAttenLimDb: Float = 100.0
        var frameLength: Int = 480
        var pending: [Float] = []
        var frameIn: [Float] = []
        var frameOut: [Float] = []
    }

    private let controlLock: OSAllocatedUnfairLock<ControlState>
    private let engineLock = OSAllocatedUnfairLock(initialState: EngineState())
    private let cleanupQueue = DispatchQueue(label: "com.synctranslator.dfn.cleanup", qos: .utility)
    private let modelPath: String?

    public init(modelPath: String? = nil, attenuationLimitDb: Float = 100.0) {
        self.modelPath = modelPath
            ?? Bundle.main.path(forResource: "DeepFilterNet3_onnx", ofType: "tar.gz")
        self.controlLock = OSAllocatedUnfairLock(initialState: ControlState(attenLimDb: attenuationLimitDb))
    }

    deinit {
        let orphaned = controlLock.withLock { s -> UncheckedPointerBox? in
            let box = s.freshlyCreated.map { UncheckedPointerBox(ptr: $0.ptr) }
            s.freshlyCreated = nil
            return box
        }
        if let orphaned {
            df_free(orphaned.ptr)
        }
        engineLock.withLock { e in
            if let st = e.dfState {
                df_free(st)
                e.dfState = nil
            }
        }
    }

    public func prepareAsync() {
        let initRequest: (generation: UInt64, atten: Float)? = controlLock.withLock { s in
            guard s.lifecycle == .idle else { return nil }
            s.lifecycle = .loading(s.generation)
            return (s.generation, s.attenLimDb)
        }
        guard let initRequest else { return }

        guard let path = modelPath, FileManager.default.fileExists(atPath: path) else {
            print("[DeepFilterNet] Модель DeepFilterNet3_onnx.tar.gz не найдена в Bundle Resources")
            controlLock.withLock { s in
                if s.generation == initRequest.generation {
                    s.lifecycle = .failed
                }
            }
            return
        }

        // Инициализация ONNX-графа в tract требует увеличенный стек (8 МБ) и выполняется полностью в фоне
        let thread = Thread { [weak self] in
            let createdPtr: OpaquePointer? = path.withCString { cPath in
                df_create(cPath, initRequest.atten, nil)
            }

            guard let self else {
                if let createdPtr { df_free(createdPtr) }
                return
            }

            let ptrToFree: UncheckedPointerBox? = self.controlLock.withLock { s in
                guard let createdPtr else {
                    if s.generation == initRequest.generation {
                        s.lifecycle = .failed
                    }
                    return nil
                }

                // Если за время загрузки вызвали reset() — освобождаем созданный экземпляр, не «воскрешая» его
                guard s.generation == initRequest.generation,
                      s.lifecycle == .loading(initRequest.generation)
                else {
                    return UncheckedPointerBox(ptr: createdPtr)
                }

                s.freshlyCreated = CreatedState(
                    ptr: createdPtr,
                    generation: initRequest.generation,
                    initialAttenLimDb: initRequest.atten
                )
                s.lifecycle = .ready
                return nil
            }

            if let ptrToFree {
                df_free(ptrToFree.ptr)
            }
        }
        thread.name = "com.synctranslator.dfn.init"
        thread.stackSize = 8 * 1024 * 1024
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    public func process48k(_ samples: [Float]) -> DenoiserProcessResult {
        let snapshot = controlLock.withLock { s -> (Lifecycle, UInt64, Float, CreatedState?) in
            let created = s.freshlyCreated
            s.freshlyCreated = nil
            return (s.lifecycle, s.generation, s.attenLimDb, created)
        }

        let (lifecycle, currentGen, targetAtten, freshlyCreated) = snapshot

        switch lifecycle {
        case .idle:
            if let freshlyCreated {
                df_free(freshlyCreated.ptr)
            }
            prepareAsync()
            return .warmingUp

        case .loading:
            if let freshlyCreated {
                df_free(freshlyCreated.ptr)
            }
            return .warmingUp

        case .failed:
            if let freshlyCreated {
                df_free(freshlyCreated.ptr)
            }
            return .failed

        case .ready:
            break
        }

        guard !samples.isEmpty else {
            // Всё равно забираем freshlyCreated в EngineState, чтобы не потерять указатель
            if let freshlyCreated {
                installFreshState(freshlyCreated, currentGen: currentGen)
            }
            return .processed([])
        }

        return engineLock.withLock { e in
            if let created = freshlyCreated {
                if let old = e.dfState {
                    df_free(old)
                    e.dfState = nil
                }
                if created.generation == currentGen {
                    Self.adopt(created, into: &e)
                } else {
                    df_free(created.ptr)
                }
            }

            if let st = e.dfState, e.stateGeneration != currentGen {
                df_free(st)
                e.dfState = nil
                e.pending.removeAll(keepingCapacity: false)
            }

            guard let st = e.dfState else {
                return .warmingUp
            }

            if e.appliedAttenLimDb != targetAtten {
                df_set_atten_lim(st, targetAtten)
                e.appliedAttenLimDb = targetAtten
            }

            e.pending.append(contentsOf: samples)
            let frameLen = e.frameLength
            let totalFrames = e.pending.count / frameLen
            guard totalFrames > 0 else { return .processed([]) }

            var output: [Float] = []
            output.reserveCapacity(totalFrames * frameLen)

            if e.frameIn.count != frameLen {
                e.frameIn = [Float](repeating: 0, count: frameLen)
            }
            if e.frameOut.count != frameLen {
                e.frameOut = [Float](repeating: 0, count: frameLen)
            }

            for frameIdx in 0..<totalFrames {
                let offset = frameIdx * frameLen
                e.pending.withUnsafeBufferPointer { pendingBuf in
                    e.frameIn.withUnsafeMutableBufferPointer { inBuf in
                        inBuf.baseAddress!.update(
                            from: pendingBuf.baseAddress!.advanced(by: offset),
                            count: frameLen
                        )
                    }
                }

                _ = e.frameIn.withUnsafeMutableBufferPointer { inBuf in
                    e.frameOut.withUnsafeMutableBufferPointer { outBuf in
                        df_process_frame(st, inBuf.baseAddress, outBuf.baseAddress)
                    }
                }
                output.append(contentsOf: e.frameOut)
            }

            e.pending.removeFirst(totalFrames * frameLen)
            return .processed(output)
        }
    }

    public func setAttenuationLimit(_ limitDb: Float) {
        controlLock.withLock { s in
            s.attenLimDb = limitDb
        }
    }

    public func reset() {
        let (newGen, orphaned) = controlLock.withLock { s -> (UInt64, UncheckedPointerBox?) in
            s.generation &+= 1
            s.lifecycle = .idle
            let box = s.freshlyCreated.map { UncheckedPointerBox(ptr: $0.ptr) }
            s.freshlyCreated = nil
            return (s.generation, box)
        }

        // Освобождение C-состояния выполняется асинхронно, чтобы MainActor не ждал df_process_frame
        cleanupQueue.async { [weak self] in
            if let orphaned {
                df_free(orphaned.ptr)
            }
            guard let self else { return }
            self.engineLock.withLock { e in
                if let st = e.dfState, e.stateGeneration < newGen {
                    df_free(st)
                    e.dfState = nil
                    e.pending.removeAll(keepingCapacity: false)
                    e.frameIn.removeAll(keepingCapacity: false)
                    e.frameOut.removeAll(keepingCapacity: false)
                }
            }
        }
    }

    private func installFreshState(_ created: CreatedState, currentGen: UInt64) {
        engineLock.withLock { e in
            if let old = e.dfState {
                df_free(old)
                e.dfState = nil
            }
            if created.generation == currentGen {
                Self.adopt(created, into: &e)
            } else {
                df_free(created.ptr)
            }
        }
    }

    private static func adopt(_ created: CreatedState, into e: inout EngineState) {
        e.dfState = created.ptr
        e.stateGeneration = created.generation
        e.appliedAttenLimDb = created.initialAttenLimDb
        let len = Int(df_get_frame_length(created.ptr))
        e.frameLength = len > 0 ? len : 480
        e.pending.removeAll(keepingCapacity: true)
        e.frameIn = [Float](repeating: 0, count: e.frameLength)
        e.frameOut = [Float](repeating: 0, count: e.frameLength)
    }
}
