import Foundation
import NaturalLanguage

/// A translation language pair component. Codable for history persistence,
/// Hashable for SwiftUI selection.
struct TranslationLanguage: Codable, Equatable, Hashable {
    var displayName: String
    var apiName: String
    var symbol: String

    static let english = TranslationLanguage(
        displayName: "English",
        apiName: "natural, idiomatic English",
        symbol: "EN"
    )
    static let chinese = TranslationLanguage(
        displayName: "中文",
        apiName: "natural, idiomatic Simplified Chinese (简体中文)",
        symbol: "中"
    )
    static let japanese = TranslationLanguage(
        displayName: "日本語",
        apiName: "natural, idiomatic Japanese",
        symbol: "日"
    )
    static let korean = TranslationLanguage(
        displayName: "한국어",
        apiName: "natural, idiomatic Korean",
        symbol: "한"
    )

    /// The targets the language picker offers. Anything else can still be *detected* as
    /// a source (see `fromNLLanguage`), but is not offered as a target.
    static let presets: [TranslationLanguage] = [
        .english, .chinese, .japanese, .korean
    ]

    /// Identity for routing, not instance equality. `fromNLLanguage` builds a
    /// different `chinese` value than the `.chinese` preset (`"Chinese"` / `"ZH"`
    /// versus `"中文"` / `"中"`), so `== .chinese` would miss it and simple mode
    /// would try to translate Chinese into Chinese.
    var isChinese: Bool { self == .chinese || apiName.lowercased().contains("chinese") }
    var isJapanese: Bool { self == .japanese || apiName.lowercased().contains("japanese") }
    var isKorean: Bool { self == .korean || apiName.lowercased().contains("korean") }
    var isEnglish: Bool { self == .english || apiName.lowercased().contains("english") }

    func isSame(as other: TranslationLanguage) -> Bool {
        if self == other { return true }
        if isChinese && other.isChinese { return true }
        if isJapanese && other.isJapanese { return true }
        if isKorean && other.isKorean { return true }
        if isEnglish && other.isEnglish { return true }
        return false
    }

    /// Fallback for NLLanguage values not in the presets list.
    static func fromNLLanguage(_ nl: NLLanguage) -> TranslationLanguage {
        let display = shortDisplayName(for: nl)
        let raw = nl.rawValue
        return TranslationLanguage(
            displayName: display,
            apiName: "natural, idiomatic \(display)",
            symbol: raw.prefix(2).uppercased()
        )
    }

    private static func shortDisplayName(for language: NLLanguage) -> String {
        let locale = Locale(identifier: "en")
        return locale.localizedString(forLanguageCode: language.rawValue) ?? language.rawValue
    }
}

/// Register the translation should land in, plus an automatic choice for each request.
enum Tone: String, CaseIterable, Identifiable, Codable {
    case casual
    case standard
    case formal
    case automatic

    var id: String { rawValue }

    var label: String {
        switch self {
        case .standard: return L("标准")
        case .formal: return L("正式")
        case .casual: return L("口语")
        case .automatic: return L("智能")
        }
    }

    var help: String {
        switch self {
        case .standard: return L("忠实自然，适合大多数场合")
        case .formal: return L("书面、专业，适合邮件、文档")
        case .casual: return L("轻松口语，适合聊天、社交")
        case .automatic: return L("发送文本给 Jev 判断文风，再开始翻译")
        }
    }

    var promptInstruction: String {
        switch self {
        case .standard, .automatic:
            return "Use a neutral register that faithfully matches the source's own tone."
        case .formal:
            return "Use a polished, professional register suitable for business email and documentation. Prefer complete sentences and precise vocabulary; avoid slang and contractions."
        case .casual:
            return "Use a relaxed, conversational register suitable for chat and social posts. Contractions and everyday word choices are welcome; avoid stiff or bureaucratic phrasing."
        }
    }
}

/// The recognizer is a shared mutable instance (reset between uses), so the whole
/// detector is main-actor-isolated: a future off-main caller becomes a compile error
/// instead of a silent data race.
@MainActor
enum LanguageDetector {
    private static let recognizer = NLLanguageRecognizer()

