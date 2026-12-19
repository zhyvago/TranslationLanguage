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
                    Button(vm.isLoaded ? "Выгрузить модель" : "Загрузить TranslateGemma 4B") {
                        Task { await vm.toggleModel() }
                    }
                    .disabled(vm.isBusy || vm.isLoadingAudioModels)

                    if let progress = vm.downloadProgress {
                        Text("\(Int(progress * 100))%")
                            .font(.caption.monospacedDigit())
                    }
                }

                if !vm.hasAccessibilityPermission {
                    Button("Выдать доступ Accessibility (для Slack/Teams)") {
                        vm.requestAccessibility()
                    }
                    .buttonStyle(.borderedProminent)
                }

                Group {
                    Text("⌥⌘T — перевести выделенное в HUD")
                    Text("⌥⌘R — перевести и заменить в поле ввода")
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                Divider()

                TextEditor(text: $vm.inputText)
                    .frame(height: 64)
                    .font(.body)
                    .border(Color.secondary.opacity(0.3))

                Button("Тест перевода в окне") {
                    Task { await vm.runManualTranslation() }
                }
                .disabled(!vm.isLoaded || vm.isBusy)

                ScrollView {
                    Text(vm.outputText.isEmpty ? "Здесь появится перевод..." : vm.outputText)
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
                    Text("Аудио-контур (Этап 2)")
                        .font(.caption.weight(.semibold))

                    Toggle("Резервный захват (весь системный звук)", isOn: $vm.useSystemTapFallback)
                        .font(.caption)
                        .disabled(vm.isTapRunning)

                    Toggle("Шумодав DeepFilterNet3 (CPU 48 кГц)", isOn: $vm.isDenoiserEnabled)
                        .font(.caption)

                    if vm.isDenoiserEnabled {
                        Picker("Сила:", selection: $vm.denoiserAttenLimDb) {
                            Text("Мягкий (18 дБ)").tag(Float(18.0))
                            Text("Макс (100 дБ)").tag(Float(100.0))
                        }
                        .pickerStyle(.segmented)
                        .controlSize(.small)
                    }

                    HStack {
                        Button(vm.isTapRunning ? "Стоп захвата" : "Старт захвата Slack/Teams") {
                            vm.toggleIncomingTap()
                        }
                        ProgressView(value: Double(vm.incomingLevel), total: 1.0)
                            .frame(width: 110)
                    }

                    HStack {
                        Button("Тест-тон в BlackHole") {
                            vm.sendTestToneToBlackHole()
                        }
                        Button(vm.isMicBypassOn ? "Bypass: ВКЛ" : "Bypass: ВЫКЛ") {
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
                    Text("Живые субтитры (Этап 3)")
                        .font(.caption.weight(.semibold))

                    Toggle("Маркировать спикеров (Speaker 1, 2…)", isOn: $vm.isDiarizationEnabled)
                        .font(.caption)
                        .disabled(vm.isSubtitlesRunning || vm.isLoadingAudioModels)

                    Toggle("Черновой RU-перевод (эксперимент)", isOn: $vm.isDraftTranslationEnabled)
                        .font(.caption)

                    Toggle("Озвучка перевода (TTS + Ducking)", isOn: Binding(
                        get: { vm.isVoiceoverEnabled },
                        set: { newValue in
                            Task { await vm.setVoiceoverEnabled(newValue) }
                        }
                    ))
                    .font(.caption)
                    .disabled(vm.isLoadingVoiceover)

                    if vm.isVoiceoverEnabled {
                        Toggle("Приглушать оригинал звонка (Ducking)", isOn: $vm.isDuckingEnabled)
                            .font(.caption)

                        if vm.isDuckingEnabled {
                            Picker("Ducking:", selection: $vm.duckingAttenuationDb) {
                                Text("-12 дБ").tag(Float(12.0))
                                Text("-15 дБ").tag(Float(15.0))
                                Text("-18 дБ").tag(Float(18.0))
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

                    Button(vm.isSubtitlesRunning ? "Остановить субтитры" : "Запустить субтитры (Авто → RU)") {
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

                Button("Выйти") {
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
    // Этапы 0–1 (перевод текста и чатов)
    @Published var inputText = "Посмотри, пожалуйста, PR по обновлению WebView — на iOS пропадает фокус после модалки."
    @Published var outputText = ""
    @Published var statusLine = ""
    @Published var isLoaded = false
    @Published var isBusy = false
    @Published var downloadProgress: Double?
    @Published var hasAccessibilityPermission = false

    // Этап 2 (аудио-контур + опциональный шумодав DeepFilterNet3)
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

    // Этап 3 (живые субтитры + диаризация спикеров)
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

    // Этап 3+ (синхронная озвучка TTS + адаптивное ускорение + Core Audio ducking)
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
        self.subtitlePipeline = LiveSubtitlePipeline(translationEngine: engine)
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
                    let speakingTag = telemetry.isSpeaking ? " · говорит" : ""
                    let dropTag = telemetry.droppedCount > 0 ? " · проп. \(telemetry.droppedCount)" : ""
                    vm.ttsStatus = String(
                        format: "%@ | %.2fx | буфер %.1fs%@%@",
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
            statusLine = "Модель выгружена"
            return
        }

        await ensureModelLoaded()
    }

    func runManualTranslation() async {
        isBusy = true
        outputText = ""
        defer { isBusy = false }

        do {
            let result = try await engine.translate(inputText) { [weak self] chunk in
                guard let viewModel = self else { return }
                Task { @MainActor in
                    viewModel.outputText += chunk
                }
            }
            statusLine = formatMetrics(result.metrics)
        } catch {
            statusLine = "Ошибка: \(error.localizedDescription)"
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
            audioStatus = "Захват остановлен"
            return
        }

        incomingTap.onTelemetry = { [weak self] telemetry in
            guard let vm = self else { return }
            Task { @MainActor in
                vm.incomingLevel = telemetry.rmsLevel
                if telemetry.isAllZeroStream {
                    vm.audioStatus = "Только нули — проверьте System Audio Recording в настройках macOS"
                } else {
                    let apps = telemetry.capturedProcessNames.joined(separator: ", ")
                    let dfnSuffix: String
                    switch telemetry.denoiserState {
                    case .off:
                        dfnSuffix = ""
                    case .warmingUp:
                        dfnSuffix = " | DFN загрузка..."
                    case .active(let ms):
                        dfnSuffix = String(format: " | DFN %.1fms/40ms", ms)
                    case .failed:
                        dfnSuffix = " | DFN: ошибка загрузки"
                    }
                    let duckSuffix = telemetry.isDuckingPassThrough ? " | Ducking" : ""
                    vm.audioStatus = "Захват: \(apps) (\(Int(telemetry.inputSampleRate)) Hz → 16 kHz)\(dfnSuffix)\(duckSuffix)"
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
            audioStatus = "Тон 440 Гц отправлен в BlackHole 2ch"
        } catch {
            audioStatus = error.localizedDescription
        }
    }

    func toggleMicBypass() {
        isMicBypassOn.toggle()
        virtualMic.setLiveMicBypass(isMicBypassOn)
        audioStatus = isMicBypassOn ? "Bypass ВКЛ (микрофон → BlackHole 2ch)" : "Bypass ВЫКЛ"
    }

    // MARK: - Stage 3: Live Subtitles & Speaker Diarization

    func toggleLiveSubtitles() async {
        if isSubtitlesRunning {
            await stopLiveSubtitles()
            return
        }

        isLoadingAudioModels = true
        subtitlesStatus = "Подготовка VAD, Parakeet, Diarizer и TranslateGemma..."

        do {
            if !isLoaded {
                await ensureModelLoaded()
            }
            guard isLoaded else {
                isLoadingAudioModels = false
                subtitlesStatus = "Сначала загрузите TranslateGemma"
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

            // Если озвучка уже включена пользователем — лениво поднимаем TTS ДО старта tap,
            // чтобы Core Audio зарегистрировал процесс приложения и исключил петлю в systemExcludingSelf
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
            subtitlesStatus = isDiarizationEnabled
                ? "Субтитры активны (Авто → RU, спикеры ВКЛ)"
                : "Субтитры активны (Авто → RU)"
        } catch {
            subtitlesStatus = "Ошибка: \(error.localizedDescription)"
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
        subtitlesStatus = "Субтитры остановлены"
    }

    // MARK: - Block 2: Synchronous Voiceover (TTS + Adaptive TimePitch + Core Audio Ducking)

    func setVoiceoverEnabled(_ enabled: Bool) async {
        voiceoverToggleGeneration &+= 1
        let myGen = voiceoverToggleGeneration

        if enabled {
            isLoadingVoiceover = true
            subtitlesWindow.viewModel.isLoadingVoiceover = true
            ttsStatus = "Загрузка TTS..."

            do {
                // 1. Сначала запускаем AVAudioEngine озвучки, чтобы Core Audio зарегистрировал наш PID
                try await ttsPlayer.start { [weak self] msg in
                    guard let vm = self else { return }
                    Task { @MainActor in vm.ttsStatus = msg }
                }

                // Если за время загрузки пользователь уже выключил озвучку — откатываемся
                guard voiceoverToggleGeneration == myGen else {
                    await ttsPlayer.stopAndUnload()
                    return
                }

                isVoiceoverEnabled = true
                if subtitlesWindow.viewModel.isVoiceoverEnabled != true {
                    subtitlesWindow.viewModel.isVoiceoverEnabled = true
                }

                // 2. Затем переключаем Process Tap в режим mutedWhenTapped + ducking pass-through
                applyDuckingRoutingState()
            } catch {
                guard voiceoverToggleGeneration == myGen else { return }
                isVoiceoverEnabled = false
                if subtitlesWindow.viewModel.isVoiceoverEnabled != false {
                    subtitlesWindow.viewModel.isVoiceoverEnabled = false
                }
                ttsStatus = "Ошибка TTS: \(error.localizedDescription)"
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
            // Сначала возвращаем tap в .unmuted, чтобы звук звонка мгновенно пошёл напрямую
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
            ttsStatus = "Ducking недоступен: \(error.localizedDescription)"
            subtitlesWindow.viewModel.lastError = ttsStatus
        }
    }

    private func enqueueVoiceoverIfFinal(_ entry: SubtitleEntry) {
        guard isVoiceoverEnabled,
              !entry.isStreaming,
              entry.sourceLanguageCode != "ru",
              !entry.translatedText.isEmpty,
              !spokenEntryIDs.contains(entry.id)
        else { return }

        spokenEntryIDs.insert(entry.id)
        if spokenEntryIDs.count > 200 {
            spokenEntryIDs.removeAll(keepingCapacity: true)
            spokenEntryIDs.insert(entry.id)
        }
        ttsPlayer.enqueue(entry.translatedText, language: .ru)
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

        let dir = TranslationEngine.detectDirection(for: source)
        hud.viewModel.directionLabel = "\(dir.source.rawValue.uppercased()) → \(dir.target.rawValue.uppercased())"
        hud.viewModel.translatedText = ""
        hud.viewModel.statusText = isLoaded ? "Перевод..." : "Загрузка модели..."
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
            let result = try await engine.translate(source, direction: dir) { [weak self] chunk in
                guard let viewModel = self else { return }
                Task { @MainActor in
                    viewModel.hud.viewModel.translatedText += chunk
                }
            }
            hud.viewModel.translatedText = result.text
            hud.viewModel.statusText = formatMetrics(result.metrics)
            statusLine = hud.viewModel.statusText
        } catch {
            hud.viewModel.statusText = "Ошибка: \(error.localizedDescription)"
        }
        hud.viewModel.isStreaming = false
    }

    private func runInPlaceReplacement() async {
        guard let source = await SelectionBridge.captureSelectedText(selectAllIfEmpty: true),
              !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return }

        await ensureModelLoaded()
        guard isLoaded else { return }

        let dir = TranslationEngine.detectDirection(for: source)
        do {
            let result = try await engine.translate(source, direction: dir)
            guard !Task.isCancelled, !result.text.isEmpty else { return }
            await SelectionBridge.replaceSelection(with: result.text)
            statusLine = "Заменено: \(formatMetrics(result.metrics))"
        } catch {
            statusLine = "Ошибка: \(error.localizedDescription)"
        }
    }

    private func ensureModelLoaded() async {
        if isLoaded { return }
        isBusy = true
        defer { isBusy = false }

        do {
            statusLine = "Загрузка весов..."
            try await engine.loadModel { [weak self] fraction in
                guard let viewModel = self else { return }
                Task { @MainActor in
                    viewModel.downloadProgress = fraction
                }
            }
            downloadProgress = nil
            isLoaded = true
            let mem = await engine.memorySnapshotMB()
            statusLine = "Готово | RAM: \(mem.active)+\(mem.cache) MB"
        } catch {
            statusLine = "Ошибка: \(error.localizedDescription)"
        }
    }

    private func formatMetrics(_ m: TranslationMetrics) -> String {
        "\(m.direction.source.rawValue.uppercased())→\(m.direction.target.rawValue.uppercased()) | " +
        "TTFT \(m.timeToFirstTokenMs)ms | \(m.totalTimeMs)ms | " +
        "\(String(format: "%.0f", m.tokensPerSecond)) t/s | " +
        "\(m.activeMemoryMB)+\(m.cacheMemoryMB)MB"
    }
}
