import Foundation
import os

public nonisolated enum DenoiserProcessResult: Sendable {
    /// Model is loading in the background — raw audio can pass through unprocessed
    case warmingUp
    /// Model failed to initialize — raw audio passes through unprocessed
    case failed
    /// Model is active; array may be empty when fewer than one frame (480 samples) is buffered
    case processed([Float])
}

public nonisolated protocol AudioDenoiser: Sendable {
    /// Starts asynchronous background model initialization (idempotent, non-blocking)
    func prepareAsync()
    /// Accepts 48 kHz mono Float32 PCM and returns the denoising result (never blocks on model load)
    func process48k(_ samples: [Float]) -> DenoiserProcessResult
    /// Attenuation limit in dB (100 = maximum, 15–20 = gentle mode)
    func setAttenuationLimit(_ limitDb: Float)
    /// Clears the pending buffer and asynchronously frees the native model state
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

    /// Fast control state (lock held for nanoseconds only, never across C processing)
    private nonisolated struct ControlState: @unchecked Sendable {
        var generation: UInt64 = 0
        var attenLimDb: Float
        var lifecycle: Lifecycle = .idle
        var freshlyCreated: CreatedState?
    }

    /// Working C-engine state (acquired on background threads only, never on MainActor)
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

        // tract ONNX graph initialization requires an enlarged stack (8 MB) and runs fully in the background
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

                // If reset() was called while loading, free the newly created state instead of resurrecting it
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
            // Still adopt freshlyCreated into EngineState so the pointer is not dropped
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

        // Free native C state asynchronously so MainActor never waits on df_process_frame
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
