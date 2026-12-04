import Accelerate
import CoreML
import Foundation

/// CTC Viterbi forced alignment: finds the most likely frames for a known token sequence.
enum CTCForcedAlignment {
    static let blank = 0
    /// Subtracted from the wildcard's best letter score so matching lyric tokens (including held vowels) win.
    private static let wildcardPenalty: Float = 0.5
    /// Caps wildcard emissions so the path cannot trade strong lyric peaks for the filler.
    private static let maxWildcardScore: Float = -2.0
    /// The first letter in the vocabulary; `<pad>`, `</s>` and `<unk>` before it are never sung.
    private static let firstLetter = 4
    private static let blankState = -1
    private static let wildcardState = -2

    struct TokenSpan: Equatable {
        let firstFrame: Int
        let lastFrame: Int
        /// Summed log-probability of the token over its frames.
        let logProbability: Float
    }

    /// `logProbs` is row-major `[frame][vocab]`. `allowedFrames`, when given, limits each token to a frame range.
    /// `wildcardPositions` inserts an optional self-looping filler ("star") state before the given token
    /// indices (in `0...tokens.count`, e.g. line boundaries), scored at the frame's best letter minus a
    /// small penalty and capped. Returns nil when the tokens cannot fit.
    static func align(
        logProbs: [Float],
        vocabSize: Int,
        tokens: [Int],
        allowedFrames: [ClosedRange<Int>]? = nil,
        wildcardPositions: Set<Int> = []
    ) -> [TokenSpan]? {
        align(
            logProbs: logProbs[...],
            vocabSize: vocabSize,
            tokens: tokens,
            allowedFrames: allowedFrames,
            wildcardPositions: wildcardPositions
        )
    }

    private struct StateMeta {
        var kind: Int32
        var token: Int32
        var skipOffset: Int8
        var hasStar: Bool
        var trailingWildcard: Bool
        var allowedLow: Int32
        var allowedHigh: Int32
    }

    static func align(
        logProbs: ArraySlice<Float>,
        vocabSize: Int,
        tokens: [Int],
        allowedFrames: [ClosedRange<Int>]? = nil,
        wildcardPositions: Set<Int> = []
    ) -> [TokenSpan]? {
        let frameCount = logProbs.count / vocabSize
        guard !tokens.isEmpty, frameCount > 0 else { return nil }
        let impossible = -Float.infinity

        var meta: [StateMeta] = []
        meta.reserveCapacity(2 * tokens.count + 1 + wildcardPositions.count)
        for boundary in 0...tokens.count {
            meta.append(StateMeta(
                kind: Int32(blankState),
                token: Int32(blank),
                skipOffset: 0,
                hasStar: false,
                trailingWildcard: false,
                allowedLow: 0,
                allowedHigh: Int32(frameCount - 1)
            ))
            if wildcardPositions.contains(boundary) {
                meta.append(StateMeta(
                    kind: Int32(wildcardState),
                    token: Int32(blank),
                    skipOffset: 0,
                    hasStar: false,
                    trailingWildcard: false,
                    allowedLow: 0,
                    allowedHigh: Int32(frameCount - 1)
                ))
            }
            if boundary < tokens.count {
                let allowed = allowedFrames?[boundary]
                meta.append(StateMeta(
                    kind: Int32(boundary),
                    token: Int32(tokens[boundary]),
                    skipOffset: 0,
                    hasStar: false,
                    trailingWildcard: false,
                    allowedLow: Int32(allowed?.lowerBound ?? 0),
                    allowedHigh: Int32(allowed?.upperBound ?? (frameCount - 1))
                ))
            }
        }
        let stateCount = meta.count
        let hasWildcards = stateCount > 2 * tokens.count + 1

        for state in 0..<stateCount {
            let kind = Int(meta[state].kind)
            if kind == blankState {
                meta[state].trailingWildcard = state + 1 < stateCount && Int(meta[state + 1].kind) == wildcardState
            } else if kind >= 0 {
                let hasStar = state > 0 && Int(meta[state - 1].kind) == wildcardState
                meta[state].hasStar = hasStar
                if kind > 0, tokens[kind] != tokens[kind - 1] {
                    meta[state].skipOffset = hasStar ? 3 : 2
                }
            }
        }

        // Tighten blank/wildcard [allowedLow...allowedHigh] bounds from adjacent token states.
        var minLow: Int32 = 0
        for state in 0..<stateCount {
            if meta[state].kind >= 0 {
                if meta[state].allowedLow > minLow { minLow = meta[state].allowedLow }
            } else if minLow > meta[state].allowedLow {
                meta[state].allowedLow = minLow
            }
        }
        var maxHigh = Int32(frameCount - 1)
        for state in stride(from: stateCount - 1, through: 0, by: -1) {
            if meta[state].kind >= 0 {
                if meta[state].allowedHigh < maxHigh { maxHigh = meta[state].allowedHigh }
            } else if maxHigh < meta[state].allowedHigh {
                meta[state].allowedHigh = maxHigh
            }
        }

        let hasLeadingWildcard = stateCount > 1 && Int(meta[1].kind) == wildcardState
        let firstTokenState = hasLeadingWildcard ? 2 : 1

        var score = [Float](repeating: impossible, count: stateCount)
        var next = [Float](repeating: impossible, count: stateCount)
        // Signed offset from `state` to its chosen predecessor in the previous frame (`prev = state + step`).
        var steps = [Int8](repeating: 0, count: frameCount * stateCount)

        let hasTrailingWildcard = Int(meta[stateCount - 1].kind) == wildcardState
        let lastTokenState = stateCount - (hasTrailingWildcard ? 3 : 2)
        var bestFinalState = lastTokenState
        var bestFinalScore = impossible

        logProbs.withUnsafeBufferPointer { lpBuf in
            guard let lp = lpBuf.baseAddress else { return }

            func wildcardEmission(_ frameOffset: Int) -> Float {
                guard vocabSize > firstLetter else { return impossible }
                var best = impossible
                vDSP_maxv(lp + frameOffset + firstLetter, 1, &best, vDSP_Length(vocabSize - firstLetter))
                return min(best - wildcardPenalty, maxWildcardScore)
            }

            let frame0Wildcard = hasWildcards ? wildcardEmission(0) : impossible
            var activeLow = stateCount
            var activeHigh = -1
            for state in 0...firstTokenState {
                let m = meta[state]
                if m.kind == Int32(blankState) {
                    score[state] = lp[blank]
                } else if m.kind == Int32(wildcardState) {
                    score[state] = frame0Wildcard
                } else if m.allowedLow <= 0, m.allowedHigh >= 0 {
                    score[state] = lp[Int(m.token)]
                }
                if score[state] > impossible {
                    if state < activeLow { activeLow = state }
                    if state > activeHigh { activeHigh = state }
                }
            }
            guard activeHigh >= activeLow else { return }

            meta.withUnsafeBufferPointer { metaBuf in
                score.withUnsafeMutableBufferPointer { sBuf in
                    next.withUnsafeMutableBufferPointer { nBuf in
                        steps.withUnsafeMutableBufferPointer { stBuf in
                            guard let mPtr = metaBuf.baseAddress,
                                  var s = sBuf.baseAddress,
                                  var n = nBuf.baseAddress,
                                  let st = stBuf.baseAddress
                            else { return }

                            var clearLow = 0
                            var clearHigh = -1

                            for frame in 1..<frameCount {
                                let frame32 = Int32(frame)
                                let frameOffset = frame * vocabSize
                                let wildcardScore = hasWildcards ? wildcardEmission(frameOffset) : impossible
                                let stepRowOffset = frame * stateCount

                                if clearHigh >= clearLow {
                                    for idx in clearLow...clearHigh {
                                        n[idx] = impossible
                                    }
                                }

                                let loopLow = max(0, activeLow - 1)
                                let loopHigh = min(stateCount - 1, activeHigh + 3)
                                var newLow = stateCount
                                var newHigh = -1

                                for state in loopLow...loopHigh {
                                    let m = mPtr[state]
                                    if frame32 < m.allowedLow || frame32 > m.allowedHigh {
                                        n[state] = impossible
                                        continue
                                    }
                                    var best = s[state]
                                    var step: Int8 = 0
                                    let emit: Float
                                    if m.kind == Int32(blankState) {
                                        if m.trailingWildcard, s[state + 1] > best {
                                            best = s[state + 1]
                                            step = 1
                                        }
                                        if state > 0, s[state - 1] > best {
                                            best = s[state - 1]
                                            step = -1
                                        }
                                        emit = lp[frameOffset + blank]
                                    } else if m.kind == Int32(wildcardState) {
                                        if s[state - 1] > best {
                                            best = s[state - 1]
                                            step = -1
                                        }
                                        if state >= 2, s[state - 2] > best {
                                            best = s[state - 2]
                                            step = -2
                                        }
                                        emit = wildcardScore
                                    } else {
                                        if s[state - 1] > best {
                                            best = s[state - 1]
                                            step = -1
                                        }
                                        if m.hasStar, s[state - 2] > best {
                                            best = s[state - 2]
                                            step = -2
                                        }
                                        let skipOffset = Int(m.skipOffset)
                                        if skipOffset > 0, s[state - skipOffset] > best {
                                            best = s[state - skipOffset]
                                            step = Int8(-skipOffset)
                                        }
                                        emit = lp[frameOffset + Int(m.token)]
                                    }
                                    let val = best + emit
                                    n[state] = val
                                    st[stepRowOffset + state] = step
                                    if val > impossible {
                                        if state < newLow { newLow = state }
                                        if state > newHigh { newHigh = state }
                                    }
                                }

                                clearLow = activeLow
                                clearHigh = activeHigh
                                activeLow = newLow
                                activeHigh = newHigh
                                swap(&s, &n)
                                if activeHigh < activeLow { return }
                            }

                            bestFinalScore = s[lastTokenState]
                            for candidate in (lastTokenState + 1)..<stateCount where s[candidate] >= bestFinalScore {
                                bestFinalState = candidate
                                bestFinalScore = s[candidate]
                            }
                        }
                    }
                }
            }
        }

        var state = bestFinalState
        guard bestFinalScore > impossible else { return nil }
        var first = [Int](repeating: -1, count: tokens.count)
        var last = [Int](repeating: -1, count: tokens.count)
        var total = [Float](repeating: 0, count: tokens.count)
        let baseIdx = logProbs.startIndex
        for frame in stride(from: frameCount - 1, through: 0, by: -1) {
            let kind = Int(meta[state].kind)
            if kind >= 0 {
                if last[kind] < 0 { last[kind] = frame }
                first[kind] = frame
                total[kind] += logProbs[baseIdx + frame * vocabSize + tokens[kind]]
            }
            state += Int(steps[frame * stateCount + state])
        }
        return tokens.indices.map { TokenSpan(firstFrame: first[$0], lastFrame: last[$0], logProbability: total[$0]) }
    }
}

/// Lyric words and the romanized readings the aligner's acoustic model spells them with.
enum ForcedAlignmentText {
    enum Script: Equatable {
        case latin, japanese, korean, chinese

        static func detect(in lines: [LyricLine]) -> Script {
            let lyricalLines = lines.filter { !ForcedAlignmentText.isStructuralTag($0.text) }
            if JapaneseRomanizer.isJapaneseTrack(lyricalLines) { return .japanese }
            if KoreanRomanizer.isKoreanTrack(lyricalLines) { return .korean }
            if ChineseRomanizer.isChineseTrack(lyricalLines) { return .chinese }
            return .latin
        }
    }

    struct Word: Equatable {
        let display: String
        let reading: String
        let tokenIndex: Int
        /// A backing vocal stripped from the lyric sits between this word and the previous one.
        var followsBackingVocal = false
        var tokenIDs: [Int] { reading.compactMap { ForcedAlignmentText.vocabulary[$0] } }
    }

    /// The MMS forced-aligner's letters (`<blank>` is 0; `<pad>`, `</s>`, `<unk>` are unused).
    static let vocabulary: [Character: Int] = Dictionary(uniqueKeysWithValues: Array("aienoutsrmkldghybpwcvjzf'qx")
        .enumerated().map { ($1, $0 + 4) })

