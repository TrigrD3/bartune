<p align="center">
  <img src="docs/logo.png" width="144" height="144" alt="BarTune App Icon" />
</p>

<h1 align="center">BarTune</h1>

<p align="center">
  <strong>Real-time karaoke lyrics in your macOS menu bar — tucked cleanly to the left of the MacBook notch.</strong><br/>
  Zero window overlap. Zero accounts or API keys. Built natively in Swift.
</p>

<p align="center">
  <a href="https://github.com/TrigrD3/bartune/releases/latest"><img src="https://img.shields.io/github/v/release/TrigrD3/bartune?label=Release" alt="Latest Release" /></a>
  <a href="https://github.com/TrigrD3/bartune/actions/workflows/ci.yml"><img src="https://github.com/TrigrD3/bartune/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
  <a href="https://github.com/TrigrD3/bartune/actions/workflows/codeql.yml"><img src="https://github.com/TrigrD3/bartune/actions/workflows/codeql.yml/badge.svg" alt="CodeQL" /></a>
  <a href="https://github.com/TrigrD3/bartune/actions/workflows/secret-scan.yml"><img src="https://github.com/TrigrD3/bartune/actions/workflows/secret-scan.yml/badge.svg" alt="Secret Scan" /></a>
  <a href="https://coderabbit.ai"><img src="https://img.shields.io/coderabbit/prs/github/TrigrD3/bartune?utm_source=oss&utm_medium=github&utm_campaign=TrigrD3%2Fbartune&labelColor=171717&color=FF570A&label=CodeRabbit" alt="CodeRabbit Pull Request Reviews" /></a>
  <br/>
  <img src="https://img.shields.io/badge/macOS-14.2%2B-black?logo=apple" alt="macOS 14.2+" />
  <img src="https://img.shields.io/badge/Swift-5.9%2B-F05138?logo=swift&logoColor=white" alt="Swift 5.9+" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-GPLv3-blue.svg" alt="GPLv3 License" /></a>
</p>

<p align="center">
  <img src="docs/preview.gif" width="840" alt="BarTune preview — real-time karaoke lyrics tucked beside the MacBook notch" />
  <br/>
  <sub><a href="docs/preview.mp4">Watch full 1080p 60fps preview (MP4)</a></sub>
</p>

---

## Why BarTune?

Most desktop lyrics apps float over your editor, browser tabs, or terminal. **BarTune** lives strictly inside the unused menu bar space to the left of your MacBook notch (`NSScreen.auxiliaryTopLeftArea`), smoothly sweeping lyrics in sync with your music — and instantly stepping aside the moment your cursor hovers over app menus.

## Highlights

- **Tucked beside the notch.** BarTune occupies only the unused menu bar space to the left of your MacBook notch (`NSScreen.auxiliaryTopLeftArea`), so it never floats over your editor, browser, or terminal.
- **Steps aside on hover.** Pick **Cursor Spotlight** to peek only the menu item under your pointer, or **Hide Entire Bar** to reveal the full app menu bar on hover.
- **Works across desktop and web players.** Tracks **Spotify** and **Apple Music** natively, and falls back to **YouTube Music, Spotify Web, SoundCloud, and Apple Music Web** in Chrome, Arc, Brave, Edge, or Safari. Ordinary **YouTube** videos (including Chapters) are opt-in.
- **Word-level karaoke sync and audio alignment.** Pulls millisecond **NetEase YRC** lyrics with **LRCLIB** fallback, and can optionally align lyrics to the playing audio using **Lyrics Alignment**, which aligns the fetched lyrics to the audio instead of transcribing them (Apple silicon; Settings downloads **BarTune Music Aligner** (519 MB), a Core ML conversion of mrfakename's w2v-BERT 2.0 music lyrics CTC model (MIT), itself fine-tuned from Meta's w2v-BERT 2.0 (MIT), built by `scripts/convert-music-lyrics-aligner.py` in a **Neural Engine** version (default, less memory and power) and a **GPU** version (slightly more accurate and faster); either or both can be downloaded and removed, and the older MMS forced-aligner model (CC BY-NC 4.0) keeps working until one is installed; it keeps every line it aligns confidently, later plays listen only for the lines still missing, and the sync badge shows Synced once every line is aligned). Lyrics Alignment refines its word timings with the captured vocal waveform: held notes keep a word lit until the singer lets go, words placed in silence are dropped, and a line the model heard less clearly is still kept when the voice comes in right where it starts. With **Syllable Timing** on, it sweeps each syllable on its own note (Korean, Chinese and Latin-script lyrics; Japanese stays word by word). Synced timings are cached on disk so repeat plays load without recalculating, with a toggleable sync badge in the lyrics bar. A song synced with a different alignment model than the one now in use shows its saved timing and re-syncs in the background.
- **Manual Lyric Timing Editor.** Open **Edit Lyric Timing…** from the menu bar (or **Open Editor…** in Settings → Lyrics) to tap-to-time lines and words by hand, drag boundaries on a timeline overlaid with the captured vocal waveform, loop a line or song with built-in transport controls, preview Romaji, undo and redo edits with **⌘Z** / **⇧⌘Z**, and save a **Custom** lyric source per track. Taps are timed to the sound you hear, after output latency, and the track's timing offset is never applied to Custom lyrics.
- **Translation and offline romanization.** Translate lyrics into your preferred language (cached locally) or turn on offline **Japanese → Romaji**, **Korean → Romanized**, and **Chinese → Pinyin** for sing-along readability.
- **Offline cache you can inspect.** Stores fetched lyrics, translations, audio-synced timings, and per-track timing offsets locally with a configurable cache limit, a searchable **Cached Songs** list (inspect, reveal in Finder, or remove individual songs), and a separate **Clear Audio Sync** action that keeps fetched, translated, and custom lyrics intact.
- **Custom themes, visualizers, and live diagnostics.** Choose from 5 visualizer styles (**Bars, Wave, Dots, Vinyl, Note**), album-art accent or backdrop themes, custom highlight colors and typography, Launch at Login, macOS permission status indicators, live/average CPU and memory metrics (**About → Diagnostics**), and audio sync diagnostics (**Audio Sync → Advanced**) in a 7-pane Settings window (`⌘,`) that remembers the last pane, plus signed, SHA-256-verified updates with one-click **Install & Relaunch** (for non-Homebrew installs) from **About**.

