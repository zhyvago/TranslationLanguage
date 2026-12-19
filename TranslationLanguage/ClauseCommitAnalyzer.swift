import FluidAudio
import Foundation

public nonisolated struct ClauseSplitDecision: Sendable, Equatable {
    /// Finalized text clause ready to be sent for translation (nil while still buffering draft)
    public let committedText: String?
    /// Number of 16 kHz samples to slice from the front of speechBuffer for the committed clause
    public let cutSampleIndex: Int
    /// Remaining tail text that stays in the live grey draft
    public let remainingDraftText: String
}

/// Analyzes streaming Parakeet output (text + WordTiming) to decide
/// which completed clause to commit and the exact sample index to trim the audio buffer.
public nonisolated enum ClauseCommitAnalyzer {
    public struct Config: Sendable {
        public let sampleRate: Int
        /// Minimum words required to commit on a hard sentence boundary (. ? !)
        public let hardSentenceMinWords: Int
        /// Minimum words required to commit on a soft clause boundary (, ; : —)
        public let softClauseMinWords: Int
        /// Clause duration threshold (seconds) after which a comma commit is allowed from 4 words
        public let softClauseMinSeconds: TimeInterval
        /// Acoustic micro-pause after a trailing period at the end of the buffer (seconds)
        public let trailingPauseAfterSentenceSeconds: TimeInterval
        /// Hard buffer cap without punctuation (samples @ 16 kHz) — force-commit at a word boundary
        public let forceCommitSamples: Int
        /// Number of trailing words kept in the tail buffer on a forced monologue commit
        public let forceCommitKeepTailWords: Int
        /// Minimum buffer slice (samples) to prevent zero-length or degenerate cuts
        public let minCutSamples: Int

        public static let `default` = Config(
            sampleRate: 16_000,
            hardSentenceMinWords: 2,
            softClauseMinWords: 6,
            softClauseMinSeconds: 2.2,
            trailingPauseAfterSentenceSeconds: 0.25,
            forceCommitSamples: 80_000, // 5.0 sec
            forceCommitKeepTailWords: 2,
            minCutSamples: 1_600        // 100 ms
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

        // Always commit the entire buffer on VAD speechEnd or pipeline stop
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
            // Fallback when model returns no timestamps: commit only at the hard cap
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

        // 1. Interior sentence boundary (. ? !) followed by >= 1 trailing word
        //    (guards against unstable trailing punctuation at the live buffer edge)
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

        // 2. Trailing sentence punctuation followed by a real acoustic micro-pause (>= 250 ms silence)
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

        // 3. Interior soft clause boundary (, ; : —) once long enough,
        //    avoiding tiny fragments like "Well," that translate poorly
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

        // 4. Forced commit for long unpunctuated monologues (~5 sec):
        //    commit everything except the last 2 trailing words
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
        // Midpoint between the end of the committed word and the start of the next word —
        // minimizes boundary artifacts for both gapped and tightly coarticulated speech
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
            // Exclude initials like "A." or "J."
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