    private static let structuralTag = try! NSRegularExpression(
        pattern: #"^(?:\[\s*(?:(?:pre|post)[ -]?)?(?:chorus|verse|intro|bridge|outro|instrumental|interlude|refrain|hook|break|(?:guitar\s+)?solo)(?:\s+\d+)?(?:\s+x\d+)?(?:\s*:[^\[\]]*)?\s*\]|\(\s*(?:x\s*\d+|\d+\s*x)\s*\))$"#,
        options: .caseInsensitive
    )

    static func isStructuralTag(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.first == "[" || trimmed.first == "(" else { return false }
        return structuralTag.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)) != nil
    }

    private static let symbolReadings: [Character: String] = ["&": "and", "%": "percent", "+": "plus"]

    /// A symbol-only display token can still be spoken by the forced alignment model.
    static func displaySymbols(in text: String) -> String {
        String(text.filter { symbolReadings[$0] != nil })
    }

    static func containsLead(_ display: String, withBackingVocalsRemoved lead: String) -> Bool {
        display == lead || lead.contains(where: canBeSung)
    }

    private static func canBeSung(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || symbolReadings[character] != nil
    }

    private static func parentheticalGroups(in displays: [String]) -> [Range<Int>] {
        var groups: [Range<Int>] = []
        var stack: [(start: Int, isFullWidth: Bool)] = []
        for (offset, character) in displays.lazy.flatMap({ $0 }).enumerated() {
            if character == "(" || character == "（" {
                stack.append((offset, character == "（"))
            } else if character == ")" || character == "）", let top = stack.last {
                let matchesFullWidth = character == "）"
                if top.isFullWidth == matchesFullWidth {
                    stack.removeLast()
                    if stack.isEmpty { groups.append(top.start..<(offset + 1)) }
                }
            }
        }
        return groups
    }

    /// Same token boundaries as the original display, with inline backing vocals removed from readings.
    static func leadDisplays(in displays: [String]) -> [String] {
        guard displays.contains(where: { $0.contains("(") || $0.contains("（") }) else { return displays }
        let groups = parentheticalGroups(in: displays)
        guard !groups.isEmpty else { return displays }

        var offset = 0
        var group = 0
        let outside = displays.map { display in
            display.filter { _ in
                defer { offset += 1 }
                if group < groups.count, offset == groups[group].upperBound { group += 1 }
                return group == groups.count || !groups[group].contains(offset)
            }
        }
        let hasLead = outside.contains { $0.contains(where: canBeSung) }
        return hasLead ? outside : displays
    }

    /// Returns the extracted backing-vocal spans stripped by `leadDisplays(in:)`.
    static func backingDisplays(in displays: [String]) -> [String] {
        guard displays.contains(where: { $0.contains("(") || $0.contains("（") }) else { return [] }
        let groups = parentheticalGroups(in: displays)
        guard !groups.isEmpty else { return [] }

        var offset = 0
        var group = 0
        var hasLead = false
        var insideTokens: [String] = []
        for display in displays {
            var inside = ""
            for ch in display {
                defer { offset += 1 }
                if group < groups.count, offset == groups[group].upperBound { group += 1 }
                if group < groups.count, groups[group].contains(offset) {
                    if ch != "(" && ch != ")" && ch != "（" && ch != "）" {
                        inside.append(ch)
                    }
                } else if canBeSung(ch) {
                    hasLead = true
                }
            }
            let trimmed = inside.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, trimmed.contains(where: canBeSung) {
                insideTokens.append(trimmed)
            }
        }
        return hasLead ? insideTokens : []
    }

    static func resolveLineScript(for text: String, trackScript: Script) -> Script {
        if JapaneseRomanizer.containsKana(text) {
            return .japanese
        }
        if KoreanRomanizer.containsHangul(text) {
            return .korean
        }
        if ChineseRomanizer.containsHan(text) {
            return trackScript == .japanese ? .japanese : .chinese
        }
        return trackScript
    }

    /// Lyric tokens of one line (as `LyricsAudioAligner.tokenizeLine` splits it) with their readings.
    /// Tokens with no model reading, such as decorative punctuation, are left out.
    static func words(for text: String, script: Script) -> [Word] {
        guard !isStructuralTag(text) else { return [] }
        let tokens = LyricsAudioAligner.tokenizeLine(text)
        let lead = leadDisplays(in: tokens.map(\.display)).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let leadIndices = lead.indices.filter { !lead[$0].isEmpty }
        let spoken = leadIndices.map { lead[$0] }
        let lineScript = resolveLineScript(for: spoken.joined(separator: " "), trackScript: script)
        let readings: [String] = switch lineScript {
        case .japanese: JapaneseRomanizer.romanizeWords(spoken, forAlignment: true)
        case .korean: spoken.map(KoreanRomanizer.romanizeLine)
        case .chinese: spoken.map(ChineseRomanizer.romanizeLine)
        case .latin: spoken
        }
        var previousIndex: Int?
        return zip(leadIndices, readings).compactMap { index, reading in
            let leadDisplay = lead[index]
            let isLatin = lineScript == .latin || (!JapaneseRomanizer.containsJapaneseOrCJK(leadDisplay) && !KoreanRomanizer.containsHangul(leadDisplay))
            let rawReading: String = if isLatin && !reading.isEmpty {
                latinReading(leadDisplay)
            } else {
                reading
            }
            let letters = letters(of: rawReading, collapseElongations: isLatin)
            let display = tokens[index].display.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !letters.isEmpty else { return nil }
            let stripped = previousIndex.map { previous in
                ((previous + 1)..<index).contains { lead[$0].isEmpty && !tokens[$0].display.allSatisfy(\.isWhitespace) }
            } ?? false
            previousIndex = index
            return Word(display: display, reading: letters, tokenIndex: index, followsBackingVocal: stripped)
        }
    }

    private static let elisions = ["'bout": "about", "'cause": "cause", "'cuz": "cause", "'til": "until", "'em": "them", "'round": "around"]
    private static let numericToken = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}])(?:[0-9]{1,3}(?:,[0-9]{3})+|24/7|[0-9]{1,4}(?:st|nd|rd|th)?)(?![\p{L}\p{N}])"#
    )
    private static let smallNumbers = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
        "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen",
    ]
    private static let tens = ["", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety"]
    private static let cardinalScales: [(Int, String)] = [
        (1_000_000_000_000_000_000, "quintillion"),
        (1_000_000_000_000_000, "quadrillion"),
        (1_000_000_000_000, "trillion"),
        (1_000_000_000, "billion"),
        (1_000_000, "million"),
        (1000, "thousand"),
    ]
    private static let irregularOrdinals = [
        "one": "first",
        "two": "second",
        "three": "third",
        "five": "fifth",
        "eight": "eighth",
        "nine": "ninth",
        "twelve": "twelfth"
    ]

    private static let initialismLetterReadings: [Character: String] = [
        "A": "a", "B": "bi", "C": "si", "D": "di", "E": "i",
        "F": "ef", "G": "ji", "H": "ech", "I": "ai", "J": "je",
        "K": "ka", "L": "el", "M": "em", "N": "en", "O": "o",
        "P": "pi", "Q": "kiu", "R": "ar", "S": "es", "T": "ti",
        "U": "iu", "V": "vi", "W": "dabliu", "X": "eks", "Y": "wai",
        "Z": "zi",
    ]

    /// Splits a hyphenated uppercase initialism (e.g. `T-A-K-E,`) into per-letter display chunks and
    /// spoken letter readings, ignoring compounds (`T-shirt`), stutters (`C-C-COLD`), and exclamations (`O-O-H`).
    private static func spelledInitialismPieces(in text: String) -> [(display: String, reading: String)]? {
        guard text.contains("-") else { return nil }
        let chars = Array(text)
        guard let firstLetter = chars.firstIndex(where: \.isLetter),
              let lastLetter = chars.lastIndex(where: \.isLetter),
              firstLetter < lastLetter
        else { return nil }

        let segments = chars[firstLetter...lastLetter].split(separator: "-", omittingEmptySubsequences: false)
        guard segments.count >= 2,
              segments.allSatisfy({ $0.count == 1 && $0.first?.isASCII == true && ($0.first?.isUppercase ?? false) })
        else { return nil }

        let letters = segments.compactMap(\.first)
        let distinct = Set(letters)
        guard distinct.count >= 2, !(letters.last == "H" && distinct.count == 2) else { return nil }

        let prefix = String(chars[..<firstLetter])
        let suffix = String(chars[chars.index(after: lastLetter)...])
        var pieces: [(display: String, reading: String)] = []
        pieces.reserveCapacity(letters.count)
        for (idx, ch) in letters.enumerated() {
            guard let reading = initialismLetterReadings[ch] else { return nil }
            let lead = idx == 0 ? prefix : ""
            let trail = idx + 1 < letters.count ? "-" : suffix
            pieces.append((lead + String(ch) + trail, reading))
        }
        return pieces
    }

    private static func latinReading(_ text: String) -> String {
        guard !text.allSatisfy(\.isLetter) else { return text }
        if let initialism = spelledInitialismPieces(in: text) {
            return initialism.map(\.reading).joined()
        }
        let straight = text.lowercased().replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "‘", with: "'")
        var reading = straight
        if let apostrophe = straight.firstIndex(where: { $0.isLetter || $0 == "'" }), straight[apostrophe] == "'" {
            let word = straight[straight.index(after: apostrophe)...].prefix(while: \.isLetter)
            if let expansion = elisions["'" + word] {
                reading.replaceSubrange(apostrophe..<word.endIndex, with: expansion)
            }
        }
        if reading.utf8.contains(where: { (48...57).contains($0) }) {
            let numericMatches = numericToken.matches(in: reading, range: NSRange(reading.startIndex..., in: reading))
            // Edit in reverse order so the next match's UTF-16 offsets still refer to the same text.
            for match in numericMatches.reversed() {
                guard let range = Range(match.range, in: reading) else { continue }
                reading.replaceSubrange(range, with: numberReading(reading[range]))
            }
        }
        for (symbol, spoken) in symbolReadings where reading.contains(symbol) {
            reading = reading.replacingOccurrences(of: String(symbol), with: spoken)
        }
        return reading
    }

    private static func numberReading(_ text: Substring) -> String {
        if text == "24/7" { return "twenty four seven" }
        // Comma grouping makes the cardinal reading explicit, even for four-digit values.
        if text.contains(",") {
            guard let number = Int(text.replacingOccurrences(of: ",", with: "")) else { return String(text) }
            return cardinal(number)
        }
        let digits = text.prefix(while: \.isNumber)
        guard let number = Int(digits) else { return String(text) }
        if digits.count < text.count {
            var components = cardinal(number).split(separator: " ")
            guard let last = components.popLast() else { return String(text) }
            let ordinal = irregularOrdinals[String(last)] ?? (last.hasSuffix("y") ? "\(last.dropLast())ieth" : "\(last)th")
            return (components + [Substring(ordinal)]).joined(separator: " ")
        }
        let remainder = number % 100
        if (1100...1999).contains(number) {
            let century = cardinal(number / 100)
            if remainder == 0 { return century + " hundred" }
            return century + (remainder < 10 ? " oh " : " ") + cardinal(remainder)
        }
        if (2010...2099).contains(number) { return "twenty " + cardinal(remainder) }
        return cardinal(number)
    }

    private static func cardinal(_ number: Int) -> String {
        if number < smallNumbers.count { return smallNumbers[number] }
        for (base, scale) in cardinalScales where number >= base {
            let high = cardinal(number / base) + " " + scale
            let low = number % base
            return low == 0 ? high : high + " " + cardinal(low)
        }
        let base = number < 100 ? 10 : 100
        let high = base == 10 ? tens[number / base] : smallNumbers[number / base] + " hundred"
        let low = number % base
        return low == 0 ? high : high + " " + cardinal(low)
    }

    private static let nonDecomposingLatin: [Character: String] = [
        "ß": "ss", "ẞ": "ss",
        "æ": "ae", "Æ": "ae",
        "ø": "o", "Ø": "o",
        "œ": "oe", "Œ": "oe",
        "ł": "l", "Ł": "l",
        "đ": "d", "Đ": "d",
        "ð": "d", "Ð": "d",
        "þ": "th", "Þ": "th",
        "ı": "i",
    ]

    /// The model's letters in `reading`, with non-decomposing Latin mapped, diacritics stripped,
    /// and optionally 3+ consecutive identical letters collapsed to 2 (e.g. `"oooooh"` → `"ooh"`).
    private static func letters(of reading: String, collapseElongations: Bool = false) -> String {
        var mapped = ""
        mapped.reserveCapacity(reading.count)
        for ch in reading {
            if let replacement = nonDecomposingLatin[ch] {
                mapped.append(replacement)
            } else {
                mapped.append(ch)
            }
        }
        let folded = (mapped.applyingTransform(.stripDiacritics, reverse: false) ?? mapped).lowercased()
        var out = ""
        out.reserveCapacity(folded.count)
        var lastChar: Character?
        var runLength = 0
        for ch in folded where vocabulary[ch] != nil {
            if collapseElongations, ch == lastChar {
                runLength += 1
                if runLength <= 2 { out.append(ch) }
            } else {
                lastChar = ch
                runLength = 1
                out.append(ch)
            }
        }
        return out
    }

    struct Syllable: Equatable {
        let display: String
        /// How many letters of the word's reading this syllable spans.
        let letterCount: Int
    }

    /// `word` split into sung syllables whose letters spell its reading in order: one per Hangul block,
    /// one per hanzi in a Chinese song, per-mora for pure-kana Japanese, vowel groups for Latin text.
    /// Empty for a one-syllable word, for Japanese kanji (a kanji's reading spans several morae),
    /// or when the pieces don't spell the reading.
    static func syllables(of word: Word, script: Script, latinRules: LatinSyllabifier.Rules = .standard) -> [Syllable] {
        if let initialism = spelledInitialismPieces(in: word.display) {
            let expanded = initialism.map { Syllable(display: $0.display, letterCount: $0.reading.count) }
            if expanded.count > 1, expanded.reduce(0, { $0 + $1.letterCount }) == word.reading.count {
                return expanded
            }
        }
        let composedDisplay = word.display.precomposedStringWithCanonicalMapping
        let characters = Array(composedDisplay)
        let spans: [(display: String, reading: String)]
        let isLatinSpan: Bool
        if characters.contains(where: isHangulSyllable) {
            spans = KoreanRomanizer.romanizeSyllables(composedDisplay)
            isLatinSpan = false
        } else if characters.contains(where: { ChineseRomanizer.containsHan(String($0)) }) {
            guard script == .chinese else { return [] }
            spans = ChineseRomanizer.romanizeSyllables(word.display)
            isLatinSpan = false
        } else if JapaneseRomanizer.containsKana(word.display) {
            spans = JapaneseRomanizer.kanaMoraSpans(word.display)
            isLatinSpan = false
        } else {
            spans = LatinSyllabifier.split(word.display, rules: latinRules).map { ($0, $0) }
            isLatinSpan = true
        }
        guard !spans.isEmpty else { return [] }

        var syllables: [(display: String, letters: String)] = []
        var pendingDisplay = ""
        for span in spans {
            let pieceLetters = letters(of: span.reading, collapseElongations: isLatinSpan)
            if pieceLetters.isEmpty {
                // Letterless pieces (punctuation) ride along with a neighbouring syllable.
                if syllables.isEmpty { pendingDisplay += span.display } else { syllables[syllables.count - 1].display += span.display }
            } else {
                syllables.append((pendingDisplay + span.display, pieceLetters))
                pendingDisplay = ""
            }
        }
        guard syllables.count > 1, syllables.map(\.letters).joined() == word.reading else { return [] }
        return syllables.map { Syllable(display: $0.display, letterCount: $0.letters.count) }
    }

    private static func isHangulSyllable(_ character: Character) -> Bool {
        character.unicodeScalars.contains { (0xAC00...0xD7A3).contains($0.value) }
    }
}

