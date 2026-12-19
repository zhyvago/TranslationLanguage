import AppKit
import Combine
import SwiftUI

@main
struct SyncTranslatorApp: App {
    @StateObject private var vm = TranslatorAppViewModel()

    var body: some Scene {
        MenuBarExtra("Translator", systemImage: "character.bubble") {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Button(vm.isLoaded ? "Unload Model" : "Load TranslateGemma 4B") {
                        Task { await vm.toggleModel() }
                    }
                    .disabled(vm.isBusy || vm.isLoadingAudioModels)

                    if let progress = vm.downloadProgress {
                        Text("\(Int(progress * 100))%")
                            .font(.caption.monospacedDigit())
                    }
                }

                if !vm.hasAccessibilityPermission {
                    Button("Grant Accessibility Permission (for Slack/Teams)") {
                        vm.requestAccessibility()
                    }
                    .buttonStyle(.borderedProminent)
                }

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text("Translate to:")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 78, alignment: .leading)
                        Picker("Translate to", selection: $vm.targetLanguageCode) {
                            ForEach(LanguageDetector.supportedTargetLanguages) { lang in
                                Text("\(lang.flag) \(lang.localizedName)").tag(lang.code)
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                    }

                    HStack(spacing: 8) {
                        Text("Chat reply:")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 78, alignment: .leading)
                        Picker("Chat reply", selection: $vm.chatReplyLanguageCode) {
                            ForEach(LanguageDetector.supportedTargetLanguages) { lang in
                                Text("\(lang.flag) \(lang.localizedName)").tag(lang.code)
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                    }
                }

                Group {
                    Text("⌥⌘T — translate selection to HUD")
                    Text("⌥⌘R — translate & replace in input field")
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                Divider()

                TextEditor(text: $vm.inputText)
                    .frame(height: 64)
                    .font(.body)
                    .border(Color.secondary.opacity(0.3))

                Button("Test Translation") {
                    Task { await vm.runManualTranslation() }
                }
                .disabled(!vm.isLoaded || vm.isBusy)

                ScrollView {
                    Text(vm.outputText.isEmpty ? "Translation will appear here..." : vm.outputText)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 70)

                if !vm.statusLine.isEmpty {
                    Text(vm.statusLine)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Text("Audio Capture & Routing")
                        .font(.caption.weight(.semibold))

                    Toggle("Fallback capture (all system audio)", isOn: $vm.useSystemTapFallback)
                        .font(.caption)
                        .disabled(vm.isTapRunning)

                    Toggle("DeepFilterNet3 denoiser (CPU 48 kHz)", isOn: $vm.isDenoiserEnabled)
                        .font(.caption)

                    if vm.isDenoiserEnabled {
                        Picker("Strength:", selection: $vm.denoiserAttenLimDb) {
                            Text("Soft (18 dB)").tag(Float(18.0))
                            Text("Max (100 dB)").tag(Float(100.0))
                        }
                        .pickerStyle(.segmented)
                        .controlSize(.small)
                    }

                    HStack {
                        Button(vm.isTapRunning ? "Stop Capture" : "Start Slack/Teams Capture") {
                            vm.toggleIncomingTap()
                        }
                        ProgressView(value: Double(vm.incomingLevel), total: 1.0)
                            .frame(width: 110)
                    }

                    HStack {
                        Button("Test Tone → BlackHole") {
                            vm.sendTestToneToBlackHole()
                        }
                        Button(vm.isMicBypassOn ? "Bypass: ON" : "Bypass: OFF") {
                            vm.toggleMicBypass()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(vm.isMicBypassOn ? .green : .gray)
                    }

                    if !vm.audioStatus.isEmpty {
                        Text(vm.audioStatus)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Text("Live Subtitles")
                        .font(.caption.weight(.semibold))

                    Toggle("Label speakers (Speaker 1, 2…)", isOn: $vm.isDiarizationEnabled)
                        .font(.caption)
                        .disabled(vm.isSubtitlesRunning || vm.isLoadingAudioModels)

                    Toggle("Live draft translation (experimental)", isOn: $vm.isDraftTranslationEnabled)
                        .font(.caption)

                    Toggle("Voiceover (TTS + Ducking)", isOn: Binding(
                        get: { vm.isVoiceoverEnabled },
                        set: { newValue in
                            Task { await vm.setVoiceoverEnabled(newValue) }
                        }
                    ))
                    .font(.caption)
                    .disabled(vm.isLoadingVoiceover)

                    if vm.isVoiceoverEnabled {
                        Toggle("Duck original call audio", isOn: $vm.isDuckingEnabled)
                            .font(.caption)

                        if vm.isDuckingEnabled {
                            Picker("Ducking:", selection: $vm.duckingAttenuationDb) {
                                Text("-12 dB").tag(Float(12.0))
                                Text("-15 dB").tag(Float(15.0))
                                Text("-18 dB").tag(Float(18.0))
                            }
                            .pickerStyle(.segmented)
                            .controlSize(.small)
                        }
                    }

                    if !vm.ttsStatus.isEmpty {
                        Text(vm.ttsStatus)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Button(vm.isSubtitlesRunning ? "Stop Subtitles" : "Start Subtitles (Auto → \(vm.targetLanguageCode.uppercased()))") {
                        Task { await vm.toggleLiveSubtitles() }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(vm.isSubtitlesRunning ? .red : .blue)
                    .disabled(vm.isLoadingAudioModels || vm.isBusy)

                    if !vm.subtitlesStatus.isEmpty {
                        Text(vm.subtitlesStatus)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Divider()

                Button("Quit") {
                    vm.shutdown()
                    NSApplication.shared.terminate(nil)
                }
            }
            .padding(12)
            .frame(width: 390)
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
final class TranslatorAppViewModel: ObservableObject {
    private static let targetLangDefaultsKey = "SyncTranslator.targetLanguageCode"
    private static let replyLangDefaultsKey = "SyncTranslator.chatReplyLanguageCode"

    // Language preferences (persisted in UserDefaults)
    @Published var targetLanguageCode: String {
        didSet {
            guard targetLanguageCode != oldValue else { return }
            UserDefaults.standard.set(targetLanguageCode, forKey: Self.targetLangDefaultsKey)
            if chatReplyLanguageCode == targetLanguageCode {
                chatReplyLanguageCode = (oldValue != targetLanguageCode)
                    ? oldValue
                    : (targetLanguageCode == "en" ? "ru" : "en")
            }
            subtitlePipeline.setTargetLanguageCode(targetLanguageCode)
            if subtitlesWindow.viewModel.targetLanguageCode != targetLanguageCode {
                subtitlesWindow.viewModel.targetLanguageCode = targetLanguageCode
            }
            subtitlesWindow.viewModel.lastError = ""
            if isSubtitlesRunning {
                subtitlesStatus = activeSubtitlesStatus()
            }
        }
    }
    @Published var chatReplyLanguageCode: String {
        didSet {
            guard chatReplyLanguageCode != oldValue else { return }
            UserDefaults.standard.set(chatReplyLanguageCode, forKey: Self.replyLangDefaultsKey)
            if chatReplyLanguageCode == targetLanguageCode {
                targetLanguageCode = (oldValue != chatReplyLanguageCode)
                    ? oldValue
                    : (chatReplyLanguageCode == "en" ? "ru" : "en")
            }
        }
    }

    // Stages 0–1 (text & chat translation)
    @Published var inputText = "Please take a look at the WebView update PR — focus is lost on iOS after dismissing the modal."
    @Published var outputText = ""
    @Published var statusLine = ""
    @Published var isLoaded = false
    @Published var isBusy = false
    @Published var downloadProgress: Double?
    @Published var hasAccessibilityPermission = false

    // Stage 2 (audio routing + optional DeepFilterNet3 denoiser)
    @Published var isTapRunning = false
    @Published var incomingLevel: Float = 0
    @Published var audioStatus = ""
    @Published var isMicBypassOn = false
    @Published var useSystemTapFallback = false
    @Published var isDenoiserEnabled = false {
        didSet { incomingTap.setDenoiserEnabled(isDenoiserEnabled) }
    }
    @Published var denoiserAttenLimDb: Float = 100.0 {
        didSet { denoiser.setAttenuationLimit(denoiserAttenLimDb) }
    }

    // Stage 3 (live subtitles + speaker diarization)
    @Published var isSubtitlesRunning = false
    @Published var isLoadingAudioModels = false
    @Published var isDiarizationEnabled = true
    @Published var isDraftTranslationEnabled = false {
        didSet {
            if isDraftTranslationEnabled != oldValue {
                subtitlePipeline.setDraftTranslationEnabled(isDraftTranslationEnabled)
                if subtitlesWindow.viewModel.enableDraftTranslation != isDraftTranslationEnabled {
                    subtitlesWindow.viewModel.enableDraftTranslation = isDraftTranslationEnabled
                }
            }
        }
    }
    @Published var subtitlesStatus = ""

    // Stage 3+ (synchronous TTS voiceover + adaptive speedup + Core Audio ducking)
    @Published var isVoiceoverEnabled = false
    @Published var isLoadingVoiceover = false
    @Published var isDuckingEnabled = true {
        didSet {
            guard isDuckingEnabled != oldValue else { return }
            applyDuckingRoutingState()
        }
    }
    @Published var duckingAttenuationDb: Float = 15.0 {
        didSet {
            incomingTap.setDuckingAttenuationDb(duckingAttenuationDb)
        }
    }
    @Published var ttsStatus = ""

    private let engine = TranslationEngine(preset: .fast4Bit, cacheLimitMB: 256)
    private let hud = TranslationHUDController()
    private let incomingTap = IncomingCallTap()
    private let denoiser = DeepFilterNetDenoiser(attenuationLimitDb: 100.0)
    private let virtualMic = VirtualMicRouter()
    private let ttsPlayer = AdaptiveTTSPlayer(synthesizer: SystemSpeechSynthesizer())
    private let subtitlePipeline: LiveSubtitlePipeline
    private let subtitlesWindow = LiveSubtitlesWindowController()
    private var spokenEntryIDs: Set<UUID> = []
    private var voiceoverToggleGeneration: UInt64 = 0
    private var activeTask: Task<Void, Never>?

    init() {
        let savedTarget = UserDefaults.standard.string(forKey: Self.targetLangDefaultsKey) ?? "ru"
        let validTarget = LanguageDetector.supportedTargetCodes.contains(savedTarget) ? savedTarget : "ru"
        let savedReply = UserDefaults.standard.string(forKey: Self.replyLangDefaultsKey)
            ?? (validTarget == "en" ? "ru" : "en")
        let validReply = LanguageDetector.supportedTargetCodes.contains(savedReply)
            ? savedReply
            : (validTarget == "en" ? "ru" : "en")
        self.targetLanguageCode = validTarget
        self.chatReplyLanguageCode = (validReply == validTarget) ? (validTarget == "en" ? "ru" : "en") : validReply

        self.subtitlePipeline = LiveSubtitlePipeline(translationEngine: engine)
        self.subtitlePipeline.setTargetLanguageCode(validTarget)
        self.subtitlesWindow.viewModel.targetLanguageCode = validTarget
        incomingTap.setDenoiser(denoiser)
        incomingTap.setDuckingAttenuationDb(duckingAttenuationDb)

        let tap = self.incomingTap
        let tts = self.ttsPlayer

        incomingTap.onOutputDeviceChanged = {
            tts.restartAudioEngine()
        }

        ttsPlayer.onSpeakingStateChanged = { isSpeaking in
            tap.setDuckingActive(isSpeaking)
        }
        ttsPlayer.onTelemetry = { [weak self] telemetry in
            guard let vm = self else { return }
            Task { @MainActor in
                vm.subtitlesWindow.viewModel.ttsTelemetry = telemetry
                if telemetry.isActive {
                    let speakingTag = telemetry.isSpeaking ? " · speaking" : ""
                    let dropTag = telemetry.droppedCount > 0 ? " · dropped \(telemetry.droppedCount)" : ""
                    vm.ttsStatus = String(
                        format: "%@ | %.2fx | queue %.1fs%@%@",
                        telemetry.voiceName,
                        telemetry.currentRate,
                        telemetry.backlogSeconds,
                        speakingTag,
                        dropTag
                    )
                }
            }
        }
        ttsPlayer.onError = { [weak self] message in
            guard let vm = self else { return }
            Task { @MainActor in
                vm.ttsStatus = message
                vm.subtitlesWindow.viewModel.lastError = message
            }
        }

        subtitlesWindow.viewModel.onDraftTranslationChanged = { [weak self] enabled in
            guard let self else { return }
            if self.isDraftTranslationEnabled != enabled {
                self.isDraftTranslationEnabled = enabled
            }
            self.subtitlePipeline.setDraftTranslationEnabled(enabled)
        }
        subtitlesWindow.viewModel.onVoiceoverToggleChanged = { [weak self] enabled in
            guard let self else { return }
            if self.isVoiceoverEnabled != enabled {
                Task { await self.setVoiceoverEnabled(enabled) }
            }
        }
        subtitlesWindow.viewModel.onTargetLanguageChanged = { [weak self] newCode in
            guard let self else { return }
            if self.targetLanguageCode != newCode {
                self.targetLanguageCode = newCode
            }
        }
        hasAccessibilityPermission = SelectionBridge.ensureAccessibilityPermission(prompt: false)
        GlobalHotKeyManager.shared.register { [weak self] action in
            self?.handleHotKey(action)
        }
    }

    func shutdown() {
        activeTask?.cancel()
        incomingTap.onPCM16kChunk = nil
        incomingTap.onOutputDeviceChanged = nil
        incomingTap.stop()
        virtualMic.stop()
        subtitlesWindow.hide()
        let pipeline = self.subtitlePipeline
        let tts = self.ttsPlayer
        Task {
            await pipeline.stop()
            await tts.stopAndUnload()
        }
        GlobalHotKeyManager.shared.unregister()
    }

    func requestAccessibility() {
        hasAccessibilityPermission = SelectionBridge.ensureAccessibilityPermission(prompt: true)
    }

    func toggleModel() async {
        isBusy = true
        defer { isBusy = false }

        if isLoaded {
            if isSubtitlesRunning {
                await stopLiveSubtitles()
            }
            await engine.unloadModel()
            isLoaded = false
            statusLine = "Model unloaded"
            return
        }

        await ensureModelLoaded()
    }

    func runManualTranslation() async {
        isBusy = true
        outputText = ""
        defer { isBusy = false }

        let pair = resolveTextTranslationPair(for: inputText)
        do {
            let result = try await engine.translate(
                inputText,
                sourceLanguageCode: pair.sourceCode,
                targetLanguageCode: pair.targetCode
            ) { [weak self] chunk in
                guard let viewModel = self else { return }
                Task { @MainActor in
                    viewModel.outputText += chunk
                }
            }
            statusLine = formatMetrics(result.metrics)
        } catch {
            statusLine = "Error: \(error.localizedDescription)"
        }
    }

    // MARK: - Stage 2: Audio Loop

    func toggleIncomingTap() {
        if isTapRunning {
            if isSubtitlesRunning {
                Task { await stopLiveSubtitles() }
            }
            incomingTap.stop()
            isTapRunning = false
            incomingLevel = 0
            audioStatus = "Capture stopped"
            return
        }

        incomingTap.onTelemetry = { [weak self] telemetry in
            guard let vm = self else { return }
            Task { @MainActor in
                vm.incomingLevel = telemetry.rmsLevel
                if telemetry.isAllZeroStream {
                    vm.audioStatus = "All zeros — check System Audio Recording in macOS Settings"
                } else {
                    let apps = telemetry.capturedProcessNames.joined(separator: ", ")
                    let dfnSuffix: String
                    switch telemetry.denoiserState {
                    case .off:
                        dfnSuffix = ""
                    case .warmingUp:
                        dfnSuffix = " | DFN loading..."
                    case .active(let ms):
                        dfnSuffix = String(format: " | DFN %.1fms/40ms", ms)
                    case .failed:
                        dfnSuffix = " | DFN: load failed"
                    }
                    let duckSuffix = telemetry.isDuckingPassThrough ? " | Ducking" : ""
                    vm.audioStatus = "Capturing: \(apps) (\(Int(telemetry.inputSampleRate)) Hz → 16 kHz)\(dfnSuffix)\(duckSuffix)"
                }
            }
        }

        do {
            let mode: TapCaptureMode = useSystemTapFallback ? .systemExcludingSelf : .slackAndTeamsOnly
            let enableDuckPassThrough = isVoiceoverEnabled && isDuckingEnabled
            try incomingTap.start(mode: mode, enableDuckingPassThrough: enableDuckPassThrough)
            isTapRunning = true
        } catch {
            audioStatus = error.localizedDescription
        }
    }

    func sendTestToneToBlackHole() {
        do {
            try virtualMic.playTestChime()
            audioStatus = "440 Hz test tone sent to BlackHole 2ch"
        } catch {
            audioStatus = error.localizedDescription
        }
    }

    func toggleMicBypass() {
        isMicBypassOn.toggle()
        virtualMic.setLiveMicBypass(isMicBypassOn)
        audioStatus = isMicBypassOn ? "Bypass ON (mic → BlackHole 2ch)" : "Bypass OFF"
    }

    // MARK: - Stage 3: Live Subtitles & Speaker Diarization

    func toggleLiveSubtitles() async {
        if isSubtitlesRunning {
            await stopLiveSubtitles()
            return
        }

        isLoadingAudioModels = true
        subtitlesStatus = "Preparing VAD, Parakeet, Diarizer & TranslateGemma..."

        do {
            if !isLoaded {
                await ensureModelLoaded()
            }
            guard isLoaded else {
                isLoadingAudioModels = false
                subtitlesStatus = "Load TranslateGemma first"
                return
            }

            try await subtitlePipeline.loadAudioModels(
                includeDiarizer: isDiarizationEnabled
            ) { [weak self] msg in
                guard let vm = self else { return }
                Task { @MainActor in vm.subtitlesStatus = msg }
            }

            let pipeline = self.subtitlePipeline
            incomingTap.onPCM16kChunk = { chunk in
                pipeline.enqueuePCM16k(chunk)
            }

            // If voiceover is already toggled on, lazily start TTS BEFORE starting the tap
            // so Core Audio registers this app's process and excludes it from systemExcludingSelf
            if isVoiceoverEnabled && !ttsPlayer.isRunning {
                await setVoiceoverEnabled(true)
            }

            if !isTapRunning {
                toggleIncomingTap()
            }
            guard isTapRunning else {
                isLoadingAudioModels = false
                subtitlesStatus = audioStatus
                return
            }

            spokenEntryIDs.removeAll()

            subtitlesWindow.show(
                onClear: {
                    Task { await pipeline.resetSpeakers() }
                },
                onClose: { [weak self] in
                    guard let vm = self else { return }
                    Task { @MainActor in await vm.stopLiveSubtitles() }
                }
            )

            try await subtitlePipeline.start(
                targetLanguageCode: targetLanguageCode,
                enableDiarization: isDiarizationEnabled,
                enableDraftTranslation: isDraftTranslationEnabled,
                onStateChange: { [weak self] state in
                    guard let vm = self else { return }
                    Task { @MainActor in
                        vm.subtitlesWindow.viewModel.speechState = state
                    }
                },
                onDraftUpdate: { [weak self] draft in
                    guard let vm = self else { return }
                    Task { @MainActor in
                        vm.subtitlesWindow.viewModel.updateDraft(draft)
                    }
                },
                onEntryUpsert: { [weak self] entry in
                    guard let vm = self else { return }
                    Task { @MainActor in
                        vm.subtitlesWindow.viewModel.upsert(entry)
                        vm.enqueueVoiceoverIfFinal(entry)
                    }
                },
                onError: { [weak self] message in
                    guard let vm = self else { return }
                    Task { @MainActor in
                        vm.subtitlesWindow.viewModel.lastError = message
                    }
                }
            )

            isSubtitlesRunning = true
            subtitlesStatus = activeSubtitlesStatus()
        } catch {
            subtitlesStatus = "Error: \(error.localizedDescription)"
        }

        isLoadingAudioModels = false
    }

    func stopLiveSubtitles() async {
        incomingTap.onPCM16kChunk = nil
        await subtitlePipeline.stop()
        if isVoiceoverEnabled || ttsPlayer.isRunning {
            await setVoiceoverEnabled(false)
        }
        spokenEntryIDs.removeAll()
        subtitlesWindow.hide()
        subtitlesWindow.viewModel.updateDraft(nil)
        subtitlesWindow.viewModel.speechState = .idle
        isSubtitlesRunning = false
        subtitlesStatus = "Subtitles stopped"
    }

    // MARK: - Block 2: Synchronous Voiceover (TTS + Adaptive TimePitch + Core Audio Ducking)

    func setVoiceoverEnabled(_ enabled: Bool) async {
        voiceoverToggleGeneration &+= 1
        let myGen = voiceoverToggleGeneration

        if enabled {
            isLoadingVoiceover = true
            subtitlesWindow.viewModel.isLoadingVoiceover = true
            ttsStatus = "Loading TTS..."

            do {
                // 1. Start the voiceover AVAudioEngine first so Core Audio registers our PID
                try await ttsPlayer.start { [weak self] msg in
                    guard let vm = self else { return }
                    Task { @MainActor in vm.ttsStatus = msg }
                }

                // Roll back if the user turned off voiceover while TTS was still loading
                guard voiceoverToggleGeneration == myGen else {
                    await ttsPlayer.stopAndUnload()
                    return
                }

                isVoiceoverEnabled = true
                if subtitlesWindow.viewModel.isVoiceoverEnabled != true {
                    subtitlesWindow.viewModel.isVoiceoverEnabled = true
                }

                // 2. Switch Process Tap into mutedWhenTapped + ducking pass-through mode
                applyDuckingRoutingState()
            } catch {
                guard voiceoverToggleGeneration == myGen else { return }
                isVoiceoverEnabled = false
                if subtitlesWindow.viewModel.isVoiceoverEnabled != false {
                    subtitlesWindow.viewModel.isVoiceoverEnabled = false
                }
                ttsStatus = "TTS error: \(error.localizedDescription)"
                subtitlesWindow.viewModel.lastError = ttsStatus
            }

            if voiceoverToggleGeneration == myGen {
                isLoadingVoiceover = false
                subtitlesWindow.viewModel.isLoadingVoiceover = false
            }
        } else {
            isVoiceoverEnabled = false
            isLoadingVoiceover = false
            subtitlesWindow.viewModel.isLoadingVoiceover = false
            if subtitlesWindow.viewModel.isVoiceoverEnabled != false {
                subtitlesWindow.viewModel.isVoiceoverEnabled = false
            }
            // Return the tap to .unmuted first so call audio routes directly right away
            try? incomingTap.setDuckingPassThroughEnabled(false)
            await ttsPlayer.stopAndUnload()
            if voiceoverToggleGeneration == myGen {
                subtitlesWindow.viewModel.ttsTelemetry = .inactive
                ttsStatus = ""
            }
        }
    }

    private func applyDuckingRoutingState() {
        let shouldDuckPassThrough = isVoiceoverEnabled && isDuckingEnabled
        do {
            try incomingTap.setDuckingPassThroughEnabled(shouldDuckPassThrough)
        } catch {
            ttsStatus = "Ducking unavailable: \(error.localizedDescription)"
            subtitlesWindow.viewModel.lastError = ttsStatus
        }
    }

    private func enqueueVoiceoverIfFinal(_ entry: SubtitleEntry) {
        guard isVoiceoverEnabled,
              !entry.isStreaming,
              entry.sourceLanguageCode != entry.targetLanguageCode,
              !entry.translatedText.isEmpty,
              !spokenEntryIDs.contains(entry.id)
        else { return }

        spokenEntryIDs.insert(entry.id)
        if spokenEntryIDs.count > 200 {
            spokenEntryIDs.removeAll(keepingCapacity: true)
            spokenEntryIDs.insert(entry.id)
        }
        ttsPlayer.enqueue(entry.translatedText, languageCode: entry.targetLanguageCode)
    }

    // MARK: - Stage 1: HotKey Flow

    private func handleHotKey(_ action: HotKeyAction) {
        hasAccessibilityPermission = SelectionBridge.ensureAccessibilityPermission(prompt: true)
        guard hasAccessibilityPermission else { return }

        activeTask?.cancel()
        activeTask = Task {
            switch action {
            case .translateToHUD:
                await runHUDTranslation()
            case .translateAndReplace:
                await runInPlaceReplacement()
            }
        }
    }

    private func runHUDTranslation() async {
        guard let source = await SelectionBridge.captureSelectedText(selectAllIfEmpty: false),
              !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return }

        let pair = resolveTextTranslationPair(for: source)
        hud.viewModel.directionLabel = "\(pair.sourceCode.uppercased()) → \(pair.targetCode.uppercased())"
        hud.viewModel.translatedText = ""
        hud.viewModel.statusText = isLoaded ? "Translating..." : "Loading model..."
        hud.viewModel.isStreaming = true

        hud.showNearCursor { [weak self] in
            guard let text = self?.hud.viewModel.translatedText, !text.isEmpty else { return }
            Task { await SelectionBridge.replaceSelection(with: text) }
        }

        await ensureModelLoaded()
        guard isLoaded else {
            hud.viewModel.isStreaming = false
            hud.viewModel.statusText = statusLine
            return
        }

        do {
            let result = try await engine.translate(
                source,
                sourceLanguageCode: pair.sourceCode,
                targetLanguageCode: pair.targetCode
            ) { [weak self] chunk in
                guard let viewModel = self else { return }
                Task { @MainActor in
                    viewModel.hud.viewModel.translatedText += chunk
                }
            }
            hud.viewModel.translatedText = result.text
            hud.viewModel.statusText = formatMetrics(result.metrics)
            statusLine = hud.viewModel.statusText
        } catch {
            hud.viewModel.statusText = "Error: \(error.localizedDescription)"
        }
        hud.viewModel.isStreaming = false
    }

    private func runInPlaceReplacement() async {
        guard let source = await SelectionBridge.captureSelectedText(selectAllIfEmpty: true),
              !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return }

        await ensureModelLoaded()
        guard isLoaded else { return }

        let pair = resolveTextTranslationPair(for: source)
        do {
            let result = try await engine.translate(
                source,
                sourceLanguageCode: pair.sourceCode,
                targetLanguageCode: pair.targetCode
            )
            guard !Task.isCancelled, !result.text.isEmpty else { return }
            await SelectionBridge.replaceSelection(with: result.text)
            statusLine = "Replaced: \(formatMetrics(result.metrics))"
        } catch {
            statusLine = "Error: \(error.localizedDescription)"
        }
    }

    private func ensureModelLoaded() async {
        if isLoaded { return }
        isBusy = true
        defer { isBusy = false }

        do {
            statusLine = "Loading weights..."
            try await engine.loadModel { [weak self] fraction in
                guard let viewModel = self else { return }
                Task { @MainActor in
                    viewModel.downloadProgress = fraction
                }
            }
            downloadProgress = nil
            isLoaded = true
            let mem = await engine.memorySnapshotMB()
            statusLine = "Ready | RAM: \(mem.active)+\(mem.cache) MB"
        } catch {
            statusLine = "Error: \(error.localizedDescription)"
        }
    }

    private func resolveTextTranslationPair(for text: String) -> (sourceCode: String, targetCode: String) {
        let detected = LanguageDetector.detect(
            for: text,
            fallbackCode: chatReplyLanguageCode,
            constrainToParakeet: false
        )
        if detected.code == targetLanguageCode {
            let fallbackReply = (chatReplyLanguageCode != targetLanguageCode)
                ? chatReplyLanguageCode
                : (targetLanguageCode == "en" ? "ru" : "en")
            return (detected.code, fallbackReply)
        }
        return (detected.code, targetLanguageCode)
    }

    private func activeSubtitlesStatus() -> String {
        let target = targetLanguageCode.uppercased()
        return isDiarizationEnabled
            ? "Subtitles active (Auto → \(target), speakers ON)"
            : "Subtitles active (Auto → \(target))"
    }

    private func formatMetrics(_ m: TranslationMetrics) -> String {
        "\(m.sourceLanguageCode.uppercased())→\(m.targetLanguageCode.uppercased()) | " +
        "TTFT \(m.timeToFirstTokenMs)ms | \(m.totalTimeMs)ms | " +
        "\(String(format: "%.0f", m.tokensPerSecond)) t/s | " +
        "\(m.activeMemoryMB)+\(m.cacheMemoryMB)MB"
    }
}
