@testable import BarTune
import XCTest

final class RomanizerTests: XCTestCase {
    func testDetectsAndRomanizesKoreanHangul() {
        XCTAssertTrue(KoreanRomanizer.containsHangul("안녕하세요"))
        XCTAssertFalse(KoreanRomanizer.containsHangul("Hello world"))

        let romanized = KoreanRomanizer.romanizeLine("사랑해요")
        XCTAssertFalse(KoreanRomanizer.containsHangul(romanized))
        XCTAssertTrue(romanized.lowercased().contains("sarang"))
    }

    func testLeavesEnglishTextUnchanged() {
        XCTAssertEqual(KoreanRomanizer.romanizeLine("BOOMBAYAH"), "BOOMBAYAH")
        XCTAssertEqual(JapaneseRomanizer.romanizeLine("BOOMBAYAH"), "BOOMBAYAH")
    }

    func testRomanizesComposedAndDecomposedHangulIdentically() {
        let word = "사랑"
        XCTAssertEqual(KoreanRomanizer.romanizeLine(word), "sarang")
        XCTAssertEqual(KoreanRomanizer.romanizeLine(word.decomposedStringWithCanonicalMapping), "sarang")
    }

    func testKoreanDisplaySpansOnlySeparateSyllablesAtSourceWhitespace() {
        func preview(_ tokens: [String]) -> String {
            let words = tokens.map { EditableWord(text: $0) }
            return LyricTimingSession.displayWordSpans(for: words, japanese: false, korean: true)
                .map(\.previewText).joined()
        }

        XCTAssertEqual(preview(["사", "", "랑"]), "sarang")
        XCTAssertEqual(preview(["사", " ", "랑"]), "sa rang")
        XCTAssertEqual(preview(["사", "", " 랑"]), "sa rang")
    }

    func testDetectsKoreanTrack() {
        let lines = [
            LyricLine(id: 0, timestamp: 1.0, text: "Blackpink in your area"),
            LyricLine(id: 1, timestamp: 5.0, text: "붐바야"),
        ]
        XCTAssertTrue(KoreanRomanizer.isKoreanTrack(lines))
    }

    func testDetectsAndRomanizesChineseToPinyin() {
        let chineseLines = [
            LyricLine(id: 0, timestamp: 1.0, text: "你好世界"),
            LyricLine(id: 1, timestamp: 5.0, text: "我爱你"),
        ]
        XCTAssertTrue(ChineseRomanizer.isChineseTrack(chineseLines))

        let pinyin = ChineseRomanizer.romanizeLine("你好世界")
        XCTAssertFalse(ChineseRomanizer.containsHan(pinyin))
        XCTAssertTrue(pinyin.lowercased().contains("ni hao"))
        XCTAssertEqual(ChineseRomanizer.romanizeLine("Hello"), "Hello")
    }

    func testDoesNotMisclassifyJapaneseKanjiTrackAsChinese() {
        let japaneseLines = [
            LyricLine(id: 0, timestamp: 1.0, text: "夢ならばどれほどよかったでしょう"),
        ]
        XCTAssertTrue(JapaneseRomanizer.isJapaneseTrack(japaneseLines))
        XCTAssertFalse(ChineseRomanizer.isChineseTrack(japaneseLines))
    }

    func testKoreanPhonologicalAssimilation() {
        XCTAssertEqual(KoreanRomanizer.romanizeLine("있어"), "isseo")
        XCTAssertEqual(KoreanRomanizer.romanizeLine("합니다"), "hamnida")
        XCTAssertEqual(KoreanRomanizer.romanizeLine("빨리"), "ppalli")
        XCTAssertEqual(KoreanRomanizer.romanizeLine("먹어"), "meogeo")
    }
}

final class JapaneseWordRomanizerTests: XCTestCase {
    func testTimedWordsKeepTheWholeLineReading() {
        let words = ["舵取り", "粘土", "に", "固まっ", "て", "いく", "越し", "が", "曇っ", "て"]
        let romanized = JapaneseRomanizer.romanizeWords(words)

        XCTAssertEqual(romanized.count, words.count)
        XCTAssertEqual(
            romanized.filter { !$0.isEmpty }.joined(separator: " "),
            JapaneseRomanizer.romanizeLine(words.joined())
        )
        XCTAssertTrue(romanized.joined(separator: " ").contains("katamatte"), "\(romanized)")
        XCTAssertFalse(romanized.contains("katama"))
    }

    func testLatinWordsPassThrough() {
        XCTAssertEqual(JapaneseRomanizer.romanizeWords(["hello ", "world"]), ["hello ", "world"])
    }

