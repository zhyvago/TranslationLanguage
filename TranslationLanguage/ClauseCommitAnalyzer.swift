import FluidAudio
import Foundation

public nonisolated struct ClauseSplitDecision: Sendable, Equatable {
    /// Зафиксированная часть текста, готовая к отправке в перевод (nil — пока копим черновик)
    public let committedText: String?
    /// Сколько сэмплов (16 кГц) отрезать от начала speechBuffer вместе с зафиксированной клаузой
    public let cutSampleIndex: Int
    /// Оставшийся «хвост» текста, который остаётся в сером черновике
    public let remainingDraftText: String
}

/// Анализирует потоковый результат Parakeet (текст + WordTiming) и решает,
/// какую завершённую клаузу зафиксировать и в какой точно точке подрезать аудио-буфер.
public nonisolated enum ClauseCommitAnalyzer {
    public struct Config: Sendable {
        public let sampleRate: Int
        /// Минимум слов для фиксации по завершённому предложению (. ? !)
        public let hardSentenceMinWords: Int
        /// Минимум слов для фиксации по мягкой границе (, ; : —)
        public let softClauseMinWords: Int
        /// Порог длительности клаузы (сек), после которого разрешаем фиксацию по запятой от 4 слов
        public let softClauseMinSeconds: TimeInterval
        /// Акустическая микропауза после финальной точки в конце буфера (сек)
        public let trailingPauseAfterSentenceSeconds: TimeInterval
        /// Жёсткий лимит буфера без знаков препинания (сэмплы @ 16 кГц) — принудительно режем по границе слов
        public let forceCommitSamples: Int
        /// Сколько последних слов оставляем в хвосте при принудительной фиксации длинного монолога
        public let forceCommitKeepTailWords: Int
        /// Минимальный срез буфера (сэмплы), чтобы избежать нулевых/вырожденных подрезок
        public let minCutSamples: Int

        public static let `default` = Config(
            sampleRate: 16_000,
            hardSentenceMinWords: 2,
            softClauseMinWords: 6,
            softClauseMinSeconds: 2.2,
            trailingPauseAfterSentenceSeconds: 0.25,
            forceCommitSamples: 80_000, // 5.0 сек
            forceCommitKeepTailWords: 2,
            minCutSamples: 1_600        // 100 мс
        )
    }

    private static let abbreviations: Set<String> = [
        "mr.", "mrs.", "ms.", "dr.", "prof.", "sr.", "jr.",
        "vs.", "etc.", "e.g.", "i.e.", "st.", "no.", "fig.",
    ]

    public static func analyze(
        text: String,
        tokenTimings: [TokenTiming]?,
        bufferSampleCount: Int,
        isFinalFlush: Bool,
        config: Config = .default
    ) -> ClauseSplitDecision {
        let cleanedFull = normalizeSpacing(text)
        guard !cleanedFull.isEmpty else {
            return ClauseSplitDecision(
                committedText: nil,
                cutSampleIndex: isFinalFlush ? bufferSampleCount : 0,
                remainingDraftText: ""
            )
        }

        // На VAD speechEnd или остановке пайплайна всегда фиксируем весь буфер целиком
        if isFinalFlush {
            return ClauseSplitDecision(
                committedText: cleanedFull,
                cutSampleIndex: bufferSampleCount,
                remainingDraftText: ""
            )
        }

        let words = tokenTimings.map { buildWordTimings(from: $0) } ?? []
        let bufferDuration = Double(bufferSampleCount) / Double(config.sampleRate)

        guard !words.isEmpty else {
            // Запасной путь, если модель не вернула таймстемпы: фиксируем только по жёсткому лимиту
            if bufferSampleCount >= config.forceCommitSamples + 16_000 {
                let overlapSamples = min(2_400, bufferSampleCount)
                return ClauseSplitDecision(
                    committedText: cleanedFull,
                    cutSampleIndex: max(0, bufferSampleCount - overlapSamples),
                    remainingDraftText: ""
                )
            }
            return ClauseSplitDecision(
                committedText: nil,
                cutSampleIndex: 0,
                remainingDraftText: cleanedFull
            )
        }

        // 1. Внутренняя граница предложения (. ? !), за которой уже есть >= 1 слово хвоста
        //    (защита от мерцающей точки на самом обрыве буфера)
        if words.count >= config.hardSentenceMinWords + 1 {
            for idx in stride(from: words.count - 2, through: config.hardSentenceMinWords - 1, by: -1) {
                if isHardSentenceBoundary(words[idx].word) {
                    return makeSplit(
                        words: words,
                        commitEndIdx: idx,
                        bufferSampleCount: bufferSampleCount,
                        config: config
                    )
                }
            }
        }

        // 2. Точка в самом конце буфера + реальная акустическая микропауза (>= 250 мс тишины после слова)
        if words.count >= config.hardSentenceMinWords,
           let lastWord = words.last,
           isHardSentenceBoundary(lastWord.word),
           (bufferDuration - lastWord.endTime) >= config.trailingPauseAfterSentenceSeconds {
            let cutTime = min(bufferDuration, lastWord.endTime + 0.08)
            let cutSample = min(max(0, Int(cutTime * Double(config.sampleRate))), bufferSampleCount)
            if cutSample >= config.minCutSamples {
                let committed = joinWords(words[...])
                return ClauseSplitDecision(
                    committedText: committed,
                    cutSampleIndex: cutSample,
                    remainingDraftText: ""
                )
            }
        }

        // 3. Внутренняя мягкая граница (, ; : —) при достаточной длине клаузы,
        //    чтобы не дробить фразы на бессмысленные обрывки вроде "Well,"
        if words.count >= 5 {
            for idx in stride(from: words.count - 2, through: 3, by: -1) {
                guard isSoftClauseBoundary(words[idx].word) else { continue }
                let wordCount = idx + 1
                let enoughWords = wordCount >= config.softClauseMinWords
                let enoughDuration = wordCount >= 4 && words[idx].endTime >= config.softClauseMinSeconds
                if enoughWords || enoughDuration {
                    return makeSplit(
                        words: words,
                        commitEndIdx: idx,
                        bufferSampleCount: bufferSampleCount,
                        config: config
                    )
                }
            }
        }

        // 4. Принудительная фиксация длинного монолога без пауз и пунктуации (~5 сек):
        //    отрезаем всё, кроме последних 2 слов в хвосте
        if bufferSampleCount >= config.forceCommitSamples,
           words.count >= config.forceCommitKeepTailWords + 3 {
            let commitEndIdx = words.count - config.forceCommitKeepTailWords - 1
            return makeSplit(
                words: words,
                commitEndIdx: commitEndIdx,
                bufferSampleCount: bufferSampleCount,
                config: config
            )
        }

        return ClauseSplitDecision(
            committedText: nil,
            cutSampleIndex: 0,
            remainingDraftText: cleanedFull
        )
    }

    // MARK: - Helpers

    private static func makeSplit(
        words: [WordTiming],
        commitEndIdx: Int,
        bufferSampleCount: Int,
        config: Config
    ) -> ClauseSplitDecision {
        let committedEnd = words[commitEndIdx].endTime
        let nextStart = words[commitEndIdx + 1].startTime
        // Середина между концом зафиксированного слова и началом следующего —
        // минимальный артефакт и при паузе, и при плотной коартикуляции
        let cutTime = max(0, (committedEnd + nextStart) * 0.5)
        let cutSample = min(max(0, Int(cutTime * Double(config.sampleRate))), bufferSampleCount)

        guard cutSample >= config.minCutSamples else {
            return ClauseSplitDecision(
                committedText: nil,
                cutSampleIndex: 0,
                remainingDraftText: joinWords(words[...])
            )
        }

        let committed = joinWords(words[...commitEndIdx])
        let remaining = joinWords(words[(commitEndIdx + 1)...])
        return ClauseSplitDecision(
            committedText: committed,
            cutSampleIndex: cutSample,
            remainingDraftText: remaining
        )
    }

    private static func isHardSentenceBoundary(_ rawWord: String) -> Bool {
        let trimmed = rawWord.trimmingCharacters(in: CharacterSet(charactersIn: "\"'”’)]} "))
        guard let last = trimmed.last, last == "." || last == "?" || last == "!" else {
            return false
        }
        if last == "." {
            let lower = trimmed.lowercased()
            if abbreviations.contains(lower) { return false }
            // Исключаем инициалы вроде "A." или "J."
            if trimmed.count <= 2 { return false }
        }
        return true
    }

    private static func isSoftClauseBoundary(_ rawWord: String) -> Bool {
        let trimmed = rawWord.trimmingCharacters(in: CharacterSet(charactersIn: "\"'”’)]} "))
        guard let last = trimmed.last else { return false }
        return last == "," || last == ";" || last == ":" || last == "—" || last == "–"
    }

    private static func joinWords(_ slice: ArraySlice<WordTiming>) -> String {
        normalizeSpacing(slice.map(\.word).joined(separator: " "))
    }

    private static func normalizeSpacing(_ text: String) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for punct in [".", ",", "?", "!", ";", ":"] {
            result = result.replacingOccurrences(of: " \(punct)", with: punct)
        }
        while result.contains("  ") {
            result = result.replacingOccurrences(of: "  ", with: " ")
        }
        return result
    }
}
