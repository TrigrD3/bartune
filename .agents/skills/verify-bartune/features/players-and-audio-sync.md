# Players and audio sync

BarTune follows what Spotify, Apple Music or a supported browser tab is playing, fetches its lyrics from NetEase or LRCLIB, can translate or romanize them, and can sync them to the song's audio. These paths need the owner's players, macOS permissions, downloaded models or the network, so the fixture run leaves them out; each one is reachable only with the precondition named below.

## Sub-features

- `players-native` follows Spotify and Apple Music through AppleScript, with transport from the status menu.
- `players-browser` follows YouTube Music, Spotify Web, SoundCloud and Apple Music Web tabs in Chrome, Arc, Brave, Edge and Safari.
- `lyrics-fetch` fetches lyrics for a real track from NetEase and LRCLIB.
- `lyrics-translate` adds a translated line (Settings → `Lyrics` → `Translate Lyrics`).
- `audio-sync` aligns lyrics to captured audio (Settings → `Audio Sync` → `Sync lyrics to the song's audio`).

## How to get to it (user POV)

- Play a song in Spotify, Music or a supported browser tab.
- Turn on `Translate Lyrics` or audio sync in Settings.

## Driving it with bartune-verify

Preconditions:

- The owner has agreed to the run: it controls their music and shows permission prompts on their screen.

- **Real player.** Run `$V cleanup`, then `$V launch --live`. macOS asks the owner to allow `BarTune` to control each running player. With music playing, `$V menu` shows `<artist> — <title>` of their track and the overlay shows its lyrics (`$V shot live-overlay`).
- **Transport.** Run `$V click "Pause"`; the player pauses and `$V menu` shows `Play`. Run `$V click "Play"` to resume.
- **Translation.** In a fixture or live run, open Settings → `Lyrics`, press `Translate Lyrics` and pick a `Target Language`. A second line appears under the lyric (`$V shot overlay-translated`). Google Translate receives the lyric text unless Apple's on-device pair for that language is downloaded.
- **Audio sync.** Unreachable in a fixture run: it needs Screen & System Audio Recording access for `com.arya.BarTune.dev`, an alignment model downloaded into the run's home folder, and real audio. Report it as unverified with those reasons, or verify with `swift test` and `AlignmentEvalTests` (see `CLAUDE.md`).

## Gotchas

- Every grant macOS records belongs to `com.arya.BarTune.dev` and an ad hoc signature, so a rebuild may ask again.
- `--live` with nothing playing shows `Not Playing` and no overlay; that is the expected idle state, not a failure.
- Browser following needs *Allow JavaScript from Apple Events* in the browser.
