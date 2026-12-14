import Foundation
import os

public nonisolated protocol AudioDenoiser: Sendable {
    /// Принимает моно PCM 48 кГц Float32 и возвращает очищенный 48 кГц Float32
    func process48k(_ samples: [Float]) -> [Float]
    /// Порог подавления в дБ (100 = максимум, 15–20 = мягкий режим)
    func setAttenuationLimit(_ limitDb: Float)
    /// Сбрасывает накопленный буфер и освобождает внутреннее состояние модели
    func reset()
}

public nonisolated final class DeepFilterNetDenoiser: AudioDenoiser, @unchecked Sendable {
    private nonisolated struct State: @unchecked Sendable {
        var dfState: OpaquePointer?
        var frameLength: Int = 480
        var pending: [Float] = []
        var attenLimDb: Float
        var initFailed: Bool = false
    }

    private let lock: OSAllocatedUnfairLock<State>
    private let modelPath: String?

    public init(modelPath: String? = nil, attenuationLimitDb: Float = 100.0) {
        self.modelPath = modelPath
            ?? Bundle.main.path(forResource: "DeepFilterNet3_onnx", ofType: "tar.gz")
        self.lock = OSAllocatedUnfairLock(initialState: State(attenLimDb: attenuationLimitDb))
    }

    deinit {
        lock.withLock { s in
            if let st = s.dfState {
                df_free(st)
                s.dfState = nil
            }
        }
    }

    public func process48k(_ samples: [Float]) -> [Float] {
        guard !samples.isEmpty else { return [] }

        let needInit: (shouldCreate: Bool, atten: Float) = lock.withLock { s in
            if s.dfState == nil && !s.initFailed {
                return (true, s.attenLimDb)
            }
            return (false, s.attenLimDb)
        }

        if needInit.shouldCreate {
            guard let path = modelPath, FileManager.default.fileExists(atPath: path) else {
                print("[DeepFilterNet] Модель DeepFilterNet3_onnx.tar.gz не найдена в Bundle Resources")
                lock.withLock { $0.initFailed = true }
                return samples
            }

            let created = Self.createStateOnLargeStack(path: path, attenLimDb: needInit.atten)
            lock.withLock { s in
                if let created {
                    if s.dfState == nil {
                        s.dfState = created
                        if s.attenLimDb != needInit.atten {
                            df_set_atten_lim(created, s.attenLimDb)
                        }
                        let len = Int(df_get_frame_length(created))
                        s.frameLength = len > 0 ? len : 480
                    } else {
                        df_free(created)
                    }
                } else {
                    s.initFailed = true
                }
            }
        }

        return lock.withLock { s in
            guard let st = s.dfState else { return samples }

            s.pending.append(contentsOf: samples)
            let frameLen = s.frameLength
            let totalFrames = s.pending.count / frameLen
            guard totalFrames > 0 else { return [] }

            var output: [Float] = []
            output.reserveCapacity(totalFrames * frameLen)

            var frameIn = [Float](repeating: 0, count: frameLen)
            var frameOut = [Float](repeating: 0, count: frameLen)

            for frameIdx in 0..<totalFrames {
                let offset = frameIdx * frameLen
                for i in 0..<frameLen {
                    frameIn[i] = s.pending[offset + i]
                }

                _ = frameIn.withUnsafeMutableBufferPointer { inBuf in
                    frameOut.withUnsafeMutableBufferPointer { outBuf in
                        df_process_frame(st, inBuf.baseAddress, outBuf.baseAddress)
                    }
                }
                output.append(contentsOf: frameOut)
            }

            s.pending.removeFirst(totalFrames * frameLen)
            return output
        }
    }

    public func setAttenuationLimit(_ limitDb: Float) {
        lock.withLock { s in
            s.attenLimDb = limitDb
            if let st = s.dfState {
                df_set_atten_lim(st, limitDb)
            }
        }
    }

    public func reset() {
        lock.withLock { s in
            s.pending.removeAll(keepingCapacity: false)
            s.initFailed = false
            if let st = s.dfState {
                df_free(st)
                s.dfState = nil
            }
        }
    }

    private static func createStateOnLargeStack(path: String, attenLimDb: Float) -> OpaquePointer? {
        final class Box: @unchecked Sendable {
            var ptr: OpaquePointer?
        }

        let box = Box()
        let sem = DispatchSemaphore(value: 0)

        let thread = Thread {
            path.withCString { cPath in
                box.ptr = df_create(cPath, attenLimDb, nil)
            }
            sem.signal()
        }
        thread.stackSize = 8 * 1024 * 1024 // 8 MB для инициализации ONNX-графа в tract
        thread.qualityOfService = .userInitiated
        thread.start()

        sem.wait()
        return box.ptr
    }
}
