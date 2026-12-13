import AppKit
import Combine
import SwiftUI

@MainActor
final class HUDViewModel: ObservableObject {
    @Published var directionLabel = ""
    @Published var translatedText = ""
    @Published var statusText = ""
    @Published var isStreaming = false
}

private final class NonActivatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class TranslationHUDController {
    let viewModel = HUDViewModel()

    private var panel: NonActivatingPanel?
    private var globalKeyMonitor: Any?
    private var globalClickMonitor: Any?
    private var localKeyMonitor: Any?

    func showNearCursor(onReplace: @escaping () -> Void) {
        if panel == nil {
            createPanel(onReplace: onReplace)
        }
        guard let panel else { return }

        positionNearMouse(panel)
        panel.orderFrontRegardless()
        installDismissMonitors()
    }

    func hide() {
        panel?.orderOut(nil)
        removeDismissMonitors()
    }

    private func createPanel(onReplace: @escaping () -> Void) {
        let p = NonActivatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 190),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = true
        p.level = .floating
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.hidesOnDeactivate = false
        p.sharingType = .none // Скрыто при демонстрации экрана в Slack/Teams
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        p.isMovableByWindowBackground = true

        let rootView = HUDContentView(
            vm: viewModel,
            onCopy: { [weak self] in
                guard let text = self?.viewModel.translatedText, !text.isEmpty else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                self?.hide()
            },
            onReplace: { [weak self] in
                self?.hide()
                onReplace()
            },
            onClose: { [weak self] in
                self?.hide()
            }
        )

        p.contentView = NSHostingView(rootView: rootView)
        panel = p
    }

    private func positionNearMouse(_ panel: NSPanel) {
        let mouse = NSEvent.mouseLocation
        let screenFrame = NSScreen.screens.first(where: { $0.frame.contains(mouse) })?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let size = panel.frame.size
        var originX = mouse.x + 14
        var originY = mouse.y - size.height - 14

        if originX + size.width > screenFrame.maxX {
            originX = screenFrame.maxX - size.width - 12
        }
        if originX < screenFrame.minX {
            originX = screenFrame.minX + 12
        }
        if originY < screenFrame.minY {
            originY = min(mouse.y + 18, screenFrame.maxY - size.height - 12)
        }

        panel.setFrameOrigin(NSPoint(x: originX, y: originY))
    }

    private func installDismissMonitors() {
        removeDismissMonitors()

        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { // Esc
                Task { @MainActor in self?.hide() }
            }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                Task { @MainActor in self?.hide() }
                return nil
            }
            return event
        }
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in
            Task { @MainActor in
                guard let self, let panel = self.panel else { return }
                if !panel.frame.contains(NSEvent.mouseLocation) {
                    self.hide()
                }
            }
        }
    }

    private func removeDismissMonitors() {
        if let m = globalKeyMonitor { NSEvent.removeMonitor(m); globalKeyMonitor = nil }
        if let m = localKeyMonitor { NSEvent.removeMonitor(m); localKeyMonitor = nil }
        if let m = globalClickMonitor { NSEvent.removeMonitor(m); globalClickMonitor = nil }
    }
}

private struct HUDContentView: View {
    @ObservedObject var vm: HUDViewModel
    let onCopy: () -> Void
    let onReplace: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(vm.directionLabel.isEmpty ? "Перевод" : vm.directionLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if vm.isStreaming {
                    ProgressView()
                        .controlSize(.mini)
                }
                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            ScrollView {
                Text(vm.translatedText.isEmpty ? "…" : vm.translatedText)
                    .font(.system(size: 14))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 115)

            HStack {
                Text(vm.statusText)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Button("Копировать", action: onCopy)
                    .controlSize(.small)
                    .disabled(vm.translatedText.isEmpty)
                Button("Вставить", action: onReplace)
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .disabled(vm.translatedText.isEmpty || vm.isStreaming)
            }
        }
        .padding(12)
        .frame(width: 420)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
        )
    }
}
