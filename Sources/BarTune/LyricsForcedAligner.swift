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

/// Lyric words and the readings the aligner's acoustic model spells them with: romanized for the
/// MMS model, in their own script for a model that carries its vocabulary.
///
/// The letters a model can spell, and the token index of each, are an `AlignerAlphabet`.
struct AlignerAlphabet: Equatable, Sendable {
    /// Every letter the model can spell mapped to its token index; `<blank>` owns row 0 and the
    /// letters rows 1 and above.
    let ids: [Character: Int]
    /// The width of a log-probability row: one column per letter, plus the blank slot.
    let size: Int
    /// True when the letters are a model's own vocabulary tokens rather than the MMS letters.
    let isModelVocabulary: Bool

    static let mms = AlignerAlphabet(
        ids: ForcedAlignmentText.vocabulary,
        size: ForcedAlignmentText.vocabularySize,
        isModelVocabulary: false
    )

    /// A model's vocabulary as an alphabet: every single-token letter except `<blank>`, the
    /// separator and the multi-token specials (`<unk>`, `<pad>`, `</s>`) maps to its token index.
    /// Nil when the metadata is missing, holds no `<blank>`, or would place a letter on the blank
    /// row or below it: Viterbi reads `<blank>` from row 0, so such a vocabulary would silently
    /// misalign every word and falls back to nil instead.
    static func model(vocabularyJSON: String?, separator: String?) -> AlignerAlphabet? {
        guard let json = vocabularyJSON?.data(using: .utf8),
              let vocabulary = try? JSONDecoder().decode([String: Int].self, from: json),
              let blank = vocabulary["<blank>"]
        else { return nil }
        var ids: [Character: Int] = [:]
        ids.reserveCapacity(vocabulary.count)
        for (token, id) in vocabulary where token != "<blank>" && token != separator {
            guard token.count == 1, let letter = token.first else { continue }
            ids[letter] = id
        }
        guard !ids.isEmpty else { return nil }
        guard blank >= 0, ids.values.allSatisfy({ $0 >= 1 }) else { return nil }
        return AlignerAlphabet(ids: ids, size: max(ids.values.max() ?? 0, blank) + 1, isModelVocabulary: true)
    }
}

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
        /// The model token IDs that spell `reading`, in order.
        let tokenIDs: [Int]
        /// A backing vocal stripped from the lyric sits between this word and the previous one.
        var followsBackingVocal = false
        /// True when this word belongs to a repeated inline backing echo kept in CTC to prevent
        /// the lead words from latching onto the later echo.
        var isBackingEcho = false
    }

    /// The MMS forced-aligner's letters (`<blank>` is 0; `<pad>`, `</s>`, `<unk>` are unused).
    static let vocabulary: [Character: Int] = Dictionary(
        uniqueKeysWithValues: Array("aienoutsrmkldghybpwcvjzf'qx")
        .enumerated().map { ($1, $0 + 4) }
    )
    /// The blank, the three unused specials and the letters.
    static let vocabularySize = 4 + vocabulary.count

    private static let structuralTag = NSRegularExpression.literal(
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

    struct AlignmentDisplays {
        let displays: [String]
        let echoTokenIndices: Set<Int>
    }

    /// Same token boundaries as the original display, stripping unrelated inline backing vocals
    /// while keeping parenthetical groups that repeat a contiguous phrase of the lead vocal.
    static func alignmentDisplays(in displays: [String]) -> AlignmentDisplays {
        guard displays.contains(where: { $0.contains("(") || $0.contains("（") }) else {
            return AlignmentDisplays(displays: displays, echoTokenIndices: [])
        }
        let groups = parentheticalGroups(in: displays)
        guard !groups.isEmpty else {
            return AlignmentDisplays(displays: displays, echoTokenIndices: [])
        }

        let totalChars = displays.reduce(0) { $0 + $1.count }
        var groupAtOffset = [Int?](repeating: nil, count: totalChars)
        var tokenAtOffset = [Int](repeating: 0, count: totalChars)
        var offset = 0
        var groupIdx = 0
        for (tokIdx, display) in displays.enumerated() {
            for _ in display {
                if groupIdx < groups.count, offset == groups[groupIdx].upperBound { groupIdx += 1 }
                if groupIdx < groups.count, groups[groupIdx].contains(offset) {
                    groupAtOffset[offset] = groupIdx
                }
                tokenAtOffset[offset] = tokIdx
                offset += 1
            }
        }

        var outsideChars = ""
        var tokenHasOutsideSung = [Bool](repeating: false, count: displays.count)
        offset = 0
        for (tokIdx, display) in displays.enumerated() {
            for ch in display {
                if groupAtOffset[offset] == nil {
                    outsideChars.append(ch)
                    if canBeSung(ch) { tokenHasOutsideSung[tokIdx] = true }
                }
                offset += 1
            }
        }
        let hasLead = outsideChars.contains(where: canBeSung)
        guard hasLead else {
            return AlignmentDisplays(displays: displays, echoTokenIndices: [])
        }

        let outsideWords = LyricsAudioAligner.tokenizeLine(outsideChars).map(\.normalized).filter { !$0.isEmpty }
        var groupInnerTexts = [String](repeating: "", count: groups.count)
        var groupSharesTokenWithOutside = [Bool](repeating: false, count: groups.count)
        offset = 0
        for display in displays {
            for ch in display {
                if let gIdx = groupAtOffset[offset] {
                    if ch != "(" && ch != ")" && ch != "（" && ch != "）" {
                        groupInnerTexts[gIdx].append(ch)
                    }
                    if canBeSung(ch), tokenHasOutsideSung[tokenAtOffset[offset]] {
                        groupSharesTokenWithOutside[gIdx] = true
                    }
                }
                offset += 1
            }
        }

        var keptEchoGroups = Set<Int>()
        for gIdx in groups.indices where !groupSharesTokenWithOutside[gIdx] {
            let inner = groupInnerTexts[gIdx].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !inner.isEmpty, !isStructuralTag("(\(inner))") else { continue }
            let innerWords = LyricsAudioAligner.tokenizeLine(inner).map(\.normalized).filter { !$0.isEmpty }
            if isRepeatedLeadEcho(inner: innerWords, outside: outsideWords) {
                keptEchoGroups.insert(gIdx)
            }
        }

        guard !keptEchoGroups.isEmpty else {
            let lead = leadDisplays(in: displays)
            return AlignmentDisplays(displays: lead, echoTokenIndices: [])
        }

        offset = 0
        var echoTokens = Set<Int>()
        let filtered = displays.enumerated().map { tokIdx, display in
            String(display.filter { ch in
                defer { offset += 1 }
                guard let gIdx = groupAtOffset[offset] else { return true }
                guard keptEchoGroups.contains(gIdx) else { return false }
                if canBeSung(ch) { echoTokens.insert(tokIdx) }
                return true
            })
        }
        return AlignmentDisplays(displays: filtered, echoTokenIndices: echoTokens)
    }

    /// True when `inner` consists entirely of contiguous phrase(s) from `outside` (e.g. a full or partial echo).
    private static func isRepeatedLeadEcho(inner: [String], outside: [String]) -> Bool {
        guard !inner.isEmpty, !outside.isEmpty else { return false }
        let minSlice = outside.count == 1 ? 1 : 2
        guard inner.count >= minSlice else { return false }

        var reachable = [Bool](repeating: false, count: inner.count + 1)
        reachable[0] = true
        for start in 0..<inner.count where reachable[start] {
            let maxLen = min(outside.count, inner.count - start)
            guard maxLen >= minSlice else { continue }
            for len in minSlice...maxLen {
                let candidate = inner[start..<(start + len)]
                for outStart in 0...(outside.count - len) where outside[outStart..<(outStart + len)].elementsEqual(candidate) {
                    reachable[start + len] = true
                    break
                }
            }
        }
        return reachable[inner.count]
    }

    /// Lyric tokens of one line (as `LyricsAudioAligner.tokenizeLine` splits it) with their readings.
    /// Tokens with no model reading, such as decorative punctuation, are left out. A model that
    /// carries its vocabulary spells the words with its own letters; the MMS model gets romanized
    /// readings.
    static func words(for text: String, script: Script, alphabet: AlignerAlphabet = .mms) -> [Word] {
        guard !isStructuralTag(text) else { return [] }
        let tokens = LyricsAudioAligner.tokenizeLine(text)
        let alignment = alignmentDisplays(in: tokens.map(\.display))
        let lead = alignment.displays.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let leadIndices = lead.indices.filter { !lead[$0].isEmpty }
        let spoken = leadIndices.map { lead[$0] }
        let lineScript = resolveLineScript(for: spoken.joined(separator: " "), trackScript: script)
        let readings: [String] = if alphabet.isModelVocabulary {
            // The model reads the words in their own script; no romanization.
            spoken
        } else {
            switch lineScript {
            case .japanese: JapaneseRomanizer.romanizeWords(spoken, forAlignment: true)
            case .korean: spoken.map(KoreanRomanizer.romanizeLine)
            case .chinese: spoken.map(ChineseRomanizer.romanizeLine)
            case .latin: spoken
            }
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
            let letters = letters(of: rawReading, script: lineScript, collapseElongations: isLatin, alphabet: alphabet)
            let display = tokens[index].display.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !letters.isEmpty else { return nil }
            let stripped = previousIndex.map { previous in
                ((previous + 1)..<index).contains { lead[$0].isEmpty && !tokens[$0].display.allSatisfy(\.isWhitespace) }
            } ?? false
            previousIndex = index
            return Word(
                display: display,
                reading: letters,
                tokenIndex: index,
                tokenIDs: letters.unicodeScalars.compactMap { alphabet.ids[Character($0)] },
                followsBackingVocal: stripped,
                isBackingEcho: alignment.echoTokenIndices.contains(index)
            )
        }
    }

    private static let elisions = ["'bout": "about", "'cause": "cause", "'cuz": "cause", "'til": "until", "'em": "them", "'round": "around"]
    private static let numericToken = NSRegularExpression.literal(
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

    /// ICU's Any-Latin transform, which romanizes the scripts without a romanizer of their own
    /// (Cyrillic, Greek, Arabic, Hebrew, Thai) so the MMS model can still read them.
    private static let anyLatin = StringTransform("Any-Latin")

    static func foldedLatin(_ text: String) -> String {
        var mapped = ""
        mapped.reserveCapacity(text.count)
        for ch in text {
            if let replacement = nonDecomposingLatin[ch] {
                mapped.append(replacement)
            } else {
                mapped.append(ch)
            }
        }
        let latinized = mapped.applyingTransform(anyLatin, reverse: false) ?? mapped
        return (latinized.applyingTransform(.stripDiacritics, reverse: false) ?? latinized).lowercased()
    }

    /// The model's letters in `reading`. The MMS alphabet maps non-decomposing Latin, strips
    /// diacritics and passes scripts without a romanizer through ICU's Any-Latin; a model that
    /// carries its vocabulary keeps its own letters. Both optionally collapse 3+ consecutive
    /// identical letters to 2 (e.g. `"oooooh"` → `"ooh"`).
    private static func letters(
        of reading: String,
        script: Script = .latin,
        collapseElongations: Bool = false,
        alphabet: AlignerAlphabet = .mms
    ) -> String {
        let source = alphabet.isModelVocabulary
            ? nativeReading(of: reading, script: script, alphabet: alphabet)
            : foldedLatin(reading)
        // A jamo sequence re-clusters into multi-scalar Characters, so the vocabulary lookup and
        // the collapsing run per scalar rather than per Character.
        var out = ""
        out.reserveCapacity(source.count)
        var lastScalar: Unicode.Scalar?
        var runLength = 0
        for scalar in source.unicodeScalars where alphabet.ids[Character(scalar)] != nil {
            if collapseElongations, scalar == lastScalar {
                runLength += 1
                if runLength <= 2 { out.unicodeScalars.append(scalar) }
            } else {
                lastScalar = scalar
                runLength = 1
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    /// Spells `word` with the letters of a model's own vocabulary: Hangul syllables decompose to
    /// the jamo the model reads, kana and the model's Han characters pass through, and a Han or
    /// kana character the model does not know falls back to its reading — kana for a Japanese
    /// line, pinyin otherwise. Characters outside the vocabulary are left for the caller to drop.
    private static func nativeReading(of word: String, script: Script, alphabet: AlignerAlphabet) -> String {
        var out = ""
        out.reserveCapacity(word.count)
        // Precompose so a combining mark joins its base letter (か + ゙ becomes が) instead of
        // being dropped as a scalar of its own the vocabulary does not know.
        let word = word.precomposedStringWithCanonicalMapping
        for scalar in word.unicodeScalars {
            out += nativeReading(of: scalar, script: script, alphabet: alphabet)
        }
        return out
    }

    private static func nativeReading(of scalar: Unicode.Scalar, script: Script, alphabet: AlignerAlphabet) -> String {
        let character = Character(scalar)
        // The vocabulary is all lowercase; a letter the model knows keeps its diacritics.
        if let letter = nativeLetter(character, alphabet: alphabet) { return String(letter) }
        // Hangul syllables decompose to the jamo tokens the model reads.
        if (0xAC00...0xD7A3).contains(scalar.value) {
            let jamo = Array(String(character).decomposedStringWithCanonicalMapping.unicodeScalars)
            if jamo.allSatisfy({ nativeLetter(Character($0), alphabet: alphabet) != nil }) {
                return jamo.map { String(Character($0)) }.joined()
            }
            return KoreanRomanizer.romanizeLine(String(character))
        }
        // Halfwidth and compatibility forms fold to letters the model reads.
        let compatible = String(character).decomposedStringWithCompatibilityMapping
        if compatible != String(character) {
            let parts = compatible.unicodeScalars.compactMap { nativeLetter(Character($0), alphabet: alphabet) }
            if parts.count == compatible.unicodeScalars.count {
                return String(parts)
            }
        }
        // A Han or kana character the model does not know: its reading, kana for a Japanese line.
        if ChineseRomanizer.containsHan(String(character)) || JapaneseRomanizer.containsKana(String(character)) {
            if script == .japanese, let kana = JapaneseRomanizer.kanaReading(of: String(character)) { return kana }
            let pinyin = ChineseRomanizer.romanizeLine(String(character))
            if pinyin != String(character) { return pinyin }
            return JapaneseRomanizer.romanizeLine(String(character))
        }
        // Diacritics fold to a base letter the model reads.
        if let folded = String(character).applyingTransform(.stripDiacritics, reverse: false)?.lowercased(),
           folded.unicodeScalars.count == 1, let letter = folded.first, alphabet.ids[letter] != nil {
            return String(letter)
        }
        return ""
    }

    /// `character` or its lowercase when the model's vocabulary holds that letter.
    private static func nativeLetter(_ character: Character, alphabet: AlignerAlphabet) -> Character? {
        if alphabet.ids[character] != nil { return character }
        let lowered = String(character).lowercased()
        if lowered.unicodeScalars.count == 1, let letter = lowered.first, alphabet.ids[letter] != nil { return letter }
        return nil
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
    static func syllables(
        of word: Word,
        script: Script,
        latinRules: LatinSyllabifier.Rules = .standard,
        alphabet: AlignerAlphabet = .mms
    ) -> [Syllable] {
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
        if alphabet.isModelVocabulary {
            (spans, isLatinSpan) = nativeSyllableSpans(of: composedDisplay, script: script, latinRules: latinRules, alphabet: alphabet)
        } else if characters.contains(where: isHangulSyllable) {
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
            let pieceLetters = letters(of: span.reading, script: script, collapseElongations: isLatinSpan, alphabet: alphabet)
            if pieceLetters.isEmpty {
                // Letterless pieces (punctuation) ride along with a neighbouring syllable.
                if syllables.isEmpty { pendingDisplay += span.display } else { syllables[syllables.count - 1].display += span.display }
            } else {
                syllables.append((pendingDisplay + span.display, pieceLetters))
                pendingDisplay = ""
            }
        }
        guard syllables.count > 1, syllables.map(\.letters).joined() == word.reading else { return [] }
        return syllables.map { Syllable(display: $0.display, letterCount: $0.letters.unicodeScalars.count) }
    }

    /// One span per sung unit of `text` for a model's own vocabulary: a Hangul block, a kana mora,
    /// a Han character, or a Latin vowel group, each read with the model's own letters.
    private static func nativeSyllableSpans(
        of text: String,
        script: Script,
        latinRules: LatinSyllabifier.Rules,
        alphabet: AlignerAlphabet
    ) -> (spans: [(display: String, reading: String)], isLatin: Bool) {
        let characters = Array(text)
        if characters.contains(where: isHangulSyllable) {
            // One span per character: a Hangul block reads as its jamo, anything else keeps its own letters.
            return (characters.map { (String($0), nativeReading(of: String($0), script: script, alphabet: alphabet)) }, false)
        }
        if characters.contains(where: { ChineseRomanizer.containsHan(String($0)) }) {
            guard script == .chinese else { return ([], false) }
            // One span per Han character.
            return (characters.map { (String($0), nativeReading(of: String($0), script: script, alphabet: alphabet)) }, false)
        }
        if JapaneseRomanizer.containsKana(text) {
            let moraSpans = JapaneseRomanizer.kanaMoraSpans(text)
            guard !moraSpans.isEmpty else { return ([], false) }
            return (moraSpans.map { ($0.display, nativeReading(of: $0.display, script: script, alphabet: alphabet)) }, false)
        }
        return (LatinSyllabifier.split(text, rules: latinRules).map { ($0, $0) }, true)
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
    /// The letters this model spells words with: the MMS alphabet, or a model's own vocabulary
    /// when it carries one.
    var alphabet: AlignerAlphabet { get }
    /// Row-major `[frame][vocab]` log-probabilities for a zero-mean, unit-variance window.
    func logProbabilities(window: [Float]) throws -> [Float]
    /// Seconds of blank between letters that are still part of singing, for models that emit each letter
    /// as a short spike instead of holding it through the vowel.
    var spikeAllowance: Double { get }
    /// Seconds to add to every frame time, for a model whose letters peak a steady amount after they are sung.
    var onsetShift: Double { get }
}

extension CTCAcousticModel {
    var spikeAllowance: Double { 0 }
    var onsetShift: Double { 0 }
    var alphabet: AlignerAlphabet { .mms }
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
        var lineConfidences: [Int: Double] = [:]
        var leadEnds: [Int: Double] = [:]
        /// Lines whose retry stretched back over earlier singing: left unaligned without holding back later lines.
        var stretchedLines: Set<Int> = []
    }

    private struct AlignedWord {
        let word: RecognizedAudioWord
        let internalBlankGap: Double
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
    private static let maxWeakBlankGap = 0.6
    private static let maxUnconfidentBlankGap = 0.75
    private static let maxStrayTrimOffsetDeviation = 0.6
    /// Below this the rest of the line is near chance, and its words land no closer than an even sweep.
    private static let minStrayTrimConfidence = 0.035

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
        let alphabet = model.alphabet
        let instrumentalGap = 12.0
        var prepared: [PreparedLine] = []
        var spans: [ClosedRange<Double>?] = []
        var anchoredWordIntervals: [[ClosedRange<Double>]?] = []
        for (index, line) in alignmentRows.enumerated() {
            let words = ForcedAlignmentText.words(for: line.text, script: script, alphabet: alphabet)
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
                    return ForcedAlignmentText.syllables(of: $0, script: wordScript, latinRules: latinRules, alphabet: alphabet)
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
            return runStartTime + ((Double(frame) * 320.0 + 200.0) / Double(Self.sampleRate) + model.onsetShift) * runRate
        }
        return runStartTime + (Double(frame) * secondsPerFrame + model.onsetShift) * runRate
    }

    private func runFrame(atTrackTime time: Double) -> Int {
        if isWav2Vec2Stride {
            let centerOffset = 200.0 / Double(Self.sampleRate) + model.onsetShift
            return Int((((time - runStartTime) / runRate - centerOffset) / secondsPerFrame).rounded())
        }
        return Int((((time - runStartTime) / runRate - model.onsetShift) / secondsPerFrame).rounded())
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
        _ batch: [Int],
        keeping keep: Int,
        coarseShift: Double? = nil,
        usesWordPriors: Bool = true,
        frameBounds: ClosedRange<Int>? = nil,
        suppressEchoForLines: Set<Int> = []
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
            let skipEcho = suppressEchoForLines.contains(index)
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
            var previousWasEcho = false
            for (wordIndex, word) in line.words.enumerated() {
                if skipEcho && word.isBackingEcho { continue }
                if word.followsBackingVocal || (word.isBackingEcho && !previousWasEcho) {
                    wildcardBoundaries.insert(tokens.count)
                }
                previousWasEcho = word.isBackingEcho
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
        let echoLines = Set(batch.filter {
            !suppressEchoForLines.contains($0) && lines[$0].words.contains(where: \.isBackingEcho)
        })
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
        else {
            if restrictedByWordPriors {
                return align(
                    batch, keeping: keep, coarseShift: coarseShift, usesWordPriors: false,
                    frameBounds: frameBounds, suppressEchoForLines: suppressEchoForLines
                )
            }
            if !echoLines.isEmpty {
                return align(
                    batch, keeping: keep, coarseShift: coarseShift, usesWordPriors: usesWordPriors,
                    frameBounds: frameBounds, suppressEchoForLines: suppressEchoForLines.union(echoLines)
                )
            }
            return nil
        }

        let kept = Set(batch.prefix(keep))
        let frameSeconds = secondsPerFrame * runRate
        var words: [AlignedWord] = []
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
            let allowance = model.spikeAllowance
            let maxInternalGap = (cursor..<end).reduce(0.0) { best, idx in
                let gapFrames = spans[idx + 1].firstFrame - spans[idx].lastFrame - 1
                return gapFrames > 0 ? max(best, Double(gapFrames) * frameSeconds - allowance) : best
            }
            let start = trackTime(ofRunFrame: lowFrame + spans[cursor].firstFrame)
            // The shift corrects late letter peaks; where the singing stops is not late.
            var finish = trackTime(ofRunFrame: lowFrame + spans[end].lastFrame + 1) - model.onsetShift * runRate
            if allowance > 0 {
                let nextOnset = end + 1 < spans.count ? trackTime(ofRunFrame: lowFrame + spans[end + 1].firstFrame) : .infinity
                finish = min(finish + allowance, max(finish, nextOnset))
            }
            let word = RecognizedAudioWord(
                text: lines[owner.line].words[owner.word].display,
                startTime: start,
                duration: finish - start,
                confidence: Double(exp(logProbability / Float(max(1, frameCount)))),
                syllables: syllables(lines[owner.line].syllables[owner.word], spans: spans[cursor...end], from: lowFrame),
                sourceLineId: lines[owner.line].id
            )
            words.append(AlignedWord(word: word, internalBlankGap: maxInternalGap))
            cursor = end + 1
        }
        let keptLines = batch.prefix(keep)
        let trailingContext = batch.dropFirst(keep)
        var alignment = dropUnreliableLines(
            words,
            lines: keptLines,
            pinningRanges: pinningRanges,
            isCoarseProbe: coarseShift != nil,
            suppressEchoForLines: suppressEchoForLines
        )
        if restrictedByWordPriors {
            if alignment.words.isEmpty {
                // A provider's times can spell the lyrics correctly yet miss the actual vocal entirely.
                return align(
                    batch, keeping: keep, coarseShift: coarseShift, usesWordPriors: false,
                    frameBounds: frameBounds, suppressEchoForLines: suppressEchoForLines
                ) ?? alignment
            }
            alignment = retryRejectedLines(
                in: alignment,
                keeping: keptLines,
                coarseShift: coarseShift,
                usesWordPriors: false,
                suppressEchoForLines: suppressEchoForLines
            )
        }
        if !echoLines.isEmpty {
            let acceptedIDs = Set(alignment.words.compactMap(\.sourceLineId))
            let hasRejectedEcho = keptLines.contains { echoLines.contains($0) && !acceptedIDs.contains(lines[$0].id) }
            if hasRejectedEcho {
                // When an inline echo wasn't sung separately, retrying lead-only lets the lead lock cleanly.
                alignment = retryRejectedLines(
                    in: alignment,
                    keeping: keptLines,
                    coarseShift: coarseShift,
                    usesWordPriors: usesWordPriors,
                    suppressEchoForLines: suppressEchoForLines.union(echoLines),
                    onlyIfRunMatches: { $0.contains { echoLines.contains($0) } }
                )
            }
            alignment = uncrowdEchoSuffixes(
                in: alignment,
                keeping: keptLines,
                trailingContext: trailingContext,
                echoLines: echoLines,
                highFrame: highFrame,
                options: RetryOptions(
                    coarseShift: coarseShift,
                    usesWordPriors: usesWordPriors,
                    suppressEchoForLines: suppressEchoForLines
                )
            )
        }
        return alignment
    }

    private func retryRejectedLines(
        in alignment: Alignment,
        keeping kept: ArraySlice<Int>,
        coarseShift: Double?,
        usesWordPriors: Bool = false,
        suppressEchoForLines: Set<Int> = [],
        onlyIfRunMatches: (ArraySlice<Int>) -> Bool = { _ in true }
    ) -> Alignment {
        let accepted = Dictionary(grouping: alignment.words, by: \.sourceLineId)
        let rejectedRuns = kept.split { accepted[lines[$0].id] != nil }.filter(onlyIfRunMatches)
        guard !rejectedRuns.isEmpty else { return alignment }

        var combined = alignment
        var neighborOffsets = lineOffsets
        for line in kept where neighborOffsets[line] == nil {
            if let first = accepted[lines[line].id]?.first {
                neighborOffsets[line] = first.startTime - lines[line].start
            }
        }
        // Each rejected run can search the full line windows between its accepted neighbors.
        for run in rejectedRuns {
            var low = alignedUntilFrame
            var high = committedFrames - 1
            if run.startIndex > kept.startIndex {
                let prevLine = kept[run.startIndex - 1]
                if let leadEnd = alignment.leadEnds[prevLine] {
                    low = runFrame(atTrackTime: leadEnd)
                } else if let previous = accepted[lines[prevLine].id]?.last {
                    low = runFrame(atTrackTime: previous.startTime + previous.duration)
                }
            }
            if run.endIndex < kept.endIndex, let next = accepted[lines[kept[run.endIndex]].id]?.first {
                high = runFrame(atTrackTime: next.startTime) - 1
            }
            guard low < high,
                  var retry = align(
                      Array(run),
                      keeping: run.count,
                      coarseShift: coarseShift,
                      usesWordPriors: usesWordPriors,
                      frameBounds: low...high,
                      suppressEchoForLines: suppressEchoForLines
                  )
            else { continue }
            // Alone between its neighbours, a run can stretch back over earlier singing:
            // drop a line that starts well before the offsets its accepted neighbours agree on.
            for line in run {
                let id = lines[line].id
                guard let first = retry.words.first(where: { $0.sourceLineId == id }),
                      let cluster = Self.coherentNeighborOffset(
                          around: line, in: lines.indices, using: neighborOffsets, deviation: maxOffsetDeviation
                      ),
                      first.startTime - lines[line].start < cluster - maxOffsetDeviation
                else { continue }
                retry.words.removeAll { $0.sourceLineId == id }
                retry.confidentOffsets[line] = nil
                retry.nearlyConfident.remove(line)
                retry.confidenceSum -= retry.lineConfidences.removeValue(forKey: line) ?? 0
                retry.leadEnds[line] = nil
                combined.stretchedLines.insert(line)
            }
            combined.words.append(contentsOf: retry.words)
            combined.confidentOffsets.merge(retry.confidentOffsets) { accepted, _ in accepted }
            combined.nearlyConfident.formUnion(retry.nearlyConfident)
            combined.confidenceSum += retry.confidenceSum
            combined.lineConfidences.merge(retry.lineConfidences) { accepted, _ in accepted }
            combined.leadEnds.merge(retry.leadEnds) { accepted, _ in accepted }
        }
        combined.words.sort { $0.startTime < $1.startTime }
        return combined
    }

    private struct RetryOptions {
        let coarseShift: Double?
        let usesWordPriors: Bool
        let suppressEchoForLines: Set<Int>
    }

    private static let minUncrowdConfidence = 0.03

    /// Re-aligns lines pushed past a preceding line's overlapping backing echo from that line's lead end.
    private func uncrowdEchoSuffixes(
        in alignment: Alignment,
        keeping kept: ArraySlice<Int>,
        trailingContext: ArraySlice<Int> = [],
        echoLines: Set<Int>,
        highFrame: Int,
        options: RetryOptions
    ) -> Alignment {
        guard kept.count > 1 else { return alignment }
        var current = alignment
        var wordsByID = Dictionary(grouping: current.words, by: \.sourceLineId)
        for pos in kept.indices where pos + 1 < kept.endIndex {
            let line = kept[pos]
            let lineWords = wordsByID[lines[line].id] ?? []
            guard echoLines.contains(line),
                  let leadEnd = current.leadEnds[line],
                  let lastEcho = lineWords.last,
                  lastEcho.startTime + lastEcho.duration > leadEnd + 0.1
            else { continue }

            let echoStart = lineWords.first { $0.startTime + $0.duration > leadEnd + 0.1 }?.startTime
            let echoEnd = lastEcho.startTime + lastEcho.duration
            let nextLine = kept[pos + 1]
            let existingNext = wordsByID[lines[nextLine].id] ?? []
            var localOffsets = lineOffsets.merging(current.confidentOffsets) { _, new in new }
            for idx in current.nearlyConfident where localOffsets[idx] == nil {
                if let first = wordsByID[lines[idx].id]?.first {
                    localOffsets[idx] = first.startTime - lines[idx].start
                }
            }
            let expectedOnset = lines[nextLine].start + offsetEstimate(around: nextLine, using: localOffsets).offset
            let isDelayedPastExpected = !existingNext.isEmpty && existingNext[0].startTime > expectedOnset + 0.4
            let crowdedMissing = existingNext.isEmpty
            let crowdedLate = !existingNext.isEmpty
                && current.confidentOffsets[nextLine] == nil
                && existingNext[0].startTime >= echoEnd - 0.15
                && (isDelayedPastExpected
                    || (echoEnd - leadEnd >= 0.4 && existingNext[0].startTime <= echoEnd + 0.15))
            guard crowdedMissing || crowdedLate else { continue }

            let retryLow = runFrame(atTrackTime: leadEnd)
            let suffix = Array(kept[(pos + 1)...])
            guard retryLow < highFrame,
                  let retried = align(
                      suffix + trailingContext,
                      keeping: suffix.count,
                      coarseShift: options.coarseShift,
                      usesWordPriors: options.usesWordPriors,
                      frameBounds: retryLow...highFrame,
                      suppressEchoForLines: options.suppressEchoForLines
                  )
            else { continue }

            let suffixSet = Set(suffix)
            let existingSuffixConfident = current.confidentOffsets.keys.filter(suffixSet.contains).count
            guard retried.confidentOffsets.count >= existingSuffixConfident else { continue }
            let retriedNext = retried.words.filter { $0.sourceLineId == lines[nextLine].id }
            guard let retriedFirst = retriedNext.first else { continue }
            let retriedMean = retried.lineConfidences[nextLine] ?? 0
            guard retried.confidentOffsets[nextLine] != nil
                || (retriedFirst.startTime >= expectedOnset - maxOffsetDeviation
                    && (retriedMean >= Self.onsetLockConfidence
                        || retriedFirst.startTime >= expectedOnset - 0.5))
            else { continue }

            let shouldAdopt: Bool
            if let existingFirst = existingNext.first {
                let existingMean = current.lineConfidences[nextLine] ?? 0
                let retriedEnd = retriedNext.last.map { $0.startTime + $0.duration } ?? retriedFirst.startTime
                let overlapsKeptEchoWithoutLock = retried.confidentOffsets[nextLine] == nil
                    && existingFirst.startTime <= echoEnd + 0.15
                    && echoStart.map { retriedFirst.startTime < echoEnd && retriedEnd > $0 } == true
                let closerWithoutLock = isDelayedPastExpected
                    || (retriedMean >= Self.onsetLockConfidence
                        && abs(retriedFirst.startTime - expectedOnset) <= abs(existingFirst.startTime - expectedOnset))
                shouldAdopt = retried.confidentOffsets[nextLine] != nil
                    || (!overlapsKeptEchoWithoutLock
                        && closerWithoutLock
                        && retriedFirst.startTime < existingFirst.startTime - 0.35
                        && retriedMean >= max(Self.minUncrowdConfidence, existingMean)
                        && (existingMean < Self.onsetLockConfidence || retriedMean >= Self.onsetLockConfidence))
            } else {
                shouldAdopt = true
            }
            guard shouldAdopt else { continue }

            let prefixLines = Set(kept[...pos])
            let prefixIDs = Set(prefixLines.map { lines[$0].id })
            var updated = Alignment()
            updated.words = current.words.filter { $0.sourceLineId.map(prefixIDs.contains) ?? false } + retried.words
            updated.confidentOffsets = current.confidentOffsets.filter { prefixLines.contains($0.key) }
                .merging(retried.confidentOffsets) { prefix, _ in prefix }
            updated.nearlyConfident = current.nearlyConfident.filter(prefixLines.contains).union(retried.nearlyConfident)
            updated.lineConfidences = current.lineConfidences.filter { prefixLines.contains($0.key) }
                .merging(retried.lineConfidences) { prefix, _ in prefix }
            updated.leadEnds = current.leadEnds.filter { prefixLines.contains($0.key) }
                .merging(retried.leadEnds) { prefix, _ in prefix }
            updated.confidenceSum = updated.lineConfidences.values.reduce(0, +)
            updated.stretchedLines = current.stretchedLines.filter(prefixLines.contains).union(retried.stretchedLines)
            current = updated
            wordsByID = Dictionary(grouping: current.words, by: \.sourceLineId)
        }
        return current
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
        if let maxLeadEnd = alignment.leadEnds.values.max() {
            alignedUntilFrame = runFrame(atTrackTime: maxLeadEnd)
        } else if let last = alignment.words.last {
            alignedUntilFrame = runFrame(atTrackTime: last.startTime + last.duration)
        }
        return alignment.words
    }

    private func commitBatch(_ alignment: Alignment, keeping kept: ArraySlice<Int>) -> [RecognizedAudioWord] {
        let acceptedIDs = Set(alignment.words.compactMap(\.sourceLineId))
        guard let firstRejected = kept.dropLast().firstIndex(where: {
            !acceptedIDs.contains(lines[$0].id) && !alignment.stretchedLines.contains($0)
        }) else {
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
        accepted.lineConfidences = alignment.lineConfidences.filter { $0.key < kept[firstRejected] }
        accepted.leadEnds = alignment.leadEnds.filter { $0.key < kept[firstRejected] }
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

    private static func localNeighbors(
        around index: Int,
        in indices: Range<Int>,
        using offsets: [Int: Double]
    ) -> (priorCount: Int, combined: [Double]) {
        guard !offsets.isEmpty, indices.contains(index) else { return (0, []) }
        let before = Array(indices[..<index].reversed().lazy.compactMap { offsets[$0] }.prefix(3))
        let after = Array(indices[(index + 1)...].lazy.compactMap { offsets[$0] }.prefix(3))
        let combined: [Double] = if !before.isEmpty, !after.isEmpty {
            Array(before.prefix(2)) + Array(after.prefix(1))
        } else if !before.isEmpty {
            before
        } else {
            after
        }
        return (before.count, combined)
    }

    static func localOffsetEstimate(
        around index: Int,
        in indices: Range<Int>,
        using offsets: [Int: Double]
    ) -> (offset: Double, priorCount: Int, neighborCount: Int) {
        let (priorCount, combined) = localNeighbors(around: index, in: indices, using: offsets)
        return (median(combined) ?? median(Array(offsets.values)) ?? 0, priorCount, combined.count)
    }

    static func coherentNeighborOffset(
        around index: Int,
        in indices: Range<Int>,
        using offsets: [Int: Double],
        deviation: Double
    ) -> Double? {
        let (_, combined) = localNeighbors(around: index, in: indices, using: offsets)
        guard combined.count >= 2, let center = median(combined) else { return nil }
        let agreeing = combined.filter { abs($0 - center) <= deviation * 0.5 }
        return agreeing.count >= 2 ? center : nil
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
        _ words: [AlignedWord],
        lines kept: ArraySlice<Int>,
        pinningRanges: [ClosedRange<Int>],
        isCoarseProbe: Bool,
        suppressEchoForLines: Set<Int> = []
    ) -> Alignment {
        struct Candidate {
            let line: Int
            let leadEnd: Double
            let emittedWords: [RecognizedAudioWord]
            let trimmedPrefix: Bool
            let isWeakAfterTrim: Bool
            let meanConfidence: Double
            let offset: Double
            let supportsLock: Bool
            let isConfident: Bool
        }

        var candidates: [Candidate] = []
        var offsets = lineOffsets
        var cursor = 0
        for (line, range) in zip(kept, pinningRanges) {
            let preparedWords = suppressEchoForLines.contains(line)
                ? lines[line].words.filter { !$0.isBackingEcho }
                : lines[line].words
            let next = cursor + preparedWords.count
            let lineItems = Array(words[cursor..<next])
            cursor = next
            var leadItems: [AlignedWord] = []
            var echoWords: [RecognizedAudioWord] = []
            leadItems.reserveCapacity(lineItems.count)
            for (item, meta) in zip(lineItems, preparedWords) {
                if meta.isBackingEcho {
                    echoWords.append(item.word)
                } else {
                    leadItems.append(item)
                }
            }
            let evaluatedItems = leadItems.isEmpty ? lineItems : leadItems
            if let firstItem = evaluatedItems.first,
               firstItem.word.confidence < Self.lockConfidence,
               firstItem.internalBlankGap > Self.maxWeakBlankGap
                   || (firstItem.word.confidence < 0.02
                       && firstItem.word.duration > Self.maxUnconfidentBlankGap
                       && firstItem.internalBlankGap >= 0.45) {
                continue
            }
            let interiorItems = evaluatedItems.count >= 2 ? Array(evaluatedItems.dropFirst().dropLast()) : []
            guard !interiorItems.contains(where: {
                $0.word.confidence < Self.lockConfidence && $0.internalBlankGap > Self.maxUnconfidentBlankGap
            }) else { continue }
            if evaluatedItems.count >= 2,
               let lastItem = evaluatedItems.last,
               lastItem.word.confidence < Self.lockConfidence,
               lastItem.internalBlankGap > maxOffsetDeviation {
                continue
            }

            let evaluatedWords = evaluatedItems.map(\.word)
            guard !evaluatedWords.contains(where: { $0.duration > Self.maxWordSpan }),
                  !zip(evaluatedWords, evaluatedWords.dropFirst()).contains(where: { $1.startTime - $0.endTime > Self.maxWordSpan })
            else { continue }

            let (trimmedWords, trimmedPrefix) = Self.trimWeakLeadingGap(in: evaluatedWords) ?? ([], false)
            guard let first = trimmedWords.first, let last = trimmedWords.last else { continue }
            let end = last.startTime + last.duration
            let meanConfidence = trimmedWords.reduce(0) { $0 + $1.confidence } / Double(trimmedWords.count)
            // A CTC path can bridge silence without losing token confidence.
            guard meanConfidence >= 0.01,
                  end - first.startTime <= Self.maxLineSpan(wordCount: trimmedWords.count)
            else { continue }
            let squished = trimmedWords.count >= 4 && end - first.startTime + 1e-9 < Double(trimmedWords.count) * 0.16
            if squished, meanConfidence < Self.lockConfidence { continue }
            let pinned = runFrame(atTrackTime: first.startTime) <= range.lowerBound + 1
                || runFrame(atTrackTime: end) >= range.upperBound
            if pinned, meanConfidence < Self.onsetLockConfidence { continue }
            // A few high-confidence words can lift the mean of a coarse match made mostly of guesses.
            if isCoarseProbe, trimmedWords.count > 1,
               trimmedWords.lazy.filter({ $0.confidence >= 0.10 }).count <= trimmedWords.count / 2 { continue }

            let offset = first.startTime - lines[line].start
            let supportsLock = !trimmedPrefix
                && meanConfidence >= Self.onsetLockConfidence
                && Self.hasAcousticSupport(in: trimmedWords.map(\.confidence))
            // In a short line one strong word can lift the mean over a weak guess; neighbours must vouch for it.
            let isCarriedByOneWord = trimmedWords.count < 4
                && trimmedWords.contains { $0.confidence < Self.onsetLockConfidence }
            let neighborsVouch = !isCarriedByOneWord
                || (!offsets.isEmpty
                    && abs(offset - offsetEstimate(around: line, using: offsets).offset) <= maxOffsetDeviation)
            let isConfident = supportsLock && meanConfidence >= Self.lockConfidence && neighborsVouch
            if isConfident {
                offsets[line] = offset
            }
            let emittedWords = !echoWords.isEmpty && Self.hasReliableEchoWords(echoWords, after: end)
                ? trimmedWords + echoWords
                : trimmedWords
            candidates.append(Candidate(
                line: line,
                leadEnd: end,
                emittedWords: emittedWords,
                trimmedPrefix: trimmedPrefix,
                isWeakAfterTrim: trimmedPrefix && meanConfidence < Self.onsetLockConfidence,
                meanConfidence: meanConfidence,
                offset: offset,
                supportsLock: supportsLock,
                isConfident: isConfident
            ))
        }

        let provisionalOffsets = Dictionary(
            uniqueKeysWithValues: candidates
                .filter { !$0.trimmedPrefix }
                .map { ($0.line, $0.offset) }
        )
        var accepted = Alignment()
        for candidate in candidates {
            if candidate.isWeakAfterTrim {
                // Only anchors around the line can vouch for a weak line that lost its first word.
                guard offsets.count >= 4,
                      let local = Self.coherentNeighborOffset(
                          around: candidate.line, in: lines.indices, using: offsets, deviation: maxOffsetDeviation
                      )
                else { continue }
                // The rest of the line starts after the line itself, by about the missing word.
                guard (0...Self.maxStrayTrimOffsetDeviation).contains(candidate.offset - local) else { continue }
            } else if candidate.isConfident {
                accepted.confidentOffsets[candidate.line] = candidate.offset
            } else if offsets.count >= 2 {
                if offsets.count >= 4 || !candidate.supportsLock {
                    let estimate = offsetEstimate(around: candidate.line, using: offsets).offset
                    if candidate.trimmedPrefix {
                        if candidate.offset < estimate - maxOffsetDeviation { continue }
                    } else if abs(candidate.offset - estimate) > maxOffsetDeviation {
                        continue
                    }
                }
            } else if !isCoarseProbe, !candidate.trimmedPrefix {
                let others = provisionalOffsets.filter { $0.key != candidate.line }
                if let cluster = Self.coherentNeighborOffset(
                    around: candidate.line, in: lines.indices, using: others, deviation: maxOffsetDeviation
                ) {
                    if abs(candidate.offset - cluster) > maxOffsetDeviation { continue }
                } else if candidate.meanConfidence < Self.onsetLockConfidence,
                          abs(candidate.offset) > maxOffsetDeviation {
                    continue
                }
            }
            if candidate.supportsLock, !candidate.isConfident {
                accepted.nearlyConfident.insert(candidate.line)
            }
            accepted.words.append(contentsOf: candidate.emittedWords)
            // A stray-trimmed line must not tip which candidate alignment wins.
            if !candidate.isWeakAfterTrim { accepted.confidenceSum += candidate.meanConfidence }
            accepted.lineConfidences[candidate.line] = candidate.meanConfidence
            accepted.leadEnds[candidate.line] = candidate.leadEnd
        }
        return accepted
    }

    private static func trimWeakLeadingGap(in words: [RecognizedAudioWord]) -> ([RecognizedAudioWord], Bool)? {
        var weakBreaks: [Int] = []
        for idx in 0..<max(0, words.count - 1) {
            let gap = words[idx + 1].startTime - words[idx].endTime
            if gap > maxWeakBlankGap,
               min(words[idx].confidence, words[idx + 1].confidence) < onsetLockConfidence {
                weakBreaks.append(idx)
            }
        }
        guard let cut = weakBreaks.last else { return (words, false) }
        // Strong words on every side of the weak gaps place the line; the gaps are pauses in the singing.
        let bounds = [-1] + weakBreaks + [words.count - 1]
        let stretchesAreStrong = zip(bounds, bounds.dropFirst()).allSatisfy { low, high in
            let stretch = words[(low + 1)...high]
            return stretch.reduce(0) { $0 + $1.confidence } / Double(stretch.count) >= lockConfidence
        }
        if stretchesAreStrong { return (words, false) }
        let isHeldBack = words[...cut].allSatisfy { $0.confidence < onsetLockConfidence }
        // A weak last word that drifted past a gap is held from the word before it, at most one gap longer.
        if weakBreaks == [words.count - 2], words.count >= 3, !isHeldBack,
           let last = words.last, last.confidence < onsetLockConfidence {
            let start = words[cut].endTime
            let held = RecognizedAudioWord(
                text: last.text,
                startTime: start,
                duration: min(last.startTime + last.duration - start, last.duration + maxWeakBlankGap),
                confidence: last.confidence,
                sourceLineId: last.sourceLineId
            )
            return (Array(words.dropLast()) + [held], false)
        }
        guard isHeldBack else { return nil }
        let suffix = Array(words[(cut + 1)...])
        guard !suffix.isEmpty else { return nil }
        let suffixMean = suffix.reduce(0) { $0 + $1.confidence } / Double(suffix.count)
        // Line matching would take a later copy of the stray word as the line's start.
        let stray = LyricsAudioAligner.normalizeToken(words[0].text)
        let strayRepeats = suffix.contains { LyricsAudioAligner.tokensMatch(LyricsAudioAligner.normalizeToken($0.text), stray) }
        guard suffixMean >= onsetLockConfidence || (cut == 0 && !strayRepeats && suffixMean >= minStrayTrimConfidence)
        else { return nil }
        return (suffix, true)
    }

    private static func hasReliableEchoWords(_ echoWords: [RecognizedAudioWord], after leadEnd: Double) -> Bool {
        guard let first = echoWords.first, let last = echoWords.last else { return false }
        let echoMean = echoWords.reduce(0) { $0 + $1.confidence } / Double(echoWords.count)
        let span = last.startTime + last.duration - first.startTime
        guard echoMean >= 0.01,
              first.startTime - leadEnd <= maxWordSpan,
              span <= maxLineSpan(wordCount: echoWords.count),
              !echoWords.contains(where: { $0.duration > maxWordSpan }),
              !zip(echoWords, echoWords.dropFirst()).contains(where: { $1.startTime - $0.endTime > maxWordSpan })
        else { return false }
        return !(echoWords.count >= 3 && span < Double(echoWords.count) * 0.10)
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
    private let sourceVocabSize: Int
    /// The letters this model spells words with; its own vocabulary when it carries one.
    let alphabet: AlignerAlphabet
    let spikeAllowance: Double
    let onsetShift: Double
    /// For a model with its own vocabulary: the model token indices grouped behind each aligner token.
    private let tokenMap: [[Int]]?

    /// `url` is a compiled `.mlmodelc`. Returns nil when the model can't load or has an unexpected shape.
    /// The CPU path returns NaN for the MMS model; the Neural Engine path matches PyTorch.
    init?(compiledModelURL url: URL, computeUnits: MLComputeUnits = .cpuAndNeuralEngine) {
        let config = MLModelConfiguration()
        config.computeUnits = computeUnits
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
        sourceVocabSize = output[2].intValue
        // `MLModel.compileModel` writes no metadata.json, so the settings come from the loaded model.
        let metadata = model.modelDescription.metadata[.creatorDefinedKey] as? [String: String] ?? [:]
        let vocabularyJSON = metadata["bartune.vocab"]
        let separator = metadata["bartune.separator"]
        if let modelAlphabet = AlignerAlphabet.model(vocabularyJSON: vocabularyJSON, separator: separator) {
            alphabet = modelAlphabet
            tokenMap = Self.tokenMapping(vocabularyJSON: vocabularyJSON, separator: separator, alphabet: modelAlphabet)
            vocabSize = modelAlphabet.size
        } else {
            alphabet = .mms
            tokenMap = nil
            vocabSize = sourceVocabSize
        }
        spikeAllowance = metadata["bartune.spikeAllowance"].flatMap(Double.init) ?? 0
        onsetShift = metadata["bartune.onsetShift"].flatMap(Double.init) ?? 0
    }

    /// For a model with its own vocabulary (a JSON token → index object): the model tokens grouped behind
    /// each alphabet letter (blank + separator, and every token whose letter is that letter). A
    /// model-vocabulary alphabet takes each single-token letter as its own; the MMS alphabet folds
    /// tokens onto its letters instead.
    static func tokenMapping(
        vocabularyJSON: String?,
        separator: String?,
        alphabet: AlignerAlphabet = .mms
    ) -> [[Int]]? {
        guard let json = vocabularyJSON?.data(using: .utf8),
              let vocab = try? JSONDecoder().decode([String: Int].self, from: json),
              let blank = vocab["<blank>"]
        else { return nil }
        var map = [[Int]](repeating: [], count: alphabet.size)
        map[CTCForcedAlignment.blank].append(blank)
        if let separator, let separatorIndex = vocab[separator], separatorIndex != blank {
            map[CTCForcedAlignment.blank].append(separatorIndex)
        }
        for (token, id) in vocab where token != "<blank>" && token != separator {
            // A model-vocabulary alphabet takes each single-token letter as its own; the MMS
            // alphabet folds tokens onto its letters instead.
            let folded = alphabet.isModelVocabulary ? token : ForcedAlignmentText.foldedLatin(token)
            guard folded.count == 1, let letter = folded.first else { continue }
            let index = alphabet.isModelVocabulary ? alphabet.ids[letter] : ForcedAlignmentText.vocabulary[letter]
            guard let index else { continue }
            map[index].append(id)
        }
        for index in map.indices {
            map[index].sort()
        }
        return map
    }

    /// Re-expresses each frame in the aligner's letters; grouped model tokens combine by log-sum-exp.
    static func mappedToAlignerTokens(
        _ values: [Float], frameCount: Int, sourceWidth: Int, tokenMap: [[Int]]
    ) -> [Float] {
        let width = tokenMap.count
        var mapped = [Float](repeating: -50, count: frameCount * width)
        for frame in 0..<frameCount {
            let row = frame * sourceWidth
            let outRow = frame * width
            for (index, group) in tokenMap.enumerated() {
                switch group.count {
                case 0:
                    continue
                case 1:
                    mapped[outRow + index] = values[row + group[0]]
                default:
                    var high = values[row + group[0]]
                    for source in group.dropFirst() {
                        let value = values[row + source]
                        if value > high { high = value }
                    }
                    guard high > -.infinity else {
                        mapped[outRow + index] = -.infinity
                        continue
                    }
                    var sum: Float = 0
                    for source in group {
                        sum += exp(values[row + source] - high)
                    }
                    mapped[outRow + index] = high + log(sum)
                }
            }
        }
        return mapped
    }

    func logProbabilities(window: [Float]) throws -> [Float] {
        let values = try sourceLogProbabilities(window: window)
        guard let tokenMap else { return values }
        return Self.mappedToAlignerTokens(
            values, frameCount: frameCount, sourceWidth: sourceVocabSize, tokenMap: tokenMap
        )
    }

    private func sourceLogProbabilities(window: [Float]) throws -> [Float] {
        let vocabSize = sourceVocabSize
        try Task.checkCancellation()
        lock.lock()
        defer { lock.unlock() }
        Self.writeWindow(window, into: inputArray)
        guard let output = try model.prediction(from: inputProvider).featureValue(for: "logprobs")?.multiArrayValue,
              output.shape.count == 3,
              output.shape[1].intValue >= frameCount,
              output.shape[2].intValue >= vocabSize
        else {
            throw OutputError.invalidOutput
        }
        let values = Self.flattenedLogProbabilities(output, frameCount: frameCount, vocabSize: vocabSize)
        guard values.allSatisfy(\.isFinite) else {
            throw OutputError.invalidOutput
        }
        return values
    }

    /// Copies `window` into the model's `[1, samples]` input and zero-fills the rest.
    static func writeWindow(_ window: [Float], into input: MLMultiArray) {
        let sampleCount = input.shape[1].intValue
        // Use the accessor's strides: Core ML may switch the array to a new backing buffer with different strides.
        input.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, strides in
            for index in 0..<sampleCount {
                buffer[index * strides[1]] = index < window.count ? window[index] : 0
            }
        }
    }

    /// The first `frameCount` × `vocabSize` log-probs of a `[1, frames, vocab]` output, row-major.
    static func flattenedLogProbabilities(_ output: MLMultiArray, frameCount: Int, vocabSize: Int) -> [Float] {
        // Rows can be padded, so elements are read through the strides, not the flat subscript.
        let frameStride = output.strides[1].intValue, vocabStride = output.strides[2].intValue
        var values = [Float](repeating: 0, count: frameCount * vocabSize)
        // Raw bytes, not withUnsafeBufferPointer(ofType:): Float16's MLShapedArrayScalar conformance needs macOS 15.
        func copy<Scalar>(_: Scalar.Type, _ convert: (Scalar) -> Float) {
            output.withUnsafeBytes { raw in
                let base = raw.assumingMemoryBound(to: Scalar.self)
                for frame in 0..<frameCount {
                    for token in 0..<vocabSize {
                        values[frame * vocabSize + token] = convert(base[frame * frameStride + token * vocabStride])
                    }
                }
            }
        }
        switch output.dataType {
        case .float32 where vocabStride == 1:
            output.withUnsafeBufferPointer(ofType: Float.self) { source in
                guard let base = source.baseAddress else { return }
                values.withUnsafeMutableBufferPointer { dst in
                    guard let dstBase = dst.baseAddress else { return }
                    if frameStride == vocabSize {
                        dstBase.update(from: base, count: frameCount * vocabSize)
                    } else {
                        for frame in 0..<frameCount {
                            dstBase.advanced(by: frame * vocabSize).update(from: base.advanced(by: frame * frameStride), count: vocabSize)
                        }
                    }
                }
            }
        case .float32:
            copy(Float.self) { $0 }
        #if arch(arm64)
        // Float16 is unavailable on Intel macOS; x86_64 builds take the default path.
        case .float16:
            var converted = false
            if vocabStride == 1, frameStride >= vocabSize {
                let err = output.withUnsafeBytes { source -> vImage_Error in
                    guard let srcBase = source.baseAddress else { return kvImageNullPointerArgument }
                    return values.withUnsafeMutableBufferPointer { dst -> vImage_Error in
                        guard let dstBase = dst.baseAddress else { return kvImageNullPointerArgument }
                        // vImage only reads the source; its buffer type takes a mutable pointer.
                        var srcBuffer = vImage_Buffer(
                            data: UnsafeMutableRawPointer(mutating: srcBase),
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

/// The downloadable alignment models trained on sung lyrics; either or both can be installed, and the user picks one.
enum AlignerModelVariant: String, CaseIterable, Identifiable, Sendable {
    case neuralEngine
    case gpu

    static let preferenceKey = "bartune.alignmentModel"
    static let displayName = "BarTune Music Aligner"
    static let credit = "Based on w2v-BERT 2.0 music lyrics CTC by mrfakename (MIT), fine-tuned from Meta's w2v-BERT 2.0 (MIT)."
    static let noticeFileName = "BarTune-Music-Aligner-NOTICE.txt"
    /// Installed beside the models: the MIT license asks that its notice travel with every copy.
    static let notice = """
    BarTune Music Aligner is a Core ML conversion of "w2v-bert-2.0-music-lyrics-ctc" by mrfakename
    (https://huggingface.co/mrfakename/w2v-bert-2.0-music-lyrics-ctc), fine-tuned from mrfakename's
    "w2v-bert-2.0-music", which is fine-tuned from Meta's "w2v-bert-2.0" (https://huggingface.co/facebook/w2v-bert-2.0).
    Both model cards declare the MIT License and state no copyright line. BarTune converted the weights to 8-bit,
    rewrote the attention's relative-position step for the Neural Engine, and calibrated its timing; it did not
    retrain the model.

    MIT License

    Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated
    documentation files (the "Software"), to deal in the Software without restriction, including without limitation
    the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and
    to permit persons to whom the Software is furnished to do so, subject to the following conditions:

    The above copyright notice and this permission notice shall be included in all copies or substantial portions of
    the Software.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO
    THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
    AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF
    CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS
    IN THE SOFTWARE.
    """
    /// Published as a pre-release so the app updater never treats it as an app release.
    private static let releaseURLString = "https://github.com/TrigrD3/bartune/releases/download/lyrics-aligner-model-2/"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .neuralEngine: "Neural Engine"
        case .gpu: "GPU"
        }
    }

    var summary: String {
        switch self {
        case .neuralEngine: "Uses less memory and power."
        case .gpu: "Slightly more accurate and faster, but uses more memory and power."
        }
    }

    private var fileStem: String {
        switch self {
        case .neuralEngine: "LyricsAligner-NeuralEngine"
        case .gpu: "LyricsAligner-GPU"
        }
    }

    var packageName: String { fileStem + ".mlpackage" }
    var compiledName: String { fileStem + ".mlmodelc" }

    /// Each model was converted for one processor; the Neural Engine runs the GPU model's attention 6x slower.
    var computeUnits: MLComputeUnits {
        switch self {
        case .neuralEngine: .cpuAndNeuralEngine
        case .gpu: .cpuAndGPU
        }
    }
    var downloadURLString: String { Self.releaseURLString + packageName + ".zip" }

    var downloadSHA256: String {
        switch self {
        case .neuralEngine: "538bbb92e495d37193bc5c725997c45e0deaecb7659875ae0b8900ca205d7791"
        case .gpu: "1f2670641f75f4049b082730c526fb8740a0210d073310657bd36872e39cf7ad"
        }
    }

    var downloadSizeDescription: String {
        switch self {
        case .neuralEngine: "519 MB"
        case .gpu: "519 MB"
        }
    }

    /// The model the user chose, the Neural Engine one unless they picked another.
    static func preferred(in userDefaults: UserDefaults = .standard) -> AlignerModelVariant {
        userDefaults.string(forKey: preferenceKey).flatMap(Self.init(rawValue:)) ?? .neuralEngine
    }
}

/// Where the Core ML alignment model lives, and how a sync session loads it. `packageName`/`compiledName` are the
/// legacy MMS model, which keeps working until a model from `AlignerModelVariant` is installed.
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

    static let legacySizeDescription = "274 MB"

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

    static func download(_ variant: AlignerModelVariant, into directory: URL = directory) async throws {
        guard let url = URL(string: variant.downloadURLString) else { throw InstallError.invalidURL }
        let (archive, response) = try await URLSession.shared.download(from: url)
        defer { try? FileManager.default.removeItem(at: archive) }
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw InstallError.httpStatus(http.statusCode)
        }
        try await Task.detached(priority: .utility) {
            try install(
                archive: archive,
                expectedSHA256: variant.downloadSHA256,
                into: directory,
                packageName: variant.packageName,
                compiledName: variant.compiledName,
                compile: compileModel
            )
            try writeMusicAlignerNotice(in: directory)
        }.value
    }

    static func writeMusicAlignerNotice(in directory: URL) throws {
        try Data(AlignerModelVariant.notice.utf8).write(to: directory.appendingPathComponent(AlignerModelVariant.noticeFileName))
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
            if compiledName == Self.compiledName || AlignerModelVariant.allCases.contains(where: { $0.compiledName == compiledName }) {
                releaseCachedModel()
            }
            onInstalled?()
        }
    }

    static func isLegacyInstalled(in directory: URL = directory) -> Bool {
        let fileManager = FileManager.default
        return fileManager.fileExists(atPath: directory.appendingPathComponent(compiledName).path)
            || fileManager.fileExists(atPath: directory.appendingPathComponent(packageName).path)
    }

    static func isInstalled(_ variant: AlignerModelVariant, in directory: URL = directory) -> Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent(variant.compiledName).path)
    }

    /// The installed variant a sync session uses: the preferred one, else the other; nil when only the legacy model
    /// (or none) is installed.
    static func activeVariant(preferring preferred: AlignerModelVariant, in directory: URL = directory) -> AlignerModelVariant? {
        ([preferred] + AlignerModelVariant.allCases.filter { $0 != preferred }).first { isInstalled($0, in: directory) }
    }

    static let legacyModelID = "mms"

    /// Names the model `launch` loads, as saved with each audio sync: the active variant's raw value, else
    /// `legacyModelID`; nil when no model is installed.
    static func activeModelID(preferring preferred: AlignerModelVariant = .preferred(), in directory: URL = directory) -> String? {
        activeVariant(preferring: preferred, in: directory)?.rawValue ?? (isLegacyInstalled(in: directory) ? legacyModelID : nil)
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

    /// Removes the variant, and the model notice with the last one.
    static func remove(_ variant: AlignerModelVariant, from directory: URL = directory, fileManager: FileManager = .default) throws {
        let isLast = AlignerModelVariant.allCases.allSatisfy { $0 == variant || !isInstalled($0, in: directory) }
        try removeArtifacts(
            names: [variant.packageName, variant.compiledName] + (isLast ? [AlignerModelVariant.noticeFileName] : []),
            from: directory,
            fileManager: fileManager,
            lock: modelFilesLock,
            onRemoved: releaseCachedModel
        )
    }

    static func removeLegacy(from directory: URL = directory, fileManager: FileManager = .default) throws {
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

    /// Returns an aligner for `lines` on the installed variant `activeVariant` picks, else the legacy model (compiling
    /// its `.mlpackage` once and removing it), reusing the loaded `CoreMLAcousticModel` across tracks until released;
    /// nil when no model is installed or it fails to load.
    static func launch(
        lines: [LyricLine],
        anchors: [Int: ClosedRange<Double>] = [:],
        priorLines: [Int: LyricLine] = [:],
        directory: URL = directory,
        preferring preferred: AlignerModelVariant = .preferred()
    ) async -> AudioChunkTranscribing? {
        #if arch(arm64)
            return await Task.detached(priority: .utility) {
                modelFilesLock.withLock {
                    let fileManager = FileManager.default
                    let variant = activeVariant(preferring: preferred, in: directory)
                    guard let compiled = variant.map({ directory.appendingPathComponent($0.compiledName) })
                        ?? prepareCompiledModel(in: directory, fileManager: fileManager)
                    else { return nil }
                    let modDate = (try? fileManager.attributesOfItem(atPath: compiled.path))?[.modificationDate] as? Date
                    return sharedModelCache.load(compiledURL: compiled, modificationDate: modDate) {
                        CoreMLAcousticModel(compiledModelURL: $0, computeUnits: variant?.computeUnits ?? .cpuAndNeuralEngine)
                    }.map { LyricsForcedAligner(lines: lines, model: $0, anchors: anchors, priorLines: priorLines) }
                }
            }.value
        #else
            return nil
        #endif
    }
}
