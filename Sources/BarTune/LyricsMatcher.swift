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
        "acoustic", "unplugged", "demo", "nightcore", "8d", "reverb", "mashup", "tribute",
        "piano", "orchestral", "acapella", "a cappella", "tv size", "short ver", "extended", "radio edit",
    ].map { keyword in
        let escaped = NSRegularExpression.escapedPattern(for: keyword)
        return (keyword, try! NSRegularExpression(pattern: "(?<![A-Za-z0-9])\(escaped)(?![A-Za-z0-9])", options: .caseInsensitive))
    }

    private static let unwantedCJKKeywords = [
        "翻自", "伴奏", "纯音乐", "翻唱", "现场", "カバー", "オフボーカル",
    ]

    private static let instrumentalRegex = unwantedASCIIKeywordRegexes.first { $0.keyword == "instrumental" }?.regex
    private static let singAlongRegex = try! NSRegularExpression(
        // オフボーカル sits outside the ASCII word boundaries: Japanese titles run it straight into letters.
        pattern: "(?:(?<![A-Za-z0-9])(?:karaoke|off[ -]?vocal|sing[ -]?along)(?![A-Za-z0-9])|オフボーカル)",
        options: .caseInsensitive
    )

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

    static func primaryArtist(of raw: String) -> String {
        let nsRaw = raw as NSString
        let replaced = artistSplitRegex.stringByReplacingMatches(
            in: raw,
            range: NSRange(location: 0, length: nsRaw.length),
            withTemplate: "\u{1F}"
        )
        let first = replaced
            .components(separatedBy: "\u{1F}")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        return first ?? raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func normalize(_ text: String) -> String {
        let folded = text.precomposedStringWithCompatibilityMapping
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(folded.unicodeScalars.count)
        for scalar in folded.unicodeScalars where CharacterSet.alphanumerics.contains(scalar) {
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
            guard min(candidate.count, expected.count) >= 4 else {
                return false
            }
            return candidate.contains(expected) || expected.contains(candidate)
        }
    }

    static func isUnwantedVariant(candidateTitle: String, expectedTitle: String) -> Bool {
        let cand = candidateTitle.precomposedStringWithCompatibilityMapping
        let exp = expectedTitle.precomposedStringWithCompatibilityMapping
        let candRange = NSRange(location: 0, length: (cand as NSString).length)
        let expRange = NSRange(location: 0, length: (exp as NSString).length)
        for entry in unwantedASCIIKeywordRegexes {
            let inCand = entry.regex.firstMatch(in: cand, range: candRange) != nil
            guard inCand else { continue }
            let inExp = entry.regex.firstMatch(in: exp, range: expRange) != nil
            if !inExp {
                return true
            }
        }
        for keyword in unwantedCJKKeywords where cand.contains(keyword) && !exp.contains(keyword) {
            return true
        }
        return false
    }

    /// Instrumental versions get no lyrics; karaoke, off-vocal and sing-along versions keep the original's for singing along.
    static func isInstrumentalVersion(title: String, lrclibInstrumental: Bool = false) -> Bool {
        let text = title.precomposedStringWithCompatibilityMapping
        let range = NSRange(location: 0, length: (text as NSString).length)
        guard singAlongRegex.firstMatch(in: text, range: range) == nil else { return false }
        return lrclibInstrumental || instrumentalRegex?.firstMatch(in: text, range: range) != nil
    }

    private static let titleBracketRegex = try! NSRegularExpression(
        pattern: #"[\(\[\{\（\【][^\)\]\}\）\】]*[\)\]\}\）\】]"#
    )
    private static let titleFeatRegex = try! NSRegularExpression(
        pattern: #"\s+(?:feat\.?|ft\.?|featuring)\b.*$"#,
        options: .caseInsensitive
    )

    static func stripTitleDecorations(_ title: String) -> String {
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
        return stripped.trimmingCharacters(in: .whitespacesAndNewlines)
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

    private static func containsNonLatinScript(_ text: String) -> Bool {
        JapaneseRomanizer.containsJapaneseOrCJK(text) || KoreanRomanizer.containsHangul(text)
    }

    private static func romanizedForms(of text: String) -> [String] {
        var forms: [String] = []
        if KoreanRomanizer.containsHangul(text) {
            let kr = normalize(KoreanRomanizer.romanizeLine(text))
            if !kr.isEmpty { forms.append(kr) }
        }
        if JapaneseRomanizer.containsKana(text) {
            let ja = normalize(JapaneseRomanizer.romanizeLine(text))
            if !ja.isEmpty { forms.append(ja) }
        } else if JapaneseRomanizer.containsJapaneseOrCJK(text) {
            let ja = normalize(JapaneseRomanizer.romanizeLine(text))
            if !ja.isEmpty { forms.append(ja) }
            let zh = normalize(ChineseRomanizer.romanizeLine(text))
            if !zh.isEmpty, zh != ja { forms.append(zh) }
        }
        return forms
    }

    private static func crossScriptMatches(_ lhs: String, _ rhs: String) -> Bool {
        let lhsCompat = lhs.precomposedStringWithCompatibilityMapping
        let rhsCompat = rhs.precomposedStringWithCompatibilityMapping
        let lhsNonLatin = containsNonLatinScript(lhsCompat)
        let rhsNonLatin = containsNonLatinScript(rhsCompat)
        guard lhsNonLatin != rhsNonLatin else { return false }
        let (nonLatin, ascii) = lhsNonLatin ? (lhsCompat, rhsCompat) : (rhsCompat, lhsCompat)
        let asciiNorm = normalize(ascii)
        guard !asciiNorm.isEmpty else { return false }
        return romanizedForms(of: nonLatin).contains { $0 == asciiNorm }
    }

    private static func crossScriptTitleMatches(_ candidateTitle: String, _ expectedTitle: String) -> Bool {
        if crossScriptMatches(candidateTitle, expectedTitle) {
            return true
        }
        let candCore = stripTitleDecorations(candidateTitle)
        let expCore = stripTitleDecorations(expectedTitle)
        return crossScriptMatches(candCore, expCore)
            || crossScriptMatches(candCore, expectedTitle)
            || crossScriptMatches(candidateTitle, expCore)
    }

    private static func crossScriptArtistMatches(candidateArtists: [String], expectedArtist: String) -> Bool {
        let expectedPrimary = primaryArtist(of: expectedArtist)
        return candidateArtists.contains { raw in
            crossScriptMatches(raw, expectedArtist)
                || crossScriptMatches(primaryArtist(of: raw), expectedPrimary)
        }
    }

    static func rankedNetEaseSongs(_ songs: [NetEaseSongCandidate], for track: TrackInfo) -> [NetEaseSongCandidate] {
        let nonVariant = songs.filter {
            !isUnwantedVariant(candidateTitle: $0.name, expectedTitle: track.title)
        }

        let hasValidDuration = hasValidDuration(track.duration)
        func durationDelta(_ song: NetEaseSongCandidate) -> Double {
            guard hasValidDuration else { return 0 }
            return song.durationMs.map { abs($0 / 1000.0 - track.duration) } ?? 3.0
        }

        // 1. Prefer candidates with matching artist and title within 6s duration tolerance.
        let artistMatched = nonVariant
            .filter { song in
                let durDiff = (hasValidDuration ? song.durationMs.map { abs($0 / 1000.0 - track.duration) } : nil) ?? 0
                return artistMatches(candidateArtists: song.artists, expectedArtist: track.artist)
                    && titleMatches(candidateTitle: song.name, expectedTitle: track.title)
                    && durDiff <= 6.0
            }
            .sorted {
                guard hasValidDuration else { return false }
                return durationDelta($0) < durationDelta($1)
            }

        var ranked: [NetEaseSongCandidate] = []
        ranked.reserveCapacity(artistMatched.count)
        var seenIds = Set<Int>()
        for song in artistMatched where seenIds.insert(song.id).inserted {
            ranked.append(song)
        }

        // 2. Cross-script romanized matching (e.g. "夜に駆ける" vs "Yoru ni Kakeru", "澤野弘之" vs "Sawano Hiroyuki").
        let romanizedMatched = nonVariant
            .filter { song in
                guard !seenIds.contains(song.id) else { return false }
                let durDiff = hasValidDuration
                    ? (song.durationMs.map { abs($0 / 1000.0 - track.duration) } ?? .infinity)
                    : 0
                guard durDiff <= 3.0 else { return false }
                let titleOk = titleMatches(candidateTitle: song.name, expectedTitle: track.title)
                    || crossScriptTitleMatches(song.name, track.title)
                let artistOk = artistMatches(candidateArtists: song.artists, expectedArtist: track.artist)
                    || crossScriptArtistMatches(candidateArtists: song.artists, expectedArtist: track.artist)
                return titleOk && artistOk
            }
            .sorted {
                guard hasValidDuration else { return false }
                return durationDelta($0) < durationDelta($1)
            }
        for song in romanizedMatched where seenIds.insert(song.id).inserted {
            ranked.append(song)
        }

        // 3. Legacy cross-script fallback: non-ASCII artist name, exact normalized title, and duration within 1.5s.
        let expectedNormTitle = normalize(track.title)
        if !expectedNormTitle.isEmpty, hasValidDuration {
            let crossScript = nonVariant
                .filter { song in
                    guard !seenIds.contains(song.id) else { return false }
                    let hasNonASCIIArtist = song.artists.contains { artist in
                        artist.unicodeScalars.contains { !$0.isASCII }
                    }
                    let durDiff = song.durationMs.map { abs($0 / 1000.0 - track.duration) } ?? 999
                    return hasNonASCIIArtist && normalize(song.name) == expectedNormTitle && durDiff <= 1.5
                }
                .sorted { durationDelta($0) < durationDelta($1) }
            for song in crossScript where seenIds.insert(song.id).inserted {
                ranked.append(song)
            }
        }

        return ranked
    }

    static func selectBestNetEaseSong(_ songs: [NetEaseSongCandidate], for track: TrackInfo) -> NetEaseSongCandidate? {
        rankedNetEaseSongs(songs, for: track).first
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
                var usedCrossScript = false
                if let trackName = record.trackName {
                    guard !isUnwantedVariant(candidateTitle: trackName, expectedTitle: track.title) else { return nil }
                    if !titleMatches(candidateTitle: trackName, expectedTitle: track.title) {
                        guard crossScriptTitleMatches(trackName, track.title) else { return nil }
                        usedCrossScript = true
                    }
                } else if !normalize(track.title).isEmpty {
                    return nil
                }
                if let artist = record.artistName, !artistMatches(candidateArtists: [artist], expectedArtist: track.artist) {
                    guard crossScriptArtistMatches(candidateArtists: [artist], expectedArtist: track.artist) else {
                        return nil
                    }
                    usedCrossScript = true
                }
                if hasValidDuration, let dur = record.duration {
                    let maxDelta = usedCrossScript ? 3.0 : 6.0
                    if abs(dur - track.duration) > maxDelta {
                        return nil
                    }
                } else if usedCrossScript, hasValidDuration {
                    return nil
                }
                let parsed = LRCParser.parse(synced)
                guard parsed.contains(where: { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                    return nil
                }
                return (record, parsed, AnnotatedLyrics.isAnnotated(parsed))
            }
            .min { lhs, rhs in
                // Prefer plain lyrics over annotated fan uploads.
                if lhs.isAnnotated != rhs.isAnnotated { return !lhs.isAnnotated }
                let d1 = hasValidDuration ? (lhs.record.duration.map { abs($0 - track.duration) } ?? 3.0) : 0.0
                let d2 = hasValidDuration ? (rhs.record.duration.map { abs($0 - track.duration) } ?? 3.0) : 0.0
                // Prefer word-level enhanced LRC over line-only LRC when both are plain and duration is within 2.0s.
                if !lhs.isAnnotated && !rhs.isAnnotated {
                    let lhsEnhanced = !lhs.lines.allSatisfy(\.words.isEmpty)
                    let rhsEnhanced = !rhs.lines.allSatisfy(\.words.isEmpty)
                    if lhsEnhanced != rhsEnhanced, !hasValidDuration || abs(d1 - d2) <= 2.0 {
                        return lhsEnhanced
                    }
                }
                guard hasValidDuration else { return false }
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

    /// The lyric segment is Japanese/CJK/Korean and some later segment is not.
    private static func isAnnotated(_ text: String) -> Bool {
        let segments = text.components(separatedBy: separator)
        guard segments.count >= 2 else { return false }
        if JapaneseRomanizer.containsJapaneseOrCJK(segments[0]) {
            return segments.dropFirst().contains { !JapaneseRomanizer.containsJapaneseOrCJK($0) }
        }
        if KoreanRomanizer.containsHangul(segments[0]) {
            return segments.dropFirst().contains { !KoreanRomanizer.containsHangul($0) }
        }
        return false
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