/// Splits a Latin-script word at its vowel groups (`to·night`, `se·la·ma·nya`), which is where sung
/// notes change. A rule of thumb, not a dictionary: it works for any Latin language but splits some
/// English words differently from a dictionary (`fo·re·ver`).
enum LatinSyllabifier {
    enum Rules: Equatable {
        case standard
        /// Indonesian and Malay: every vowel is sounded (no silent e, `su·a·ra`, `di·a`) except in the
        /// diphthongs ai, au, oi and ei, "y" is a consonant, and "ng" is one consonant (`de·ngar`).
        case indonesian

        static func detect(in lines: [LyricLine]) -> Rules {
            let identifier = LyricsLanguageDetector.detectSpeechLocale(for: lines).identifier
            return identifier.hasPrefix("id") || identifier.hasPrefix("ms") ? .indonesian : .standard
        }
    }

    /// Consonant pairs that start a syllable together, so a split goes before them (`mo·ther`, `hun·dred`).
    private static let onsets: Set<String> = [
        "ch", "sh", "th", "ph", "wh", "kh", "ny", "sy",
        "bl", "br", "cl", "cr", "dr", "fl", "fr", "gl", "gr", "pl", "pr", "tr",
    ]
    private static let indonesianDiphthongs: Set<String> = ["ai", "au", "oi", "ei"]

    static func split(_ word: String, rules: Rules = .standard) -> [String] {
        let characters = Array(word)
        let bases = characters.map { character -> Character? in
            let folded = String(character).applyingTransform(.stripDiacritics, reverse: false) ?? String(character)
            return folded.lowercased().first.flatMap { $0.isLetter && $0.isASCII ? $0 : nil }
        }
        func isVowel(_ index: Int) -> Bool {
            guard let base = bases[index] else { return false }
            if "aeiou".contains(base) { return true }
            // "y" is a vowel after a consonant (my, lyrics) and a consonant otherwise (you, beyond).
            guard rules == .standard, base == "y", index > 0, let previous = bases[index - 1] else { return false }
            return !"aeiouy".contains(previous)
        }

        func extends(_ nucleus: (start: Int, end: Int), with index: Int) -> Bool {
            guard nucleus.end == index else { return false }
            guard rules == .indonesian else { return true }
            guard nucleus.end - nucleus.start == 1, let first = bases[nucleus.start], let second = bases[index] else { return false }
            return indonesianDiphthongs.contains(String([first, second]))
        }

        // Each nucleus is a run of vowels: (first index, index after its last vowel).
        var nuclei: [(start: Int, end: Int)] = []
        for index in characters.indices where isVowel(index) {
            if let last = nuclei.last, extends(last, with: index) {
                nuclei[nuclei.count - 1].end = index + 1
            } else {
                nuclei.append((index, index + 1))
            }
        }
        if rules == .standard, nuclei.count > 1, let last = nuclei.last, isSilentFinalE(last, bases: bases) {
            nuclei.removeLast()
        }
        guard nuclei.count > 1 else { return [word] }

        var cuts: [Int] = []
        for (left, right) in zip(nuclei, nuclei.dropFirst()) {
            let gap = right.start - left.end
            let pair = { (index: Int) in bases[index].flatMap { first in bases[index + 1].map { String([first, $0]) } } }
            var cut: Int = if gap <= 1 {
                left.end
            } else if let last = pair(right.start - 2), onsets.contains(last) || (rules == .indonesian && last == "ng") {
                right.start - 2
            } else if gap > 2, pair(left.end) == "ng" {
                // "ng" before another consonant closes the syllable (mang·gil, ang·ka).
                left.end + 2
            } else {
                left.end + 1
            }
            // "ck" stays with the syllable before it (pick·ing).
            if cut < right.start, bases[cut - 1] == "c", bases[cut] == "k" { cut += 1 }
            cuts.append(cut)
        }
        let bounds = [0] + cuts + [characters.count]
        return zip(bounds, bounds.dropFirst()).map { String(characters[$0..<$1]) }
    }

    /// English's silent final e (love, smile, loved, times), but not a sounded "-le" (lit·tle),
    /// "-ted"/"-ded" (wan·ted) or "-ses"-like (ro·ses) ending.
    private static func isSilentFinalE(_ nucleus: (start: Int, end: Int), bases: [Character?]) -> Bool {
        guard nucleus.end - nucleus.start == 1, bases[nucleus.start] == "e", nucleus.start > 0,
              let before = bases[nucleus.start - 1]
        else { return false }
        let after = bases[nucleus.end...].compactMap { $0 }
        switch after {
        case []:
            guard before == "l", nucleus.start > 1, let consonant = bases[nucleus.start - 2] else { return true }
            return "aeiouy".contains(consonant)
        case ["d"]: return !"td".contains(before)
        case ["s"]: return !"sxzcgh".contains(before)
        default: return false
        }
    }
}

/// A CTC acoustic model that scores one fixed-length window of 16 kHz mono audio.
protocol CTCAcousticModel: AnyObject, Sendable {
    var windowSampleCount: Int { get }
    var frameCount: Int { get }
    var vocabSize: Int { get }
    /// Row-major `[frame][vocab]` log-probabilities for a zero-mean, unit-variance window.
    func logProbabilities(window: [Float]) throws -> [Float]
}

/// Aligns the known lyrics to captured audio instead of transcribing it. Each chunk is scored in a window
/// that ends with it; a line is aligned once audio covering its search window has been scored: its LRC time
/// ± `lineWindow`, narrowed to 3 × MAD (at least 1 s) of the locked offsets once four or more exist.
/// An engine that reports which lyric lines it had the audio for, and which of them it aligned confidently.
protocol LineAttemptReporting: AnyObject, Sendable {
    /// Lyrics attempted against captured audio, including lines with no reliable match. Anchors are excluded.
    var attemptedLineIDs: Set<Int> { get }
    /// Aligned lines whose words the model heard clearly enough to lock.
    var confidentLineIDs: Set<Int> { get }
    /// Aligned lines just below that, locked only when the vocal envelope rises at their start.
    var nearlyConfidentLineIDs: Set<Int> { get }
    /// Releases a provisional offset after a sustained run of attempted lines with no new locks.
    func discardStaleOffset(lockedLineIDs: Set<Int>) -> Bool
    func needsAudio(from start: Double, to end: Double) -> Bool
}

extension LineAttemptReporting {
    func needsAudio(from _: Double, to _: Double) -> Bool {
        true
    }
}

final class LyricsForcedAligner: AudioChunkTranscribing, LineAttemptReporting, @unchecked Sendable {
    private struct PreparedLine {
        let id: Int
        let start: Double
        /// The next row provides context even when a held vocal extends past it.
        let contextEnd: Double
        let searchEnd: Double
        let words: [ForcedAlignmentText.Word]
        let normalizedWords: [String]
        let wordIntervals: [ClosedRange<Double>]?
        let priorWordIntervals: [ClosedRange<Double>]?
        /// Each word's syllables, empty for a word of one.
        let syllables: [[ForcedAlignmentText.Syllable]]
        /// Track-time limits from the nearest lines already aligned before and after this one.
        var lowerBound = -Double.infinity
        var upperBound = Double.infinity
    }

    private struct SearchWindow {
        let start: Double
        let end: Double
        let readyAt: Double
        let earliestOnset: Double
        let latestOnset: Double
        /// The search edges before neighboring anchors constrain the CTC path.
        let rawStart: Double
        let rawEnd: Double
        /// Estimated track-time shift for word priors; nil while testing a coarse offset.
        let wordOffset: Double?
    }

    private struct Alignment {
        var words: [RecognizedAudioWord] = []
        var confidentOffsets: [Int: Double] = [:]
        var nearlyConfident: Set<Int> = []
        var confidenceSum = 0.0
    }

    private let model: CTCAcousticModel
    private let lines: [PreparedLine]
    private let lineWindow: Double
    private let holdBackSamples: Int
    private let lock = NSLock()
    private var done = Set<Int>()
    private let anchoredIndices: Set<Int>
    private var confident = Set<Int>()
    private var nearlyConfident = Set<Int>()
    /// Word intervals relative to the locked line's aligned start, keyed by `lines` index.
    private var lockedRelativeWordIntervals: [Int: [ClosedRange<Double>]] = [:]

