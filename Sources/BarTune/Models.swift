import Foundation

extension NSRegularExpression {
    static func literal(pattern: String, options: Options = []) -> NSRegularExpression {
        do {
            return try NSRegularExpression(pattern: pattern, options: options)
        } catch {
            fatalError("Invalid regular expression literal \(pattern): \(error)")
        }
    }
}

struct TrackInfo: Equatable {
    let id: String
    let title: String
    let artist: String
    let album: String
    let duration: Double
    let artworkURL: String?
    let sourceBundleId: String?

    init(
        id: String,
        title: String,
        artist: String,
        album: String,
        duration: Double,
        artworkURL: String?,
        sourceBundleId: String? = nil
    ) {
        self.id = id
        self.title = title
        self.artist = artist
        self.album = album
        self.duration = duration
        self.artworkURL = artworkURL
        self.sourceBundleId = sourceBundleId
    }
}

enum VocalRole: String, Codable, Equatable, Sendable {
    case lead
    case backing
}

struct WordTimestamp: Equatable, Codable {
    let timestamp: Double
    let duration: Double?
    let text: String
    let vocalRole: VocalRole?

    var effectiveVocalRole: VocalRole { vocalRole ?? .lead }

    init(timestamp: Double, duration: Double? = nil, text: String, vocalRole: VocalRole? = nil) {
        self.timestamp = timestamp
        self.duration = duration
        self.text = text
        self.vocalRole = vocalRole
    }
}

struct LyricLine: Identifiable, Equatable, Codable {
    let id: Int
    let timestamp: Double
    let duration: Double?
    let text: String
    let words: [WordTimestamp]
    let vocalRole: VocalRole?
    let parentLineId: Int?
    let timingCorroborated: Bool

    var effectiveVocalRole: VocalRole { vocalRole ?? .lead }
    var isBackingVocal: Bool { vocalRole == .backing }

    init(
        id: Int,
        timestamp: Double,
        duration: Double? = nil,
        text: String,
        words: [WordTimestamp] = [],
        vocalRole: VocalRole? = nil,
        parentLineId: Int? = nil,
        timingCorroborated: Bool = false
    ) {
        self.id = id
        self.timestamp = timestamp
        self.duration = duration
        self.text = text
        self.words = words
        self.vocalRole = vocalRole
        self.parentLineId = parentLineId
        self.timingCorroborated = timingCorroborated
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            id: container.decode(Int.self, forKey: .id),
            timestamp: container.decode(Double.self, forKey: .timestamp),
            duration: container.decodeIfPresent(Double.self, forKey: .duration),
            text: container.decode(String.self, forKey: .text),
            words: container.decode([WordTimestamp].self, forKey: .words),
            vocalRole: container.decodeIfPresent(VocalRole.self, forKey: .vocalRole),
            parentLineId: container.decodeIfPresent(Int.self, forKey: .parentLineId),
            timingCorroborated: container.decodeIfPresent(Bool.self, forKey: .timingCorroborated) ?? false
        )
    }
}

enum VocalRoleClassifier {
    private static let structuralTagRegex = NSRegularExpression.literal(
        pattern: #"^(?:[x×]\s*\d+|\d+\s*[x×]|(?:pre-?|post-?)?(?:chorus|verse|bridge|intro|outro|hook|refrain|interlude|instrumental|solo|break|repeat)(?:\s*\d+)?)$"#,
        options: .caseInsensitive
    )

    private static let creditLineRegex = NSRegularExpression.literal(
        pattern: #"^(?:作词|作曲|编曲|制作人|Lyrics\s+by|Composed\s+by|Arranged\s+by)\s*[:：]"#,
        options: .caseInsensitive
    )

