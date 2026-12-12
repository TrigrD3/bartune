import Foundation

enum JapaneseRomanizer {
    private static let jaLocale = Locale(identifier: "ja") as CFLocale
    private static let tokenizerLock = NSLock()
    private static var sharedTokenizer: CFStringTokenizer?

    static func containsKana(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x3040...0x309F).contains(v)
                || (0x30A0...0x30FF).contains(v)
                || (0xFF66...0xFF9F).contains(v) {
                return true
            }
        }
        return false
    }

    private static func isSupplementaryHan(_ v: UInt32) -> Bool {
        (0x20000...0x2FA1F).contains(v) || (0x30000...0x323AF).contains(v)
    }

    static func containsKanji(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x4E00...0x9FFF).contains(v)
                || (0x3400...0x4DBF).contains(v)
                || (0xF900...0xFAFF).contains(v)
                || isSupplementaryHan(v)
                || v == 0x3005 || v == 0x3006 || v == 0x30F6 {
                return true
            }
        }
        return false
    }

    static func containsJapaneseOrCJK(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x3040...0x309F).contains(v)
                || (0x30A0...0x30FF).contains(v)
                || (0x4E00...0x9FFF).contains(v)
                || (0x3400...0x4DBF).contains(v)
                || isSupplementaryHan(v) {
                return true
            }
        }
        return false
    }

    static func isJapaneseTrack(_ lines: [LyricLine]) -> Bool {
        lines.contains { containsKana($0.text) }
    }

    static func romanizeLine(_ text: String) -> String {
        guard containsJapaneseOrCJK(text) else { return text }
        let joined = finish(romanizedParts(text).map(\.text).joined(separator: " "))
        return joined.isEmpty ? text : joined
    }

    struct RomanizedWordSpan: Equatable {
        let text: String
        let sourceRange: ClosedRange<Int>
    }

    /// Romanizes the words of one timed line in context, so readings and small っ that span word
    /// boundaries come out as they do for the whole line. Returns one string per word; a word whose
    /// reading was merged into the previous word gets "".
    /// When `forAlignment` is true, particles `を` and `へ` are mapped to `"o"` and `"e"` to match
    /// sung pronunciation for acoustic alignment without changing display romanization.
    static func romanizeWords(_ words: [String], forAlignment: Bool = false) -> [String] {
        let text = words.joined()
        guard containsJapaneseOrCJK(text) else { return words }
        var out = Array(repeating: "", count: words.count)
        for span in buildWordSpans(words, forAlignment: forAlignment) {
            out[span.sourceRange.lowerBound] = span.text
        }
        return out
    }

    /// Romanizes timed words in context and returns each non-empty romanized span along with the
    /// inclusive range of source word indices that contributed to it.
    static func romanizeWordSpans(_ words: [String]) -> [RomanizedWordSpan] {
        buildWordSpans(words, forAlignment: false)
    }

    private static func buildWordSpans(_ words: [String], forAlignment: Bool) -> [RomanizedWordSpan] {
        guard !words.isEmpty else { return [] }
        guard containsJapaneseOrCJK(words.joined()) else {
            return words.enumerated().map { RomanizedWordSpan(text: $0.element, sourceRange: $0.offset...$0.offset) }
        }
        var text = ""
        var wordStarts: [Int] = []
        wordStarts.reserveCapacity(words.count)
        for (index, word) in words.enumerated() {
            // Unspaced, adjacent Latin words merge in the tokenizer and all but the first lose their reading.
            if index > 0, let previous = words[index - 1].last, let next = word.first,
               previous.isASCII, !previous.isWhitespace, next.isASCII, next.isLetter || next.isNumber {
                text += " "
            }
            wordStarts.append((text as NSString).length)
            text += word
        }
        var grouped = Array(repeating: [String](), count: words.count)
        var endIndices = Array(0..<words.count)
        var ownerCursor = 0
        for part in romanizedParts(text, forAlignment: forAlignment) {
            while ownerCursor + 1 < wordStarts.count && wordStarts[ownerCursor + 1] <= part.location {
                ownerCursor += 1
            }
            let owner = ownerCursor
            var lastWord = owner
            while lastWord + 1 < wordStarts.count && wordStarts[lastWord + 1] < part.end {
                lastWord += 1
            }
            grouped[owner].append(part.text)
            if lastWord > endIndices[owner] {
                endIndices[owner] = lastWord
            }
        }
        return grouped.enumerated().compactMap { index, parts in
            let finished = finish(parts.joined(separator: " "))
            guard !finished.isEmpty else { return nil }
            return RomanizedWordSpan(text: finished, sourceRange: index...endIndices[index])
        }
    }

    private static func finish(_ joined: String) -> String {
        resolveSokuon(
            joined
                .replacingOccurrences(of: "~tsu ", with: "~tsu")
                .replacingOccurrences(of: " ,", with: ",")
                .replacingOccurrences(of: " .", with: ".")
                .replacingOccurrences(of: " !", with: "!")
                .replacingOccurrences(of: " ?", with: "?")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    /// Romanized tokens and punctuation of `text`, each with its UTF-16 range. A token ending in a
    /// small っ is merged with the token after it, which supplies the doubled consonant.
    private static func romanizedParts(_ text: String, forAlignment: Bool = false) -> [(location: Int, end: Int, text: String)] {
        let nsText = text as NSString
        let cfText = text as CFString
        let fullRange = CFRange(location: 0, length: CFStringGetLength(cfText))

        tokenizerLock.lock()
        defer { tokenizerLock.unlock() }

        let tokenizer: CFStringTokenizer
        if let existing = sharedTokenizer {
            CFStringTokenizerSetString(existing, cfText, fullRange)
            tokenizer = existing
        } else if let created = CFStringTokenizerCreate(
            kCFAllocatorDefault,
            cfText,
            fullRange,
            kCFStringTokenizerUnitWord,
            jaLocale
        ) {
            sharedTokenizer = created
            tokenizer = created
        } else {
            return [(0, nsText.length, text)]
        }

        var parts: [(location: Int, end: Int, text: String)] = []
        var cursor = 0

        while !CFStringTokenizerAdvanceToNextToken(tokenizer).isEmpty {
            let tokenRange = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            guard tokenRange.location != kCFNotFound, tokenRange.length > 0 else { continue }

            // Preserve any gap (punctuation/spaces) between tokens
            if tokenRange.location > cursor {
                let gap = nsText.substring(with: NSRange(location: cursor, length: tokenRange.location - cursor))
                    .trimmingCharacters(in: .whitespaces)
                if !gap.isEmpty {
                    parts.append((cursor, tokenRange.location, normalizeJapanesePunctuation(gap)))
                }
            }

            let tokenEnd = tokenRange.location + tokenRange.length
            let rawToken = nsText.substring(with: NSRange(location: tokenRange.location, length: tokenRange.length))
            if containsJapaneseOrCJK(rawToken),
               let latin = CFStringTokenizerCopyCurrentTokenAttribute(
                   tokenizer,
                   kCFStringTokenizerAttributeLatinTranscription
               ) as? String,
               !latin.isEmpty {
                // Convert macOS macrons (ō, ū, etc.) to clean readable romaji and normalize particles
                let cleaned = latin
                    .replacingOccurrences(of: "ō", with: "ou")
                    .replacingOccurrences(of: "ū", with: "uu")
                    .replacingOccurrences(of: "ā", with: "aa")
                    .replacingOccurrences(of: "ī", with: "ii")
                    .replacingOccurrences(of: "ē", with: "ee")
                if rawToken == "は" && cleaned == "ha" {
                    parts.append((tokenRange.location, tokenEnd, "wa"))
                } else if forAlignment, rawToken == "を" && cleaned == "wo" {
                    parts.append((tokenRange.location, tokenEnd, "o"))
                } else if forAlignment, rawToken == "へ" && cleaned == "he" {
                    parts.append((tokenRange.location, tokenEnd, "e"))
                } else {
                    parts.append((tokenRange.location, tokenEnd, cleaned))
                }
            } else {
                parts.append((tokenRange.location, tokenEnd, rawToken))
            }

            cursor = tokenEnd
        }

        if cursor < nsText.length {
            let tail = nsText.substring(from: cursor).trimmingCharacters(in: .whitespaces)
            if !tail.isEmpty {
                parts.append((cursor, nsText.length, normalizeJapanesePunctuation(tail)))
            }
        }

        var merged: [(location: Int, end: Int, text: String)] = []
        for part in parts {
            if let last = merged.last,
               last.text.hasSuffix("~tsu"),
               part.text.first?.isLetter == true {
                merged[merged.count - 1].text = last.text + part.text
                merged[merged.count - 1].end = max(last.end, part.end)
            } else {
                merged.append(part)
            }
        }
        return merged
    }

    private static func normalizeJapanesePunctuation(_ text: String) -> String {
        text
            .replacingOccurrences(of: "、", with: ", ")
            .replacingOccurrences(of: "。", with: ".")
            .replacingOccurrences(of: "！", with: "!")
            .replacingOccurrences(of: "？", with: "?")
            .replacingOccurrences(of: "「", with: "\"")
            .replacingOccurrences(of: "」", with: "\"")
    }

    /// Converts macOS tokenizer's `~tsu` (small っ) into a doubled following consonant (e.g., `waka~tsuteru` -> `wakatteru`).
    private static func resolveSokuon(_ input: String) -> String {
        guard input.contains("~tsu") else { return input }
        let chars = Array(input)
        var out = ""
        var i = 0
        while i < chars.count {
            if i + 3 < chars.count,
               chars[i] == "~", chars[i + 1] == "t", chars[i + 2] == "s", chars[i + 3] == "u" {
                if i + 4 < chars.count, chars[i + 4].isLetter {
                    out.append(chars[i + 4])
                }
                i += 4
            } else {
                out.append(chars[i])
                i += 1
            }
        }
        return out
    }

    /// Splits a pure hiragana/katakana string into per-mora `(display, reading)` spans.
    /// Returns `[]` immediately if any Kanji is present or no kana are found.
    static func kanaMoraSpans(_ text: String) -> [(display: String, reading: String)] {
        guard containsKana(text), !containsKanji(text) else { return [] }

        let chars = Array(text)
        var spans: [(display: String, reading: String)] = []
        var i = 0
        var pendingSokuon = ""

        while i < chars.count {
            let ch = chars[i]
            let hira = toHiragana(ch)

            // Small っ/ッ (sokuon) doubles the consonant of the following kana.
            if hira == "っ" {
                if i + 1 < chars.count, isBaseKana(chars[i + 1]) {
                    pendingSokuon.append(ch)
                    i += 1
                    continue
                }
                if !pendingSokuon.isEmpty {
                    if !spans.isEmpty {
                        spans[spans.count - 1].display.append(pendingSokuon)
                    } else {
                        spans.append((pendingSokuon, ""))
                    }
                    pendingSokuon = ""
                }
                if !spans.isEmpty {
                    spans[spans.count - 1].display.append(ch)
                } else {
                    spans.append((String(ch), ""))
                }
                i += 1
                continue
            }

            // Prolonged sound mark ー lengthens the preceding mora's vowel.
            if hira == "ー" {
                if !spans.isEmpty {
                    let prev = spans[spans.count - 1].reading
                    let ext: String = switch prev.last {
                    case "a": "a"
                    case "i": "i"
                    case "u": "u"
                    case "e": "e"
                    case "o": "u"
                    default: ""
                    }
                    spans[spans.count - 1].display.append(ch)
                    spans[spans.count - 1].reading += ext
                } else {
                    spans.append((String(ch), ""))
                }
                i += 1
                continue
            }

            if isBaseKana(ch) {
                var display = pendingSokuon + String(ch)
                var key = String(hira)
                if i + 1 < chars.count {
                    let nextHira = toHiragana(chars[i + 1])
                    let combinedKey = key + String(nextHira)
                    if smallCombiningKana.contains(nextHira), kanaTable[combinedKey] != nil {
                        display.append(chars[i + 1])
                        key = combinedKey
                        i += 1
                    }
                }
                let baseReading = kanaTable[key] ?? ""
                let reading: String = if !pendingSokuon.isEmpty, let first = baseReading.first, first.isLetter {
                    String(first) + baseReading
                } else {
                    baseReading
                }
                pendingSokuon = ""
                spans.append((display, reading))
                i += 1
            } else {
                if !pendingSokuon.isEmpty {
                    spans.append((pendingSokuon, ""))
                    pendingSokuon = ""
                }
                spans.append((String(ch), String(ch)))
                i += 1
            }
        }

        if !pendingSokuon.isEmpty {
            spans.append((pendingSokuon, ""))
        }
        return spans
    }

    private static func toHiragana(_ ch: Character) -> Character {
        let composed = String(ch).precomposedStringWithCompatibilityMapping.precomposedStringWithCanonicalMapping
        guard let scalar = composed.unicodeScalars.first, composed.unicodeScalars.count == 1 else { return ch }
        let v = scalar.value
        if (0x30A1...0x30F6).contains(v), let mapped = Unicode.Scalar(v - 0x60) {
            return Character(mapped)
        }
        return Character(composed)
    }

    private static func isBaseKana(_ ch: Character) -> Bool {
        let composed = String(ch).precomposedStringWithCompatibilityMapping.precomposedStringWithCanonicalMapping
        guard let scalar = composed.unicodeScalars.first, composed.unicodeScalars.count == 1 else { return false }
        let v = scalar.value
        return (0x3041...0x3096).contains(v) || (0x30A1...0x30F6).contains(v)
    }

    private static let smallCombiningKana: Set<Character> = ["ゃ", "ゅ", "ょ", "ぁ", "ぃ", "ぅ", "ぇ", "ぉ", "ゎ"]

    private static let kanaTable: [String: String] = [
        "あ": "a", "い": "i", "う": "u", "え": "e", "お": "o",
        "ぁ": "a", "ぃ": "i", "ぅ": "u", "ぇ": "e", "ぉ": "o",
        "か": "ka", "き": "ki", "く": "ku", "け": "ke", "こ": "ko",
        "さ": "sa", "し": "shi", "す": "su", "せ": "se", "そ": "so",
        "た": "ta", "ち": "chi", "つ": "tsu", "て": "te", "と": "to",
        "な": "na", "に": "ni", "ぬ": "nu", "ね": "ne", "の": "no",
        "は": "ha", "ひ": "hi", "ふ": "fu", "へ": "he", "ほ": "ho",
        "ま": "ma", "み": "mi", "む": "mu", "め": "me", "も": "mo",
        "や": "ya", "ゆ": "yu", "よ": "yo",
        "ら": "ra", "り": "ri", "る": "ru", "れ": "re", "ろ": "ro",
        "わ": "wa", "ゐ": "wi", "ゑ": "we", "を": "o", "ん": "n",
        "が": "ga", "ぎ": "gi", "ぐ": "gu", "げ": "ge", "ご": "go",
        "ざ": "za", "じ": "ji", "ず": "zu", "ぜ": "ze", "ぞ": "zo",
        "だ": "da", "ぢ": "ji", "づ": "zu", "で": "de", "ど": "do",
        "ば": "ba", "び": "bi", "ぶ": "bu", "べ": "be", "ぼ": "bo",
        "ぱ": "pa", "ぴ": "pi", "ぷ": "pu", "ぺ": "pe", "ぽ": "po",
        "ゔ": "vu",
        "きゃ": "kya", "きゅ": "kyu", "きょ": "kyo",
        "しゃ": "sha", "しゅ": "shu", "しょ": "sho", "しぇ": "she",
        "ちゃ": "cha", "ちゅ": "chu", "ちょ": "cho", "ちぇ": "che",
        "にゃ": "nya", "にゅ": "nyu", "にょ": "nyo",
        "ひゃ": "hya", "ひゅ": "hyu", "ひょ": "hyo",
        "みゃ": "mya", "みゅ": "myu", "みょ": "myo",
        "りゃ": "rya", "りゅ": "ryu", "りょ": "ryo",
        "ぎゃ": "gya", "ぎゅ": "gyu", "ぎょ": "gyo",
        "じゃ": "ja", "じゅ": "ju", "じょ": "jo", "じぇ": "je",
        "びゃ": "bya", "びゅ": "byu", "びょ": "byo",
        "ぴゃ": "pya", "ぴゅ": "pyu", "ぴょ": "pyo",
        "ふぁ": "fa", "ふぃ": "fi", "ふぇ": "fe", "ふぉ": "fo",
        "てぃ": "ti", "てゅ": "tyu", "でぃ": "di", "でゅ": "dyu", "とぅ": "tu", "どぅ": "du",
        "つぁ": "tsa", "すぃ": "si", "いぇ": "ye", "くぁ": "kwa", "うぁ": "wa",
        "うぃ": "wi", "うぇ": "we", "うぉ": "wo",
        "ゔぁ": "va", "ゔぃ": "vi", "ゔぇ": "ve", "ゔぉ": "vo",
    ]

    /// The kana reading of `text`: its romaji decoded back to kana with the mora table inverted,
    /// for feeding an aligner model that reads kana but not a kanji of the lyrics.
    static func kanaReading(of text: String) -> String? {
        guard containsJapaneseOrCJK(text) else { return nil }
        let romaji = romanizeLine(text)
        guard romaji != text else { return nil }
        var out = ""
        var rest = Substring(romaji)
        while !rest.isEmpty {
            if let match = kanaByRomaji.first(where: { rest.hasPrefix($0.key) }) {
                out += match.value
                rest = rest.dropFirst(match.key.count)
            } else {
                rest = rest.dropFirst()
            }
        }
        return out.isEmpty ? nil : out
    }

    /// The inverted `kanaTable`, longest romaji first so compound readings decode greedily.
    /// Ambiguous romaji prefer a single kana over a compound one and a regular kana over a small
    /// one (small kana sit two code points before their regular form); a few commoner forms
    /// (お, じ, ず) are pinned explicitly.
    private static let kanaByRomaji: [(key: String, value: String)] = {
        var best: [String: String] = [:]
        for (kana, romaji) in kanaTable {
            if let existing = best[romaji],
               !(kana.count < existing.count || (kana.count == existing.count && kana > existing)) {
                continue
            }
            best[romaji] = kana
        }
        var resolved = best
        for (romaji, kana) in preferredKanaForRomaji where resolved[romaji] != nil {
            resolved[romaji] = kana
        }
        return resolved.map { ($0.key, $0.value) }.sorted { $0.key.count > $1.key.count }
    }()

    /// The commoner kana for the romaji whose default pick is a rarer form (を/お, ぢ/じ, づ/ず).
    private static let preferredKanaForRomaji: [String: String] = ["o": "お", "ji": "じ", "zu": "ず"]
}

enum KoreanRomanizer {
    private static let initials = [
        "g", "kk", "n", "d", "tt", "r", "m", "b", "pp", "s",
        "ss", "", "j", "jj", "ch", "k", "t", "p", "h",
    ]
    private static let medials = [
        "a", "ae", "ya", "yae", "eo", "e", "yeo", "ye", "o", "wa",
        "wae", "oe", "yo", "u", "wo", "we", "wi", "yu", "eu", "ui", "i",
    ]
    private static let finals = [
        "", "k", "k", "k", "n", "n", "n", "t", "l", "k",
        "m", "l", "l", "l", "l", "l", "m", "p", "p", "t",
        "t", "ng", "t", "t", "k", "t", "p", "t",
    ]

    static func containsHangul(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0xAC00...0xD7A3).contains(v)
                || (0x1100...0x11FF).contains(v)
                || (0x3130...0x318F).contains(v) {
                return true
            }
        }
        return false
    }

    static func isKoreanTrack(_ lines: [LyricLine]) -> Bool {
        lines.contains { containsHangul($0.text) }
    }

    private static let liaisonOnsets: [Int: (codas: String, onset: String)] = [
        1: ("", "g"), 2: ("", "kk"), 3: ("k", "s"), 4: ("", "n"), 5: ("n", "j"),
        6: ("n", ""), 7: ("", "d"), 8: ("", "r"), 9: ("l", "g"), 10: ("l", "m"),
        11: ("l", "b"), 12: ("l", "s"), 13: ("l", "t"), 14: ("l", "p"), 15: ("l", ""),
        16: ("", "m"), 17: ("", "b"), 18: ("p", "s"), 19: ("", "s"), 20: ("", "ss"),
        22: ("", "j"), 23: ("", "ch"), 24: ("", "k"), 25: ("", "t"), 26: ("", "p"),
        27: ("", ""),
    ]

    private static let compatibilityJamoMap: [UInt32: String] = [
        0x3131: "g", 0x3132: "kk", 0x3134: "n", 0x3137: "d", 0x3138: "tt",
        0x3139: "r", 0x3141: "m", 0x3142: "b", 0x3143: "pp", 0x3145: "s",
        0x3146: "ss", 0x3147: "", 0x3148: "j", 0x3149: "jj", 0x314A: "ch",
        0x314B: "k", 0x314C: "t", 0x314D: "p", 0x314E: "h",
        0x314F: "a", 0x3150: "ae", 0x3151: "ya", 0x3152: "yae", 0x3153: "eo",
        0x3154: "e", 0x3155: "yeo", 0x3156: "ye", 0x3157: "o", 0x3158: "wa",
        0x3159: "wae", 0x315A: "oe", 0x315B: "yo", 0x315C: "u", 0x315D: "wo",
        0x315E: "we", 0x315F: "wi", 0x3160: "yu", 0x3161: "eu", 0x3162: "ui",
        0x3163: "i",
    ]

    private static let aspirationFromH: [Int: String] = [0: "k", 3: "t", 7: "p", 12: "ch"]
    private static let aspirationBeforeH: [Int: (coda: String, onset: String)] = [
        1: ("", "k"), 2: ("", "k"), 24: ("", "k"), 9: ("l", "k"),
        7: ("", "t"), 19: ("", "t"), 20: ("", "t"), 25: ("", "t"),
        17: ("", "p"), 26: ("", "p"), 11: ("l", "p"),
        22: ("", "ch"), 23: ("", "ch"), 5: ("n", "ch"),
    ]

    static func romanizeLine(_ text: String) -> String {
        guard containsHangul(text) else { return text }
        let joined = romanizeSyllables(text).map(\.reading).joined()
        let trimmed = joined.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? text : trimmed
    }

    /// Produces per-Hangul-block context-aware `(display, reading)` pairs, preserving liaison,
    /// nasalization, palatalization, and aspiration boundaries so joining all readings equals `romanizeLine`.
    static func romanizeSyllables(_ text: String) -> [(display: String, reading: String)] {
        let scalars = Array(text.precomposedStringWithCanonicalMapping.unicodeScalars)
        var result: [(display: String, reading: String)] = []
        result.reserveCapacity(scalars.count)
        var carriedOnset: String?

        func decodeHangul(_ scalar: Unicode.Scalar) -> (initial: Int, medial: Int, final: Int)? {
            let v = scalar.value
            guard v >= 0xAC00, v <= 0xD7A3 else { return nil }
            let index = Int(v - 0xAC00)
            return (index / (21 * 28), (index % (21 * 28)) / 28, index % 28)
        }

        for idx in scalars.indices {
            let scalar = scalars[idx]
            let display = String(scalar)
            if let syllable = decodeHangul(scalar) {
                var reading = carriedOnset ?? initials[syllable.initial]
                carriedOnset = nil
                reading.append(medials[syllable.medial])

                let nextSyllable = (idx + 1 < scalars.count) ? decodeHangul(scalars[idx + 1]) : nil
                if syllable.final != 0, let next = nextSyllable {
                    if next.initial == 11, next.medial == 20, [7, 13, 25].contains(syllable.final) {
                        // Palatalization: ㄷ+이 -> ji, ㅌ+이 -> chi, ㄾ+이 -> l+chi.
                        if syllable.final == 13 { reading.append("l") }
                        carriedOnset = syllable.final == 7 ? "j" : "ch"
                    } else if [6, 15, 27].contains(syllable.final), let aspirated = aspirationFromH[next.initial] {
                        // Aspiration: final ㅎ/ㄶ/ㅀ + ㄱ/ㄷ/ㅂ/ㅈ -> k/t/p/ch.
                        if syllable.final == 6 {
                            reading.append("n")
                        } else if syllable.final == 15 {
                            reading.append("l")
                        }
                        carriedOnset = aspirated
                    } else if syllable.final == 7, next.initial == 18, next.medial == 20 {
                        // Palatalization with aspiration: ㄷ + 히 -> 치 (e.g. 닫히다 -> dachida).
                        carriedOnset = "ch"
                    } else if next.initial == 18, let aspirated = aspirationBeforeH[syllable.final] {
                        // Aspiration: final ㄱ/ㄷ/ㅂ/ㅈ + initial ㅎ -> k/t/p/ch.
                        reading.append(aspirated.coda)
                        carriedOnset = aspirated.onset
                    } else if next.initial == 11, let liaison = liaisonOnsets[syllable.final] {
                        // Liaison: batchim moves into the following silent ㅇ onset.
                        reading.append(liaison.codas)
                        carriedOnset = liaison.onset
                    } else if (next.initial == 2 || next.initial == 6) && [17, 18, 26].contains(syllable.final) {
                        reading.append("m")
                    } else if (next.initial == 2 || next.initial == 6) && [7, 19, 20, 22, 23, 25, 27].contains(syllable.final) {
                        reading.append("n")
                    } else if (next.initial == 2 || next.initial == 6) && [1, 2, 3, 24].contains(syllable.final) {
                        reading.append("ng")
                    } else if syllable.final == 8 && (next.initial == 5 || next.initial == 2) {
                        reading.append("l")
                        carriedOnset = "l"
                    } else if syllable.final == 4 && next.initial == 5 {
                        reading.append("l")
                        carriedOnset = "l"
                    } else {
                        reading.append(finals[syllable.final])
                    }
                } else {
                    reading.append(finals[syllable.final])
                }
                result.append((display, reading))
            } else if let jamo = compatibilityJamoMap[scalar.value] {
                carriedOnset = nil
                result.append((display, jamo))
            } else {
                carriedOnset = nil
                result.append((display, display))
            }
        }

        return result
    }
}