    /// Detects the source language of the input text. In simple (CN↔EN) mode the
    /// caller derives the target from the source; in multi-language mode the caller
    /// uses the user's selected target. Returns the detected source language plus a
    /// short display label.
    ///
    /// The decision is script-based rather than NLLanguageRecognizer's dominant-language
    /// guess for the CN-vs-not-CN question. The recognizer reads "这个 PR 需要 rebase 一下"
    /// as Spanish and "支持主用 API 和 fallback" as English, because a few Latin tokens
    /// outweigh the Han characters in its probabilities. Script analysis doesn't have that
    /// problem.
    static func detect(_ text: String) -> (source: TranslationLanguage, sourceLabel: String) {
        let sample = String(text.prefix(400)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sample.isEmpty else { return (.chinese, "中") }

        recognizer.reset()
        recognizer.processString(sample)
        let dominant = recognizer.dominantLanguage

        let hanCount = sample.unicodeScalars.filter(isHan).count
        let latinWords = latinWordCount(in: sample)

        // Kana and Hangul decide, unless they are outnumbered *and* the recognizer
        // disagrees: a shop called 优の良品, or an English question about 안녕. The
        // recognizer is dependable here — Japanese headlines with a single kana come
        // back as Japanese with full confidence.
        let kanaCount = sample.unicodeScalars.filter(isKana).count
        let hangulCount = sample.unicodeScalars.filter(isHangul).count
        if kanaCount + hangulCount > 0 {
            let isJapanese = kanaCount >= hangulCount
            let outnumbered = hanCount + latinWords > kanaCount + hangulCount
            if !outnumbered || dominant == nil || dominant == (isJapanese ? .japanese : .korean) {
                return isJapanese ? (.japanese, "日") : (.korean, "한")
            }
        }

        // Weigh Han characters against Latin words: one Han character carries roughly
        // one word of meaning, so this compares like with like for mixed-script text.
        // Ties fall to "not Chinese" — "I love 中国" reads as English with a loanword.
        if hanCount > 0, hanCount > latinWords {
            return (.chinese, "中")
        }

        guard let language = dominant else {
            // Nothing the recognizer can name: fall back to the same default the empty
            // input takes, keeping source and label consistent.
            return (.chinese, "中")
        }
        let detected = TranslationLanguage.fromNLLanguage(language)
        return (detected, shortLabel(for: language))
    }

    /// Sanity-checks a finished translation against the language it was supposed to land
    /// in. Catches the failure where the model treats the source text as something to
    /// answer rather than translate and replies in the wrong language entirely — the
    /// system prompt forbids that, but prompt rules are not a guarantee.
    ///
    /// Deliberately one-sided: it only reports a mismatch on decisive *script* evidence,
    /// never on `detect`'s best guess. `detect` defaults to Chinese for anything it can't
    /// name, reads kanji-only Japanese as Chinese, and reads Latin-heavy Chinese as
    /// English — running a result through it and comparing for equality would flag
    /// correct translations. Every rule below therefore needs a script that the target
    /// language essentially never writes in, and short results are not judged at all.
    /// A false negative just leaves today's behaviour; a false positive would tell the
    /// user a good translation is broken.
    static func looksLikeWrongLanguage(_ output: String, target: TranslationLanguage) -> Bool {
        let sample = String(output.prefix(400)).trimmingCharacters(in: .whitespacesAndNewlines)
        // Below this there isn't enough signal: "OK." is a plausible result in almost
        // any target language.
        guard sample.count >= 6 else { return false }

        // Letters only — CJK punctuation is excluded here (unlike `isHan`, which counts
        // it as meaning-bearing for direction detection) so a stray "。" in an otherwise
        // Latin result can't build toward a mismatch.
        let han = sample.unicodeScalars.filter(isHanLetter).count
        let kana = sample.unicodeScalars.filter(isKana).count
        let hangul = sample.unicodeScalars.filter(isHangul).count
        let cjk = han + kana + hangul
        let latin = latinWordCount(in: sample)

        switch expectedScript(for: target) {
        case .nonCJK:
            // A Latin/Cyrillic/Arabic/... target that came back mostly CJK. The 4-char
            // floor keeps a quoted loanword ("the 中国 market") from tripping it.
            return cjk >= 4 && cjk > latin
        case .han:
            return han == 0 && (kana + hangul > 0 || latin >= 3)
        case .japanese:
            // Short Kanji-only phrases (e.g. addresses/nouns) are valid Japanese, whereas a
            // clause-length Chinese output with zero Kana indicates the model replied in Chinese.
            if kana == 0, han >= 16 {
                recognizer.reset()
                recognizer.processString(sample)
                if let dominant = recognizer.dominantLanguage,
                   dominant == .simplifiedChinese || dominant == .traditionalChinese {
                    return true
                }
            }
            return kana == 0 && han == 0 && (hangul > 0 || latin >= 3)
        case .hangul:
            return hangul == 0 && (han >= 4 || latin >= 3)
        }
    }

    /// The script a finished translation in `target` must plausibly contain.
    private enum ExpectedScript {
        case han
        case japanese
        case hangul
        case nonCJK
    }

    private static func expectedScript(for target: TranslationLanguage) -> ExpectedScript {
        if target.isChinese { return .han }
        if target.isJapanese { return .japanese }
        if target.isKorean { return .hangul }
        // Targets built by `fromNLLanguage` aren't the preset instances, so fall back to
        // the English language name baked into `apiName`.
        let name = target.apiName.lowercased()
        if name.contains("chinese") { return .han }
        if name.contains("japanese") { return .japanese }
        if name.contains("korean") { return .hangul }
        return .nonCJK
    }

    // MARK: - Script tests

    private static func isHan(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x2E80...0x2EFF,       // CJK radicals
             0x3000...0x303F,       // CJK punctuation
             0x3400...0x4DBF,       // CJK Unified Extension A
             0x4E00...0x9FFF,       // CJK Unified
             0xF900...0xFAFF,       // CJK Compatibility
             0x20000...0x2FFFF:     // CJK Extension B–F
            return true
        default:
            return false
        }
    }

