import AppKit
import Foundation

struct YouTubeChapter: Equatable {
    let start: Double
    let title: String
}

struct BrowserTabDescriptor: Equatable {
    let windowIndex: Int
    let tabIndex: Int
    let url: String
}

enum BrowserMediaParser {
    static let supportedHosts: [String] = [
        "music.youtube.com",
        "open.spotify.com",
        "soundcloud.com",
        "music.apple.com",
        "listen.tidal.com",
        "www.deezer.com",
        "bandcamp.com",
        "music.amazon.com",
    ]

    static let minChapterVideoDuration: Double = 600.0
    static let maxPlaybackRate: Double = 4.0

    static func isStandardYouTubeHost(_ host: String) -> Bool {
        let normalized = host.lowercased()
        return normalized == "youtube.com" || normalized == "www.youtube.com"
    }

    static func isStandardYouTubeTrackId(_ trackId: String) -> Bool {
        trackId.hasPrefix("browser:www.youtube.com:") || trackId.hasPrefix("browser:youtube.com:")
    }

    static func isSupportedMusicHost(_ host: String, includeYouTubeVideos: Bool = true) -> Bool {
        let normalized = host.lowercased()
        if supportedHosts.contains(where: { normalized == $0 || normalized.hasSuffix("." + $0) }) {
            return true
        }
        guard includeYouTubeVideos else { return false }
        return isStandardYouTubeHost(normalized)
    }