    static func isIntroCreditLine(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let ns = trimmed as NSString
        return creditLineRegex.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)) != nil
    }

    private static let roleCreditWords: Set<String> = [
        "acoustic", "additional", "arrange", "arranged", "arrangement", "arrangements",
        "backing", "bass", "by", "cello", "chorus", "choir", "co", "composed", "composer",
        "conductor", "drum", "drums", "electric", "engineer", "engineering", "executive",
        "flute", "guitar", "guitars", "harp", "harmony", "harmonies", "keyboard", "keyboards",
        "lead", "lyrics", "mastered", "mastering", "mixing", "organ", "percussion", "piano",
        "producer", "produced", "production", "programming", "recorded", "recording",
        "sax", "saxophone", "saxophones", "string", "strings", "synth", "synths",
        "synthesizer", "synthesizers", "trumpet", "trombone", "viola", "violin", "violins",
        "vocal", "vocals", "vocalist", "vocalists", "written",
    ]

    private static let roleListSeparators = [",", "&", "/", "+", "、", "，", ";", "；"]

    private static func roleListTokenCount(_ text: String) -> Int {
        text.split(whereSeparator: { character in
            let asString = String(character)
            return character.isWhitespace || roleListSeparators.contains(asString)
                || String(character).lowercased() == "and"
        }).count
    }

    private static func isRoleWordList(_ text: String) -> Bool {
        var sawRoleWord = false
        for rawToken in text.split(whereSeparator: { character in
            let asString = String(character)
            return character.isWhitespace || roleListSeparators.contains(asString)
                || String(character).lowercased() == "and"
        }) {
            for part in rawToken.split(separator: "-") {
                let word = part.lowercased()
                if Int(word) != nil { continue }
                guard roleCreditWords.contains(word) else { return false }
                sawRoleWord = true
            }
        }
        return sawRoleWord
    }

    static func isRoleCreditLine(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if isIntroCreditLine(trimmed) { return true }
        guard let roleEnd = trimmed.firstRange(of: " : ") ?? trimmed.firstRange(of: " ： ") else { return false }
        return isRoleWordList(String(trimmed[..<roleEnd.lowerBound]))
    }

    private static func isBareRoleWordList(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return roleListTokenCount(trimmed) >= 2 && isRoleWordList(trimmed)
    }

    static let untimedLastLineLength = 4.5

    static func withoutTrailingCredits(_ lines: [LyricLine]) -> [LyricLine] {
        var end = lines.count
        var droppedCredit = false
        while end > 0 {
            let text = lines[end - 1].text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty {
                end -= 1
                continue
            }
            if isRoleCreditLine(text) {
                end -= 1
                droppedCredit = true
                continue
            }
            if isBareRoleWordList(text), end >= 2, isRoleCreditLine(lines[end - 2].text) {
                end -= 1
                droppedCredit = true
                continue
            }
            break
        }
        guard droppedCredit, end > 0 else { return lines }
        let lastSung = lines[end - 1]
        let lastWord = lastSung.words.last
        let firstDropped = lines[end].timestamp
        let knownEnd = lastSung.duration.map { lastSung.timestamp + $0 }
            ?? lastWord.flatMap { word in word.duration.map { word.timestamp + $0 } }
        let lastStart = lastWord?.timestamp ?? lastSung.timestamp
        let endMarker = LyricLine(
            id: end,
            timestamp: knownEnd.map { max(firstDropped, $0) }
                ?? min(firstDropped, lastStart + untimedLastLineLength),
            text: ""
        )
        return Array(lines[..<end]) + [endMarker]
    }

    static func isStructuralTag(_ innerText: String) -> Bool {
        let trimmed = innerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let ns = trimmed as NSString
        return structuralTagRegex.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)) != nil
    }

    private static func isKanji(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x4E00...0x9FFF, 0x3400...0x4DBF, 0xF900...0xFAFF:
            return true
        default:
            return false
        }
    }

    private static func isKanaOnly(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            let isKana = (0x3040...0x309F).contains(v)
                || (0x30A0...0x30FF).contains(v)
                || v == 0x30FC
                || v == 0x30FB
                || CharacterSet.whitespaces.contains(scalar)
            if !isKana { return false }
        }
        return true
    }

    static func isWholeLineParenthetical(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        var depth = 0
        var groupStart: String.Index?
        var hasNonStructuralGroup = false

        for idx in trimmed.indices {
            let ch = trimmed[idx]
            if ch == "(" || ch == "（" {
                if depth == 0 {
                    groupStart = trimmed.index(after: idx)
                }
                depth += 1
            } else if ch == ")" || ch == "）" {
                depth -= 1
                if depth < 0 { return false }
                if depth == 0, let start = groupStart {
                    let inner = String(trimmed[start..<idx])
                    if !isStructuralTag(inner) {
                        hasNonStructuralGroup = true
                    }
                    groupStart = nil
                }
            } else if depth == 0 {
                if !ch.isWhitespace {
                    return false
                }
            }
        }

        return depth == 0 && hasNonStructuralGroup
    }

    private static func explicitEnd(of line: LyricLine) -> Double? {
        if let duration = line.duration {
            return line.timestamp + duration
        }
        if let lastWord = line.words.last, let wordDur = lastWord.duration {
            return lastWord.timestamp + wordDur
        }
        return nil
    }

    static func classifyLines(_ lines: [LyricLine]) -> [LyricLine] {
        var result: [LyricLine] = []
        result.reserveCapacity(lines.count)
        var lastLead: (line: LyricLine, end: Double?)?

        func isBackingLine(_ line: LyricLine, against lead: (line: LyricLine, end: Double?)?) -> Bool {
            if isWholeLineParenthetical(line.text) {
                return true
            }
            guard let lead, let leadEnd = lead.end, leadEnd - line.timestamp >= 0.15 else {
                return false
            }
            let isShorter = line.text.trimmingCharacters(in: .whitespacesAndNewlines).count
                < lead.line.text.trimmingCharacters(in: .whitespacesAndNewlines).count
            guard isShorter else { return false }
            if let lineEnd = explicitEnd(of: line) {
                return lineEnd <= leadEnd + 0.35
                    || (min(leadEnd, lineEnd) - line.timestamp) / max(0.2, lineEnd - line.timestamp) >= 0.5
            }
            return true
        }

        func emit(_ line: LyricLine, role: VocalRole) -> LyricLine {
            LyricLine(
                id: line.id,
                timestamp: line.timestamp,
                duration: line.duration,
                text: line.text,
                words: line.words,
                vocalRole: role,
                parentLineId: line.parentLineId
            )
        }

        var index = 0
        while index < lines.count {
            let groupStart = lines[index].timestamp
            var groupEnd = index + 1
            while groupEnd < lines.count, abs(lines[groupEnd].timestamp - groupStart) <= 0.01 {
                groupEnd += 1
            }

            if groupEnd - index == 1 {
                let line = lines[index]
                if let existingRole = line.vocalRole {
                    result.append(line)
                    if existingRole == .lead {
                        lastLead = (line, explicitEnd(of: line))
                    }
                } else if isBackingLine(line, against: lastLead) {
                    result.append(emit(line, role: .backing))
                } else {
                    let leadLine = emit(line, role: .lead)
                    result.append(leadLine)
                    lastLead = (leadLine, explicitEnd(of: leadLine))
                }
                index = groupEnd
                continue
            }

            let group = Array(lines[index..<groupEnd])
            var groupLead: (line: LyricLine, end: Double?)?

            let explicitLeads = group.filter { $0.vocalRole == .lead }
            if let primaryExplicit = explicitLeads.max(by: {
                let lhsLen = $0.text.trimmingCharacters(in: .whitespacesAndNewlines).count
                let rhsLen = $1.text.trimmingCharacters(in: .whitespacesAndNewlines).count
                if lhsLen != rhsLen { return lhsLen < rhsLen }
                return (explicitEnd(of: $0) ?? $0.timestamp) < (explicitEnd(of: $1) ?? $1.timestamp)
            }) {
                groupLead = (primaryExplicit, explicitEnd(of: primaryExplicit))
            } else {
                let candidates = group.filter { $0.vocalRole == nil && !isWholeLineParenthetical($0.text) }
                if candidates.count == 1, let single = candidates.first {
                    groupLead = (single, explicitEnd(of: single))
                } else if candidates.count > 1 {
                    let sorted = candidates.sorted {
                        let lhsLen = $0.text.trimmingCharacters(in: .whitespacesAndNewlines).count
                        let rhsLen = $1.text.trimmingCharacters(in: .whitespacesAndNewlines).count
                        if lhsLen != rhsLen { return lhsLen > rhsLen }
                        return (explicitEnd(of: $0) ?? -Double.infinity) > (explicitEnd(of: $1) ?? -Double.infinity)
                    }
                    let firstLen = sorted[0].text.trimmingCharacters(in: .whitespacesAndNewlines).count
                    let secondLen = sorted[1].text.trimmingCharacters(in: .whitespacesAndNewlines).count
                    let firstEnd = explicitEnd(of: sorted[0])
                    let secondEnd = explicitEnd(of: sorted[1])
                    let isClearWinner = firstLen > secondLen
                        || (firstEnd != nil && secondEnd != nil && (firstEnd ?? 0) > (secondEnd ?? 0) + 0.01)
                    if isClearWinner {
                        groupLead = (sorted[0], firstEnd)
                    }
                }
            }

            var groupLeads: [LyricLine] = []
            for line in group {
                if let existingRole = line.vocalRole {
                    result.append(line)
                    if existingRole == .lead {
                        groupLeads.append(line)
                    }
                    continue
                }
                if isWholeLineParenthetical(line.text) {
                    result.append(emit(line, role: .backing))
                    continue
                }
                if let groupLead, groupLead.line.id == line.id {
                    if isBackingLine(line, against: lastLead) {
                        result.append(emit(line, role: .backing))
                    } else {
                        let leadLine = emit(line, role: .lead)
                        result.append(leadLine)
                        groupLeads.append(leadLine)
                    }
                    continue
                }
                let anchor = groupLead ?? lastLead
                if isBackingLine(line, against: anchor) {
                    result.append(emit(line, role: .backing))
                } else {
                    let leadLine = emit(line, role: .lead)
                    result.append(leadLine)
                    groupLeads.append(leadLine)
                }
            }
            if let deterministicLead = groupLeads.max(by: {
                let lhsEnd = explicitEnd(of: $0) ?? $0.timestamp
                let rhsEnd = explicitEnd(of: $1) ?? $1.timestamp
                if abs(lhsEnd - rhsEnd) > 0.001 { return lhsEnd < rhsEnd }
                let lhsLen = $0.text.trimmingCharacters(in: .whitespacesAndNewlines).count
                let rhsLen = $1.text.trimmingCharacters(in: .whitespacesAndNewlines).count
                if lhsLen != rhsLen { return lhsLen < rhsLen }
                return $0.id > $1.id
            }) {
                lastLead = (deterministicLead, explicitEnd(of: deterministicLead))
            }
            index = groupEnd
        }

        return result
    }

    private static func collapseInlineWhitespace(_ value: String) -> String {
        var result = ""
        result.reserveCapacity(value.count)
        var inSpace = false
        for ch in value {
            if ch.isWhitespace {
                if !inSpace {
                    result.append(" ")
                    inSpace = true
                }
            } else {
                result.append(ch)
                inSpace = false
            }
        }
        return result
    }

    static func splitInlineBacking(
        from line: LyricLine,
        nextTimestamp: Double
    ) -> (lead: LyricLine, backing: [LyricLine])? {
        guard !line.isBackingVocal, !isWholeLineParenthetical(line.text) else { return nil }

        let text = line.text
        var spans: [(outerStart: String.Index, outerEnd: String.Index, inner: String)] = []
        var depth = 0
        var openIdx: String.Index?

        for idx in text.indices {
            let ch = text[idx]
            if ch == "(" || ch == "（" {
                if depth == 0 {
                    openIdx = idx
                }
                depth += 1
            } else if ch == ")" || ch == "）" {
                guard depth > 0 else { return nil }
                depth -= 1
                if depth == 0, let start = openIdx {
                    let innerStart = text.index(after: start)
                    let outerEnd = text.index(after: idx)
                    let inner = String(text[innerStart..<idx]).trimmingCharacters(in: .whitespacesAndNewlines)
                    openIdx = nil

                    if inner.isEmpty || isStructuralTag(inner) {
                        continue
                    }

                    if start > text.startIndex {
                        let prevChar = text[text.index(before: start)]
                        if let prevScalar = prevChar.unicodeScalars.last,
                           prevChar.unicodeScalars.count == 1,
                           isKanji(prevScalar),
                           isKanaOnly(inner) {
                            continue
                        }
                    }

                    spans.append((outerStart: start, outerEnd: outerEnd, inner: inner))
                }
            }
        }

        guard depth == 0, !spans.isEmpty else { return nil }

        var leadParts: [String] = []
        var cursor = text.startIndex
        for span in spans {
            if cursor < span.outerStart {
                leadParts.append(String(text[cursor..<span.outerStart]))
            }
            cursor = span.outerEnd
        }
        if cursor < text.endIndex {
            leadParts.append(String(text[cursor..<text.endIndex]))
        }

        let leadText = leadParts
            .joined()
            .components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !leadText.isEmpty else { return nil }

        let lineEnd = line.duration.map { line.timestamp + $0 } ?? max(line.timestamp + 0.2, nextTimestamp)
        let lineDuration = max(0.2, lineEnd - line.timestamp)
        let totalChars = max(1, text.count)

        let wordsCoverText = !line.words.isEmpty && line.words.map(\.text).joined() == text
        var wordCharRanges: [(word: WordTimestamp, startOffset: Int, endOffset: Int)] = []
        if wordsCoverText {
            var offset = 0
            for word in line.words {
                let len = word.text.count
                wordCharRanges.append((word: word, startOffset: offset, endOffset: offset + len))
                offset += len
            }
        }

        func charOffset(of index: String.Index) -> Int {
            text.distance(from: text.startIndex, to: index)
        }

        var backingLines: [LyricLine] = []
        backingLines.reserveCapacity(spans.count)

        for (spanIdx, span) in spans.enumerated() {
            let spanStartOffset = charOffset(of: span.outerStart)
            let spanEndOffset = charOffset(of: span.outerEnd)
            let innerStartOffset = spanStartOffset + 1
            let innerEndOffset = max(innerStartOffset, spanEndOffset - 1)
            let backingId = -((line.id + 1) * 100 + spanIdx + 1)

            if wordsCoverText {
                var backingWords: [WordTimestamp] = []
                var hasCollapsedSourceWord = false
                var rawLastEnd: Double?
                for (wIdx, entry) in wordCharRanges.enumerated() {
                    let overlapStart = max(innerStartOffset, entry.startOffset)
                    let overlapEnd = min(innerEndOffset, entry.endOffset)
                    guard overlapStart < overlapEnd else { continue }

                    if let explicitDur = entry.word.duration, explicitDur <= 0.001 {
                        hasCollapsedSourceWord = true
                    }

                    let wStart = entry.word.timestamp
                    let wFallbackEnd = (wIdx + 1 < wordCharRanges.count) ? wordCharRanges[wIdx + 1].word.timestamp : lineEnd
                    let rawWordEnd = entry.word.duration.map { wStart + $0 } ?? max(wStart + 0.03, wFallbackEnd)
                    let wEnd = max(wStart + 0.03, rawWordEnd)
                    let wDur = max(0.03, wEnd - wStart)
                    let wLen = max(1, entry.endOffset - entry.startOffset)

                    if overlapStart == entry.startOffset && overlapEnd == entry.endOffset {
                        if !entry.word.text.trimmingCharacters(in: .whitespaces).isEmpty {
                            backingWords.append(WordTimestamp(
                                timestamp: entry.word.timestamp,
                                duration: entry.word.duration,
                                text: entry.word.text,
                                vocalRole: .backing
                            ))
                            rawLastEnd = max(rawLastEnd ?? rawWordEnd, rawWordEnd)
                        }
                    } else {
                        let startFrac = Double(overlapStart - entry.startOffset) / Double(wLen)
                        let endFrac = Double(overlapEnd - entry.startOffset) / Double(wLen)
                        let subStart = wStart + wDur * startFrac
                        let subDur = max(0.03, wDur * (endFrac - startFrac))
                        let rawSubEnd = wStart + max(0.0, rawWordEnd - wStart) * endFrac
                        let sIdx = entry.word.text.index(entry.word.text.startIndex, offsetBy: overlapStart - entry.startOffset)
                        let eIdx = entry.word.text.index(entry.word.text.startIndex, offsetBy: overlapEnd - entry.startOffset)
                        let subText = String(entry.word.text[sIdx..<eIdx])
                        if !subText.trimmingCharacters(in: .whitespaces).isEmpty {
                            backingWords.append(WordTimestamp(
                                timestamp: subStart,
                                duration: subDur,
                                text: subText,
                                vocalRole: .backing
                            ))
                            rawLastEnd = max(rawLastEnd ?? rawSubEnd, rawSubEnd)
                        }
                    }
                }

                let fracStart = Double(spanStartOffset) / Double(totalChars)
                let fracEnd = Double(spanEndOffset) / Double(totalChars)
                let proportionalDur = max(0.2, lineDuration * (fracEnd - fracStart))
                if !hasCollapsedSourceWord,
                   let firstWord = backingWords.first,
                   let lastWord = backingWords.last {
                    let rawSpan = (rawLastEnd ?? lastWord.timestamp) - firstWord.timestamp
                    let minAcceptableSpan = backingWords.count > 1
                        ? max(0.08, proportionalDur * 0.4)
                        : 0.08
                    if rawSpan >= minAcceptableSpan || lineDuration < 0.4 {
                        let lastWordEnd = lastWord.duration.map { lastWord.timestamp + $0 } ?? (lastWord.timestamp + 0.2)
                        let clampedEnd = min(lineEnd, max(firstWord.timestamp + 0.05, lastWordEnd))
                        let bDur = min(max(0.2, lastWordEnd - firstWord.timestamp), max(0.05, clampedEnd - firstWord.timestamp))
                        backingLines.append(LyricLine(
                            id: backingId,
                            timestamp: firstWord.timestamp,
                            duration: bDur,
                            text: span.inner,
                            words: backingWords,
                            vocalRole: .backing,
                            parentLineId: line.id
                        ))
                        continue
                    }
                }
            }

            let fracStart = Double(spanStartOffset) / Double(totalChars)
            let fracEnd = Double(spanEndOffset) / Double(totalChars)
            let bStart = line.timestamp + lineDuration * fracStart
            let bDur = max(0.2, lineDuration * (fracEnd - fracStart))
            backingLines.append(LyricLine(
                id: backingId,
                timestamp: bStart,
                duration: bDur,
                text: span.inner,
                words: [],
                vocalRole: .backing,
                parentLineId: line.id
            ))
        }

        let leadWords: [WordTimestamp]
        if wordsCoverText {
            let spanOffsets = spans.map { (start: charOffset(of: $0.outerStart), end: charOffset(of: $0.outerEnd)) }
            var kept: [WordTimestamp] = []
            var pendingSpace = false

            for (wIdx, entry) in wordCharRanges.enumerated() {
                let wStart = entry.word.timestamp
                let wFallbackEnd = (wIdx + 1 < wordCharRanges.count) ? wordCharRanges[wIdx + 1].word.timestamp : lineEnd
                let wEnd = entry.word.duration.map { wStart + $0 } ?? max(wStart + 0.03, wFallbackEnd)
                let wDur = max(0.03, wEnd - wStart)
                let wLen = max(1, entry.endOffset - entry.startOffset)

                var remainingRanges: [(start: Int, end: Int)] = []
                var pos = entry.startOffset
                for sp in spanOffsets {
                    if sp.end <= pos || sp.start >= entry.endOffset { continue }
                    if pos < sp.start {
                        remainingRanges.append((pos, sp.start))
                    }
                    pos = max(pos, sp.end)
                }
                if pos < entry.endOffset {
                    remainingRanges.append((pos, entry.endOffset))
                }

                let isUnmodified = remainingRanges.count == 1
                    && remainingRanges[0].start == entry.startOffset
                    && remainingRanges[0].end == entry.endOffset

                for range in remainingRanges {
                    let sIdx = entry.word.text.index(entry.word.text.startIndex, offsetBy: range.start - entry.startOffset)
                    let eIdx = entry.word.text.index(entry.word.text.startIndex, offsetBy: range.end - entry.startOffset)
                    let rawSlice = String(entry.word.text[sIdx..<eIdx])
                    let collapsed = collapseInlineWhitespace(rawSlice)
                    if collapsed.trimmingCharacters(in: .whitespaces).isEmpty {
                        if !collapsed.isEmpty, !kept.isEmpty, kept.last?.text.last?.isWhitespace != true {
                            pendingSpace = true
                        }
                        continue
                    }

                    var piece = collapsed
                    let prevEndedWithSpace = kept.last?.text.last?.isWhitespace == true
                    if kept.isEmpty || prevEndedWithSpace {
                        while piece.first?.isWhitespace == true {
                            piece.removeFirst()
                        }
                        pendingSpace = false
                    } else if pendingSpace {
                        if piece.first?.isWhitespace != true {
                            piece = " " + piece
                        }
                        pendingSpace = false
                    }

                    guard !piece.isEmpty else { continue }
                    let ts: Double
                    let dur: Double?
                    if isUnmodified {
                        ts = entry.word.timestamp
                        dur = entry.word.duration
                    } else {
                        let startFrac = Double(range.start - entry.startOffset) / Double(wLen)
                        let endFrac = Double(range.end - entry.startOffset) / Double(wLen)
                        ts = wStart + wDur * startFrac
                        dur = max(0.03, wDur * (endFrac - startFrac))
                    }
                    kept.append(WordTimestamp(
                        timestamp: ts,
                        duration: dur,
                        text: piece,
                        vocalRole: .lead
                    ))
                }
            }
            leadWords = kept
        } else {
            leadWords = []
        }

        let leadLine = LyricLine(
            id: line.id,
            timestamp: line.timestamp,
            duration: line.duration,
            text: leadText,
            words: leadWords,
            vocalRole: .lead,
            parentLineId: line.parentLineId
        )
        return (lead: leadLine, backing: backingLines)
    }
}

