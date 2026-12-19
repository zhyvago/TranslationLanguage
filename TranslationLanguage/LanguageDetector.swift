import Foundation
import NaturalLanguage

public nonisolated struct DetectedLanguage: Sendable, Equatable {
    public let code: String          // ISO 639-1 ("en", "de", "fr", "ru", ...)
    public let shortBadge: String    // "EN", "DE", "FR", "RU", ...
    public let localizedName: String // "Английский", "Немецкий", ...
    public let flag: String          // "🇬🇧", "🇩🇪", ...
    public let confidence: Double

    public static let english = DetectedLanguage(
        code: "en",
        shortBadge: "EN",
        localizedName: "Английский",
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

/// Быстрый локальный детектор языка речи на базе встроенного Apple NaturalLanguage.
/// Ограничен 25 европейскими языками Parakeet TDT v3 и защищён от «мигания» на коротких фразах.
public nonisolated enum LanguageDetector {
    /// 25 языков, поддерживаемых Parakeet TDT v3
    private static let parakeetConstraints: [NLLanguage] = [
        .english, .russian, .german, .french, .spanish,
        .italian, .portuguese, .dutch, .polish, .ukrainian,
        .czech, .slovak, .romanian, .hungarian, .bulgarian,
        .croatian, .danish, .finnish, .swedish, .greek,
        NLLanguage("et"), NLLanguage("lt"), NLLanguage("lv"),
        NLLanguage("sl"), NLLanguage("mt"),
    ]

    private static let languageMeta: [String: (name: String, flag: String)] = [
        "en": ("Английский", "🇬🇧"),
        "ru": ("Русский", "🇷🇺"),
        "de": ("Немецкий", "🇩🇪"),
        "fr": ("Французский", "🇫🇷"),
        "es": ("Испанский", "🇪🇸"),
        "it": ("Итальянский", "🇮🇹"),
        "pt": ("Португальский", "🇵🇹"),
        "nl": ("Нидерландский", "🇳🇱"),
        "pl": ("Польский", "🇵🇱"),
        "uk": ("Украинский", "🇺🇦"),
        "cs": ("Чешский", "🇨🇿"),
        "sk": ("Словацкий", "🇸🇰"),
        "ro": ("Румынский", "🇷🇴"),
        "hu": ("Венгерский", "🇭🇺"),
        "bg": ("Болгарский", "🇧🇬"),
        "hr": ("Хорватский", "🇭🇷"),
        "da": ("Датский", "🇩🇰"),
        "fi": ("Финский", "🇫🇮"),
        "sv": ("Шведский", "🇸🇪"),
        "et": ("Эстонский", "🇪🇪"),
        "lt": ("Литовский", "🇱🇹"),
        "lv": ("Латышский", "🇱🇻"),
        "sl": ("Словенский", "🇸🇮"),
        "el": ("Греческий", "🇬🇷"),
        "mt": ("Мальтийский", "🇲🇹"),
        "tr": ("Турецкий", "🇹🇷"),
        "ja": ("Японский", "🇯🇵"),
        "zh": ("Китайский", "🇨🇳"),
        "ko": ("Корейский", "🇰🇷"),
    ]

    public static func metadata(for code: String) -> (name: String, flag: String) {
        languageMeta[code.lowercased()] ?? (code.uppercased(), "🌐")
    }

    /// Определяет язык реплики с защитой от ложных срабатываний на коротких обрывках ("Okay", "No").
    /// При низкой уверенности наследует `fallbackCode` (язык того же спикера или звонка).
    public static func detect(
        for rawText: String,
        fallbackCode: String = "en"
    ) -> DetectedLanguage {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            return .fromCode(fallbackCode, confidence: 0)
        }

        // 1. Быстрая проверка письменности для кириллицы (RU / UK / BG) и греческого
        if let scriptLang = detectByScript(text) {
            return scriptLang
        }

        let words = text.split(whereSeparator: \.isWhitespace)

        // 2. NaturalLanguage NLLanguageRecognizer с ограничением на 25 языков Parakeet
        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = parakeetConstraints
        recognizer.processString(text)

        let hypotheses = recognizer.languageHypotheses(withMaximum: 3)
        guard let best = hypotheses.max(by: { $0.value < $1.value }) else {
            return .fromCode(fallbackCode, confidence: 0)
        }

        let bestCode = normalizeISO639_1(best.key.rawValue)
        let bestConf = best.value

        // Для коротких реплик (1–2 слова или < 12 символов) требуем высокую уверенность,
        // иначе наследуем предыдущий язык спикера, чтобы бейдж не мигал EN → DE → EN на "Okay."
        let minConfidence: Double
        if words.count <= 2 || text.count < 12 {
            minConfidence = 0.82
        } else if words.count <= 4 {
            minConfidence = 0.62
        } else {
            minConfidence = 0.48
        }

        if bestCode == fallbackCode {
            return .fromCode(bestCode, confidence: bestConf)
        }

        if bestConf >= minConfidence {
            return .fromCode(bestCode, confidence: bestConf)
        }

        // Если текущий fallback тоже среди топ-гипотез с заметной вероятностью — сохраняем его
        if let fallbackProb = hypotheses.first(where: { normalizeISO639_1($0.key.rawValue) == fallbackCode })?.value,
           fallbackProb >= 0.18 {
            return .fromCode(fallbackCode, confidence: fallbackProb)
        }

        // Неуверенный fallback: передаём confidence = 0, чтобы LanguageMemory не закрепляла его как уверенный
        return .fromCode(fallbackCode, confidence: 0)
    }

    // MARK: - Helpers

    private static func detectByScript(_ text: String) -> DetectedLanguage? {
        var cyrillic = 0
        var greek = 0
        var latin = 0
        var ukSpecific = 0
        var ruSpecific = 0

        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x0400...0x04FF).contains(v) || (0x0500...0x052F).contains(v) {
                cyrillic += 1
                switch v {
                case 0x0404, 0x0454, // Є є
                     0x0406, 0x0456, // І і
                     0x0407, 0x0457, // Ї ї
                     0x0490, 0x0491: // Ґ ґ
                    ukSpecific += 1
                case 0x0401, 0x0451, // Ё ё
                     0x042B, 0x044B, // Ы ы
                     0x042D, 0x044D: // Э э
                    ruSpecific += 1
                default:
                    break
                }
            } else if (0x0370...0x03FF).contains(v) {
                greek += 1
            } else if (0x0041...0x005A).contains(v) || (0x0061...0x007A).contains(v) {
                latin += 1
            }
        }

        let total = cyrillic + greek + latin
        guard total > 0 else { return nil }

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
            // Уточняем RU / UK / BG через NLLanguageRecognizer среди кириллических языков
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