    func testLatinWordsInAMixedLineKeepTheirOwnReadings() {
        let words = ["I", "don't", "have", "no", "friends,", "そう", "誰", "も"]
        let romanized = JapaneseRomanizer.romanizeWords(words, forAlignment: true)

        XCTAssertEqual(Array(romanized.prefix(5)).map { $0.lowercased() }, ["i", "don't", "have", "no", "friends,"])
        XCTAssertEqual(
            ForcedAlignmentText.words(for: "I don't have no friends, そう誰も", script: .japanese).prefix(5).map(\.reading),
            ["i", "don't", "have", "no", "friends"]
        )
        XCTAssertEqual(
            JapaneseRomanizer.romanizeWordSpans(words).prefix(5).map { $0.text.lowercased() },
            ["i", "don't", "have", "no", "friends,"]
        )
        // Japanese punctuation is not a Latin word boundary.
        XCTAssertFalse(JapaneseRomanizer.romanizeWords(["空", "、", "海"]).joined().contains(" "))
    }

    func testAlignmentRomanizationMapsParticlesWoAndHeWithoutChangingDisplay() {
        XCTAssertEqual(JapaneseRomanizer.romanizeWords(["空", "へ"], forAlignment: true), ["sora", "e"])
        XCTAssertEqual(
            JapaneseRomanizer.romanizeWords(["君", "を", "愛し", "てる"], forAlignment: true),
            ["kimi", "o", "aishi", "teru"]
        )
        XCTAssertEqual(JapaneseRomanizer.romanizeWords(["海", "へ", "行く"], forAlignment: true), ["umi", "e", "iku"])

        // Non-particle へ inside words must keep its consonant.
        XCTAssertEqual(JapaneseRomanizer.romanizeWords(["部屋", "へ"], forAlignment: true), ["heya", "e"])
        XCTAssertEqual(JapaneseRomanizer.romanizeWords(["平和", "を"], forAlignment: true), ["heiwa", "o"])

        // Display romanization preserves the existing を -> wo and へ -> he convention.
        XCTAssertEqual(JapaneseRomanizer.romanizeWords(["空", "へ"]), ["sora", "he"])
        XCTAssertEqual(
            JapaneseRomanizer.romanizeWords(["君", "を", "愛し", "てる"]),
            ["kimi", "wo", "aishi", "teru"]
        )
        XCTAssertEqual(JapaneseRomanizer.romanizeLine("空へ"), "sora he")
        XCTAssertEqual(JapaneseRomanizer.romanizeLine("君を愛してる"), "kimi wo aishi teru")
        XCTAssertEqual(JapaneseRomanizer.romanizeWordSpans(["海", "へ", "行く"]).map(\.text), ["umi", "he", "iku"])
    }

    func testNormalizesTrailingJapanesePunctuation() {
        let line = JapaneseRomanizer.romanizeLine("さよなら！")
        XCTAssertTrue(line.hasSuffix("!"), "Expected ASCII exclamation mark in \(line)")
        XCTAssertFalse(line.contains("！"))
    }

    func testKanaReadingDecodesToTheCommonerKana() {
        // preferredKanaForRomaji pins the commoner forms: を/ぉ share "o" with お, ぢ shares "ji"
        // with じ and づ shares "zu" with ず, and the rarer forms have higher code points.
        XCTAssertEqual(JapaneseRomanizer.kanaReading(of: "お"), "お")
        XCTAssertEqual(JapaneseRomanizer.kanaReading(of: "じ"), "じ")
        XCTAssertEqual(JapaneseRomanizer.kanaReading(of: "ず"), "ず")
        // A single kana beats a compound reading of the same romaji ("wa" is also うぁ), and a
        // regular kana beats the small kana sharing its romaji (ぁ/ぃ/ぅ/ぇ).
        XCTAssertEqual(JapaneseRomanizer.kanaReading(of: "わ"), "わ", "single わ beats compound うぁ")
        XCTAssertEqual(JapaneseRomanizer.kanaReading(of: "あ"), "あ", "regular あ beats small ぁ")
        XCTAssertEqual(JapaneseRomanizer.kanaReading(of: "い"), "い", "regular い beats small ぃ")
        XCTAssertEqual(JapaneseRomanizer.kanaReading(of: "う"), "う", "regular う beats small ぅ")
        XCTAssertEqual(JapaneseRomanizer.kanaReading(of: "え"), "え", "regular え beats small ぇ")
    }
}