    // The current run of contiguous audio; a seek or rate change starts a new one.
    private var skippedInRun = Set<Int>()
    private var doneAtRunStart = Set<Int>()
    private var runStartTime = 0.0
    private var runRate = 1.0
    private var expectedNextChunkStart: Double?
    private var history: [Float] = []
    private var historyHead = 0
    private var runSamples = 0
    private var frames: [Float] = []
    private var framesHead = 0
    private var heldBackFrames: [Float] = []
    private var heldBackFrameCount = 0
    private var prunedFrames = 0
    private var committedFrames = 0
    /// The last window kept back its newest `holdBack` frames, or its prediction failed.
    private var holdsFrames = false
    /// End of the last aligned word in this run; later lines can't start before it.
    private var alignedUntilFrame = 0
    /// Onset minus LRC time of each anchor and confident line, across runs.
    private var lineOffsets: [Int: Double] = [:]
    private let maxOffsetDeviation = 1.25
    static let maxBracketWindow = 24.0
    static let maxWordSpan = 3.5
    static let maxIntroStart = 10.0

    static func maxLineSpan(wordCount: Int) -> Double {
        max(6, Double(wordCount) * 1.7)
    }

    /// A line whose words average at least this confidence is locked. Tuned on JamendoLyrics (English):
    /// 93% of such lines start within 300 ms of the sung onset, against 70% of all aligned lines.
    static let lockConfidence = 0.15
    /// A line from this confidence up is locked when its start sits on a vocal onset (`VocalEnvelope.onsetRise`).
    static let onsetLockConfidence = 0.08

    static let sampleRate = 16000

    /// `anchors` are lines aligned on an earlier play (line ID -> sung span in track time): they are not
    /// aligned again, and bound the lines between them.
    /// `priorLines` are unlocked lines aligned on an earlier play: their word intervals guide replay without locking.
    init(
        lines: [LyricLine],
        model: CTCAcousticModel,
        anchors: [Int: ClosedRange<Double>] = [:],
        priorLines: [Int: LyricLine] = [:],
        lineWindow: Double = 3.0,
        holdBack: Double = 2.0
    ) {
        self.model = model
        self.lineWindow = lineWindow
        holdBackSamples = Int(holdBack * Double(Self.sampleRate))
        let alignmentRows = lines.filter { !ForcedAlignmentText.isStructuralTag($0.text) }
        let script = ForcedAlignmentText.Script.detect(in: lines)
        let latinRules = LatinSyllabifier.Rules.detect(in: alignmentRows)
        let instrumentalGap = 12.0
        var prepared: [PreparedLine] = []
        var spans: [ClosedRange<Double>?] = []
        var anchoredWordIntervals: [[ClosedRange<Double>]?] = []
        for (index, line) in alignmentRows.enumerated() {
            let words = ForcedAlignmentText.words(for: line.text, script: script)
            guard !words.isEmpty else { continue }
            let next = index + 1 < alignmentRows.count ? alignmentRows[index + 1] : nil
            let endsAtBlank = next?.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true
            let duration = line.duration ?? 0
            let nextTime = next?.timestamp ?? (line.timestamp + max(5, duration))
            let hasLongGap = !endsAtBlank && next.map { $0.timestamp - line.timestamp > instrumentalGap } == true
            // A distant row adds little context. Allow a plausible declared duration for the line before it.
            let estimatedDuration = max(8, Double(words.count) * 1.2, duration <= instrumentalGap ? duration : 0)
            let contextEnd = hasLongGap ? min(nextTime, line.timestamp + estimatedDuration) : nextTime
            let wordIntervals = Self.wordIntervals(in: line, matching: words)
            let priorWordIntervals = anchors[line.id] == nil
                ? priorLines[line.id].flatMap { Self.wordIntervals(in: $0, matching: words) }
                : nil
            let anchoredIntervals = anchors[line.id] != nil
                ? (priorLines[line.id].flatMap { Self.wordIntervals(in: $0, matching: words) } ?? wordIntervals)
                : nil
            prepared.append(PreparedLine(
                id: line.id,
                start: line.timestamp,
                contextEnd: contextEnd,
                searchEnd: endsAtBlank || hasLongGap ? contextEnd : max(contextEnd, line.timestamp + duration),
                words: words,
                normalizedWords: LyricsAudioAligner.tokenizeLine(line.text).map(\.normalized).filter { !$0.isEmpty },
                wordIntervals: wordIntervals,
                priorWordIntervals: priorWordIntervals,
                syllables: words.map {
                    let wordScript = ForcedAlignmentText.resolveLineScript(for: $0.display, trackScript: script)
                    return ForcedAlignmentText.syllables(of: $0, script: wordScript, latinRules: latinRules)
                }
            ))
            spans.append(anchors[line.id])
            anchoredWordIntervals.append(anchoredIntervals)
        }
        var anchored = Set<Int>()
        var offsets: [Int: Double] = [:]
        var lockedIntervals: [Int: [ClosedRange<Double>]] = [:]
        var lowerBound = -Double.infinity
        for index in prepared.indices {
            if let span = spans[index] {
                anchored.insert(index)
                offsets[index] = span.lowerBound - prepared[index].start
                lowerBound = span.upperBound
                if Self.isRepeatableLine(prepared[index].normalizedWords),
                   let intervals = anchoredWordIntervals[index],
                   let relative = Self.relativeWordIntervals(from: intervals, expectedCount: prepared[index].words.count) {
                    lockedIntervals[index] = relative
                }
            } else {
                prepared[index].lowerBound = lowerBound
            }
        }
        var upperBound = Double.infinity
        for index in prepared.indices.reversed() {
            if let span = spans[index] {
                upperBound = span.lowerBound
            } else {
                prepared[index].upperBound = upperBound
            }
        }
        self.lines = prepared
        anchoredIndices = anchored
        done = anchored
        lineOffsets = offsets
        lockedRelativeWordIntervals = lockedIntervals
    }

    private static func wordIntervals(in line: LyricLine, matching words: [ForcedAlignmentText.Word]) -> [ClosedRange<Double>]? {
        guard !line.words.isEmpty,
              line.words.allSatisfy({ word in
                  let duration = word.duration ?? 0
                  return word.timestamp >= 0 && duration >= 0 && (word.timestamp + duration).isFinite
              }),
              !zip(line.words, line.words.dropFirst()).contains(where: { $0.timestamp > $1.timestamp })
        else { return nil }

        let groups: [[WordTimestamp]]
        if let displayGroups = LyricsAudioAligner.tokenGroups(of: line) {
            groups = words.map { displayGroups[$0.tokenIndex] }
        } else {
            // Some providers omit surrounding whitespace on individual timed words.
            let displays = LyricsAudioAligner.tokenizeLine(line.text).map(\.display)
            let coversAllDisplayTokens = line.words.count == displays.count
            let expected = coversAllDisplayTokens ? displays : words.map(\.display)
            guard line.words.count == expected.count, zip(line.words, expected).allSatisfy({ word, display in
                word.text.trimmingCharacters(in: .whitespacesAndNewlines) == display.trimmingCharacters(in: .whitespacesAndNewlines)
            }) else { return nil }
            groups = coversAllDisplayTokens ? words.map { [line.words[$0.tokenIndex]] } : line.words.map { [$0] }
        }
        let intervals = groups.compactMap { group -> ClosedRange<Double>? in
            guard let start = group.first?.timestamp,
                  let end = group.map({ $0.timestamp + ($0.duration ?? 0) }).max()
            else { return nil }
            return start...end
        }
        return intervals.count == words.count ? intervals : nil
    }

    var attemptedLineIDs: Set<Int> {
        lock.lock()
        defer { lock.unlock() }
        return Set(done.subtracting(anchoredIndices).map { lines[$0].id })
    }

    var confidentLineIDs: Set<Int> {
        lock.lock()
        defer { lock.unlock() }
        return Set(confident.map { lines[$0].id })
    }

    var nearlyConfidentLineIDs: Set<Int> {
        lock.lock()
        defer { lock.unlock() }
        return Set(nearlyConfident.subtracting(confident).map { lines[$0].id })
    }

