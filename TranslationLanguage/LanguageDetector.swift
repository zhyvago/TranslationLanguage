import Foundation
import NaturalLanguage

public nonisolated struct DetectedLanguage: Identifiable, Sendable, Equatable, Hashable {
    public var id: String { code }
    public let code: String          // ISO 639-1 ("en", "de", "fr", "ru", ...)
    public let shortBadge: String    // "EN", "DE", "FR", "RU", ...
    public let localizedName: String // English display name (e.g. "English", "German", ...)
    public let flag: String          // "🇬🇧", "🇩🇪", ...
    public let confidence: Double

    public static let english = DetectedLanguage(
        code: "en",
        shortBadge: "EN",
        localizedName: "English",
        flag: "🇬🇧",
        confidence: 1.0
    )

    public static func fromCode(_ rawCode: String, confidence: Double = 1.0) -> DetectedLanguage {
        let code = rawCode.lowercased()
        let meta = LanguageDetector.metadata(for: code)
        return DetectedLanguage(
            code: code,
            shortBadge: code.uppercased(),
            localizedName: meta.name,
            flag: meta.flag,
            confidence: confidence
        )
    }
}

/// Fast on-device speech language detector built on Apple NaturalLanguage.
/// Constrained to Parakeet TDT v3's 25 European languages with anti-flicker protection for short phrases.
public nonisolated enum LanguageDetector {
    /// Curated list of target translation languages supported by TranslateGemma 4B (ordered by common usage)
    public static let supportedTargetCodes: [String] = [
        "en", "ru", "de", "fr", "es", "it", "pt", "uk", "pl", "nl",
        "cs", "sk", "ro", "hu", "bg", "hr", "da", "fi", "sv", "el",
        "et", "lt", "lv", "sl", "mt", "tr", "ja", "zh", "ko",
    ]

    public static let supportedTargetLanguages: [DetectedLanguage] = supportedTargetCodes.map {
        .fromCode($0)
    }

    /// 25 languages supported by Parakeet TDT v3
    private static let parakeetConstraints: [NLLanguage] = [
        .english, .russian, .german, .french, .spanish,
        .italian, .portuguese, .dutch, .polish, .ukrainian,
        .czech, .slovak, .romanian, .hungarian, .bulgarian,
        .croatian, .danish, .finnish, .swedish, .greek,
        NLLanguage("et"), NLLanguage("lt"), NLLanguage("lv"),
        NLLanguage("sl"), NLLanguage("mt"),
    ]

    /// All 29 supported languages for chat/text detection (European + Turkish/CJK)
    private static let allSupportedConstraints: [NLLanguage] = parakeetConstraints + [
        .turkish, .japanese, .simplifiedChinese, .traditionalChinese, .korean,
    ]

    private static let languageMeta: [String: (name: String, flag: String)] = [
        "en": ("English", "🇬🇧"),
        "ru": ("Russian", "🇷🇺"),
        "de": ("German", "🇩🇪"),
        "fr": ("French", "🇫🇷"),
        "es": ("Spanish", "🇪🇸"),
        "it": ("Italian", "🇮🇹"),
        "pt": ("Portuguese", "🇵🇹"),
        "nl": ("Dutch", "🇳🇱"),
        "pl": ("Polish", "🇵🇱"),
        "uk": ("Ukrainian", "🇺🇦"),
        "cs": ("Czech", "🇨🇿"),
        "sk": ("Slovak", "🇸🇰"),
        "ro": ("Romanian", "🇷🇴"),
        "hu": ("Hungarian", "🇭🇺"),
        "bg": ("Bulgarian", "🇧🇬"),
        "hr": ("Croatian", "🇭🇷"),
        "da": ("Danish", "🇩🇰"),
        "fi": ("Finnish", "🇫🇮"),
        "sv": ("Swedish", "🇸🇪"),
        "et": ("Estonian", "🇪🇪"),
        "lt": ("Lithuanian", "🇱🇹"),
        "lv": ("Latvian", "🇱🇻"),
        "sl": ("Slovenian", "🇸🇮"),
        "el": ("Greek", "🇬🇷"),
        "mt": ("Maltese", "🇲🇹"),
        "tr": ("Turkish", "🇹🇷"),
        "ja": ("Japanese", "🇯🇵"),
        "zh": ("Chinese", "🇨🇳"),
        "ko": ("Korean", "🇰🇷"),
    ]

    public static func metadata(for code: String) -> (name: String, flag: String) {
        languageMeta[code.lowercased()] ?? (code.uppercased(), "🌐")
    }

    /// Detects the language of an utterance while guarding against false switches on short fragments ("Okay", "No").
    /// Falls back to `fallbackCode` (same speaker's or call's recent language) when confidence is low.
    public static func detect(
        for rawText: String,
        fallbackCode: String = "en",
        constrainToParakeet: Bool = true
    ) -> DetectedLanguage {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            return .fromCode(fallbackCode, confidence: 0)
        }

        // 1. Fast script-based check for Cyrillic (RU / UK / BG), Greek, and (for text) CJK/Hangul
        if let scriptLang = detectByScript(text, includeCJK: !constrainToParakeet) {
            return scriptLang
        }

        let words = text.split(whereSeparator: \.isWhitespace)

        // 2. NaturalLanguage NLLanguageRecognizer constrained to supported languages
        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = constrainToParakeet ? parakeetConstraints : allSupportedConstraints
        recognizer.processString(text)

        // Aggregate regional variants (e.g. zh-Hans + zh-Hant -> zh) before picking the top language
        var mergedHypotheses: [String: Double] = [:]
        for (lang, prob) in recognizer.languageHypotheses(withMaximum: 4) {
            let code = normalizeISO639_1(lang.rawValue)
            mergedHypotheses[code, default: 0] += prob
        }
        guard let best = mergedHypotheses.max(by: { $0.value < $1.value }) else {
            return .fromCode(fallbackCode, confidence: 0)
        }

        let bestCode = best.key
        let bestConf = best.value

        let minConfidence: Double
        if constrainToParakeet {
            // Live speech: require high confidence on short fragments (1–2 words or < 12 chars)
            // so the badge does not flicker on interjections like "Okay."
            if words.count <= 2 || text.count < 12 {
                minConfidence = 0.82
            } else if words.count <= 4 {
                minConfidence = 0.62
            } else {
                minConfidence = 0.48
            }
        } else {
            // Standalone chat/text snippets: avoid sticking to fallbackCode on short foreign phrases
            if words.count <= 2 || text.count < 12 {
                minConfidence = 0.55
            } else if words.count <= 4 {
                minConfidence = 0.45
            } else {
                minConfidence = 0.38
            }
        }

        if bestCode == fallbackCode {
            return .fromCode(bestCode, confidence: bestConf)
        }

        if bestConf >= minConfidence {
            return .fromCode(bestCode, confidence: bestConf)
        }

        // For live speech, keep current fallback if it is still among the top hypotheses
        if constrainToParakeet,
           let fallbackProb = mergedHypotheses[fallbackCode],
           fallbackProb >= 0.18 {
            return .fromCode(fallbackCode, confidence: fallbackProb)
        }

        // Low-confidence fallback: return confidence 0 so LanguageMemory does not lock it in as confident
        return .fromCode(fallbackCode, confidence: 0)
    }

    // MARK: - Helpers

    private static func detectByScript(_ text: String, includeCJK: Bool) -> DetectedLanguage? {
        var cyrillic = 0
        var greek = 0
        var hangul = 0
        var kana = 0
        var han = 0
        var latin = 0
        var ukSpecific = 0
        var ruSpecific = 0

        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x0400...0x04FF).contains(v) || (0x0500...0x052F).contains(v) {
                cyrillic += 1
                switch v {
                case 0x0404, 0x0454, // Ukrainian Ye
                     0x0406, 0x0456, // Ukrainian I
                     0x0407, 0x0457, // Ukrainian Yi
                     0x0490, 0x0491: // Ukrainian Ghe with upturn
                    ukSpecific += 1
                case 0x0401, 0x0451, // Russian Yo
                     0x042B, 0x044B, // Russian Yeru
                     0x042D, 0x044D: // Russian E
                    ruSpecific += 1
                default:
                    break
                }
            } else if (0x0370...0x03FF).contains(v) {
                greek += 1
            } else if (0xAC00...0xD7AF).contains(v) || (0x1100...0x11FF).contains(v) || (0x3130...0x318F).contains(v) {
                hangul += 1
            } else if (0x3040...0x30FF).contains(v) || (0xFF66...0xFF9F).contains(v) {
                kana += 1
            } else if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) {
                han += 1
            } else if (0x0041...0x005A).contains(v) || (0x0061...0x007A).contains(v) {
                latin += 1
            }
        }

        let total = cyrillic + greek + hangul + kana + han + latin
        guard total > 0 else { return nil }

        if includeCJK {
            if hangul > 0 && Double(hangul) / Double(total) >= 0.25 {
                return .fromCode("ko", confidence: 0.99)
            }
            if kana > 0 && Double(kana + han) / Double(total) >= 0.25 {
                return .fromCode("ja", confidence: 0.99)
            }
            if han > 0 && Double(han) / Double(total) >= 0.25 {
                let recognizer = NLLanguageRecognizer()
                recognizer.languageConstraints = [.simplifiedChinese, .traditionalChinese, .japanese]
                recognizer.processString(text)
                let hyps = recognizer.languageHypotheses(withMaximum: 3)
                let zhProb = (hyps[.simplifiedChinese] ?? 0) + (hyps[.traditionalChinese] ?? 0)
                let jaProb = hyps[.japanese] ?? 0
                if jaProb > zhProb {
                    return .fromCode("ja", confidence: jaProb)
                }
                return .fromCode("zh", confidence: max(zhProb, 0.90))
            }
        }

        if Double(greek) / Double(total) >= 0.4 {
            return .fromCode("el", confidence: 0.99)
        }

        if Double(cyrillic) / Double(total) >= 0.35 {
            if ukSpecific > 0 && ukSpecific >= ruSpecific {
                return .fromCode("uk", confidence: 0.95)
            }
            if ruSpecific > 0 {
                return .fromCode("ru", confidence: 0.95)
            }
            // Disambiguate RU / UK / BG using NLLanguageRecognizer constrained to Cyrillic languages
            let recognizer = NLLanguageRecognizer()
            recognizer.languageConstraints = [.russian, .ukrainian, .bulgarian]
            recognizer.processString(text)
            if let dom = recognizer.dominantLanguage {
                let code = normalizeISO639_1(dom.rawValue)
                let conf = recognizer.languageHypotheses(withMaximum: 1)[dom] ?? 0.85
                return .fromCode(code, confidence: conf)
            }
            return .fromCode("ru", confidence: 0.85)
        }

        return nil
    }

    private static func normalizeISO639_1(_ raw: String) -> String {
        let lower = raw.lowercased()
        if let dash = lower.firstIndex(of: "-") {
            return String(lower[..<dash])
        }
        return lower
    }
}
