import Foundation

// Hold to talk, the pure parts: which speech recognizer locale serves the user's
// language, and how dictated text joins the text already in the compose box.

public enum Dictation {
    /// The recognizer locales for `wanted`, best first: the same language (Cantonese written in
    /// Traditional Chinese also takes zh-HK, Apple's Cantonese recognizer); of those, the ones in
    /// `wanted`'s script when there are any (given, or implied by its region: zh-TW → Hant, so
    /// zh-Hans → zh-CN and zh-Hant → zh-TW / zh-HK); ordered by `wanted`'s region, then
    /// `deviceRegion`, then the most likely region of `wanted` (zh-Hant → TW, ja → JP) and of
    /// its language alone (en → US), then by identifier. Empty when nothing in the language is supported.
    public static func rankedLocales(for wanted: Locale, among supported: Set<Locale>, deviceRegion: Locale.Region?)
        -> [Locale]
    {
        let wantedLanguage = wanted.language
        guard let code = wantedLanguage.languageCode else { return [] }
        let likely = Locale.Language(identifier: wantedLanguage.maximalIdentifier)
        let traditionalCantonese = code == Locale.LanguageCode("yue") && likely.script == .hanTraditional
        var candidates = supported.filter { locale in
            guard let candidateCode = locale.language.languageCode else { return false }
            if candidateCode == code { return true }
            return traditionalCantonese && candidateCode == Locale.LanguageCode("zh") && locale.region == Locale.Region("HK")
        }
        .sorted { $0.identifier < $1.identifier }
        if let script = likely.script {
            let sameScript = candidates.filter { Self.script(of: $0) == script }
            if !sameScript.isEmpty { candidates = sameScript }
        }
        var ranked: [Locale] = []
        // The language's own most likely region too (en-AU's is AU, English's US).
        let languageRegion = Locale.Language(identifier: Locale.Language(languageCode: code).maximalIdentifier).region
        for region in [wanted.region, deviceRegion, likely.region, languageRegion].compactMap(\.self) {
            for locale in candidates where locale.region == region && !ranked.contains(locale) {
                ranked.append(locale)
            }
        }
        for locale in candidates where !ranked.contains(locale) {
            ranked.append(locale)
        }
        return ranked
    }

    /// The best of `rankedLocales` that `supportsOnDevice` accepts (one whose on-device model is
    /// there); nil when none is.
    public static func speechLocale(
        for wanted: Locale, among supported: Set<Locale>, deviceRegion: Locale.Region?,
        supportsOnDevice: (Locale) -> Bool
    ) -> Locale? {
        rankedLocales(for: wanted, among: supported, deviceRegion: deviceRegion).first(where: supportsOnDevice)
    }

    private static func script(of locale: Locale) -> Locale.Script? {
        Locale.Language(identifier: locale.language.maximalIdentifier).script
    }

    /// `text` to go after `before`: with a space between where two words would otherwise run
    /// together. None at the start, after whitespace, after an opening bracket or `/`, or next to
    /// Chinese or Japanese (which use no spaces; Korean does).
    public static func joining(_ text: String, after before: String) -> String {
        guard let last = before.unicodeScalars.last, !last.properties.isWhitespace, !"([{</".unicodeScalars.contains(last),
            let first = text.unicodeScalars.first, !first.properties.isWhitespace,
            !isUnspaced(last), !isUnspaced(first)
        else { return text }
        return " " + text
    }

    /// CJK punctuation, kana and ideographs, and fullwidth forms (not Hangul).
    private static func isUnspaced(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x2E80...0x312F, 0x3190...0x9FFF, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFFEF, 0x20000...0x3FFFF:
            true
        default:
            false
        }
    }
}
