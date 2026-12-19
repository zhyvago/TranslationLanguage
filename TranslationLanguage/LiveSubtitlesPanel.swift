import AppKit
import Combine
import SwiftUI

@MainActor
final class LiveSubtitlesViewModel: ObservableObject {
    @Published var entries: [SubtitleEntry] = []
    @Published var draft: DraftSubtitle?
    @Published private(set) var scrollTrigger = UUID()
    @Published var speechState: LiveSpeechState = .idle
    @Published var showOriginalEnglish = true
    @Published var enableDraftTranslation = false {
        didSet {
            if enableDraftTranslation != oldValue {
                onDraftTranslationChanged?(enableDraftTranslation)
            }
        }
    }
    @Published var isVoiceoverEnabled = false {
        didSet {
            if isVoiceoverEnabled != oldValue {
                onVoiceoverToggleChanged?(isVoiceoverEnabled)
            }
        }
    }
    @Published var isLoadingVoiceover = false
    @Published var ttsTelemetry: TTSPlaybackTelemetry = .inactive
    @Published var autoScrollEnabled = true
    @Published var lastError = ""

    var onDraftTranslationChanged: ((Bool) -> Void)?
    var onVoiceoverToggleChanged: ((Bool) -> Void)?

    private let maxEntries = 200

    func upsert(_ entry: SubtitleEntry) {
        if let idx = entries.lastIndex(where: { $0.id == entry.id }) {
            entries[idx] = entry
        } else {
            entries.append(entry)
            if entries.count > maxEntries {
                entries.removeFirst(entries.count - maxEntries)
            }
        }
        scrollTrigger = UUID()
    }

    func updateDraft(_ newDraft: DraftSubtitle?) {
        draft = newDraft
        if newDraft != nil {
            scrollTrigger = UUID()
        }
    }

    func clear() {
        entries.removeAll()
        draft = nil
        scrollTrigger = UUID()
        lastError = ""
        autoScrollEnabled = true
    }
}

private final class SubtitlesFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class LiveSubtitlesWindowController {
    let viewModel = LiveSubtitlesViewModel()
    private var panel: SubtitlesFloatingPanel?

    func show(onClear: @escaping () -> Void, onClose: @escaping () -> Void) {
        if panel == nil {
            createPanel(onClear: onClear, onClose: onClose)
        }
        panel?.orderFrontRegardless()
    }

    func hide() {
        panel?.orderOut(nil)
    }

    private func createPanel(onClear: @escaping () -> Void, onClose: @escaping () -> Void) {
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let width: CGFloat = 700
        let height: CGFloat = 250
        let defaultFrame = NSRect(
            x: screen.midX - width / 2,
            y: screen.minY + 48,
            width: width,
            height: height
        )

        let p = SubtitlesFloatingPanel(
            contentRect: defaultFrame,
            styleMask: [.nonactivatingPanel, .titled, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = true
        p.level = .floating
        p.minSize = NSSize(width: 440, height: 150)
        p.titleVisibility = .hidden
        p.titlebarAppearsTransparent = true
        p.standardWindowButton(.closeButton)?.isHidden = true
        p.standardWindowButton(.miniaturizeButton)?.isHidden = true
        p.standardWindowButton(.zoomButton)?.isHidden = true

        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.hidesOnDeactivate = false
        p.isMovableByWindowBackground = true
        p.sharingType = .none // Скрыто при демонстрации экрана в MS Teams / Slack
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let rootView = LiveSubtitlesView(vm: viewModel, onClear: onClear, onClose: onClose)
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.sizingOptions = []
        p.contentView = hostingView

        p.setFrameAutosaveName("SyncTranslator.LiveSubtitlesPanel")
        panel = p
    }
}

/// Нативная зона перетаскивания окна в шапке
private struct WindowDragHandle: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        DragHandleNSView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class DragHandleNSView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }

        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }
    }
}

private nonisolated struct ScrollSnapshot: Equatable, Sendable {
    let offsetY: CGFloat
    let maxY: CGFloat
    let contentHeight: CGFloat
    let containerHeight: CGFloat

    var distanceFromBottom: CGFloat {
        max(0, contentHeight - maxY)
    }

    var isScrollable: Bool {
        contentHeight > containerHeight + 2
    }
}

private struct LiveSubtitlesView: View {
    @ObservedObject var vm: LiveSubtitlesViewModel
    let onClear: () -> Void
    let onClose: () -> Void

    @State private var isProgrammaticScroll = false
    @State private var resetGuardTask: Task<Void, Never>?

    private let bottomAnchorID = "subtitles-bottom-anchor"

