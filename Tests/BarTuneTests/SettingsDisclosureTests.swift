@testable import BarTune
import XCTest

final class SettingsDisclosureTests: XCTestCase {
    func testBrowserMediaDisclosureIdentifiesExternalLyricsRecipientsAndFields() {
        XCTAssertEqual(SettingsView.privacyDisclosureTitle, "What leaves your Mac")
        let disclosure = SettingsView.browserMediaDisclosure.lowercased()
        XCTAssertTrue(disclosure.contains("netease"))
        XCTAssertTrue(disclosure.contains("music.163.com"))
        XCTAssertTrue(disclosure.contains("lrclib"))
        XCTAssertTrue(disclosure.contains("lrclib.net"))
        XCTAssertTrue(disclosure.contains("title"))
        XCTAssertTrue(disclosure.contains("artist"))
        XCTAssertTrue(disclosure.contains("album"))
        XCTAssertTrue(disclosure.contains("duration"))
        XCTAssertTrue(disclosure.contains("youtube.com/watch"))
        XCTAssertTrue(disclosure.contains("allow javascript from apple events"))
    }

    func testTranslationDisclosureIdentifiesGoogleTranslateAndSentFields() {
        let disclosure = SettingsView.translationDisclosure.lowercased()
        XCTAssertTrue(disclosure.contains("google translate"))
        XCTAssertTrue(disclosure.contains("translate.googleapis.com"))
        XCTAssertTrue(disclosure.contains("lyric"))
        XCTAssertTrue(disclosure.contains("target language"))
        XCTAssertTrue(disclosure.contains("on your mac"))
        XCTAssertTrue(disclosure.contains("translation languages"))
        XCTAssertTrue(
            disclosure.contains("other than your target language"),
            "The disclosure must state that only passages in a language other than the target go on-device"
        )
    }

    func testDestructiveDialogsIdentifyWhatIsDeleted() {
        let aligner = SettingsView.removeAlignmentModelMessage(
            modelName: "GPU", sizeDescription: "519 MB", fallbackName: "Neural Engine"
        ).lowercased()
        XCTAssertTrue(aligner.contains("permanently deletes"))
        XCTAssertTrue(aligner.contains("gpu alignment model"))
        XCTAssertTrue(aligner.contains("519 mb"))
        XCTAssertTrue(aligner.contains("audio sync will use the neural engine model"))
        let lastModel = SettingsView.removeAlignmentModelMessage(
            modelName: "older", sizeDescription: "274 MB", fallbackName: nil
        ).lowercased()
        XCTAssertTrue(lastModel.contains("older alignment model"))
        XCTAssertTrue(lastModel.contains("audio sync will stop working"))

        let separator = SettingsView.removeVocalSeparatorMessage.lowercased()
        XCTAssertTrue(separator.contains("permanently deletes"))
        XCTAssertTrue(separator.contains("vocal isolation model"))

        let offline = SettingsView.clearOfflineCacheMessage(cachedSongCount: 3, syncedSongCount: 2).lowercased()
        XCTAssertTrue(offline.contains("permanently delete"))
        XCTAssertTrue(offline.contains("3 cached songs"))
        XCTAssertTrue(offline.contains("2 audio-synced tracks"))
        XCTAssertTrue(offline.contains("custom lyrics and downloaded models are kept"))

        let audioSync = SettingsView.clearAudioSyncCacheMessage(syncedSongCount: 4).lowercased()
        XCTAssertTrue(audioSync.contains("permanently delete"))
        XCTAssertTrue(audioSync.contains("4 audio-synced tracks"))
        XCTAssertTrue(audioSync.contains("fetched lyrics, translations, and custom lyrics are kept"))

        let limit = SettingsView.lowerCacheLimitMessage(limitTitle: "250 songs", removalCount: 5).lowercased()
        XCTAssertTrue(limit.contains("permanently delete"))
        XCTAssertTrue(limit.contains("5 oldest cached songs"))
        XCTAssertTrue(limit.contains("250 songs"))

        let song = SettingsView.removeCachedSongMessage(title: "Midnight City", artist: "M83").lowercased()
        XCTAssertTrue(song.contains("permanently delete"))
        XCTAssertTrue(song.contains("cached lyrics"))
        XCTAssertTrue(song.contains("audio sync data"))
        XCTAssertTrue(song.contains("midnight city — m83"))

        let singularSong = SettingsView.removeCachedSongMessage(title: "Solo", artist: "").lowercased()
        XCTAssertTrue(singularSong.contains("\"solo\""))
    }
}
