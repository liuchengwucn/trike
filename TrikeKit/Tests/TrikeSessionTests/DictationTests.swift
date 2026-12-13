import Foundation
import Testing

@testable import TrikeSession

/// Speech recognizer locales as a phone lists them (a subset).
private let supported = Set(
    ["zh-CN", "zh-TW", "zh-HK", "yue-CN", "en-US", "en-GB", "en-IN", "en-AU", "ja-JP", "ko-KR", "fr-FR", "fr-CA"]
        .map { Locale(identifier: $0) })

private func best(_ wanted: String, region: String? = nil, without missing: Set<String> = []) -> String? {
    Dictation.speechLocale(
        for: Locale(identifier: wanted), among: supported, deviceRegion: region.map { Locale.Region($0) },
        supportsOnDevice: { !missing.contains($0.identifier) }
    )?.identifier
}

@Test func speechLocaleFollowsLanguageScriptAndRegion() {
    let cases: [(wanted: String, region: String?, expected: String?)] = [
        ("zh-Hans", "US", "zh-CN"),
        ("zh-Hans", nil, "zh-CN"),
        ("zh-Hant", "US", "zh-TW"),
        ("zh-Hant", "HK", "zh-HK"),
        ("zh-TW", "HK", "zh-TW"),
        ("yue-Hant", nil, "zh-HK"),
        ("yue-Hans", nil, "yue-CN"),
        ("en-GB", "US", "en-GB"),
        ("en", "IN", "en-IN"),
        ("en", "CN", "en-US"),
        ("ja", nil, "ja-JP"),
        ("ja-JP", "US", "ja-JP"),
        ("ko", "US", "ko-KR"),
        ("fr", "CA", "fr-CA"),
        ("cy", "GB", nil),
        ("cy-GB", nil, nil),
    ]
    for (wanted, region, expected) in cases {
        #expect(best(wanted, region: region) == expected, "\(wanted) in \(region ?? "-")")
    }
}

@Test func speechLocaleSkipsLocalesWithoutAnOnDeviceModel() {
    // Hong Kong without its model: the other Traditional Chinese one, never Simplified.
    #expect(best("zh-Hant", region: "HK", without: ["zh-HK"]) == "zh-TW")
    #expect(best("zh-Hant", region: "HK", without: ["zh-HK", "zh-TW"]) == nil)
    #expect(best("en", region: "IN", without: ["en-IN"]) == "en-US")
    #expect(best("ja", without: ["ja-JP"]) == nil)
    let ranked = Dictation.rankedLocales(
        for: Locale(identifier: "en-AU"), among: supported, deviceRegion: Locale.Region("GB")
    ).map(\.identifier)
    #expect(ranked == ["en-AU", "en-GB", "en-US", "en-IN"])
}

@Test func dictationJoinsWithASpaceOnlyBetweenWords() {
    let cases: [(before: String, text: String, expected: String)] = [
        ("", "hello", "hello"),
        ("git", "status", " status"),
        ("run it.", "Then", " Then"),
        ("fix this ", "bug", "bug"),
        ("line one\n", "line two", "line two"),
        ("look\t", "here", "here"),
        ("修复", "这个问题", "这个问题"),
        ("fix", "这个", "这个"),
        ("修复", "bug", "bug"),
        ("日本語で", "テスト", "テスト"),
        ("수정", "해주세요", " 해주세요"),
        ("fix", "버그", " 버그"),
        ("call(", "name", "name"),
        ("[", "x", "x"),
        ("{", "x", "x"),
        ("<", "x", "x"),
        ("src/", "main", "main"),
        ("done", " already spaced", " already spaced"),
    ]
    for (before, text, expected) in cases {
        #expect(Dictation.joining(text, after: before) == expected, "\(before) + \(text)")
    }
}