    func needsAudio(from start: Double, to end: Double) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done.count + skippedInRun.count >= lines.count { return false }
        guard !anchoredIndices.isEmpty else { return true }
        let contextLead = 12.0
        let rightContext = Double(holdBackSamples) / Double(Self.sampleRate)
        let halfWindow = effectiveHalfWindow(using: lineOffsets)
        for index in lines.indices where !done.contains(index) && !skippedInRun.contains(index) {
            let window = searchWindow(for: index, halfWindowOverride: halfWindow)
            if end >= window.start - contextLead && start <= window.end + rightContext {
                return true
            }
        }
        return false
    }

    func discardStaleOffset(lockedLineIDs: Set<Int>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard anchoredIndices.isEmpty, !lineOffsets.isEmpty else { return false }
        // Include locks the manager promoted using vocal onsets as well as acoustic offset evidence.
        let locks = confident.union(done.filter { lockedLineIDs.contains(lines[$0].id) })
        guard locks.count <= 4, let lastLock = locks.max() else { return false }
        // Count distinct misses after the latest lock. Nearly confident lines still support the offset.
        let misses = done.lazy.filter {
            $0 > lastLock && !self.doneAtRunStart.contains($0) && !self.nearlyConfident.contains($0)
        }
        guard misses.prefix(8).count == 8 else { return false }

        // Look for a new offset on the remaining rows. A later run can retry the discarded rows.
        skippedInRun.formUnion(done)
        done.removeAll()
        doneAtRunStart.removeAll()
        lineOffsets.removeAll()
        confident.removeAll()
        lockedRelativeWordIntervals.removeAll()
        nearlyConfident.removeAll()
        alignedUntilFrame = 0
        return true
    }

    // swiftlint:disable:next async_without_await
    func transcribe(_ request: AudioSyncManager.AudioChunkRequest) async throws -> [RecognizedAudioWord] {
        guard request.sampleRate == Self.sampleRate, !request.samples.isEmpty else { return [] }
        return try process(request)
    }

    private func process(_ request: AudioSyncManager.AudioChunkRequest) throws -> [RecognizedAudioWord] {
        lock.lock()
        defer { lock.unlock() }
        startNewRunIfNeeded(for: request)
        try score(request.samples, holdingBack: !request.isFinal)
        return alignReadyLines(throughEnd: request.isFinal)
    }

    func shutdown() {}

    var hasHeldAudio: Bool {
        lock.lock()
        defer { lock.unlock() }
        return holdsFrames
    }

    func finishRun(continuesAfterGap: Bool = false) throws -> [RecognizedAudioWord] {
        lock.lock()
        defer { lock.unlock() }
        guard holdsFrames else { return [] }
        let doneBefore = done
        if heldBackFrameCount > 0 {
            frames.append(contentsOf: heldBackFrames)
            committedFrames += heldBackFrameCount
            heldBackFrames.removeAll(keepingCapacity: false)
            heldBackFrameCount = 0
            holdsFrames = false
        } else {
            // Prior prediction failed; rescore the retained window without holding back.
            try score([], holdingBack: false)
        }
        let words = alignReadyLines(throughEnd: true)
        if continuesAfterGap {
            // A miss whose onset may come after the gap retries against the next capture span.
            let coveredEnd = trackTime(ofRunFrame: committedFrames)
            let matchedIDs = Set(words.compactMap(\.sourceLineId))
            let halfWindow = effectiveHalfWindow(using: lineOffsets)
            done.subtract(done.subtracting(doneBefore).filter { index in
                !matchedIDs.contains(lines[index].id) && searchWindow(for: index, halfWindowOverride: halfWindow).latestOnset > coveredEnd
            })
        }
        return words
    }

    private var isWav2Vec2Stride: Bool {
        model.windowSampleCount >= 400 && model.frameCount == (model.windowSampleCount - 400) / 320 + 1
    }

    private var secondsPerFrame: Double {
        if isWav2Vec2Stride {
            return 320.0 / Double(Self.sampleRate)
        }
        return Double(model.windowSampleCount) / Double(Self.sampleRate) / Double(model.frameCount)
    }

    private func trackTime(ofRunFrame frame: Int) -> Double {
        if isWav2Vec2Stride {
            return runStartTime + ((Double(frame) * 320.0 + 200.0) / Double(Self.sampleRate)) * runRate
        }
        return runStartTime + Double(frame) * secondsPerFrame * runRate
    }

    private func runFrame(atTrackTime time: Double) -> Int {
        if isWav2Vec2Stride {
            let centerOffset = 200.0 / Double(Self.sampleRate)
            return Int((((time - runStartTime) / runRate - centerOffset) / secondsPerFrame).rounded())
        }
        return Int(((time - runStartTime) / runRate / secondsPerFrame).rounded())
    }

    private func startNewRunIfNeeded(for request: AudioSyncManager.AudioChunkRequest) {
        let contiguous = expectedNextChunkStart.map { abs($0 - request.chunkStartTime) <= 0.5 } ?? false
        if request.startsNewSpan || !contiguous || abs(request.playbackRate - runRate) > 0.001 {
            runStartTime = request.chunkStartTime
            runRate = request.playbackRate
            history.removeAll(keepingCapacity: true)
            historyHead = 0
            runSamples = 0
            frames.removeAll(keepingCapacity: true)
            framesHead = 0
            heldBackFrames.removeAll(keepingCapacity: true)
            heldBackFrameCount = 0
            prunedFrames = 0
            committedFrames = 0
            alignedUntilFrame = 0
            skippedInRun.removeAll()
            doneAtRunStart = done
        }
        expectedNextChunkStart = request.chunkStartTime
            + Double(request.samples.count) / Double(Self.sampleRate) * request.playbackRate
    }

    /// Scores the window ending with `samples` and keeps the frames not yet kept, except the newest
    /// `holdBack`, which wait for the next window so they have audio on both sides (unless no window follows).
    private func score(_ samples: [Float], holdingBack: Bool) throws {
        let windowSize = model.windowSampleCount
        history.append(contentsOf: samples)
        let activeAvailable = history.count - historyHead
        if activeAvailable > windowSize {
            historyHead = history.count - windowSize
            if historyHead >= windowSize {
                history.removeFirst(historyHead)
                historyHead = 0
            }
        }
        runSamples += samples.count
        // The window stays pending until its prediction succeeds, so `finishRun` can score it again.
        holdsFrames = true

        // Clear the retained tail before calling the model so that a failed prediction
        // cannot leak heldBackFrames from an earlier prediction into finishRun().
        heldBackFrames.removeAll(keepingCapacity: true)
        heldBackFrameCount = 0

        var window = [Float](repeating: 0, count: windowSize)
        let activeCount = history.count - historyHead
        if activeCount > 0 {
            let offset = windowSize - activeCount
            let activeLength = vDSP_Length(activeCount)
            history.withUnsafeBufferPointer { hBuf in
                guard let hBase = hBuf.baseAddress else { return }
                let activePtr = hBase + historyHead
                var mean: Float = 0
                vDSP_meanv(activePtr, 1, &mean, activeLength)
                var negMean = -mean
                window.withUnsafeMutableBufferPointer { wBuf in
                    guard let wBase = wBuf.baseAddress else { return }
                    let dstPtr = wBase + offset
                    vDSP_vsadd(activePtr, 1, &negMean, dstPtr, 1, activeLength)
                    var variance: Float = 0
                    vDSP_measqv(dstPtr, 1, &variance, activeLength)
                    var scale = 1 / (variance.squareRoot() + 1e-7)
                    vDSP_vsmul(dstPtr, 1, &scale, dstPtr, 1, activeLength)
                }
            }
        }

        let logProbs = try model.logProbabilities(window: window)
        var logProbMean: Float = 0
        if !logProbs.isEmpty {
            logProbs.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                vDSP_meanv(base, 1, &logProbMean, vDSP_Length(logProbs.count))
            }
        }
        guard logProbMean.isFinite else {
            heldBackFrames.removeAll(keepingCapacity: true)
            heldBackFrameCount = 0
            throw CoreMLAcousticModel.OutputError.invalidOutput
        }
        holdsFrames = holdingBack
        let frameCount = model.frameCount
        let heldBack = holdingBack ? holdBackSamples : 0
        let windowStartFrame: Int
        let keepEnd: Int
        if isWav2Vec2Stride {
            windowStartFrame = Int((Double(runSamples - windowSize) / 320.0).rounded())
            keepEnd = min(frameCount, max(0, Int((Double(windowSize - heldBack) / 320.0).rounded())))
        } else {
            windowStartFrame = Int((Double(runSamples - windowSize) / Double(windowSize) * Double(frameCount)).rounded())
            keepEnd = Int((Double(windowSize - heldBack) / Double(windowSize) * Double(frameCount)).rounded())
        }
        let keepStart = max(0, committedFrames - windowStartFrame)
        let vocab = model.vocabSize
        let startIdx = keepStart * vocab
        let endIdx = keepEnd * vocab
        if keepEnd > keepStart {
            guard startIdx >= 0, endIdx <= logProbs.count else {
                heldBackFrames.removeAll(keepingCapacity: true)
                heldBackFrameCount = 0
                throw CoreMLAcousticModel.OutputError.invalidOutput
            }
            frames.append(contentsOf: logProbs[startIdx..<endIdx])
            committedFrames += keepEnd - keepStart
        }
        if holdingBack, keepEnd < frameCount {
            let tailFrameStart = max(keepStart, keepEnd)
            let tailStart = tailFrameStart * vocab
            let tailEnd = frameCount * vocab
            if tailFrameStart < frameCount, tailStart >= 0, tailEnd <= logProbs.count {
                heldBackFrames = Array(logProbs[tailStart..<tailEnd])
                heldBackFrameCount = frameCount - tailFrameStart
            } else {
                heldBackFrames.removeAll(keepingCapacity: true)
                heldBackFrameCount = 0
            }
        } else {
            heldBackFrames.removeAll(keepingCapacity: true)
            heldBackFrameCount = 0
        }
    }

    /// `throughEnd`: the run's audio ends here (the track's last chunk), so every line still ahead is aligned
    /// with what was heard.
    private func alignReadyLines(throughEnd: Bool = false) -> [RecognizedAudioWord] {
        var words: [RecognizedAudioWord] = []
        var previousDoneCount: Int
        repeat {
            previousDoneCount = done.count
            words += alignReadyBatch(throughEnd: throughEnd)
        } while done.count > previousDoneCount
        var pruneTarget = alignedUntilFrame
        if frames.count - framesHead > 60 * 100 * model.vocabSize {
            let halfWindow = effectiveHalfWindow(using: lineOffsets)
            var minRequiredFrame = committedFrames
            for index in lines.indices where !done.contains(index) && !skippedInRun.contains(index) {
                let start = searchWindow(for: index, halfWindowOverride: halfWindow).start
                let safetyPad = lineOffsets.isEmpty ? 12.0 : 0.0
                let reqFrame = max(0, runFrame(atTrackTime: start - safetyPad))
                if reqFrame < minRequiredFrame {
                    minRequiredFrame = reqFrame
                }
            }
            pruneTarget = max(pruneTarget, minRequiredFrame)
        }
        let pruneCount = pruneTarget - prunedFrames
        if pruneCount > 0 {
            let dropValues = min(frames.count - framesHead, pruneCount * model.vocabSize)
            if dropValues > 0 {
                framesHead += dropValues
                prunedFrames += dropValues / model.vocabSize
                if framesHead > 60 * 50 * model.vocabSize {
                    frames.removeFirst(framesHead)
                    framesHead = 0
                }
            }
        }
        return words
    }

    private func alignReadyBatch(throughEnd: Bool) -> [RecognizedAudioWord] {
        let coveredStart = runStartTime
        let coveredEnd = trackTime(ofRunFrame: committedFrames)
        let canProbe = lineOffsets.isEmpty && lineWindow > 0
        let halfWindow = effectiveHalfWindow(using: lineOffsets)
        var missedRawOnsets: [Int] = []
        var batch: [Int] = []
        for index in lines.indices where !done.contains(index) && !skippedInRun.contains(index) {
            let window = searchWindow(for: index, halfWindowOverride: halfWindow)
            guard window.latestOnset >= coveredStart else {
                // A late vocal may still be captured, even when its raw onset was missed.
                if canProbe, lines[index].start + 2 * lineWindow >= coveredStart {
                    missedRawOnsets.append(index)
                }
                continue
            }
            guard window.readyAt <= coveredEnd || (throughEnd && window.earliestOnset < coveredEnd) else { break }
            // A seek may start after the next anchor, or finish before the previous anchor,
            // or overlap by less than two frames (where `align` cannot produce a valid span).
            let effectiveLow = max(0, runFrame(atTrackTime: window.start))
            let effectiveHigh = min(committedFrames - 1, runFrame(atTrackTime: window.end))
            guard max(coveredStart, window.start) < min(coveredEnd, window.end),
                  effectiveHigh > effectiveLow
            else { continue }
            batch.append(index)
            if endsBeforeInstrumentalBreak(index) { break }
        }
        // Do not commit a batch while its trailing line (whether a context row or a row bounded by an
        // upcoming anchor) still has uncovered audio in its effective search window.
        while let last = batch.last,
              !throughEnd,
              searchWindow(for: last, halfWindowOverride: halfWindow).end > coveredEnd {
            batch.removeLast()
        }
        let keep = keptLineCount(in: batch, throughEnd: throughEnd)
        let baseline = keep > 0 ? align(batch, keeping: keep) : nil
        if canProbe, let words = commitCoarseMatch(
            in: batch, keeping: keep, baseline: baseline, missedRawOnsets: missedRawOnsets, throughEnd: throughEnd
        ) {
            return words
        }
        let kept = batch.prefix(keep)
        if let baseline { return commitBatch(baseline, keeping: kept) }
        done.formUnion(kept)
        return kept.flatMap { index in
            let withContext = batch.contains(index + 1) ? align([index, index + 1], keeping: 1) : nil
            return (withContext ?? align([index], keeping: 1)).map(commit) ?? []
        }
    }

    private func keptLineCount(in batch: [Int], throughEnd: Bool) -> Int {
        guard let last = batch.last else { return 0 }
        // The newest ready line is context unless the batch ends at a known boundary.
        let lastIsBounded = throughEnd || last == lines.count - 1 || done.contains(last + 1) || endsBeforeInstrumentalBreak(last)
        return batch.count - (lastIsBounded ? 0 : 1)
    }

    /// Tries the two adjacent timing ranges against the frames already scored for the raw batch.
    /// Returns an empty result while a plausible later window still needs audio.
    private func commitCoarseMatch(
        in batch: [Int], keeping keep: Int, baseline: Alignment?, missedRawOnsets: [Int], throughEnd: Bool
    ) -> [RecognizedAudioWord]? {
        let confidenceGain = 0.05
        let baselineLocks = baseline?.confidentOffsets.count ?? 0

        let coveredStart = alignedUntilFrame == 0 ? runStartTime : trackTime(ofRunFrame: alignedUntilFrame)
        let coveredEnd = trackTime(ofRunFrame: committedFrames)
        var winner: (alignment: Alignment, kept: ArraySlice<Int>, missed: ArraySlice<Int>, confidence: Double)?
        var waitingForAudio = false
        for shift in [-2 * lineWindow, 2 * lineWindow] {
            let candidates = shift > 0 ? missedRawOnsets + batch : batch
            let candidateKeep = keptLineCount(in: candidates, throughEnd: throughEnd)
            guard candidateKeep > 0 else { continue }
            let minimumLines = min(2, candidates.count)
            let minimumKept = min(2, candidateKeep)
            // Count rejected and uncovered lines as zero so a smaller probe cannot win by skipping weak lines.
            let comparisonCount = Double(max(keep, candidateKeep))
            let baselineConfidence = (baseline?.confidenceSum ?? 0) / comparisonCount
            guard baselineConfidence + confidenceGain <= 1 else { continue }
            let windows = candidates.map { searchWindow(for: $0, coarseShift: shift) }
            // The onset must be captured, even if the padding before it is clipped.
            let eligible = windows.drop { $0.latestOnset < coveredStart }
            let covered = eligible.prefix { window in
                let effectiveLow = max(alignedUntilFrame, runFrame(atTrackTime: window.start))
                let effectiveHigh = min(committedFrames - 1, runFrame(atTrackTime: window.end))
                return window.latestOnset >= coveredStart
                    && (throughEnd ? window.latestOnset < coveredEnd : window.end <= coveredEnd)
                    && max(coveredStart, window.start) < min(coveredEnd, window.end)
                    && effectiveHigh > effectiveLow
            }
            let lastIsBounded = throughEnd || (covered.endIndex == candidates.endIndex && candidateKeep == candidates.count)
            let probeKeep = covered.count - (lastIsBounded ? 0 : 1)
            if covered.count < minimumLines || probeKeep < minimumKept {
                waitingForAudio = waitingForAudio || (eligible.count >= minimumLines && covered.count < eligible.count)
                continue
            }
            let probe = candidates[covered.indices]
            guard let match = align(Array(probe), keeping: probeKeep, coarseShift: shift),
                  !match.confidentOffsets.isEmpty,
                  match.confidentOffsets.count >= baselineLocks
            else { continue }
            // A lone clipped row needs a clearly heard first word; later syllables can otherwise
            // pull a CTC path across a long blank stretch and manufacture an early onset.
            if throughEnd, probeKeep == 1, covered.contains(where: { $0.end > coveredEnd }),
               (match.words.first?.confidence ?? 0) < 0.01 { continue }
            let confidence = match.confidenceSum / comparisonCount
            guard confidence >= baselineConfidence + confidenceGain else { continue }
            if let winner {
                let current = winner.alignment
                guard match.confidentOffsets.count > current.confidentOffsets.count
                    || (match.confidentOffsets.count == current.confidentOffsets.count && confidence > winner.confidence)
                else { continue }
            }
            winner = (match, probe.prefix(probeKeep), candidates[..<probe.startIndex], confidence)
        }
        guard let winner else {
            return !throughEnd && baselineLocks == 0 && waitingForAudio ? [] : nil
        }
        // Earlier lines missed by capture stay eligible on a later run, and the uncovered tail stays pending.
        skippedInRun.formUnion(winner.missed)
        return commitBatch(winner.alignment, keeping: winner.kept)
    }

    /// Aligns `batch` together and evaluates the words of its first `keep` lines.
    private func align(
        _ batch: [Int], keeping keep: Int, coarseShift: Double? = nil, usesWordPriors: Bool = true, frameBounds: ClosedRange<Int>? = nil
    ) -> Alignment? {
        let halfWindow = coarseShift == nil ? effectiveHalfWindow(using: lineOffsets) : lineWindow
        let windows = batch.map { searchWindow(for: $0, coarseShift: coarseShift, halfWindowOverride: halfWindow) }
        guard let start = windows.map(\.start).min(), let end = windows.map(\.end).max() else { return nil }
        let lowFrame = max(alignedUntilFrame, runFrame(atTrackTime: start), frameBounds?.lowerBound ?? 0)
        let highFrame = min(committedFrames - 1, runFrame(atTrackTime: end), frameBounds?.upperBound ?? Int.max)
        guard highFrame > lowFrame else { return nil }

        var tokens: [Int] = []
        var allowed: [ClosedRange<Int>] = []
        var pinningRanges: [ClosedRange<Int>] = []
        var owners: [(line: Int, word: Int)] = []
        var wildcardBoundaries: Set<Int> = [0]
        var restrictedByWordPriors = false
        for (index, window) in zip(batch, windows) {
            let line = lines[index]
            let low = max(lowFrame, runFrame(atTrackTime: window.start))
            let high = min(highFrame, runFrame(atTrackTime: window.end))
            guard high >= low else { return nil }
            let lineRange = (low - lowFrame)...(high - lowFrame)
            let priors = line.priorWordIntervals
                ?? (line.wordIntervals == nil ? repeatPriorWordIntervals(for: index, window: window) : nil)
            let wordRanges = usesWordPriors
                ? (priorFrameRanges(priors, offset: coarseShift == nil ? 0 : nil, in: window, frames: low...high, from: lowFrame)
                    ?? priorFrameRanges(line.wordIntervals, offset: window.wordOffset, in: window, frames: low...high, from: lowFrame))
                : nil
            pinningRanges.append(runFrame(atTrackTime: window.rawStart)...min(committedFrames - 1, runFrame(atTrackTime: window.rawEnd)))
            for (wordIndex, word) in line.words.enumerated() {
                if word.followsBackingVocal { wildcardBoundaries.insert(tokens.count) }
                let range = wordRanges?[wordIndex] ?? lineRange
                if range != lineRange { restrictedByWordPriors = true }
                for token in word.tokenIDs {
                    tokens.append(token)
                    allowed.append(range)
                    owners.append((index, wordIndex))
                }
            }
            wildcardBoundaries.insert(tokens.count)
        }
        let vocab = model.vocabSize
        let localLow = lowFrame - prunedFrames
        let localHigh = highFrame - prunedFrames
        let startFloat = framesHead + localLow * vocab
        let endFloat = framesHead + (localHigh + 1) * vocab
        guard localLow >= 0, endFloat <= frames.count else { return nil }
        let slice = frames[startFloat..<endFloat]
        guard let spans = CTCForcedAlignment.align(
            logProbs: slice,
            vocabSize: vocab,
            tokens: tokens,
            allowedFrames: allowed,
            wildcardPositions: wildcardBoundaries
        )
        else { return restrictedByWordPriors ? align(batch, keeping: keep, coarseShift: coarseShift, usesWordPriors: false) : nil }

        let kept = Set(batch.prefix(keep))
        var words: [RecognizedAudioWord] = []
        var cursor = 0
        while cursor < spans.count, kept.contains(owners[cursor].line) {
            let owner = owners[cursor]
            var end = cursor
            while end + 1 < spans.count, owners[end + 1] == owner {
                end += 1
            }
            let wordSpans = spans[cursor...end]
            let frameCount = wordSpans.reduce(0) { $0 + $1.lastFrame - $1.firstFrame + 1 }
            let logProbability = wordSpans.reduce(Float(0)) { $0 + $1.logProbability }
            let start = trackTime(ofRunFrame: lowFrame + spans[cursor].firstFrame)
            let finish = trackTime(ofRunFrame: lowFrame + spans[end].lastFrame + 1)
            words.append(RecognizedAudioWord(
                text: lines[owner.line].words[owner.word].display,
                startTime: start,
                duration: finish - start,
                confidence: Double(exp(logProbability / Float(max(1, frameCount)))),
                syllables: syllables(lines[owner.line].syllables[owner.word], spans: spans[cursor...end], from: lowFrame),
                sourceLineId: lines[owner.line].id
            ))
            cursor = end + 1
        }
        let keptLines = batch.prefix(keep)
        let alignment = dropUnreliableLines(words, lines: keptLines, pinningRanges: pinningRanges, isCoarseProbe: coarseShift != nil)
        guard restrictedByWordPriors else { return alignment }
        if alignment.words.isEmpty {
            // A provider's times can spell the lyrics correctly yet miss the actual vocal entirely.
            return align(batch, keeping: keep, coarseShift: coarseShift, usesWordPriors: false) ?? alignment
        }
        return retryRejectedLines(in: alignment, keeping: keptLines, coarseShift: coarseShift)
    }

    private func retryRejectedLines(in alignment: Alignment, keeping kept: ArraySlice<Int>, coarseShift: Double?) -> Alignment {
        let accepted = Dictionary(grouping: alignment.words, by: \.sourceLineId)
        let rejectedRuns = kept.split { accepted[lines[$0].id] != nil }
        guard !rejectedRuns.isEmpty else { return alignment }

        var combined = alignment
        // Each rejected run can search the full line windows between its accepted neighbors.
        for run in rejectedRuns {
            var low = alignedUntilFrame
            var high = committedFrames - 1
            if run.startIndex > kept.startIndex, let previous = accepted[lines[kept[run.startIndex - 1]].id]?.last {
                low = runFrame(atTrackTime: previous.startTime + previous.duration)
            }
            if run.endIndex < kept.endIndex, let next = accepted[lines[kept[run.endIndex]].id]?.first {
                high = runFrame(atTrackTime: next.startTime) - 1
            }
            guard low < high,
                  let retry = align(Array(run), keeping: run.count, coarseShift: coarseShift, usesWordPriors: false, frameBounds: low...high)
            else { continue }
            combined.words.append(contentsOf: retry.words)
            combined.confidentOffsets.merge(retry.confidentOffsets) { accepted, _ in accepted }
            combined.nearlyConfident.formUnion(retry.nearlyConfident)
            combined.confidenceSum += retry.confidenceSum
        }
        combined.words.sort { $0.startTime < $1.startTime }
        return combined
    }

    private func priorFrameRanges(
        _ intervals: [ClosedRange<Double>]?, offset: Double?, in window: SearchWindow, frames: ClosedRange<Int>, from lowFrame: Int
    ) -> [ClosedRange<Int>]? {
        guard let intervals, let offset else { return nil }
        let start = max(window.start, trackTime(ofRunFrame: frames.lowerBound))
        let end = min(window.end, trackTime(ofRunFrame: frames.upperBound))
        let padding = 1.0
        var ranges: [ClosedRange<Int>] = []
        for interval in intervals {
            let lower = max(start, interval.lowerBound + offset - padding)
            let upper = min(end, interval.upperBound + offset + padding)
            guard lower <= upper else { return nil }
            ranges.append((runFrame(atTrackTime: lower) - lowFrame)...(runFrame(atTrackTime: upper) - lowFrame))
        }
        return ranges
    }

    private static func isRepeatableLine(_ normalizedWords: [String]) -> Bool {
        normalizedWords.count >= 2 || (normalizedWords.first?.count ?? 0) >= 8
    }

    private func repeatPriorWordIntervals(for index: Int, window: SearchWindow) -> [ClosedRange<Double>]? {
        guard let localOffset = window.wordOffset else { return nil }
        let line = lines[index]
        let matchingLock = lockedRelativeWordIntervals.keys
            .filter { candidate in
                guard candidate != index,
                      confident.contains(candidate) || anchoredIndices.contains(candidate),
                      lines[candidate].words.count == line.words.count,
                      lines[candidate].normalizedWords == line.normalizedWords
                else { return false }
                return true
            }
            .min { lhs, rhs in
                let lhsDistance = abs(lhs - index)
                let rhsDistance = abs(rhs - index)
                return lhsDistance != rhsDistance ? lhsDistance < rhsDistance : lhs < rhs
            }

        guard let lockedIndex = matchingLock,
              let relativeIntervals = lockedRelativeWordIntervals[lockedIndex]
        else { return nil }

        let expectedStart = line.start + localOffset
        return relativeIntervals.map { (expectedStart + $0.lowerBound)...(expectedStart + $0.upperBound) }
    }

    private func recordLockedWordIntervals(from alignment: Alignment) {
        guard !alignment.confidentOffsets.isEmpty, !alignment.words.isEmpty else { return }
        let wordsByLineID = Dictionary(grouping: alignment.words, by: \.sourceLineId)
        for index in alignment.confidentOffsets.keys {
            let line = lines[index]
            guard Self.isRepeatableLine(line.normalizedWords),
                  !line.words.isEmpty,
                  let lineWords = wordsByLineID[line.id],
                  lineWords.allSatisfy({ $0.duration >= 0 }),
                  let intervals = Self.relativeWordIntervals(
                      from: lineWords.map { $0.startTime...($0.startTime + $0.duration) },
                      expectedCount: line.words.count
                  )
            else { continue }
            lockedRelativeWordIntervals[index] = intervals
        }
    }

    private static func relativeWordIntervals(
        from intervals: [ClosedRange<Double>], expectedCount: Int
    ) -> [ClosedRange<Double>]? {
        guard !intervals.isEmpty,
              intervals.count == expectedCount,
              let firstStart = intervals.first?.lowerBound,
              firstStart.isFinite,
              intervals.allSatisfy({ $0.lowerBound.isFinite && $0.upperBound.isFinite && $0.lowerBound <= $0.upperBound }),
              !zip(intervals, intervals.dropFirst()).contains(where: { $0.lowerBound > $1.lowerBound })
        else { return nil }
        return intervals.map { ($0.lowerBound - firstStart)...($0.upperBound - firstStart) }
    }

    private func commit(_ alignment: Alignment) -> [RecognizedAudioWord] {
        confident.formUnion(alignment.confidentOffsets.keys)
        lineOffsets.merge(alignment.confidentOffsets) { _, offset in offset }
        nearlyConfident.formUnion(alignment.nearlyConfident)
        recordLockedWordIntervals(from: alignment)
        if let last = alignment.words.last {
            alignedUntilFrame = runFrame(atTrackTime: last.startTime + last.duration)
        }
        return alignment.words
    }

    private func commitBatch(_ alignment: Alignment, keeping kept: ArraySlice<Int>) -> [RecognizedAudioWord] {
        let acceptedIDs = Set(alignment.words.compactMap(\.sourceLineId))
        guard let firstRejected = kept.dropLast().firstIndex(where: { !acceptedIDs.contains(lines[$0].id) }) else {
            done.formUnion(kept)
            return commit(alignment)
        }
        // A rejected line can force later words off their real peaks. Leave that suffix for the next batch.
        done.formUnion(kept[...firstRejected])
        let prefix = kept[..<firstRejected]
        let prefixIDs = Set(prefix.map { lines[$0].id })
        var accepted = alignment
        accepted.words = alignment.words.filter { $0.sourceLineId.map(prefixIDs.contains) ?? false }
        accepted.confidentOffsets = alignment.confidentOffsets.filter { $0.key < kept[firstRejected] }
        accepted.nearlyConfident = alignment.nearlyConfident.filter { $0 < kept[firstRejected] }
        return commit(accepted)
    }

    /// Each syllable starts where the first of its letters was aligned.
    private func syllables(
        _ pieces: [ForcedAlignmentText.Syllable],
        spans: ArraySlice<CTCForcedAlignment.TokenSpan>,
        from lowFrame: Int
    ) -> [RecognizedAudioWord.Syllable]? {
        guard !pieces.isEmpty, pieces.reduce(0, { $0 + $1.letterCount }) == spans.count else { return nil }
        var index = spans.startIndex
        return pieces.map { piece in
            defer { index += piece.letterCount }
            return RecognizedAudioWord.Syllable(text: piece.display, startTime: trackTime(ofRunFrame: lowFrame + spans[index].firstFrame))
        }
    }

    private func endsBeforeInstrumentalBreak(_ index: Int) -> Bool {
        index + 1 < lines.count && lines[index + 1].start - lines[index].contextEnd > 2 * lineWindow
    }

    static func median(_ offsets: [Double]) -> Double? {
        guard !offsets.isEmpty else { return nil }
        let sorted = offsets.sorted()
        return (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
    }

    private func effectiveHalfWindow(using offsets: [Int: Double]) -> Double {
        guard offsets.count >= 4, let center = Self.median(Array(offsets.values)) else { return lineWindow }
        let deviations = offsets.values.map { abs($0 - center) }
        guard let mad = Self.median(deviations) else { return lineWindow }
        return min(lineWindow, max(1.0, 3.0 * mad))
    }

    static func localOffsetEstimate(
        around index: Int,
        in indices: Range<Int>,
        using offsets: [Int: Double]
    ) -> (offset: Double, priorCount: Int, neighborCount: Int) {
        guard !offsets.isEmpty, indices.contains(index) else { return (0, 0, 0) }
        let before = Array(indices[..<index].reversed().lazy.compactMap { offsets[$0] }.prefix(3))
        let after = Array(indices[(index + 1)...].lazy.compactMap { offsets[$0] }.prefix(3))
        let combined: [Double] = if !before.isEmpty, !after.isEmpty {
            Array(before.prefix(2)) + Array(after.prefix(1))
        } else if !before.isEmpty {
            before
        } else {
            after
        }
        return (median(combined) ?? median(Array(offsets.values)) ?? 0, before.count, combined.count)
    }

    private func offsetEstimate(around index: Int, using offsets: [Int: Double]) -> (offset: Double, priorCount: Int) {
        let estimate = Self.localOffsetEstimate(around: index, in: lines.indices, using: offsets)
        return (estimate.offset, estimate.priorCount)
    }

    private func searchWindow(for index: Int, coarseShift: Double? = nil, halfWindowOverride: Double? = nil) -> SearchWindow {
        let line = lines[index]
        let (offset, priorCount) = offsetEstimate(around: index, using: lineOffsets)
        let halfWindow = halfWindowOverride ?? (coarseShift == nil ? effectiveHalfWindow(using: lineOffsets) : lineWindow)
        // Keep the LRC window within reach until two earlier lines support the shift.
        let startShift = coarseShift ?? (priorCount < 2 ? min(0, offset) : offset)
        let endShift = coarseShift ?? (priorCount < 2 ? max(0, offset) : offset)
        let paddedStart = line.start + startShift - halfWindow
        var rawStart = coarseShift != nil ? max(0, paddedStart) : (index == 0 && line.start <= Self.maxIntroStart ? 0 : paddedStart)
        var rawEnd = line.searchEnd + endShift + halfWindow
        let shiftedOnset = line.start + offset
        var earliestOnset = min(line.start, shiftedOnset)
        // Later anchors can widen the search on replay; an earlier match can establish a missed onset.
        var latestOnset = coarseShift.map { line.start + $0 } ?? max(0, priorCount < 2 ? max(line.start, shiftedOnset) : shiftedOnset)
        var readyAt = min(line.contextEnd + endShift + halfWindow, line.upperBound)

        if coarseShift == nil {
            if let priorFirst = line.priorWordIntervals?.first?.lowerBound,
               let priorLast = line.priorWordIntervals?.last?.upperBound {
                rawStart = min(rawStart, max(0, priorFirst - halfWindow))
                rawEnd = max(rawEnd, priorLast + halfWindow)
                earliestOnset = min(earliestOnset, priorFirst)
                latestOnset = max(latestOnset, priorFirst)
                readyAt = min(max(readyAt, priorLast + halfWindow), line.upperBound)
            }
            if line.lowerBound.isFinite, line.upperBound.isFinite,
               line.upperBound > line.lowerBound,
               line.upperBound - line.lowerBound <= Self.maxBracketWindow {
                rawStart = min(rawStart, line.lowerBound)
                rawEnd = max(rawEnd, line.upperBound)
                earliestOnset = min(earliestOnset, line.lowerBound)
                latestOnset = max(latestOnset, line.upperBound)
                readyAt = line.upperBound
            }
        }
        return SearchWindow(
            start: max(rawStart, line.lowerBound),
            end: min(rawEnd, line.upperBound),
            readyAt: readyAt,
            earliestOnset: earliestOnset,
            latestOnset: latestOnset,
            rawStart: rawStart,
            rawEnd: rawEnd,
            wordOffset: coarseShift == nil ? offset : nil
        )
    }

    private func dropUnreliableLines(
        _ words: [RecognizedAudioWord],
        lines kept: ArraySlice<Int>,
        pinningRanges: [ClosedRange<Int>],
        isCoarseProbe: Bool
    ) -> Alignment {
        var accepted = Alignment()
        var offsets = lineOffsets
        var cursor = 0
        for (line, range) in zip(kept, pinningRanges) {
            let next = cursor + lines[line].words.count
            let lineWords = words[cursor..<next]
            cursor = next
            guard let first = lineWords.first, let last = lineWords.last else { continue }
            let end = last.startTime + last.duration
            let meanConfidence = lineWords.reduce(0) { $0 + $1.confidence } / Double(lineWords.count)
            // A CTC path can bridge silence without losing token confidence.
            guard meanConfidence >= 0.01,
                  end - first.startTime <= Self.maxLineSpan(wordCount: lineWords.count),
                  !lineWords.contains(where: { $0.duration > Self.maxWordSpan }),
                  !zip(lineWords, lineWords.dropFirst()).contains(where: { $1.startTime - $0.endTime > Self.maxWordSpan })
            else { continue }
            let squished = lineWords.count >= 4 && end - first.startTime < Double(lineWords.count) * 0.16
            if squished, meanConfidence < Self.lockConfidence { continue }
            let pinned = runFrame(atTrackTime: first.startTime) <= range.lowerBound + 1
                || runFrame(atTrackTime: end) >= range.upperBound
            if pinned, meanConfidence < Self.onsetLockConfidence { continue }
            // A few high-confidence words can lift the mean of a coarse match made mostly of guesses.
            if isCoarseProbe, lineWords.count > 1,
               lineWords.lazy.filter({ $0.confidence >= 0.10 }).count <= lineWords.count / 2 { continue }

            let offset = first.startTime - lines[line].start
            let supportsLock = meanConfidence >= Self.onsetLockConfidence
                && Self.hasAcousticSupport(in: lineWords.map(\.confidence))
            if supportsLock, meanConfidence >= Self.lockConfidence {
                accepted.confidentOffsets[line] = offset
                offsets[line] = offset
            } else {
                if offsets.count >= 4, abs(offset - offsetEstimate(around: line, using: offsets).offset) > maxOffsetDeviation {
                    continue
                }
                if supportsLock {
                    accepted.nearlyConfident.insert(line)
                }
            }
            accepted.words.append(contentsOf: lineWords)
            accepted.confidenceSum += meanConfidence
        }
        return accepted
    }

    static func hasAcousticSupport(in confidences: [Double]) -> Bool {
        guard confidences.count >= 4 else { return true }
        // Include the middle word in the prefix so it cannot mask a weak suffix.
        let middle = (confidences.count + 1) / 2
        let first = confidences[..<middle].reduce(0, +) / Double(middle)
        let second = confidences[middle...].reduce(0, +) / Double(confidences.count - middle)
        return min(first, second) >= 0.03
    }
}