enum ChineseRomanizer {
    static func containsHan(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x4E00...0x9FFF).contains(v)
                || (0x3400...0x4DBF).contains(v)
                || (0xF900...0xFAFF).contains(v)
                || (0x20000...0x2FA1F).contains(v)
                || (0x30000...0x323AF).contains(v) {
                return true
            }
        }
        return false
    }

    static func isChineseTrack(_ lines: [LyricLine]) -> Bool {
        guard !JapaneseRomanizer.isJapaneseTrack(lines),
              !KoreanRomanizer.isKoreanTrack(lines)
        else { return false }
        return lines.contains { containsHan($0.text) }
    }

    static func romanizeLine(_ text: String) -> String {
        guard containsHan(text) else { return text }
        guard let pinyin = text.applyingTransform(.mandarinToLatin, reverse: false)?
            .applyingTransform(.stripDiacritics, reverse: false)
        else { return text }

        let cleaned = pinyin
            .replacingOccurrences(of: "，", with: ", ")
            .replacingOccurrences(of: "。", with: ".")
            .replacingOccurrences(of: "！", with: "!")
            .replacingOccurrences(of: "？", with: "?")
            .replacingOccurrences(of: " ,", with: ",")
            .replacingOccurrences(of: " .", with: ".")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? text : cleaned
    }

    /// Computes context-aware Pinyin for each contiguous Han run in `text` and slices it per Han character.
    static func romanizeSyllables(_ text: String) -> [(display: String, reading: String)] {
        let chars = Array(text)
        var result: [(display: String, reading: String)] = []
        result.reserveCapacity(chars.count)
        var i = 0

        while i < chars.count {
            if containsHan(String(chars[i])) {
                var end = i + 1
                while end < chars.count, containsHan(String(chars[end])) {
                    end += 1
                }
                let hanRun = chars[i..<end]
                let hanWord = String(hanRun)
                let pinyin = hanWord.applyingTransform(.mandarinToLatin, reverse: false)?
                    .applyingTransform(.stripDiacritics, reverse: false) ?? ""
                let parts = pinyin.split(whereSeparator: \.isWhitespace).map(String.init)
                if parts.count == hanRun.count {
                    for (ch, reading) in zip(hanRun, parts) {
                        result.append((String(ch), reading))
                    }
                } else {
                    for ch in hanRun {
                        let s = String(ch)
                        result.append((s, romanizeLine(s)))
                    }
                }
                i = end
            } else {
                let s = String(chars[i])
                result.append((s, s))
                i += 1
            }
        }
        return result
    }
}