enum LRCParser {
    private static let lineTagRegex = NSRegularExpression.literal(
        pattern: #"\[(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?\]"#
    )
    private static let wordTagRegex = NSRegularExpression.literal(
        pattern: #"<(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?>"#
    )
    private static let offsetTagRegex = NSRegularExpression.literal(
        pattern: #"^\[offset:\s*([+-]?\d+)\s*\]$"#,
        options: .caseInsensitive
    )

    static func parse(_ lrc: String) -> [LyricLine] {
        var entries: [(Double, String, [WordTimestamp])] = []
        var offsetSeconds = 0.0

        for rawLine in lrc.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }

            let nsLine = line as NSString
            let fullRange = NSRange(location: 0, length: nsLine.length)
            if let offsetMatch = offsetTagRegex.firstMatch(in: line, range: fullRange),
               let offsetMs = Double(nsLine.substring(with: offsetMatch.range(at: 1))) {
                offsetSeconds = offsetMs / 1000.0
                continue
            }

            var timestamps: [Double] = []
            var cursor = 0
            while cursor < nsLine.length {
                while cursor < nsLine.length,
                      let scalar = UnicodeScalar(nsLine.character(at: cursor)),
                      CharacterSet.whitespaces.contains(scalar) {
                    cursor += 1
                }
                guard cursor < nsLine.length,
                      let match = lineTagRegex.firstMatch(
                          in: line,
                          range: NSRange(location: cursor, length: nsLine.length - cursor)
                      ),
                      match.range.location == cursor
                else {
                    break
                }
                if let ts = parseTimestamp(nsLine: nsLine, match: match) {
                    timestamps.append(ts)
                }
                cursor = match.range.location + match.range.length
            }
            guard !timestamps.isEmpty else { continue }