    var body: some View {
        VStack(spacing: 0) {
            // Шапка окна (перетаскивается за любую свободную область)
            ZStack {
                WindowDragHandle()

                HStack(spacing: 10) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 8, height: 8)
                    Text(statusLabel)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    HStack(spacing: 4) {
                        Button {
                            vm.isVoiceoverEnabled.toggle()
                        } label: {
                            HStack(spacing: 4) {
                                if vm.isLoadingVoiceover {
                                    ProgressView()
                                        .controlSize(.mini)
                                } else {
                                    Image(systemName: vm.isVoiceoverEnabled ? "speaker.wave.2.fill" : "speaker.slash")
                                        .font(.system(size: 11))
                                }
                                Text("Озвучка")
                                    .font(.caption.weight(vm.isVoiceoverEnabled ? .semibold : .regular))
                                if vm.ttsTelemetry.isActive {
                                    Text(String(format: "%.2fx", vm.ttsTelemetry.currentRate))
                                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(vm.ttsTelemetry.currentRate > 1.03 ? .orange : .green)
                                }
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(
                                vm.isVoiceoverEnabled
                                    ? (vm.ttsTelemetry.isSpeaking ? Color.green.opacity(0.28) : Color.blue.opacity(0.26))
                                    : Color.white.opacity(0.08),
                                in: Capsule()
                            )
                            .foregroundStyle(.white.opacity(vm.isVoiceoverEnabled ? 0.95 : 0.72))
                        }
                        .buttonStyle(.plain)
                        .disabled(vm.isLoadingVoiceover)
                    }

                    Toggle("RU черновик", isOn: $vm.enableDraftTranslation)
                        .toggleStyle(.checkbox)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.84))

                    Toggle("Автоскролл", isOn: $vm.autoScrollEnabled)
                        .toggleStyle(.checkbox)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.88))

                    Toggle("EN", isOn: $vm.showOriginalEnglish)
                        .toggleStyle(.checkbox)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.8))

                    Button("Очистить") {
                        vm.clear()
                        onClear()
                    }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.75))

                    Button(action: onClose) {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.white.opacity(0.75))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .frame(height: 34)
            .background(Color.black.opacity(0.42))

            // Лента субтитров
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 10) {
                        if vm.entries.isEmpty && vm.draft == nil {
                            Text("Ожидание речи собеседника...")
                                .font(.system(size: 14))
                                .foregroundStyle(.white.opacity(0.5))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.top, 8)
                        }

                        ForEach(Array(vm.entries.enumerated()), id: \.element.id) { idx, entry in
                            let prevSpeaker = idx > 0 ? vm.entries[idx - 1].speakerIndex : nil
                            let isSpeakerSwitch = idx > 0 && entry.speakerIndex != nil && entry.speakerIndex != prevSpeaker

                            VStack(alignment: .leading, spacing: 4) {
                                if isSpeakerSwitch {
                                    Divider()
                                        .overlay(Color.white.opacity(0.12))
                                        .padding(.bottom, 2)
                                }

                                if let label = entry.speakerLabel, let spIdx = entry.speakerIndex {
                                    HStack(spacing: 5) {
                                        Circle()
                                            .fill(speakerColor(for: spIdx))
                                            .frame(width: 6, height: 6)
                                        Text(label)
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(speakerColor(for: spIdx))
                                    }
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(speakerColor(for: spIdx).opacity(0.16), in: Capsule())
                                }

                                Text(entry.isStreaming
                                     ? (entry.translatedText.isEmpty ? "…" : "\(entry.translatedText) ▍")
                                     : entry.translatedText)
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(entry.isStreaming ? .white.opacity(0.92) : .white)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)

                                if vm.showOriginalEnglish {
                                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                                        Text(entry.originalText)
                                            .font(.system(size: 12))
                                            .foregroundStyle(.white.opacity(0.65))
                                            .fixedSize(horizontal: false, vertical: true)
                                            .textSelection(.enabled)
                                        Spacer(minLength: 8)
                                        Text(timingsText(for: entry))
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(.white.opacity(0.45))
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(entry.id)
                        }

                        if let draft = vm.draft, !draft.originalText.isEmpty {
                            HStack(alignment: .top, spacing: 8) {
                                RoundedRectangle(cornerRadius: 1.5)
                                    .fill(Color.white.opacity(0.28))
                                    .frame(width: 3)

                                VStack(alignment: .leading, spacing: 3) {
                                    if let draftRu = draft.draftTranslatedText, !draftRu.isEmpty {
                                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                                            Text(draftRu)
                                                .font(.system(size: 15, weight: .regular))
                                                .italic()
                                                .foregroundStyle(.white.opacity(0.68))
                                                .fixedSize(horizontal: false, vertical: true)
                                            if draft.isTranslatingDraft {
                                                ProgressView()
                                                    .controlSize(.mini)
                                            }
                                        }
                                    }

                                    if vm.showOriginalEnglish || draft.draftTranslatedText == nil {
                                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                                            Text(draft.originalText)
                                                .font(.system(size: draft.draftTranslatedText == nil ? 14 : 12))
                                                .italic()
                                                .foregroundStyle(.white.opacity(draft.draftTranslatedText == nil ? 0.58 : 0.45))
                                                .fixedSize(horizontal: false, vertical: true)
                                            if draft.draftTranslatedText == nil && draft.isTranslatingDraft {
                                                ProgressView()
                                                    .controlSize(.mini)
                                            }
                                            Spacer(minLength: 8)
                                            Text("ASR \(draft.asrMs)ms · черновик")
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundStyle(.white.opacity(0.38))
                                        }
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.top, 2)
                        }

                        Color.clear
                            .frame(height: 1)
                            .id(bottomAnchorID)
                    }
                    .padding(12)
                }
                .onScrollGeometryChange(for: ScrollSnapshot.self) { geo in
                    ScrollSnapshot(
                        offsetY: geo.visibleRect.minY,
                        maxY: geo.visibleRect.maxY,
                        contentHeight: geo.contentSize.height,
                        containerHeight: geo.containerSize.height
                    )
                } action: { oldValue, newValue in
                    handleScrollGeometryChange(old: oldValue, new: newValue, proxy: proxy)
                }
                .onChange(of: vm.scrollTrigger) { _, _ in
                    if vm.autoScrollEnabled {
                        scrollToBottom(proxy)
                    }
                }
                .onChange(of: vm.autoScrollEnabled) { _, enabled in
                    if enabled {
                        scrollToBottom(proxy)
                    }
                }
                .onChange(of: vm.showOriginalEnglish) { _, _ in
                    if vm.autoScrollEnabled {
                        scrollToBottom(proxy)
                    }
                }
            }

            if !vm.lastError.isEmpty {
                Text(vm.lastError)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
            }
        }
        .background(Color.black.opacity(0.80))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
        )
        .overlay(alignment: .bottomTrailing) {
            Image(systemName: "arrow.up.left.and.arrow.down.right")
                .font(.system(size: 9))
                .foregroundStyle(.white.opacity(0.28))
                .padding(5)
                .allowsHitTesting(false)
        }
        .ignoresSafeArea(.all, edges: .top)
    }

    private func timingsText(for entry: SubtitleEntry) -> String {
        if entry.isStreaming {
            return "ASR \(entry.asrMs)ms · перевод…"
        }
        if entry.diarMs > 0 {
            return "ASR \(entry.asrMs)ms · DIA \(entry.diarMs)ms · MT \(entry.mtMs)ms"
        }
        return "ASR \(entry.asrMs)ms · MT \(entry.mtMs)ms"
    }

    private func speakerColor(for index: Int) -> Color {
        let palette: [Color] = [
            Color(red: 0.42, green: 0.76, blue: 1.00), // Голубой
            Color(red: 0.40, green: 0.90, blue: 0.62), // Изумрудный
            Color(red: 1.00, green: 0.72, blue: 0.36), // Оранжевый
            Color(red: 0.80, green: 0.58, blue: 1.00), // Сиреневый
            Color(red: 1.00, green: 0.52, blue: 0.68), // Розовый
            Color(red: 0.36, green: 0.92, blue: 0.92), // Бирюзовый
            Color(red: 0.96, green: 0.88, blue: 0.42), // Жёлтый
            Color(red: 0.66, green: 0.74, blue: 1.00), // Индиго
        ]
        let safeIdx = max(0, index - 1) % palette.count
        return palette[safeIdx]
    }

    private func handleScrollGeometryChange(
        old: ScrollSnapshot,
        new: ScrollSnapshot,
        proxy: ScrollViewProxy
    ) {
        let contentGrew = new.contentHeight > old.contentHeight + 1
        let containerResized = abs(new.containerHeight - old.containerHeight) > 1

        if (contentGrew || containerResized) && vm.autoScrollEnabled {
            scrollToBottom(proxy)
            return
        }

        guard !isProgrammaticScroll, new.isScrollable else { return }

        let contentStable = abs(new.contentHeight - old.contentHeight) < 1 && !containerResized
        guard contentStable else { return }

        if vm.autoScrollEnabled,
           new.offsetY < old.offsetY - 1.5,
           new.distanceFromBottom > 24 {
            vm.autoScrollEnabled = false
            return
        }

        if !vm.autoScrollEnabled,
           new.offsetY > old.offsetY,
           new.distanceFromBottom <= 18 {
            vm.autoScrollEnabled = true
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        isProgrammaticScroll = true
        resetGuardTask?.cancel()

        Task { @MainActor in
            await Task.yield()
            proxy.scrollTo(bottomAnchorID, anchor: .bottom)
        }

        resetGuardTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            if !Task.isCancelled {
                isProgrammaticScroll = false
            }
        }
    }

    private var statusColor: Color {
        switch vm.speechState {
        case .idle: return .gray
        case .listening: return .green
        case .speechDetected: return .yellow
        case .processing: return .cyan
        }
    }

    private var statusLabel: String {
        switch vm.speechState {
        case .idle: return "Субтитры остановлены"
        case .listening: return "Слушаю звонок (EN → RU)"
        case .speechDetected: return "Речь собеседника..."
        case .processing: return "Распознавание и перевод..."
        }
    }
}
