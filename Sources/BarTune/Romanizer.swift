import Foundation

enum JapaneseRomanizer {
    private static let jaLocale = Locale(identifier: "ja") as CFLocale
    private static let tokenizerLock = NSLock()
    private static var sharedTokenizer: CFStringTokenizer?

    static func containsKana(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x3040...0x309F).contains(v) || (0x30A0...0x30FF).contains(v) {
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
                || (0x3400...0x4DBF).contains(v) {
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
        let text = words.joined()
        guard containsJapaneseOrCJK(text) else {
            return words.enumerated().map { RomanizedWordSpan(text: $0.element, sourceRange: $0.offset...$0.offset) }
        }
        var wordStarts: [Int] = []
        wordStarts.reserveCapacity(words.count)
        var location = 0
        for word in words {
            wordStarts.append(location)
            location += (word as NSString).length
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

    static func romanizeLine(_ text: String) -> String {
        guard containsHangul(text) else { return text }

        let scalars = Array(text.precomposedStringWithCanonicalMapping.unicodeScalars)
        var out = ""
        out.reserveCapacity(scalars.count * 2)
        var carriedOnset: String?

        func decodeHangul(_ scalar: Unicode.Scalar) -> (initial: Int, medial: Int, final: Int)? {
            let v = scalar.value
            guard v >= 0xAC00, v <= 0xD7A3 else { return nil }
            let index = Int(v - 0xAC00)
            return (index / (21 * 28), (index % (21 * 28)) / 28, index % 28)
        }

        for idx in scalars.indices {
            let scalar = scalars[idx]
            if let syllable = decodeHangul(scalar) {
                let onset = carriedOnset ?? initials[syllable.initial]
                carriedOnset = nil
                out.append(onset)
                out.append(medials[syllable.medial])

                let nextSyllable = (idx + 1 < scalars.count) ? decodeHangul(scalars[idx + 1]) : nil
                if syllable.final != 0, let next = nextSyllable {
                    if next.initial == 11, let liaison = liaisonOnsets[syllable.final] {
                        // Liaison: batchim moves into the following silent ㅇ onset.
                        out.append(liaison.codas)
                        carriedOnset = liaison.onset
                    } else if (next.initial == 2 || next.initial == 6) && [17, 18, 26].contains(syllable.final) {
                        out.append("m")
                    } else if (next.initial == 2 || next.initial == 6) && [7, 19, 20, 22, 23, 25, 27].contains(syllable.final) {
                        out.append("n")
                    } else if (next.initial == 2 || next.initial == 6) && [1, 2, 3, 24].contains(syllable.final) {
                        out.append("ng")
                    } else if syllable.final == 8 && (next.initial == 5 || next.initial == 2) {
                        out.append("l")
                        carriedOnset = "l"
                    } else if syllable.final == 4 && next.initial == 5 {
                        out.append("l")
                        carriedOnset = "l"
                    } else {
                        out.append(finals[syllable.final])
                    }
                } else {
                    out.append(finals[syllable.final])
                }
            } else if let jamo = compatibilityJamoMap[scalar.value] {
                carriedOnset = nil
                out.append(jamo)
            } else {
                carriedOnset = nil
                out.unicodeScalars.append(scalar)
            }
        }

        let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? text : trimmed
    }
}

enum ChineseRomanizer {
    static func containsHan(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) {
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
}