            let rawBody = nsLine.substring(from: cursor)
                .trimmingCharacters(in: .whitespacesAndNewlines)

            guard let lineStart = timestamps.first else { continue }
            let (cleanText, wordTimestamps) = parseEnhancedWords(rawBody, lineStart: lineStart)

            for ts in timestamps {
                let delta = ts - lineStart
                let words = delta == 0 ? wordTimestamps : wordTimestamps.map {
                    WordTimestamp(timestamp: $0.timestamp + delta, duration: $0.duration, text: $0.text)
                }
                entries.append((ts, cleanText, words))
            }
        }

        entries.sort { $0.0 < $1.0 }

        let shift = { (ts: Double) in max(0, ts - offsetSeconds) }
        var parsed = entries.map { item -> LyricLine in
            let words = item.2.map { WordTimestamp(timestamp: shift($0.timestamp), duration: $0.duration, text: $0.text) }
            return LyricLine(id: 0, timestamp: shift(item.0), text: item.1, words: words)
        }

        let nonCreditLines = parsed.filter { $0.timestamp > 15.0 || !VocalRoleClassifier.isIntroCreditLine($0.text) }
        if !nonCreditLines.isEmpty {
            parsed = nonCreditLines
        }
        parsed = VocalRoleClassifier.withoutTrailingCredits(parsed)

        let reindexed = parsed.enumerated().map { idx, line in
            LyricLine(id: idx, timestamp: line.timestamp, duration: line.duration, text: line.text, words: line.words)
        }
        return VocalRoleClassifier.classifyLines(reindexed)
    }

    private static func parseTimestamp(nsLine: NSString, match: NSTextCheckingResult) -> Double? {
        let minStr = nsLine.substring(with: match.range(at: 1))
        let secStr = nsLine.substring(with: match.range(at: 2))
        var fraction = 0.0
        if match.range(at: 3).location != NSNotFound {
            let fracStr = nsLine.substring(with: match.range(at: 3))
            if let fracVal = Double(fracStr) {
                fraction = fracVal / pow(10.0, Double(fracStr.count))
            }
        }
        guard let minutes = Double(minStr), let seconds = Double(secStr) else { return nil }
        return minutes * 60.0 + seconds + fraction
    }

    private static func parseEnhancedWords(_ body: String, lineStart: Double) -> (String, [WordTimestamp]) {
        guard body.contains("<") else {
            return (body, [])
        }
        let nsBody = body as NSString
        let fullRange = NSRange(location: 0, length: nsBody.length)
        let matches = wordTagRegex.matches(in: body, range: fullRange)
        guard !matches.isEmpty else {
            return (body, [])
        }

        var words: [WordTimestamp] = []
        var cleanParts: [String] = []

        let prefix = nsBody.substring(to: matches[0].range.location)
        if !prefix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            words.append(WordTimestamp(timestamp: lineStart, text: prefix))
            cleanParts.append(prefix)
        }

        for (i, match) in matches.enumerated() {
            guard let ts = parseTimestamp(nsLine: nsBody, match: match) else { continue }
            let textStart = match.range.location + match.range.length
            let textEnd = (i + 1 < matches.count) ? matches[i + 1].range.location : nsBody.length
            let segment = nsBody.substring(with: NSRange(location: textStart, length: max(0, textEnd - textStart)))
            let isTrailingWhitespace = segment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && (i == matches.count - 1 || segment.isEmpty)
            if isTrailingWhitespace {
                if let last = words.last, last.duration == nil, ts > last.timestamp {
                    words[words.count - 1] = WordTimestamp(timestamp: last.timestamp, duration: ts - last.timestamp, text: last.text)
                }
            } else {
                words.append(WordTimestamp(timestamp: ts, text: segment))
                cleanParts.append(segment)
            }
        }

        let joined = cleanParts.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        return (joined.isEmpty ? body : joined, words)
    }
}

