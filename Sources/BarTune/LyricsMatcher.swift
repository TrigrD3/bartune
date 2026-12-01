import Foundation

struct NetEaseSongCandidate: Equatable {
    let id: Int
    let name: String
    let artists: [String]
    let durationMs: Double?
}

enum LyricsMatcher {
    private static let unwantedASCIIKeywordRegexes: [(keyword: String, regex: NSRegularExpression)] = [
        "karaoke", "instrumental", "cover", "live", "tour", "dome", "remix", "sped up", "slowed",
    ].map { keyword in
        let escaped = NSRegularExpression.escapedPattern(for: keyword)
        return (keyword, try! NSRegularExpression(pattern: "(?<![A-Za-z0-9])\(escaped)(?![A-Za-z0-9])", options: .caseInsensitive))
    }

    private static let artistSplitRegex = try! NSRegularExpression(
        pattern: #"(?:[,&/、·×]|\b(?:feat\.?|ft\.?|featuring)\b)"#,
        options: .caseInsensitive
    )

    private static func normalizedArtistTokens(_ raw: String) -> [String] {
        let nsRaw = raw as NSString
        let replaced = artistSplitRegex.stringByReplacingMatches(
            in: raw,
            range: NSRange(location: 0, length: nsRaw.length),
            withTemplate: "\u{1F}"
        )
        return replaced
            .components(separatedBy: "\u{1F}")
            .map(normalize)
            .filter { !$0.isEmpty }
    }

    static func normalize(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(text.unicodeScalars.count)
        for scalar in text.lowercased().unicodeScalars where CharacterSet.alphanumerics.contains(scalar) {
            scalars.append(scalar)
        }
        return String(scalars)
    }

    static func artistMatches(candidateArtists: [String], expectedArtist: String) -> Bool {
        let expected = normalize(expectedArtist)
        guard !expected.isEmpty else { return true }
        guard !candidateArtists.isEmpty else { return false }
        let expectedTokens = Set(normalizedArtistTokens(expectedArtist))

        return candidateArtists.contains { raw in
            let candidate = normalize(raw)
            guard !candidate.isEmpty else { return false }
            if candidate == expected {
                return true
            }
            let candidateTokens = normalizedArtistTokens(raw)
            if candidateTokens.contains(expected) || !expectedTokens.isDisjoint(with: candidateTokens) {
                return true
            }
            guard min(candidate.count, expected.count) >= 3 else {
                return false
            }
            return candidate.contains(expected) || expected.contains(candidate)
        }
    }

    static func isUnwantedVariant(candidateTitle: String, expectedTitle: String) -> Bool {
        let candRange = NSRange(location: 0, length: (candidateTitle as NSString).length)
        let expRange = NSRange(location: 0, length: (expectedTitle as NSString).length)
        for entry in unwantedASCIIKeywordRegexes {
            let inCand = entry.regex.firstMatch(in: candidateTitle, range: candRange) != nil
            guard inCand else { continue }
            let inExp = entry.regex.firstMatch(in: expectedTitle, range: expRange) != nil
            if !inExp {
                return true
            }
        }
        if candidateTitle.contains("翻自") && !expectedTitle.contains("翻自") {
            return true
        }
        return false
    }

    private static let titleBracketRegex = try! NSRegularExpression(
        pattern: #"[\(\[\{\（\【][^\)\]\}\）\】]*[\)\]\}\）\】]"#
    )
    private static let titleFeatRegex = try! NSRegularExpression(
        pattern: #"\s+(?:feat\.?|ft\.?|featuring)\b.*$"#,
        options: .caseInsensitive
    )

    private static func stripTitleDecorations(_ title: String) -> String {
        var stripped = titleBracketRegex.stringByReplacingMatches(
            in: title,
            range: NSRange(location: 0, length: (title as NSString).length),
            withTemplate: " "
        )
        for separator in [" - ", " – ", " — "] {
            if let range = stripped.range(of: separator) {
                stripped = String(stripped[..<range.lowerBound])
            }
        }
        stripped = titleFeatRegex.stringByReplacingMatches(
            in: stripped,
            range: NSRange(location: 0, length: (stripped as NSString).length),
            withTemplate: ""
        )
        return stripped
    }

