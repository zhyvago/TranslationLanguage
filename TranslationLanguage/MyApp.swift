import Combine
import SwiftUI

@main
struct MyApp: App {
    @StateObject private var vm = SmokeTestViewModel()

    var body: some Scene {
        MenuBarExtra("Translator", systemImage: "character.bubble") {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Button(vm.isLoaded ? "Выгрузить" : "Загрузить TranslateGemma 4B") {
                        Task { await vm.toggleModel() }
                    }
                    .disabled(vm.isBusy)

                    if let progress = vm.downloadProgress {
                        Text("\(Int(progress * 100))%")
                            .font(.caption.monospacedDigit())
                    }
                }

                TextEditor(text: $vm.inputText)
                    .frame(height: 70)
                    .font(.body)
                    .border(Color.secondary.opacity(0.3))

                Button("Перевести (авто EN ⇄ RU)") {
                    Task { await vm.runTranslation() }
                }
                .disabled(!vm.isLoaded || vm.isBusy)

                ScrollView {
                    Text(vm.outputText.isEmpty ? "Здесь появится перевод..." : vm.outputText)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 80)

                if !vm.statusLine.isEmpty {
                    Text(vm.statusLine)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Divider()
                Button("Выйти") { NSApplication.shared.terminate(nil) }
            }
            .padding(12)
            .frame(width: 380)
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
final class SmokeTestViewModel: ObservableObject {
    @Published var inputText = "Посмотри, пожалуйста, PR по обновлению WebView — на iOS пропадает фокус после модалки."
    @Published var outputText = ""
    @Published var statusLine = ""
    @Published var isLoaded = false
    @Published var isBusy = false
    @Published var downloadProgress: Double?

    private let engine = TranslationEngine(preset: .fast4Bit, cacheLimitMB: 256)

    func toggleModel() async {
        isBusy = true
        defer { isBusy = false }

        if isLoaded {
            await engine.unloadModel()
            isLoaded = false
            statusLine = "Модель выгружена"
            return
        }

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
            statusLine = "Готово | Active: \(mem.active) MB, Cache: \(mem.cache) MB"
        } catch {
            statusLine = "Ошибка: \(error.localizedDescription)"
        }
    }

    func runTranslation() async {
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
            let m = result.metrics
            statusLine = """
            \(m.direction.source.rawValue.uppercased())→\(m.direction.target.rawValue.uppercased()) | \
            TTFT: \(m.timeToFirstTokenMs) ms | Total: \(m.totalTimeMs) ms | \
            \(String(format: "%.1f", m.tokensPerSecond)) tok/s | \
            RAM: \(m.activeMemoryMB)+\(m.cacheMemoryMB) MB
            """
        } catch {
            statusLine = "Ошибка: \(error.localizedDescription)"
        }
    }
}
