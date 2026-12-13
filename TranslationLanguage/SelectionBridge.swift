import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation

@MainActor
enum SelectionBridge {
    struct PasteboardBackup {
        let items: [[NSPasteboard.PasteboardType: Data]]
    }

    /// Проверяет разрешение Accessibility и при необходимости показывает системный запрос
    static func ensureAccessibilityPermission(prompt: Bool = true) -> Bool {
        let options = ["AXTrustedCheckOptionPrompt": prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    /// Считывает выделенный текст в активном приложении (AX API -> безопасный fallback на Cmd+C)
    static func captureSelectedText(selectAllIfEmpty: Bool = false) async -> String? {
        if let axText = readSelectedTextViaAX(), !axText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return axText
        }

        let pb = NSPasteboard.general
        let backup = snapshotPasteboard(pb)
        defer { restorePasteboard(pb, from: backup) }

        if let copied = await copyViaShortcut(pb) {
            return copied
        }

        if selectAllIfEmpty {
            sendKeyCombo(keyCode: CGKeyCode(kVK_ANSI_A), flags: .maskCommand)
            try? await Task.sleep(for: .milliseconds(45))
            return await copyViaShortcut(pb)
        }

        return nil
    }

    /// Вставляет переведённый текст на место выделения и восстанавливает исходный буфер обмена
    static func replaceSelection(with text: String) async {
        let pb = NSPasteboard.general
        let backup = snapshotPasteboard(pb)

        pb.clearContents()
        pb.setString(text, forType: .string)

        sendKeyCombo(keyCode: CGKeyCode(kVK_ANSI_V), flags: .maskCommand)

        // Electron-приложения читают буфер асинхронно — даём паузу перед восстановлением
        try? await Task.sleep(for: .milliseconds(220))
        restorePasteboard(pb, from: backup)
    }

    // MARK: - Private

    private static func readSelectedTextViaAX() -> String? {
        let systemWide = AXUIElementCreateSystemWide()
        var focusedValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            systemWide,
            kAXFocusedUIElementAttribute as CFString,
            &focusedValue
        ) == .success, let focusedValue else {
            return nil
        }

        let focusedElement = focusedValue as! AXUIElement
        var selectedValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            focusedElement,
            kAXSelectedTextAttribute as CFString,
            &selectedValue
        ) == .success else {
            return nil
        }

        return selectedValue as? String
    }

    private static func copyViaShortcut(_ pb: NSPasteboard) async -> String? {
        let initialChangeCount = pb.changeCount
        sendKeyCombo(keyCode: CGKeyCode(kVK_ANSI_C), flags: .maskCommand)

        for _ in 0..<12 {
            try? await Task.sleep(for: .milliseconds(15))
            if pb.changeCount != initialChangeCount {
                return pb.string(forType: .string)
            }
        }
        return nil
    }

    private static func sendKeyCombo(keyCode: CGKeyCode, flags: CGEventFlags) {
        let source = CGEventSource(stateID: .privateState)
        guard
            let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
            let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        else { return }

        keyDown.flags = flags
        keyUp.flags = flags
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
    }

    private static func snapshotPasteboard(_ pb: NSPasteboard) -> PasteboardBackup {
        let savedItems: [[NSPasteboard.PasteboardType: Data]] = (pb.pasteboardItems ?? []).map { item in
            var dict: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    dict[type] = data
                }
            }
            return dict
        }
        return PasteboardBackup(items: savedItems)
    }

    private static func restorePasteboard(_ pb: NSPasteboard, from backup: PasteboardBackup) {
        pb.clearContents()
        guard !backup.items.isEmpty else { return }

        let restored: [NSPasteboardItem] = backup.items.map { typeMap in
            let item = NSPasteboardItem()
            for (type, data) in typeMap {
                item.setData(data, forType: type)
            }
            return item
        }
        pb.writeObjects(restored)
    }
}