/// The Core ML conversion of the MMS forced-aligner, run on the Neural Engine.
final class CoreMLAcousticModel: CTCAcousticModel, @unchecked Sendable {
    enum OutputError: Error {
        case invalidOutput
    }

    private let model: MLModel
    private let lock = NSLock()
    private let inputArray: MLMultiArray
    private let inputProvider: MLDictionaryFeatureProvider
    let windowSampleCount: Int
    let frameCount: Int
    let vocabSize: Int

    /// `url` is a compiled `.mlmodelc`. Returns nil when the model can't load or has an unexpected shape.
    init?(compiledModelURL url: URL) {
        let config = MLModelConfiguration()
        // The CPU path returns NaN for this model; the Neural Engine path matches PyTorch.
        config.computeUnits = .cpuAndNeuralEngine
        guard let model = try? MLModel(contentsOf: url, configuration: config),
              let input = model.modelDescription.inputDescriptionsByName["audio"]?.multiArrayConstraint?.shape,
              let output = model.modelDescription.outputDescriptionsByName["logprobs"]?.multiArrayConstraint?.shape,
              input.count == 2, output.count == 3
        else { return nil }
        let sampleCount = input[1].intValue
        guard let reusableInput = try? MLMultiArray(shape: [1, NSNumber(value: sampleCount)], dataType: .float32),
              let reusableProvider = try? MLDictionaryFeatureProvider(dictionary: ["audio": reusableInput])
        else { return nil }
        self.model = model
        inputArray = reusableInput
        inputProvider = reusableProvider
        windowSampleCount = sampleCount
        frameCount = output[1].intValue
        vocabSize = output[2].intValue
    }