    static func isSupportedMusicURL(_ urlString: String, includeYouTubeVideos: Bool = true) -> Bool {
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = url.host?.lowercased()
        else {
            return false
        }
        if supportedHosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) {
            return true
        }
        guard includeYouTubeVideos else { return false }
        if isStandardYouTubeHost(host) &&
            (url.path == "/watch" || url.path.hasPrefix("/watch/")) {
            return true
        }
        return false
    }

    static func parseTabList(_ raw: String) -> [BrowserTabDescriptor] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        return trimmed.components(separatedBy: "\u{1E}").compactMap { entry in
            let fields = entry.components(separatedBy: "\u{1F}")
            guard fields.count >= 3,
                  let windowIndex = Int(fields[0]),
                  let tabIndex = Int(fields[1]),
                  windowIndex > 0,
                  tabIndex > 0
            else {
                return nil
            }
            let url = fields[2...].joined(separator: "\u{1F}").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !url.isEmpty else { return nil }
            return BrowserTabDescriptor(windowIndex: windowIndex, tabIndex: tabIndex, url: url)
        }
    }

    private static let leadingBadgeRegex = NSRegularExpression.literal(
        pattern: #"^\(\d+\)\s+"#
    )
    private static let trailingAfterNoiseTagRegex = NSRegularExpression.literal(
        pattern: #"^(.+?)\s*[\(\[\{]\s*(?:official\s+)?(?:music\s+video|lyric\s+video|audio|video|mv|m/v|visualizer|lyrics|hd|4k|hq)\s*[\)\]\}](?:\s+.*)?$"#,
        options: .caseInsensitive
    )
    private static let youtubeNoisePatterns: [NSRegularExpression] = [
        NSRegularExpression.literal(
            pattern: #"\s*[\(\[\{]\s*(?:official\s+)?(?:music\s+video|lyric\s+video|audio|video|mv|m/v|visualizer|lyrics|hd|4k|hq)\s*[\)\]\}]"#,
            options: .caseInsensitive
        ),
        NSRegularExpression.literal(
            pattern: #"\s+(?:official\s+)?(?:music\s+video|lyric\s+video|official\s+audio|official\s+video|mv|m/v|visualizer)$"#,
            options: .caseInsensitive
        ),
    ]

    static func cleanTitle(_ raw: String) -> String {
        var title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        title = leadingBadgeRegex.stringByReplacingMatches(
            in: title,
            range: NSRange(location: 0, length: (title as NSString).length),
            withTemplate: ""
        )
        for suffix in [" - YouTube Music", " - YouTube", " • Spotify"] where title.hasSuffix(suffix) {
            title = String(title.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        title = trailingAfterNoiseTagRegex.stringByReplacingMatches(
            in: title,
            range: NSRange(location: 0, length: (title as NSString).length),
            withTemplate: "$1"
        )
        for regex in youtubeNoisePatterns {
            title = regex.stringByReplacingMatches(
                in: title,
                range: NSRange(location: 0, length: (title as NSString).length),
                withTemplate: ""
            )
        }
        return title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func cleanArtist(_ raw: String) -> String {
        var artist = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if artist.hasSuffix(" - Topic") {
            artist = String(artist.dropLast(" - Topic".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return artist
    }

    static func splitYouTubeArtistAndTitle(title: String, fallbackArtist: String) -> (artist: String, title: String) {
        if let quotedMatch = extractQuotedArtistAndTitle(from: title) {
            return quotedMatch
        }
        for separator in [" - ", " – ", " — "] {
            if let range = title.range(of: separator) {
                let lhs = stripWrappingQuotes(String(title[..<range.lowerBound]))
                let rhs = stripWrappingQuotes(String(title[range.upperBound...]))
                if !lhs.isEmpty && !rhs.isEmpty {
                    let normFallback = LyricsMatcher.normalize(fallbackArtist)
                    let normLhs = LyricsMatcher.normalize(lhs)
                    let normRhs = LyricsMatcher.normalize(rhs)
                    if !normFallback.isEmpty,
                       normRhs.contains(normFallback),
                       !normLhs.contains(normFallback) {
                        return (artist: fallbackArtist, title: lhs)
                    }
                    return (artist: lhs, title: stripPipeTail(from: rhs))
                }
            }
        }
        return (artist: fallbackArtist, title: stripWrappingQuotes(stripPipeTail(from: title)))
    }

    private static func stripPipeTail(from text: String) -> String {
        guard let pipeRange = text.range(of: " | ") else { return text }
        let head = stripWrappingQuotes(String(text[..<pipeRange.lowerBound]))
        let tail = String(text[pipeRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard LyricsMatcher.isUnwantedVariant(candidateTitle: tail, expectedTitle: head) else { return head }
        return "\(head) (\(tail))"
    }

    private static func stripWrappingQuotes(_ text: String) -> String {
        var out = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let pairs: [(Character, Character)] = [("\"", "\""), ("“", "”"), ("「", "」"), ("『", "』")]
        for (open, close) in pairs where out.first == open && out.last == close && out.count >= 2 {
            out = String(out.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return out
    }

    private static func extractQuotedArtistAndTitle(from title: String) -> (artist: String, title: String)? {
        let title = withoutQuotedParentheticalNotes(title)
        let pairs: [(open: Character, close: Character)] = [
            ("「", "」"),
            ("『", "』"),
            ("“", "”"),
        ]
        for pair in pairs {
            guard let openIdx = title.firstIndex(of: pair.open),
                  let closeIdx = title[title.index(after: openIdx)...].firstIndex(of: pair.close)
            else { continue }
            let artist = String(title[..<openIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            let song = String(title[title.index(after: openIdx)..<closeIdx])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !artist.isEmpty && !song.isEmpty {
                return (artist: artist, title: song)
            }
        }
        return nil
    }

    private static let quotedNoteCharacters: Set<Character> = Set("「」『』“”")

    private static func withoutQuotedParentheticalNotes(_ title: String) -> String {
        var out = String()
        var depth = 0
        var note = String()
        var noteOpen: Character?
        func flushNote(_ close: Character?) {
            guard !note.contains(where: { quotedNoteCharacters.contains($0) }) else { return }
            if let noteOpen {
                out.append(noteOpen)
            }
            out.append(note)
            if let close {
                out.append(close)
            }
        }
        for character in title {
            if character == "(" || character == "（" {
                if depth == 0 {
                    noteOpen = character
                    note.removeAll(keepingCapacity: true)
                }
                depth += 1
                if depth > 1 {
                    note.append(character)
                }
            } else if character == ")" || character == "）" {
                if depth == 0 {
                    out.append(character)
                } else {
                    depth -= 1
                    if depth == 0 {
                        flushNote(character)
                    } else {
                        note.append(character)
                    }
                }
            } else if depth > 0 {
                note.append(character)
            } else {
                out.append(character)
            }
        }
        return out
    }

    static func parseTimestamp(_ raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let seconds: Double
        if !trimmed.contains(":") {
            guard let parsed = SpotifyMonitor.parseLocaleDouble(trimmed) else { return nil }
            seconds = parsed
        } else {
            let rawParts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
            guard rawParts.count == 2 || rawParts.count == 3 else { return nil }
            let parts = rawParts.compactMap { Double($0) }
            guard parts.count == rawParts.count,
                  parts.allSatisfy({ $0.isFinite && $0 >= 0 })
            else { return nil }
            if parts.count == 2 {
                seconds = parts[0] * 60.0 + parts[1]
            } else {
                seconds = parts[0] * 3600.0 + parts[1] * 60.0 + parts[2]
            }
        }
        guard seconds.isFinite, seconds >= 0, Int(exactly: seconds.rounded()) != nil else {
            return nil
        }
        return seconds
    }

    static func parseChapters(_ raw: String) -> [YouTubeChapter] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var bySecond: [Int: YouTubeChapter] = [:]
        for entry in trimmed.components(separatedBy: "\u{1D}") {
            let fields = entry.components(separatedBy: "\u{1E}")
            guard fields.count >= 2,
                  let start = parseTimestamp(fields[0]),
                  let key = Int(exactly: start.rounded())
            else { continue }
            let title = fields[1].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { continue }
            if bySecond[key] == nil {
                bySecond[key] = YouTubeChapter(start: start, title: title)
            }
        }
        return bySecond.values.sorted { $0.start < $1.start }
    }

    private static let chapterTrackNumberRegex = NSRegularExpression.literal(pattern: #"^\d{1,3}\s*[\.\)\-]\s+"#)

    static func cleanChapterTitle(_ raw: String) -> String {
        var title = cleanTitle(raw)
        let range = NSRange(location: 0, length: (title as NSString).length)
        title = chapterTrackNumberRegex.stringByReplacingMatches(in: title, range: range, withTemplate: "")
        return title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func resolveActiveChapter(
        chapters: [YouTubeChapter],
        videoDuration: Double,
        currentTime: Double
    ) -> (chapter: YouTubeChapter, duration: Double, position: Double)? {
        guard chapters.count >= 2, videoDuration >= minChapterVideoDuration else { return nil }
        let isSorted = zip(chapters, chapters.dropFirst()).allSatisfy { $0.start <= $1.start }
        let sorted = isSorted ? chapters : chapters.sorted { $0.start < $1.start }
        var activeIndex: Int?
        for (idx, chapter) in sorted.enumerated() where chapter.start <= currentTime {
            activeIndex = idx
        }
        guard let idx = activeIndex else { return nil }
        let active = sorted[idx]
        let nextStart = (idx + 1 < sorted.count) ? sorted[idx + 1].start : videoDuration
        let chapterDuration = max(0, nextStart - active.start)
        guard chapterDuration > 0 else { return nil }
        let relativePosition = max(0, currentTime - active.start)
        return (chapter: active, duration: chapterDuration, position: relativePosition)
    }

    static func parsePlaybackRate(_ raw: String) -> Double {
        guard let rate = SpotifyMonitor.parseLocaleDouble(raw), rate.isFinite else { return 1.0 }
        return min(max(rate, 0), maxPlaybackRate)
    }

    static func recordingTrackId(baseId: String, mediaId: String, duration: Double) -> String {
        let media = mediaId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !media.isEmpty {
            return "\(baseId)|v:\(media)"
        }
        guard duration.isFinite, duration > 0, let seconds = Int(exactly: duration.rounded()) else { return baseId }
        return "\(baseId)|d:\(seconds)"
    }

    static func parsePayload(
        _ raw: String,
        sourceBundleId: String? = nil,
        includeYouTubeVideos: Bool = true
    ) -> PlaybackSnapshot? {
        parsePayloadWithChapterStart(
            raw,
            sourceBundleId: sourceBundleId,
            includeYouTubeVideos: includeYouTubeVideos
        )?.snapshot
    }

    struct ParsedBrowserPayload {
        let snapshot: PlaybackSnapshot
        let chapterStart: Double
        let chapterStarts: [Double]
        let rawTitle: String
        let rawArtist: String
        let mediaId: String
        let roundedDuration: Int?
        let liveURL: String?
    }

    static func parsePayloadWithChapterStart(
        _ raw: String,
        sourceBundleId: String? = nil,
        includeYouTubeVideos: Bool = true
    ) -> ParsedBrowserPayload? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "IDLE" else { return nil }

        let parts = trimmed.components(separatedBy: "\u{1F}")
        guard parts.count >= 8 else { return nil }

        let isPlaying = parts[1].lowercased() == "playing"
        guard isPlaying else { return nil }

        var trackId = parts[2]
        guard trackId.hasPrefix("browser:") else { return nil }
        let afterPrefix = trackId.dropFirst("browser:".count)
        guard let hostSeparator = afterPrefix.firstIndex(of: ":") else { return nil }
        let payloadHost = String(afterPrefix[..<hostSeparator])
        guard isSupportedMusicHost(payloadHost, includeYouTubeVideos: includeYouTubeVideos) else { return nil }

        let rawTitle = parts[3]
        let rawArtist = parts[4]
        var title = cleanTitle(rawTitle)
        guard !title.isEmpty else { return nil }

        var artist = cleanArtist(rawArtist)
        let album = parts[5].trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedDuration = SpotifyMonitor.parseLocaleDouble(parts[6]) ?? 0
        var durationSec = (parsedDuration.isFinite && parsedDuration > 0 && Int(exactly: parsedDuration.rounded()) != nil)
            ? parsedDuration
            : 0
        let parsedPosition = SpotifyMonitor.parseLocaleDouble(parts[7]) ?? 0
        var positionSec = (parsedPosition.isFinite && parsedPosition >= 0) ? parsedPosition : 0
        let artworkURL = parts.count >= 9 && !parts[8].isEmpty ? parts[8] : nil
        let playbackRate = parts.count >= 11 ? parsePlaybackRate(parts[10]) : 1.0

        let isStandardYouTube = isStandardYouTubeTrackId(trackId)
        let mediaId = (parts.count >= 12 ? parts[11] : "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawRoundedDuration: Int? = (durationSec.isFinite && durationSec > 0) ? Int(exactly: durationSec.rounded()) : nil
        trackId = recordingTrackId(baseId: trackId, mediaId: mediaId, duration: durationSec)
        var chapterStart = 0.0
        var chapterStarts: [Double] = []

        let parsedChapters = (isStandardYouTube && parts.count >= 10 && !parts[9].isEmpty)
            ? parseChapters(parts[9])
            : []
        if isStandardYouTube,
           let resolved = resolveActiveChapter(
               chapters: parsedChapters,
               videoDuration: durationSec,
               currentTime: positionSec
           ) {
            let chapterTitle = cleanChapterTitle(resolved.chapter.title)
            if !chapterTitle.isEmpty, let chapterSecond = Int(exactly: resolved.chapter.start.rounded()) {
                let split = splitYouTubeArtistAndTitle(title: chapterTitle, fallbackArtist: artist)
                artist = split.artist
                title = split.title
                durationSec = resolved.duration
                positionSec = resolved.position
                chapterStart = resolved.chapter.start
                chapterStarts = parsedChapters.map(\.start)
                trackId = "\(trackId):ch:\(chapterSecond)"
            }
        } else if isStandardYouTube {
            let split = splitYouTubeArtistAndTitle(title: title, fallbackArtist: artist)
            artist = split.artist
            title = split.title
        }

        let track = TrackInfo(
            id: trackId,
            title: title,
            artist: artist,
            album: album,
            duration: durationSec,
            artworkURL: artworkURL,
            sourceBundleId: sourceBundleId
        )

        let snapshot = PlaybackSnapshot(
            isRunning: true,
            isPlaying: true,
            track: track,
            position: positionSec,
            playbackRate: playbackRate
        )
        let rawLiveURL = (parts.count >= 13 ? parts[12] : "").trimmingCharacters(in: .whitespacesAndNewlines)
        let liveURL = isSupportedMusicURL(rawLiveURL, includeYouTubeVideos: includeYouTubeVideos) ? rawLiveURL : nil
        return ParsedBrowserPayload(
            snapshot: snapshot,
            chapterStart: chapterStart,
            chapterStarts: chapterStarts,
            rawTitle: rawTitle,
            rawArtist: rawArtist,
            mediaId: isStandardYouTube || payloadHost == "music.youtube.com" ? mediaId : "",
            roundedDuration: rawRoundedDuration,
            liveURL: liveURL
        )
    }
}

final class BrowserMediaMonitor: @unchecked Sendable {
    struct BrowserTarget: Equatable {
        let bundleId: String
        let appName: String
        let isSafari: Bool
    }

    static let browsers: [BrowserTarget] = [
        BrowserTarget(bundleId: "com.google.Chrome", appName: "Google Chrome", isSafari: false),
        BrowserTarget(bundleId: "company.thebrowser.Browser", appName: "Arc", isSafari: false),
        BrowserTarget(bundleId: "com.brave.Browser", appName: "Brave Browser", isSafari: false),
        BrowserTarget(bundleId: "com.microsoft.edgemac", appName: "Microsoft Edge", isSafari: false),
        BrowserTarget(bundleId: "com.vivaldi.Vivaldi", appName: "Vivaldi", isSafari: false),
        BrowserTarget(bundleId: "com.operasoftware.Opera", appName: "Opera", isSafari: false),
        BrowserTarget(bundleId: "com.apple.Safari", appName: "Safari", isSafari: true),
        BrowserTarget(bundleId: "com.kagi.kagimacOS", appName: "Orion", isSafari: true),
    ]

    static let appleScriptTimeoutSeconds: Int = SpotifyMonitor.appleScriptTimeoutSeconds

    static func jsProbeSource(includeYouTubeVideos: Bool) -> String {
        let youtubeOriginClause = includeYouTubeVideos
            ? "||((h==='youtube.com'||h==='www.youtube.com')&&(location.pathname==='/watch'||location.pathname.indexOf('/watch/')===0))"
            : ""
        let youtubeChaptersBlock = includeYouTubeVideos
            ? "if((h==='www.youtube.com'||h==='youtube.com')&&m.duration>=600){var vid=new URLSearchParams(location.search).get('v');if(vid){var els=document.querySelectorAll('ytd-macro-markers-list-item-renderer');var cc=window.__barTuneChapters;if(cc&&cc.vid===vid&&cc.n===els.length&&cc.k>=2&&(Date.now()-cc.t)<15000){ch=cc.ch;}else{var gs=String.fromCharCode(29);var rs=String.fromCharCode(30);var items=Array.from(els).map(function(el){var lk=el.querySelector('a[href]');var hr=lk?lk.getAttribute('href'):'';if(hr.indexOf('v='+vid)===-1)return '';var ti=el.querySelector('h4, #details h4');var tm=el.querySelector('#time');var tt=ti?ti.textContent.trim():'';var ts=tm?tm.textContent.trim():'';return (tt&&ts)?(ts+rs+tt):'';}).filter(Boolean);ch=items.join(gs);if(items.length>=2&&items.length===els.length){window.__barTuneChapters={vid:vid,ch:ch,n:els.length,k:items.length,t:Date.now()};}}}}"
            : ""
        let youtubeAdCheck = includeYouTubeVideos
            ? "if((h==='youtube.com'||h==='www.youtube.com')&&document.querySelector('.html5-video-player.ad-showing'))return 'IDLE';"
            : ""
        return """
        (function(){try{var p=location.protocol;if(p!=='https:'&&p!=='http:')return 'IDLE';var h=(location.hostname||'').toLowerCase();var sup=['music.youtube.com','open.spotify.com','soundcloud.com','music.apple.com','listen.tidal.com','www.deezer.com','bandcamp.com','music.amazon.com'];var ok=sup.some(function(d){return h===d||h.endsWith('.'+d);})\(youtubeOriginClause);if(!ok)return 'IDLE';\(youtubeAdCheck)var ms=(typeof navigator!=='undefined'&&navigator.mediaSession)?navigator.mediaSession:null;if(ms&&ms.playbackState==='paused')return 'IDLE';var els=Array.from(document.querySelectorAll('video,audio')).filter(function(e){return !e.paused&&!e.ended&&!e.muted&&e.volume>0&&isFinite(e.duration)&&e.duration>0;});var m=els[0];if(!m)return 'IDLE';window.__barTuneActiveMedia=m;var md=(ms&&ms.metadata)?ms.metadata:null;var t=(md&&md.title)||document.title||'';var a=(md&&md.artist)||'';var al=(md&&md.album)||'';var art='';if(md&&md.artwork&&md.artwork.length){art=md.artwork[md.artwork.length-1].src||'';}var ch='';\(youtubeChaptersBlock)var id='browser:'+h+':'+t+'|'+a;var rid=new URLSearchParams(location.search).get('v')||'';var s=String.fromCharCode(31);return ['BROWSER','playing',id,t,a,al,String(m.duration),String(m.currentTime),art,ch,String(m.playbackRate),rid,location.href||''].join(s);}catch(e){return 'IDLE';}})()
        """
    }

    static var jsProbe: String {
        jsProbeSource(includeYouTubeVideos: true)
    }

    private static func escapeForAppleScript(_ js: String) -> String {
        js.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static let escapedJSWithYouTube: String = escapeForAppleScript(jsProbeSource(includeYouTubeVideos: true))
    private static let escapedJSWithoutYouTube: String = escapeForAppleScript(jsProbeSource(includeYouTubeVideos: false))

    struct ActiveBrowserTarget: Equatable {
        let browser: BrowserTarget
        let tab: BrowserTabDescriptor
        let trackId: String
        let expectedURL: String
        let chapterStart: Double
        var chapterStarts: [Double] = []
        var expectedMediaTitle: String = ""
        var expectedMediaArtist: String = ""
        var expectedMediaId: String = ""
        var expectedRoundedDuration: Int?
    }

    private struct ProbeScriptKey: Hashable {
        let bundleId: String
        let windowIndex: Int
        let tabIndex: Int
        let includeYouTubeVideos: Bool
    }

    private var compiledListScripts: [String: NSAppleScript] = [:]
    private var compiledProbeScripts: [ProbeScriptKey: NSAppleScript] = [:]
    private var compiledProbeOrder: [ProbeScriptKey] = []
    private(set) var lastActiveTab: ActiveBrowserTarget?

    private let listTabsHandler: ((BrowserTarget) -> [BrowserTabDescriptor])?
    private let probeTabHandler: ((BrowserTarget, BrowserTabDescriptor) -> String?)?
    private let now: () -> PlaybackClock.Instant
    private let automationConsent: AutomationConsentGate

    init(
        listTabs: ((BrowserTarget) -> [BrowserTabDescriptor])? = nil,
        probeTab: ((BrowserTarget, BrowserTabDescriptor) -> String?)? = nil,
        now: @escaping () -> PlaybackClock.Instant = PlaybackClock.now,
        automationConsent: AutomationConsentGate = AutomationConsentGate()
    ) {
        listTabsHandler = listTabs
        probeTabHandler = probeTab
        self.now = now
        self.automationConsent = automationConsent
    }

    func poll(runningBundleIds: Set<String>, includeYouTubeVideos: Bool = false) -> PlaybackSnapshot? {
        for browser in Self.browsers where runningBundleIds.contains(browser.bundleId) {
            automationConsent.ensureConsent(bundleId: browser.bundleId)
        }
        var skippedTab: (bundleId: String, tab: BrowserTabDescriptor)?
        if let active = lastActiveTab,
           runningBundleIds.contains(active.browser.bundleId),
           BrowserMediaParser.isSupportedMusicURL(active.expectedURL, includeYouTubeVideos: includeYouTubeVideos) {
            if let snapshot = probeAndRecord(
                tab: active.tab,
                in: active.browser,
                includeYouTubeVideos: includeYouTubeVideos
            ) {
                return snapshot
            }
            skippedTab = (active.browser.bundleId, active.tab)
        }
        for browser in Self.browsers where runningBundleIds.contains(browser.bundleId) {
            let skip = (skippedTab?.bundleId == browser.bundleId) ? skippedTab?.tab : nil
            if let snapshot = pollBrowser(browser, includeYouTubeVideos: includeYouTubeVideos, skipping: skip) {
                return snapshot
            }
        }
        if let active = lastActiveTab,
           !runningBundleIds.contains(active.browser.bundleId)
           || !BrowserMediaParser.isSupportedMusicURL(active.expectedURL, includeYouTubeVideos: includeYouTubeVideos) {
            lastActiveTab = nil
        }
        return nil
    }

    func pollBrowser(
        _ browser: BrowserTarget,
        includeYouTubeVideos: Bool = false,
        skipping skippedTab: BrowserTabDescriptor? = nil
    ) -> PlaybackSnapshot? {
        let tabs = listTabs(for: browser)
        for tab in tabs where BrowserMediaParser.isSupportedMusicURL(tab.url, includeYouTubeVideos: includeYouTubeVideos) {
            if let skippedTab,
               tab.windowIndex == skippedTab.windowIndex,
               tab.tabIndex == skippedTab.tabIndex {
                continue
            }
            if let snapshot = probeAndRecord(tab: tab, in: browser, includeYouTubeVideos: includeYouTubeVideos) {
                return snapshot
            }
        }
        return nil
    }

    private func probeAndRecord(
        tab: BrowserTabDescriptor,
        in browser: BrowserTarget,
        includeYouTubeVideos: Bool
    ) -> PlaybackSnapshot? {
        let t0 = now()
        guard let raw = probeTab(tab, in: browser, includeYouTubeVideos: includeYouTubeVideos) else {
            return nil
        }
        let t1 = now()
        guard let parsed = BrowserMediaParser.parsePayloadWithChapterStart(
            raw,
            sourceBundleId: browser.bundleId,
            includeYouTubeVideos: includeYouTubeVideos
        ) else {
            return nil
        }
        let effectiveURL = parsed.liveURL ?? tab.url
        let effectiveTab = BrowserTabDescriptor(
            windowIndex: tab.windowIndex,
            tabIndex: tab.tabIndex,
            url: effectiveURL
        )
        lastActiveTab = ActiveBrowserTarget(
            browser: browser,
            tab: effectiveTab,
            trackId: parsed.snapshot.track?.id ?? "",
            expectedURL: effectiveURL,
            chapterStart: parsed.chapterStart,
            chapterStarts: parsed.chapterStarts,
            expectedMediaTitle: parsed.rawTitle,
            expectedMediaArtist: parsed.rawArtist,
            expectedMediaId: parsed.mediaId,
            expectedRoundedDuration: parsed.roundedDuration
        )
        var snapshot = parsed.snapshot
        snapshot.sampledAt = PlaybackClock.Instant.midpoint(t0, t1)
        snapshot.roundTrip = t1.timeIntervalSince(t0)
        return snapshot
    }

    static func listTabsScriptSource(for browser: BrowserTarget) -> String {
        """
        with timeout of \(appleScriptTimeoutSeconds) seconds
            tell application "\(browser.appName)"
                set outLines to {}
                try
                    set allURLs to URL of every tab of every window
                    repeat with wi from 1 to count of allURLs
                        set winURLs to item wi of allURLs
                        repeat with ti from 1 to count of winURLs
                            set u to item ti of winURLs
                            if u is not missing value and u is not "" then
                                set end of outLines to (wi as string) & (character id 31) & (ti as string) & (character id 31) & u
                            end if
                        end repeat
                    end repeat
                on error number errNum
                    if errNum is -1712 then return ""
                    set wCount to count of windows
                    repeat with wi from 1 to wCount
                        try
                            set tCount to count of tabs of window wi
                            repeat with ti from 1 to tCount
                                try
                                    set u to URL of tab ti of window wi
                                    if u is not missing value and u is not "" then
                                        set end of outLines to (wi as string) & (character id 31) & (ti as string) & (character id 31) & u
                                    end if
                                on error number tabErrNum
                                    if tabErrNum is -1712 then return ""
                                end try
                            end repeat
                        on error number winErrNum
                            if winErrNum is -1712 then return ""
                        end try
                    end repeat
                end try
                set AppleScript's text item delimiters to (character id 30)
                set res to outLines as string
                set AppleScript's text item delimiters to ""
                return res
            end tell
        end timeout
        """
    }

    static func probeScriptSource(
        for browser: BrowserTarget,
        tab: BrowserTabDescriptor,
        includeYouTubeVideos: Bool = true
    ) -> String {
        let escapedJS = includeYouTubeVideos ? Self.escapedJSWithYouTube : Self.escapedJSWithoutYouTube
        if browser.isSafari {
            return """
            tell application "Safari"
                try
                    with timeout of \(appleScriptTimeoutSeconds) seconds
                        set res to do JavaScript "\(escapedJS)" in tab \(tab.tabIndex) of window \(tab.windowIndex)
                        if res is not missing value then return res
                    end timeout
                end try
            end tell
            return "IDLE"
            """
        }
        return """
        tell application "\(browser.appName)"
            try
                with timeout of \(appleScriptTimeoutSeconds) seconds
                    set res to execute tab \(tab.tabIndex) of window \(tab.windowIndex) javascript "\(escapedJS)"
                    if res is not missing value then return res
                end timeout
            end try
        end tell
        return "IDLE"
        """
    }

    private static func escapeForJSString(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
    }

    static func commandScriptSource(
        for command: PlaybackCommand,
        browser: BrowserTarget,
        tab: BrowserTabDescriptor,
        expectedURL: String? = nil,
        chapterStart: Double = 0.0
    ) -> String? {
        buildCommandScriptSource(
            for: command,
            target: ActiveBrowserTarget(
                browser: browser,
                tab: tab,
                trackId: "",
                expectedURL: expectedURL ?? "",
                chapterStart: chapterStart
            ),
            preActionGuardJS: ""
        )
    }

    private static func buildCommandScriptSource(
        for command: PlaybackCommand,
        target: ActiveBrowserTarget,
        preActionGuardJS: String
    ) -> String? {
        let browser = target.browser
        let tab = target.tab
        let expectedURL: String? = target.expectedURL.isEmpty ? nil : target.expectedURL
        let chapterStart = target.chapterStart
        let actionJS: String
        switch command {
        case .playPause:
            actionJS = "m.paused ? m.play() : m.pause();"
        case let .seek(seconds):
            let clamped = (seconds.isFinite && seconds > 0) ? seconds : 0.0
            let offset = (chapterStart.isFinite && chapterStart > 0) ? chapterStart : 0.0
            let absolute = max(0.0, clamped + offset)
            let formatted = String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), absolute)
            actionJS = "m.currentTime = \(formatted);"
        case .nextTrack:
            actionJS = """
            const b = document.querySelector('tp-yt-paper-icon-button.next-button, .next-button, .ytp-next-button, [data-testid="control-button-skip-forward"], .skipControl__next, button[aria-label="Next"], button[aria-label="Next Song"]'); if (b) b.click();
            """
        case .previousTrack:
            actionJS = """
            const b = document.querySelector('tp-yt-paper-icon-button.previous-button, .previous-button, .ytp-prev-button, [data-testid="control-button-skip-back"], .skipControl__previous, button[aria-label="Previous"], button[aria-label="Previous Song"]'); if (b) b.click();
            """
        }
        let urlGuard: String
        if let expectedURL, !expectedURL.isEmpty {
            let escapedURL = escapeForJSString(expectedURL)
            urlGuard = "if (location.href !== '\(escapedURL)') return;"
        } else {
            urlGuard = ""
        }
        let guardedAction = preActionGuardJS.isEmpty ? actionJS : "\(preActionGuardJS) \(actionJS)"
        let js = "(() => { \(urlGuard) const m = (window.__barTuneActiveMedia && window.__barTuneActiveMedia.isConnected) ? window.__barTuneActiveMedia : document.querySelector('video, audio'); if (m) { \(guardedAction) } })()"
        let escapedJS = escapeForAppleScript(js)
        if browser.isSafari {
            return """
            tell application "Safari"
                try
                    with timeout of \(appleScriptTimeoutSeconds) seconds
                        do JavaScript "\(escapedJS)" in tab \(tab.tabIndex) of window \(tab.windowIndex)
                    end timeout
                end try
            end tell
            """
        }
        return """
        tell application "\(browser.appName)"
            try
                with timeout of \(appleScriptTimeoutSeconds) seconds
                    execute tab \(tab.tabIndex) of window \(tab.windowIndex) javascript "\(escapedJS)"
                end timeout
            end try
        end tell
        """
    }

    static func currentChapterInterval(chapterStart: Double, chapterStarts: [Double]) -> (start: Double, end: Double?, previous: Double?)? {
        guard chapterStarts.count >= 2 else { return nil }
        let sorted = chapterStarts.sorted()
        guard let currentIndex = sorted.firstIndex(of: chapterStart) else { return nil }
        let currentEnd = sorted.indices.contains(currentIndex + 1) ? sorted[currentIndex + 1] : nil
        let previous = currentIndex > 0 ? sorted[currentIndex - 1] : nil
        return (chapterStart, currentEnd, previous)
    }

    private static func chapterIntervalGuardJS(start: Double, end: Double?) -> String {
        let locale = Locale(identifier: "en_US_POSIX")
        let minCurrent = String(format: "%.3f", locale: locale, max(0.0, start))
        let upperClause: String = if let end, end.isFinite {
            " || m.currentTime >= \(String(format: "%.3f", locale: locale, end))"
        } else {
            ""
        }
        return "if (m.currentTime < \(minCurrent)\(upperClause)) return;"
    }

    private static func liveMediaIdentityGuardJS(target: ActiveBrowserTarget) -> String {
        if !target.expectedMediaId.isEmpty {
            let escapedMediaId = escapeForJSString(target.expectedMediaId)
            return "const liveRid = new URLSearchParams(location.search).get('v') || ''; if (liveRid !== '\(escapedMediaId)') return;"
        }
        guard !target.expectedMediaTitle.isEmpty else { return "" }
        let escapedTitle = escapeForJSString(target.expectedMediaTitle)
        let escapedArtist = escapeForJSString(target.expectedMediaArtist)
        var clauses: [String] = [
            "const md = (navigator.mediaSession && navigator.mediaSession.metadata) ? navigator.mediaSession.metadata : null;",
            "const liveTitle = (md && md.title) || document.title || '';",
            "const liveArtist = (md && md.artist) || '';",
            "if (liveTitle !== '\(escapedTitle)' || liveArtist !== '\(escapedArtist)') return;",
        ]
        if let expectedDur = target.expectedRoundedDuration, expectedDur > 0 {
            clauses.append("if (!isFinite(m.duration) || Math.round(m.duration) !== \(expectedDur)) return;")
        }
        return clauses.joined(separator: " ")
    }

    static func guardedCommandScriptSource(for command: PlaybackCommand, target: ActiveBrowserTarget) -> String? {
        if let plan = chapterSkipPlan(
            command: command,
            chapterStart: target.chapterStart,
            chapterStarts: target.chapterStarts
        ) {
            return chapterSkipScriptSource(
                plan: plan,
                browser: target.browser,
                tab: target.tab,
                expectedURL: target.expectedURL
            )
        }
        let preActionGuardJS: String = switch command {
        case .nextTrack, .previousTrack, .seek:
            if let interval = currentChapterInterval(
                chapterStart: target.chapterStart,
                chapterStarts: target.chapterStarts
            ) {
                chapterIntervalGuardJS(start: interval.start, end: interval.end)
            } else {
                liveMediaIdentityGuardJS(target: target)
            }
        case .playPause:
            ""
        }
        return buildCommandScriptSource(
            for: command,
            target: target,
            preActionGuardJS: preActionGuardJS
        )
    }

    struct ChapterSkipPlan: Equatable {
        let target: Double
        let currentStart: Double
        let currentEnd: Double?
    }

    static func chapterSkipPlan(
        command: PlaybackCommand,
        chapterStart: Double,
        chapterStarts: [Double]
    ) -> ChapterSkipPlan? {
        guard let interval = currentChapterInterval(chapterStart: chapterStart, chapterStarts: chapterStarts) else { return nil }
        let destination: Double?
        switch command {
        case .nextTrack:
            destination = interval.end
        case .previousTrack:
            destination = interval.previous
        case .playPause, .seek:
            return nil
        }
        guard let destination else { return nil }
        return ChapterSkipPlan(target: destination, currentStart: interval.start, currentEnd: interval.end)
    }

    static func chapterSkipTarget(
        command: PlaybackCommand,
        chapterStart: Double,
        chapterStarts: [Double]
    ) -> Double? {
        chapterSkipPlan(command: command, chapterStart: chapterStart, chapterStarts: chapterStarts)?.target
    }

    static func chapterSkipScriptSource(
        plan: ChapterSkipPlan,
        browser: BrowserTarget,
        tab: BrowserTabDescriptor,
        expectedURL: String?
    ) -> String {
        let clamped = (plan.target.isFinite && plan.target > 0) ? plan.target : 0.0
        let locale = Locale(identifier: "en_US_POSIX")
        let formatted = String(format: "%.3f", locale: locale, clamped)
        let minCurrent = String(format: "%.3f", locale: locale, max(0.0, plan.currentStart))
        let upperClause: String = if let currentEnd = plan.currentEnd, currentEnd.isFinite {
            " || m.currentTime >= \(String(format: "%.3f", locale: locale, currentEnd))"
        } else {
            ""
        }
        let actionJS = "if (m.currentTime < \(minCurrent)\(upperClause)) return; m.currentTime = \(formatted); if (m.paused) { const p = m.play(); if (p && p.catch) p.catch(() => {}); }"
        let urlGuard: String
        if let expectedURL, !expectedURL.isEmpty {
            let escapedURL = escapeForJSString(expectedURL)
            urlGuard = "if (location.href !== '\(escapedURL)') return;"
        } else {
            urlGuard = ""
        }
        let js = "(() => { \(urlGuard) const m = (window.__barTuneActiveMedia && window.__barTuneActiveMedia.isConnected) ? window.__barTuneActiveMedia : document.querySelector('video, audio'); if (m) { \(actionJS) } })()"
        let escapedJS = escapeForAppleScript(js)
        if browser.isSafari {
            return """
            tell application "Safari"
                try
                    with timeout of \(appleScriptTimeoutSeconds) seconds
                        do JavaScript "\(escapedJS)" in tab \(tab.tabIndex) of window \(tab.windowIndex)
                    end timeout
                end try
            end tell
            """
        }
        return """
        tell application "\(browser.appName)"
            try
                with timeout of \(appleScriptTimeoutSeconds) seconds
                    execute tab \(tab.tabIndex) of window \(tab.windowIndex) javascript "\(escapedJS)"
                end timeout
            end try
        end tell
        """
    }

    func sendCommand(
        _ command: PlaybackCommand,
        runningBundleIds: Set<String>,
        expectedTrackId: String? = nil,
        scriptRunner: ((String) -> Void)? = nil
    ) {
        guard let active = lastActiveTab,
              runningBundleIds.contains(active.browser.bundleId)
        else { return }
        automationConsent.ensureConsent(bundleId: active.browser.bundleId)
        if let expectedTrackId, active.trackId != expectedTrackId {
            return
        }
        let source = Self.guardedCommandScriptSource(for: command, target: active)
        guard let source else { return }
        if let scriptRunner {
            scriptRunner(source)
            return
        }
        guard let script = NSAppleScript(source: source) else { return }
        var error: NSDictionary?
        script.executeAndReturnError(&error)
    }

    private func listTabsScript(for browser: BrowserTarget) -> NSAppleScript? {
        if let cached = compiledListScripts[browser.bundleId] {
            return cached
        }
        guard let compiled = NSAppleScript(source: Self.listTabsScriptSource(for: browser)) else { return nil }
        compiledListScripts[browser.bundleId] = compiled
        return compiled
    }

    private func probeScript(
        for browser: BrowserTarget,
        tab: BrowserTabDescriptor,
        includeYouTubeVideos: Bool
    ) -> NSAppleScript? {
        let key = ProbeScriptKey(
            bundleId: browser.bundleId,
            windowIndex: tab.windowIndex,
            tabIndex: tab.tabIndex,
            includeYouTubeVideos: includeYouTubeVideos
        )
        if let cached = compiledProbeScripts[key] {
            if let idx = compiledProbeOrder.firstIndex(of: key) {
                compiledProbeOrder.remove(at: idx)
                compiledProbeOrder.append(key)
            }
            return cached
        }
        let source = Self.probeScriptSource(for: browser, tab: tab, includeYouTubeVideos: includeYouTubeVideos)
        guard let compiled = NSAppleScript(source: source) else { return nil }
        if compiledProbeScripts.count >= 32, let oldest = compiledProbeOrder.first {
            compiledProbeOrder.removeFirst()
            compiledProbeScripts.removeValue(forKey: oldest)
        }
        compiledProbeScripts[key] = compiled
        compiledProbeOrder.append(key)
        return compiled
    }

    private func listTabs(for browser: BrowserTarget) -> [BrowserTabDescriptor] {
        if let listTabsHandler {
            return listTabsHandler(browser)
        }
        guard let script = listTabsScript(for: browser) else { return [] }
        var error: NSDictionary?
        let result = script.executeAndReturnError(&error)
        guard error == nil, let raw = result.stringValue else { return [] }
        return BrowserMediaParser.parseTabList(raw)
    }

    private func probeTab(
        _ tab: BrowserTabDescriptor,
        in browser: BrowserTarget,
        includeYouTubeVideos: Bool
    ) -> String? {
        if let probeTabHandler {
            return probeTabHandler(browser, tab)
        }
        guard let script = probeScript(for: browser, tab: tab, includeYouTubeVideos: includeYouTubeVideos) else { return nil }
        var error: NSDictionary?
        let result = script.executeAndReturnError(&error)
        guard error == nil else { return nil }
        return result.stringValue
    }
}
