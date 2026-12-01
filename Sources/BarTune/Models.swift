import Foundation

struct TrackInfo: Equatable {
    let id: String
    let title: String
    let artist: String
    let album: String
    let duration: Double // seconds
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

struct WordTimestamp: Equatable, Codable {
    let timestamp: Double // seconds
    let duration: Double? // seconds (exact duration when provided by YRC)
    let text: String

    init(timestamp: Double, duration: Double? = nil, text: String) {
        self.timestamp = timestamp
        self.duration = duration
        self.text = text
    }
}

struct LyricLine: Identifiable, Equatable, Codable {
    let id: Int
    let timestamp: Double // seconds
    let duration: Double? // seconds (exact line duration when provided by YRC)
    let text: String
    let words: [WordTimestamp]

    init(id: Int, timestamp: Double, duration: Double? = nil, text: String, words: [WordTimestamp] = []) {
        self.id = id
        self.timestamp = timestamp
        self.duration = duration
        self.text = text
        self.words = words
    }
}

enum LRCParser {
    private static let lineTagRegex = try! NSRegularExpression(
        pattern: #"\[(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?\]"#
    )
    private static let wordTagRegex = try! NSRegularExpression(
        pattern: #"<(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?>"#
    )
    private static let offsetTagRegex = try! NSRegularExpression(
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
                // Word tags are absolute to the first listed occurrence; shift them for repeats.
                let delta = ts - lineStart
                let words = delta == 0 ? wordTimestamps : wordTimestamps.map {
                    WordTimestamp(timestamp: $0.timestamp + delta, duration: $0.duration, text: $0.text)
                }
                entries.append((ts, cleanText, words))
            }
        }

        entries.sort { $0.0 < $1.0 }

        // A positive [offset:] makes lyrics appear sooner, per LRC convention.
        let shift = { (ts: Double) in max(0, ts - offsetSeconds) }
        return entries.enumerated().map { idx, item in
            let words = item.2.map { WordTimestamp(timestamp: shift($0.timestamp), duration: $0.duration, text: $0.text) }
            return LyricLine(id: idx, timestamp: shift(item.0), text: item.1, words: words)
        }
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

        // Text before the first word tag has no cue of its own; start it with the line.
        let prefix = nsBody.substring(to: matches[0].range.location)
        if !prefix.isEmpty {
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
                // A tag with no text after it (or only trailing whitespace) marks the end of the preceding word.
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

/// Parses NetEase YRC word-level karaoke format: `[lineStartMs,lineDurMs](wordStartMs,wordDurMs,0)word...`
enum YRCParser {
    private static let lineHeaderRegex = try! NSRegularExpression(
        pattern: #"^\[(\d+),(\d+)\](.*)$"#
    )
    private static let wordMarkerRegex = try! NSRegularExpression(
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

            // Slice text between markers so literal parentheses stay part of the word.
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

            result.append(LyricLine(
                id: result.count,
                timestamp: startMs / 1000.0,
                duration: max(0.2, durMs / 1000.0),
                text: trimmed,
                words: words
            ))
        }

        return result.sorted { $0.timestamp < $1.timestamp }
            .enumerated()
            .map { idx, line in
                LyricLine(id: idx, timestamp: line.timestamp, duration: line.duration, text: line.text, words: line.words)
            }
    }
}