    func logProbabilities(window: [Float]) throws -> [Float] {
        try Task.checkCancellation()
        lock.lock()
        defer { lock.unlock() }
        let destination = inputArray.dataPointer.bindMemory(to: Float.self, capacity: windowSampleCount)
        let copyCount = min(window.count, windowSampleCount)
        if copyCount > 0 {
            window.withUnsafeBufferPointer { source in
                if let base = source.baseAddress {
                    destination.update(from: base, count: copyCount)
                }
            }
        }
        if copyCount < windowSampleCount {
            destination.advanced(by: copyCount).initialize(repeating: 0, count: windowSampleCount - copyCount)
        }
        guard let output = try model.prediction(from: inputProvider).featureValue(for: "logprobs")?.multiArrayValue,
              output.shape.count == 3,
              output.shape[1].intValue >= frameCount,
              output.shape[2].intValue >= vocabSize
        else {
            throw OutputError.invalidOutput
        }
        // Rows can be padded, so elements are read through the strides, not the flat subscript.
        let frameStride = output.strides[1].intValue, vocabStride = output.strides[2].intValue
        var values = [Float](repeating: 0, count: frameCount * vocabSize)
        func copy<Scalar>(_: Scalar.Type, _ convert: (Scalar) -> Float) {
            let base = output.dataPointer.bindMemory(to: Scalar.self, capacity: frameCount * frameStride)
            for frame in 0..<frameCount {
                for token in 0..<vocabSize {
                    values[frame * vocabSize + token] = convert(base[frame * frameStride + token * vocabStride])
                }
            }
        }
        switch output.dataType {
        case .float32:
            let base = output.dataPointer.bindMemory(to: Float.self, capacity: frameCount * frameStride)
            if vocabStride == 1, frameStride == vocabSize {
                values.withUnsafeMutableBufferPointer { dst in
                    dst.baseAddress?.update(from: base, count: frameCount * vocabSize)
                }
            } else if vocabStride == 1 {
                values.withUnsafeMutableBufferPointer { dst in
                    guard let dstBase = dst.baseAddress else { return }
                    for frame in 0..<frameCount {
                        dstBase.advanced(by: frame * vocabSize).update(from: base.advanced(by: frame * frameStride), count: vocabSize)
                    }
                }
            } else {
                copy(Float.self) { $0 }
            }
        #if arch(arm64)
        // Float16 is unavailable on Intel macOS; x86_64 builds take the default path.
        case .float16:
            var converted = false
            if vocabStride == 1, frameStride >= vocabSize {
                let srcPtr = output.dataPointer
                let err = values.withUnsafeMutableBufferPointer { dst -> vImage_Error in
                    guard let dstBase = dst.baseAddress else { return kvImageNullPointerArgument }
                    var srcBuffer = vImage_Buffer(
                        data: srcPtr,
                        height: vImagePixelCount(frameCount),
                        width: vImagePixelCount(vocabSize),
                        rowBytes: frameStride * MemoryLayout<Float16>.stride
                    )
                    var dstBuffer = vImage_Buffer(
                        data: UnsafeMutableRawPointer(dstBase),
                        height: vImagePixelCount(frameCount),
                        width: vImagePixelCount(vocabSize),
                        rowBytes: vocabSize * MemoryLayout<Float>.stride
                    )
                    return vImageConvert_Planar16FtoPlanarF(&srcBuffer, &dstBuffer, 0)
                }
                converted = (err == kvImageNoError)
            }
            if !converted {
                copy(Float16.self) { Float($0) }
            }
        #endif
        default:
            for frame in 0..<frameCount {
                for token in 0..<vocabSize {
                    values[frame * vocabSize + token] = output[[0, NSNumber(value: frame), NSNumber(value: token)]].floatValue
                }
            }
        }
        guard values.allSatisfy(\.isFinite) else {
            throw OutputError.invalidOutput
        }
        return values
    }
}