    private static let alternateBracketRegex = try? NSRegularExpression(pattern: #"[\(\[\（\【]([^\)\]\）\】]+)[\)\]\）\】]"#)

    private static func alternateTitleSegments(_ title: String) -> [String] {
        var segments: [String] = []

        if let regex = alternateBracketRegex {
            let nsTitle = title as NSString
            let range = NSRange(location: 0, length: nsTitle.length)
            for match in regex.matches(in: title, range: range) where match.numberOfRanges > 1 {
                let inner = normalize(nsTitle.substring(with: match.range(at: 1)))
                if !inner.isEmpty {
                    segments.append(inner)
                }
            }
        }

        let core = stripTitleDecorations(title)
        for separator in [" / ", "／"] where core.contains(separator) {
            for part in core.components(separatedBy: separator) {
                let normalizedPart = normalize(part)
                if !normalizedPart.isEmpty {
                    segments.append(normalizedPart)
                }
            }
        }

        return segments
    }

    static func titleMatches(candidateTitle: String, expectedTitle: String) -> Bool {
        let expFull = normalize(expectedTitle)
        guard !expFull.isEmpty else { return true }
        let candFull = normalize(candidateTitle)
        guard !candFull.isEmpty else { return false }

        if candFull == expFull {
            return true
        }

        let candCore = normalize(stripTitleDecorations(candidateTitle))
        let expCore = normalize(stripTitleDecorations(expectedTitle))
        if !candCore.isEmpty, !expCore.isEmpty, candCore == expCore {
            return true
        }
        if !candCore.isEmpty, candCore == expFull {
            return true
        }
        if !expCore.isEmpty, candFull == expCore {
            return true
        }

        let candAlternates = alternateTitleSegments(candidateTitle)
        if candAlternates.contains(where: { $0 == expFull || (!expCore.isEmpty && $0 == expCore) }) {
            return true
        }
        let expAlternates = alternateTitleSegments(expectedTitle)
        if expAlternates.contains(where: { $0 == candFull || (!candCore.isEmpty && $0 == candCore) }) {
            return true
        }

        return false
    }

    private static func hasValidDuration(_ duration: Double) -> Bool {
        duration.isFinite && duration > 0 && Int(exactly: duration.rounded()) != nil
    }

    static func selectBestNetEaseSong(_ songs: [NetEaseSongCandidate], for track: TrackInfo) -> NetEaseSongCandidate? {
        let nonVariant = songs.filter {
            !isUnwantedVariant(candidateTitle: $0.name, expectedTitle: track.title)
        }

        let hasValidDuration = hasValidDuration(track.duration)

        // 1. Prefer candidates with matching artist and title within 6s duration tolerance.
        let artistMatched = nonVariant.filter { song in
            let durDiff = (hasValidDuration ? song.durationMs.map { abs($0 / 1000.0 - track.duration) } : nil) ?? 0
            return artistMatches(candidateArtists: song.artists, expectedArtist: track.artist)
                && titleMatches(candidateTitle: song.name, expectedTitle: track.title)
                && durDiff <= 6.0
        }
        if let best = artistMatched.min(by: {
            guard hasValidDuration else { return false }
            return abs(($0.durationMs ?? 0) / 1000.0 - track.duration) < abs(($1.durationMs ?? 0) / 1000.0 - track.duration)
        }) {
            return best
        }

        // 2. Cross-script fallback (e.g. Kanji "澤野弘之" vs Romaji "Sawano Hiroyuki"):
        // require a non-ASCII artist name, exact normalized title, and duration within 1.5s.
        let expectedNormTitle = normalize(track.title)
        guard !expectedNormTitle.isEmpty, hasValidDuration else { return nil }
        let crossScript = nonVariant.filter { song in
            let hasNonASCIIArtist = song.artists.contains { artist in
                artist.unicodeScalars.contains { !$0.isASCII }
            }
            let durDiff = song.durationMs.map { abs($0 / 1000.0 - track.duration) } ?? 999
            return hasNonASCIIArtist && normalize(song.name) == expectedNormTitle && durDiff <= 1.5
        }
        return crossScript.min {
            abs(($0.durationMs ?? 0) / 1000.0 - track.duration) < abs(($1.durationMs ?? 0) / 1000.0 - track.duration)
        }
    }

    static func selectBestLRCLibRecord(
        _ records: [LyricsFetcher.LRCLibRecord],
        for track: TrackInfo
    ) -> LyricsFetcher.LRCLibRecord? {
        selectBestLRCLibRecordWithLines(records, for: track)?.record
    }

    static func selectBestLRCLibRecordWithLines(
        _ records: [LyricsFetcher.LRCLibRecord],
        for track: TrackInfo
    ) -> (record: LyricsFetcher.LRCLibRecord, lines: [LyricLine])? {
        let hasValidDuration = hasValidDuration(track.duration)
        return records
            .compactMap { record -> (record: LyricsFetcher.LRCLibRecord, lines: [LyricLine], isAnnotated: Bool)? in
                guard let synced = record.syncedLyrics, !synced.isEmpty else { return nil }
                if let trackName = record.trackName {
                    guard !isUnwantedVariant(candidateTitle: trackName, expectedTitle: track.title),
                          titleMatches(candidateTitle: trackName, expectedTitle: track.title)
                    else { return nil }
                } else if !normalize(track.title).isEmpty {
                    return nil
                }
                if let artist = record.artistName,
                   !artistMatches(candidateArtists: [artist], expectedArtist: track.artist) {
                    return nil
                }
                if hasValidDuration, let dur = record.duration, abs(dur - track.duration) > 6.0 {
                    return nil
                }
                let parsed = LRCParser.parse(synced)
                guard parsed.contains(where: { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                    return nil
                }
                return (record, parsed, AnnotatedLyrics.isAnnotated(parsed))
            }
            .min { lhs, rhs in
                // Prefer plain lyrics over annotated fan uploads, then the closest duration.
                if lhs.isAnnotated != rhs.isAnnotated { return !lhs.isAnnotated }
                guard hasValidDuration else { return false }
                let d1 = abs((lhs.record.duration ?? track.duration) - track.duration)
                let d2 = abs((rhs.record.duration ?? track.duration) - track.duration)
                return d1 < d2
            }
            .map { (record: $0.record, lines: $0.lines) }
    }
}

/// Fan uploads that annotate each line, e.g. `煩(わずら)い / 와즈라이 / 번역`: the original lyric,
/// then " / "-separated pronunciation or translation in another script.
enum AnnotatedLyrics {
    private static let separator = " / "

    static func isAnnotated(_ lines: [LyricLine]) -> Bool {
        let nonEmpty = lines.filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !nonEmpty.isEmpty else { return false }
        let annotated = nonEmpty.filter { isAnnotated($0.text) }.count
        return annotated * 2 >= nonEmpty.count
    }

    /// The lyric segment is Japanese/CJK and some later segment is not.
    private static func isAnnotated(_ text: String) -> Bool {
        let segments = text.components(separatedBy: separator)
        guard segments.count >= 2, JapaneseRomanizer.containsJapaneseOrCJK(segments[0]) else { return false }
        return segments.dropFirst().contains { !JapaneseRomanizer.containsJapaneseOrCJK($0) }
    }

    private static let furiganaRegex = try? NSRegularExpression(
        pattern: "([\\p{Han}々〆ヶ?？])[(（][\\p{Hiragana}\\p{Katakana}ー]+[)）]"
    )

    /// Keeps each line's first segment and drops kana readings in brackets after kanji (`頭(あたま)` → `頭`).
    static func clean(_ lines: [LyricLine]) -> [LyricLine] {
        lines.map { line in
            let lyric = isAnnotated(line.text)
                ? line.text.components(separatedBy: separator)[0]
                : line.text
            var text = lyric
            if let regex = furiganaRegex {
                let range = NSRange(location: 0, length: (text as NSString).length)
                text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: "$1")
            }
            text = text.trimmingCharacters(in: .whitespaces)
            guard text != line.text else { return line }
            return LyricLine(id: line.id, timestamp: line.timestamp, duration: line.duration, text: text)
        }
    }
}