    /// `isHan` minus the punctuation and radical blocks: used where the question is
    /// "is this written in Han characters", not "how much meaning is here".
    private static func isHanLetter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3400...0x4DBF,       // CJK Unified Extension A
             0x4E00...0x9FFF,       // CJK Unified
             0xF900...0xFAFF,       // CJK Compatibility
             0x20000...0x2FFFF:     // CJK Extension B–F
            return true
        default:
            return false
        }
    }

    private static func isKana(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3040...0x309F,       // Hiragana
             0x30A0...0x30FF,       // Katakana
             0x31F0...0x31FF,       // Katakana phonetic extensions
             0xFF66...0xFF9D:       // Halfwidth katakana
            return true
        default:
            return false
        }
    }

    private static func isHangul(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x1100...0x11FF,       // Hangul Jamo
             0x3130...0x318F,       // Hangul Compatibility Jamo
             0xA960...0xA97F,       // Hangul Jamo Extended-A
             0xAC00...0xD7AF,       // Hangul syllables
             0xD7B0...0xD7FF:       // Hangul Jamo Extended-B
            return true
        default:
            return false
        }
    }

    private static func latinWordCount(in text: String) -> Int {
        var count = 0
        var inWord = false
        for scalar in text.unicodeScalars {
            let isLatinLetter = (0x41...0x5A).contains(scalar.value)
                || (0x61...0x7A).contains(scalar.value)
                || (0xC0...0x24F).contains(scalar.value)  // Latin-1 supplement + extended
            if isLatinLetter {
                if !inWord { count += 1; inWord = true }
            } else {
                inWord = false
            }
        }
        return count
    }

    private static func shortLabel(for language: NLLanguage) -> String {
        switch language {
        case .english: return "EN"
        case .japanese: return "日"
        case .korean: return "한"
        case .french: return "FR"
        case .german: return "DE"
        case .spanish: return "ES"
        case .portuguese: return "PT"
        case .italian: return "IT"
        case .russian: return "RU"
        case .vietnamese: return "VI"
        case .thai: return "TH"
        case .arabic: return "AR"
        case .hindi: return "HI"
        case .indonesian: return "ID"
        case .turkish: return "TR"
        case .dutch: return "NL"
        default:
            return language.rawValue.prefix(2).uppercased()
        }
    }
}