typealias AcousticModelCache = CompiledModelCache<CTCAcousticModel>

/// Reuses loaded Core ML models across tracks and coalesces concurrent loads of the same model.
final class CompiledModelCache<Model>: @unchecked Sendable {
    private struct Key: Hashable {
        let url: URL
        let modificationDate: Date?
    }

    private final class PendingLoad {
        var model: Model?
        var finished = false
    }

    private let condition = NSCondition()
    private var inFlight: [Key: PendingLoad] = [:]
    private var generation = 0
    private var currentKey: Key?
    private var cached: Model?

    func load(
        compiledURL: URL,
        modificationDate: Date?,
        loader: (URL) -> Model?
    ) -> Model? {
        let key = Key(url: compiledURL.standardizedFileURL, modificationDate: modificationDate)
        condition.lock()
        defer { condition.unlock() }
        if currentKey != key {
            currentKey = key
            cached = nil
        }
        if let cached { return cached }
        if let pending = inFlight[key] {
            while !pending.finished {
                condition.wait()
            }
            return pending.model
        }

        let pending = PendingLoad()
        inFlight[key] = pending
        let loadGeneration = generation
        condition.unlock()
        let model = loader(key.url)
        condition.lock()

        if generation == loadGeneration {
            inFlight[key] = nil
            if currentKey == key { cached = model }
        }
        // Callers already waiting on this load receive its result even after invalidation.
        pending.model = model
        pending.finished = true
        condition.broadcast()
        return model
    }

    func invalidate() {
        condition.lock()
        generation += 1
        inFlight.removeAll()
        currentKey = nil
        cached = nil
        condition.unlock()
    }
}

/// Where the Core ML alignment model lives, and how a sync session loads it.
enum LyricsAlignerModel {
    static let packageName = "LyricsAligner.mlpackage"
    static let compiledName = "LyricsAligner.mlmodelc"
    private static let sharedModelCache = AcousticModelCache()
    // Keep first-use compilation from publishing an older model after a replacement.
    private static let modelFilesLock = NSLock()

    static func releaseCachedModel() {
        sharedModelCache.invalidate()
    }

    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BarTune/Models", isDirectory: true)
    }

    /// The model, published as a pre-release so the app updater never treats it as an app release.
    static let downloadURLString =
        "https://github.com/TrigrD3/bartune/releases/download/lyrics-aligner-model-1/LyricsAligner.mlpackage.zip"
    static let downloadSHA256 = "f9c2d96ce0321f5f8d03702fc7b3f9db77f0851bdaecddfe9974837d6095a586"
    static let downloadSizeDescription = "274 MB"

    enum InstallError: LocalizedError {
        case checksumMismatch
        case httpStatus(Int)
        case unpackFailed
        case invalidURL
        case rollbackFailed(installError: String, restoreError: String)

        var errorDescription: String? {
            switch self {
            case .checksumMismatch: "The downloaded model did not match its checksum."
            case let .httpStatus(code): "Download failed with HTTP \(code)."
            case .unpackFailed: "The downloaded model could not be unpacked."
            case .invalidURL: "The model download address is invalid."
            case let .rollbackFailed(installError, restoreError):
                "Model installation failed. \(installError) The previous model could not be fully restored. \(restoreError)"
            }
        }
    }

    static func download(into directory: URL = directory) async throws {
        guard let url = URL(string: downloadURLString) else { throw InstallError.invalidURL }
        let (archive, response) = try await URLSession.shared.download(from: url)
        defer { try? FileManager.default.removeItem(at: archive) }
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw InstallError.httpStatus(http.statusCode)
        }
        try await Task.detached(priority: .utility) {
            try install(archive: archive, expectedSHA256: downloadSHA256, into: directory, compile: compileModel)
        }.value
    }

    private static func compileModel(at package: URL, to destination: URL) throws {
        let temporary = try MLModel.compileModel(at: package)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try FileManager.default.moveItem(at: temporary, to: destination)
    }

    /// Verifies and unpacks a zipped Core ML package, optionally compiling it before replacing the installed artifacts.
    /// When `compile` runs and `keepPackage` is false, only the compiled `.mlmodelc` is kept on disk.
    static func install(
        archive: URL,
        expectedSHA256: String,
        into directory: URL,
        packageName: String = packageName,
        compiledName: String = compiledName,
        keepPackage: Bool = false,
        fileManager: FileManager = .default,
        lock: NSLock = modelFilesLock,
        onInstalled: (() -> Void)? = nil,
        compile: ((URL, URL) throws -> Void)? = nil
    ) throws {
        guard try AppUpdateService.sha256Hex(ofFileAt: archive) == expectedSHA256.lowercased() else {
            throw InstallError.checksumMismatch
        }
        let staging = directory.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: staging) }

        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", archive.path, staging.path]
        try ditto.run()
        ditto.waitUntilExit()
        let unpacked = staging.appendingPathComponent(packageName)
        guard ditto.terminationStatus == 0, fileManager.fileExists(atPath: unpacked.path) else {
            throw InstallError.unpackFailed
        }
        let stagedCompiled = staging.appendingPathComponent(compiledName)
        try compile?(unpacked, stagedCompiled)
        try lock.withLock {
            let package = directory.appendingPathComponent(packageName)
            let compiled = directory.appendingPathComponent(compiledName)
            let backupPrefix = ".backup-\(UUID().uuidString)-"
            var backups: [(original: URL, backup: URL)] = []
            var installed: [URL] = []
            do {
                for original in [package, compiled] {
                    let backup = directory.appendingPathComponent(backupPrefix + original.lastPathComponent)
                    do {
                        try fileManager.moveItem(at: original, to: backup)
                        backups.append((original, backup))
                    } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError {
                        continue
                    }
                }
                let artifacts: [(URL, URL)] = if compile != nil {
                    keepPackage ? [(unpacked, package), (stagedCompiled, compiled)] : [(stagedCompiled, compiled)]
                } else {
                    [(unpacked, package)]
                }
                for (source, destination) in artifacts {
                    try fileManager.moveItem(at: source, to: destination)
                    installed.append(destination)
                }
            } catch {
                let installError = error
                var restoreError: Error?
                for artifact in installed.reversed() {
                    do {
                        try fileManager.removeItem(at: artifact)
                    } catch {
                        restoreError = restoreError ?? error
                    }
                }
                for (original, backup) in backups.reversed() {
                    do {
                        try fileManager.moveItem(at: backup, to: original)
                    } catch {
                        restoreError = restoreError ?? error
                    }
                }
                if let restoreError {
                    throw InstallError.rollbackFailed(
                        installError: installError.localizedDescription,
                        restoreError: restoreError.localizedDescription
                    )
                }
                throw installError
            }
            for (_, backup) in backups {
                try? fileManager.removeItem(at: backup)
            }
            if compiledName == Self.compiledName { releaseCachedModel() }
            onInstalled?()
        }
    }

    static func isInstalled(in directory: URL = directory) -> Bool {
        let fileManager = FileManager.default
        return fileManager.fileExists(atPath: directory.appendingPathComponent(compiledName).path)
            || fileManager.fileExists(atPath: directory.appendingPathComponent(packageName).path)
    }

    /// Returns the compiled model, compiling a legacy `.mlpackage` once and then deleting it; call with `modelFilesLock` held.
    static func prepareCompiledModel(
        in directory: URL,
        fileManager: FileManager = .default,
        compile: (URL) throws -> URL = { try MLModel.compileModel(at: $0) }
    ) -> URL? {
        let compiled = directory.appendingPathComponent(compiledName)
        let package = directory.appendingPathComponent(packageName)
        if !fileManager.fileExists(atPath: compiled.path) {
            guard fileManager.fileExists(atPath: package.path), let temporary = try? compile(package) else { return nil }
            defer { try? fileManager.removeItem(at: temporary) }
            guard (try? fileManager.moveItem(at: temporary, to: compiled)) != nil else { return nil }
            releaseCachedModel()
        }
        try? fileManager.removeItem(at: package)
        return compiled
    }

    static func remove(from directory: URL = directory, fileManager: FileManager = .default) throws {
        try removeArtifacts(
            names: [packageName, compiledName],
            from: directory,
            fileManager: fileManager,
            lock: modelFilesLock,
            onRemoved: releaseCachedModel
        )
    }

    static func removeArtifacts(
        names: [String],
        from directory: URL,
        fileManager: FileManager = .default,
        lock: NSLock,
        onRemoved: () -> Void
    ) throws {
        try lock.withLock {
            defer { onRemoved() }
            for name in names {
                do {
                    try fileManager.removeItem(at: directory.appendingPathComponent(name))
                } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError {
                    continue
                }
            }
        }
    }

    /// Returns an aligner for `lines`, compiling an installed `.mlpackage` once (and removing it) and reusing the loaded
    /// `CoreMLAcousticModel` across tracks until released; nil when the model is missing, fails to load,
    /// or the Mac has no Neural Engine (the model's CPU path returns NaN).
    static func launch(
        lines: [LyricLine],
        anchors: [Int: ClosedRange<Double>] = [:],
        priorLines: [Int: LyricLine] = [:],
        directory: URL = directory
    ) async -> AudioChunkTranscribing? {
        #if arch(arm64)
            return await Task.detached(priority: .utility) {
                modelFilesLock.withLock {
                    let fileManager = FileManager.default
                    guard let compiled = prepareCompiledModel(in: directory, fileManager: fileManager) else { return nil }
                    let modDate = (try? fileManager.attributesOfItem(atPath: compiled.path))?[.modificationDate] as? Date
                    return sharedModelCache.load(compiledURL: compiled, modificationDate: modDate) {
                        CoreMLAcousticModel(compiledModelURL: $0)
                    }.map { LyricsForcedAligner(lines: lines, model: $0, anchors: anchors, priorLines: priorLines) }
                }
            }.value
        #else
            return nil
        #endif
    }
}