## Install

### Homebrew (Recommended)

Requires **macOS 14.2 (Sonoma)+** on **Apple Silicon** (Intel Macs can build from source below).

```bash
brew install --cask TrigrD3/tap/bartune
```

### Build from Source

Requires **macOS 14.2 (Sonoma)+** and **Swift 5.9+** (Xcode or Xcode Command Line Tools).

```bash
git clone https://github.com/TrigrD3/bartune.git
cd bartune
chmod +x build.sh
./build.sh --install
open -a BarTune
```

## Settings (`⌘,`)

BarTune runs as a lightweight menu bar utility (`LSUIElement`) with a 7-pane native macOS Settings window:

| Tab | Options |
| :--- | :--- |
| **General** | Launch at Login, Media Sources (Browser Music and Include YouTube Videos toggles, Automation permission status for Spotify, Apple Music and supported browsers, and a **What leaves your Mac** disclosure for NetEase and LRCLIB), Display & Hover (Display, Hide in Fullscreen, On Hover: *Cursor Spotlight* + width slider, or *Hide Entire Bar*) |
| **Appearance** | Live Preview, Theme (*System*, *Album Accent*, *Album Tint*; Sung Text Color presets & custom), Bar (Background Opacity, Corner Radius, Show Track Title), Text (Font, Weight, Size), Visualizer (Show & Animate, Style *Bars / Wave / Dots / Vinyl / Note*, Color, Width) |
| **Animation** | Karaoke Sweep Highlight with Sung Text Glow, Word Pop and Typing Caret (disabled while the sweep is off), Line Transition (*Subtle*, *Slide*, *Blur Fade*, *Pop*, *Push*, *None*; Speed, Start Early), Smoothness (*Low CPU 15 fps* vs *High Precision* at 30, 60 or 120 fps, capped to what the display can show) |
| **Lyrics** | Translation & Target Language, Romanization (*Japanese / Korean / Chinese*), Timing (offset for the current track's fetched lyrics, output latency compensation), Custom Timing (**Open Editor…** for the Lyric Timing Editor) |
| **Audio Sync** | Sync Lyrics to Audio (Lyrics Alignment), status, System Audio Recording permission, Re-sync Audio, Per-Syllable Highlighting, lyrics-bar sync badge, Models (required alignment model, Neural Engine or GPU with a preferred-model picker, and optional vocal isolation model, each with Download and Remove; Isolate Vocals *Off / Automatic / On*, default Off, where Automatic and On need the vocal isolation model and Off is always available), collapsed **Advanced** section with diagnostics and model licences |
| **Storage** | Cached song & audio-synced counts, storage usage, cache limit, Reveal in Finder, **Clear Audio Sync Cache** and **Clear Offline Cache** (grouped apart, each confirmed), searchable **Cached Songs** list (inspect, reveal in Finder, remove) |
| **About** | Installed version, **Update Channel** (*Stable* releases or *Latest from main*), **Check for Updates**, DMG download verified by SHA-256 and BarTune's release signature, with **Install & Relaunch** (in-place update for non-Homebrew installs; `Reveal in Finder` / `Open DMG` for Homebrew installs), GitHub links, collapsed **Diagnostics** section with live & average CPU/memory usage. Also reachable from the version label under the sidebar. |

## Permissions

- **Automation (Spotify / Apple Music / Browsers):** On first launch, macOS prompts for Automation access so BarTune can read the current track and playback position. Manage this anytime under **System Settings → Privacy & Security → Automation**.
- **System Audio Recording (Optional):** Only needed if you turn on **Sync Lyrics to Audio** (*Audio Sync* pane). BarTune captures system playback audio only — never your microphone.
- **Browser Music (Optional):** To read playback from YouTube Music or web players, enable **Allow JavaScript from Apple Events** once in your browser:
  - **Chrome / Arc / Brave / Edge:** *View → Developer → Allow JavaScript from Apple Events*
  - **Safari:** *Safari → Settings → Advanced → Show features for web developers*, then *Develop → Allow JavaScript from Apple Events*

## Contributing

Contributions are welcome! See [CONTRIBUTING.md](CONTRIBUTING.md) for local setup, Conventional Commits, and testing guidelines.

The audio-sync pipeline includes optional vocal isolation for Lyrics Alignment. BarTune uses SigSep's Open-Unmix UMX-HQ vocals-only model (5.96 MB download), with 8-bit Core ML weights and a spectral mask applied in Swift. In *Automatic* mode it runs only for tracks whose saved alignment locked under 40% of at least 10 attempted lines, including when that track is re-synced. If the model is unavailable or isolation fails, alignment continues with the full mix. Build the model package with `scripts/convert-vocal-separator.py`, following the local setup and usage pattern in `scripts/convert-lyrics-aligner.py`.

## License

GNU General Public License v3.0 (GPLv3) — see [LICENSE](LICENSE).