enum YRCParser {
    private static let lineHeaderRegex = NSRegularExpression.literal(
        pattern: #"^\[(\d+),(\d+)\](.*)$"#
    )
    private static let wordMarkerRegex = NSRegularExpression.literal(
        pattern: #"\((\d+),(\d+),\d+\)"#
    )

    static func parse(_ yrc: String) -> [LyricLine] {
        var result: [LyricLine] = []

        for rawLine in yrc.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("[") else { continue }

            let nsLine = line as NSString
            let fullRange = NSRange(location: 0, length: nsLine.length)
            guard let header = lineHeaderRegex.firstMatch(in: line, range: fullRange) else { continue }

            guard let startMs = Double(nsLine.substring(with: header.range(at: 1))),
                  let durMs = Double(nsLine.substring(with: header.range(at: 2))) else { continue }

            let body = nsLine.substring(with: header.range(at: 3))
            let nsBody = body as NSString
            let bodyRange = NSRange(location: 0, length: nsBody.length)
            let wordMatches = wordMarkerRegex.matches(in: body, range: bodyRange)
            guard !wordMatches.isEmpty else { continue }

            var words: [WordTimestamp] = []
            var joined = ""

            for (i, wm) in wordMatches.enumerated() {
                guard let wStartMs = Double(nsBody.substring(with: wm.range(at: 1))),
                      let wDurMs = Double(nsBody.substring(with: wm.range(at: 2))) else { continue }
                let textStart = wm.range.location + wm.range.length
                let textEnd = (i + 1 < wordMatches.count) ? wordMatches[i + 1].range.location : nsBody.length
                let segment = nsBody.substring(with: NSRange(location: textStart, length: textEnd - textStart))
                if !segment.isEmpty {
                    words.append(WordTimestamp(
                        timestamp: wStartMs / 1000.0,
                        duration: max(0.03, wDurMs / 1000.0),
                        text: segment
                    ))
                    joined += segment
                }
            }

            let trimmed = joined.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            while let first = words.first {
                let strippedLeading = String(first.text.drop(while: { $0.isWhitespace || $0.isNewline }))
                if strippedLeading.isEmpty {
                    words.removeFirst()
                } else {
                    if strippedLeading != first.text {
                        words[0] = WordTimestamp(
                            timestamp: first.timestamp,
                            duration: first.duration,
                            text: strippedLeading,
                            vocalRole: first.vocalRole
                        )
                    }
                    break
                }
            }
            while let last = words.last {
                var strippedTrailing = last.text
                while let ch = strippedTrailing.last, ch.isWhitespace || ch.isNewline {
                    strippedTrailing.removeLast()
                }
                if strippedTrailing.isEmpty {
                    words.removeLast()
                } else {
                    if strippedTrailing != last.text {
                        words[words.count - 1] = WordTimestamp(
                            timestamp: last.timestamp,
                            duration: last.duration,
                            text: strippedTrailing,
                            vocalRole: last.vocalRole
                        )
                    }
                    break
                }
            }

            result.append(LyricLine(
                id: result.count,
                timestamp: startMs / 1000.0,
                duration: max(0.2, durMs / 1000.0),
                text: trimmed,
                words: words
            ))
        }

        var sorted = result.sorted { $0.timestamp < $1.timestamp }
        let nonCreditLines = sorted.filter { $0.timestamp > 15.0 || !VocalRoleClassifier.isIntroCreditLine($0.text) }
        if !nonCreditLines.isEmpty {
            sorted = nonCreditLines
        }
        sorted = VocalRoleClassifier.withoutTrailingCredits(sorted)

        let reindexed = sorted.enumerated().map { idx, line in
            LyricLine(id: idx, timestamp: line.timestamp, duration: line.duration, text: line.text, words: line.words)
        }
        return VocalRoleClassifier.classifyLines(reindexed)
    }
}
