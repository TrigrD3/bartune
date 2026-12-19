# BarTune

## Project Structure

```
VERSION                    # App version (single source of truth, read by build.sh & release.yml)
Package.swift              # SwiftPM manifest (macOS 14.2+, BarTune executable + BarTuneTests)
Sources/BarTune/           # Native Swift macOS menu-bar app
  main.swift               # App entry point
  DebugPlaybackFixture.swift # Debug builds only: `BARTUNE_DEBUG_FIXTURE` plays one fixture track in place of every player (Play/Pause pauses it; skip and seek do nothing), seeds its lyrics, and feeds the visualizer a repeatable level pattern instead of tapping a player, for the verify-bartune skill
  AppDelegate.swift        # Menu bar status item, hidden main menu routing ⌘,/⌘Q/⌘W/⌘M and Edit shortcuts (⌘Z/⌘X/⌘C/⌘V/⌘A), app lifecycle
  OverlayWindowController.swift # Left-of-notch overlay window (auxiliaryTopLeftArea) & hover/spotlight mask
  FullscreenSpaceDetection.swift # Window manager space type (private CGS API, dlsym-resolved at runtime so a missing symbol falls back to the gap check; a lone "Main" entry covers "Displays have separate Spaces" off) behind Hide in Fullscreen: a fullscreen Space keeps the menu bar gap in NSScreen.visibleFrame, so the space type decides when the gap check cannot
  LyricsOverlayView.swift  # Menu bar overlay container, line transitions, spotlight mask, visualizer (Core Animation: Animated loop, or live levels eased at 15/30 fps), and track marquee
  KaraokeSweepSchedule.swift # Pure keyframe schedule (progress, scroll, caret waiting, word pop) and ScheduleKey for the karaoke sweep
  KaraokeSweepView.swift   # Core Animation CALayer renderer driving the karaoke sweep, scroll, caret, and word pop at display rate
  LyricsState.swift        # Observable state & persisted user preferences
  PlaybackClock.swift      # Monotonic playback clock (`ContinuousClock.Instant`) for extrapolation, poll midpoints, and staleness checks
  MainModeScheduling.swift # Menu-safe timers & Combine delivery (fire in every run loop mode, not just .default)
  SpotifyMonitor.swift     # Event-driven AppleScript playback monitor (Spotify, Apple Music, browser fallback)
  AutomationConsentGate.swift # One TCC consent ask per automation target before its first Apple Event, so the target's permission prompt is not closed by the 2 s event timeout
  BrowserMediaMonitor.swift # Browser tab music monitor (YouTube Music, YouTube, Spotify Web, SoundCloud, Apple Music Web)
  LyricsFetcher.swift      # NetEase YRC & LRCLIB lyrics fetching and caching
  LyricsMatcher.swift      # NetEase & LRCLIB candidate ranking (title/artist/duration match, karaoke/cover/remix and instrumental detection) and fan-annotated line cleanup
  LyricsDiskCache.swift    # On-disk lyrics & translation cache (song limit, default 1000), in-memory LRU cache, per-song cache removal
  LyricsTranslator.swift   # Lyric line translation on the Mac via Apple's Translation framework (macOS 26+, downloaded language pairs only), else Google Translate's `translate_a/single` endpoint, with memory & disk caches
  HTTPUserAgent.swift      # `URLRequest.setBarTuneUserAgent(version:)`, the one place requests set `BarTune/<version> (macOS)`
  CustomLyricsStore.swift  # Application Support persistence for user-timed Custom lyrics & per-song source resolution
  LyricTimingSession.swift # Pure tap-stamping, word-splitting, nudging & duration-derivation model for the timing editor
  LyricTimingEditorView.swift # Manual Lyric Timing Editor window (tap-to-time lines/words on the heard clock, player position − output latency, while seeks stay in player time; fine-tune, per-song source picker, snapshot undo/redo ⌘Z/⇧⌘Z)
  AudioSyncManager.swift   # Audio sync orchestrator: Process Tap capture, track/playback handling, 12 s chunked Lyrics Alignment runs, vocal isolation, model load/release
  AudioLyricsAligner.swift # Audio sync engine/status types, LyricsAudioAligner (recognized words → lyric line timing), AudioSyncedLyricsCache on-disk records, `AudioSyncRecordStamp` (the outdated rule playback and Storage share, read from a record by byte search, not decoding), lyrics language detection
  LyricsForcedAligner.swift # Lyrics Alignment engine: CTC Viterbi of lyrics over a Core ML acoustic model (Neural Engine by default; a model's `bartune.*` metadata carries its own vocabulary — native-script letters fed straight to the aligner, kana/pinyin readings for Han it does not know — plus an onset shift and spike allowance; the MMS fallback romanizes, using ICU Any-Latin for scripts without a romanizer); syllable splits (Hangul, hanzi, Latin vowel groups) for Syllable Timing
  AudioChroma.swift        # Bounded 12-bin chroma profiles for Lyrics Alignment audio chunks; recovers timing for repeated passages against same-lyric locked lines
  AudioSyncDiagnostics.swift # Live audio sync diagnostics (Settings → Audio Sync → Advanced, unified log `audio-sync`); Copy Diagnostics writes the report to the pasteboard and flips the button to "Copied" for `copiedLabelDuration`
  AudioOutputLatency.swift  # CoreAudio default-output latency monitoring for the overlay and timing editor clocks (and the visualizer's delay)
  ProcessTapAudioCapture.swift # Core Audio Process Tap capture: `ProcessTapHub` shares one tap per player among its consumers (Audio Sync, the visualizer) so a player is never tapped twice; Audio Sync's consumer resamples to target rate mid/side; tracks dynamic processes & HAL route changes
  VisualizerLevelAnalyzer.swift # Pure visualizer audio analysis: FFT bands, auto-gain, attack/release smoothing, bass pulse, multi-band spectral flux beat detector (`beatPulse`, `beatCount`); latency-delayed level timeline; per-style poses
  VisualizerAudioFeed.swift # Reacts to Music: when the visualizer or menu bar pet listens (shared tap meter sink), its status, and the silence/permission fallback to the Animated loop
  MenuBarPetSprites.swift  # Code-baked 18x16 pixel-art sprite tables (Cat, Dog, Duck, Frog, Slime; 9 poses each) and 6x6 particle icons (notes, sparkle, dust, z) & RGBA CGImage renderer with adaptive Light/Dark outlines
  MenuBarPetEngine.swift   # Pure menu bar pet state machine driven by the music (fast/slow energy, beats, bass kicks; a 40-beat phrase in Animated mode): walk, sprint, jam, drop tricks, chill, wake-up, notch crossing, sleep with z on live silence; per-character motion profiles; headroom-aware leaps, squash, tilt and a 3-slot particle pool, all clamped inside the bar and clear of blocked lyrics overlay bounds
  MenuBarPetWindowController.swift # Transparent, click-through menu-bar-level window & CALayer host for the roaming pet and its 3 reused particle layers (tracks visible lyrics bounds from OverlayWindowController and keeps out of the Space for Icons setting's width (`menuBarPetStatusAreaWidth`, default 400 pt) at the right end of the bar, over the clock and menu bar icons), plus the 54 pt Settings preview host view
  VocalSeparator.swift     # Optional Open-Unmix UMX-HQ isolation, shared stereo gain and spectral masks, resampling, and download-time Core ML compilation
  VocalWaveform.swift      # Voice-band vocal envelope (stereo centre-weighted) and word timing refinement for silence gating and held notes
  VocalPitch.swift         # Background vDSP/YIN pitch and harmonicity contour for held-note endings and vocal onset locking
  Models.swift             # TrackInfo, LyricLine, WordTimestamp, LRC/YRC parsers, `NSRegularExpression.literal` for regexes written in source
  AlbumArtColorExtractor.swift # Dominant/accent color extraction from album artwork
  Romanizer.swift          # Offline Japanese → Romaji conversion via CFStringTokenizer, plus kana readings for kanji the aligner model does not know
  SettingsView.swift       # SwiftUI Settings window
  WindowPresentation.swift # How Settings, the timing editor and the Re-sync Audio alert come forward; debug `BARTUNE_BACKGROUND_WINDOWS=1` (verify-bartune) and any XCTest run keep them behind the owner's app, never activating or taking key focus
  StatusTextColors.swift   # Status text colors: system orange and green in Dark, darkened in Light to clear WCAG 4.5:1 (#430, #444, #460)
  StorageSettingsView.swift # Settings → Storage: cache summary, clear actions, and the cached songs list (a lazy `List`) with Up to Date / Outdated audio-sync badges and an All | Outdated filter; observes only the cache stats, not `LyricsState`
  AppUpdater.swift         # GitHub Releases update check & DMG download, verified by SHA-256 and the release's Ed25519 `.sig` against a built-in public key (About tab)
  AppInstaller.swift       # Install & Relaunch: mounts the verified DMG, swaps BarTune.app in place (not for Homebrew installs)
Tests/BarTuneTests/        # XCTest unit tests (LRCParserTests, BrowserMediaParserTests, etc.)
Casks/
  bartune.rb               # Homebrew Cask template synced to TrigrD3/homebrew-tap on v* tags
scripts/
  lint.sh                  # Runs SwiftFormat (--lint), SwiftLint (strict via .swiftlint.yml, plus .swiftlint-baseline.json), SendableClosureCaptures check, and repo checks (map, minimum macOS, no microphone usage description, no comments); --files lints only given or changed Swift files; --repo-only runs the repository checks (see Enforced Rules)
  check-claude-map.sh      # Fails when a file under Sources/BarTune, scripts or .github/{workflows,scripts} has no line in this map, or the map names a missing Swift file
  check-min-macos.sh       # Fails when a doc states a macOS version below Package.swift's minimum (docs/index.html and README.md: below the minimum of the release VERSION names), the site names a release other than VERSION, or build.sh's LSMinimumSystemVersion differs from Package.swift's
  README.md                # Model conversion scripts: what each builds, its pinned environment, and how to publish the result
  convert-lyrics-aligner.py # Builds LyricsAligner.mlpackage (MMS forced-aligner → Core ML, 8-bit), the older Lyrics Alignment model
  convert-music-lyrics-aligner.py # Builds the Neural Engine and GPU alignment models (w2v-BERT 2.0 music lyrics CTC → Core ML, 8-bit) users pick between
  convert-vocal-separator.py # Converts SigSep Open-Unmix UMX-HQ vocals-only model to an 8-bit Core ML package for optional vocal isolation
  check-no-comments.py     # Fails with file:line on any comment in tracked Swift, JavaScript, shell and Python files (Python docstrings included) other than the allowed tool directives (see No comments)
  export-coverage.sh       # CI LCOV export; fails when the test binary, profdata, or report is missing
  fetch-jamendolyrics.sh   # Downloads JamendoLyrics (word-annotated, Creative Commons audio; never commit it) for AlignmentEvalTests
  mutation-check.py        # Diff-scoped mutation check on added Sources/ statements (used locally and by CI `mutation` job)
  test_mutation_check.py   # Unit tests for scripts/mutation-check.py (python3 -m unittest)
  test_check_no_comments.py # Unit tests for scripts/check-no-comments.py (python3 -m unittest)
  playback-clock-report.py # Per-track summary of the `playback-clock` debug log (overlay clock vs player position per poll)
  hooks/commit-msg         # Local Conventional Commits git hook
  hooks/pre-commit         # Local git hook: runs lint.sh --files on the staged content of staged Swift files
build.sh                   # Release .app packager (--install for /Applications, --dmg for dist/*.dmg); `BARTUNE_BUNDLE_ID`, `BARTUNE_BUILD_CONFIGURATION` and `BARTUNE_APP_BUNDLE` package the verify-bartune debug copy instead, which --install and --dmg refuse
.github/
  PULL_REQUEST_TEMPLATE.md # PR body sections every PR fills in (see Git Workflow)
  release.yml              # GitHub release-notes category configuration
  filters.yml              # Shared dorny/paths-filter config (skips macOS jobs on docs-only PRs)
  dependabot.yml           # Weekly dependency updates for github-actions (Package.swift has no dependencies)
  workflows/ci.yml         # CI: changes -> lint + test + codecov + .app bundle verification + diff-scoped mutation check (macos-26); repo-checks on every PR, docs-only included
  workflows/release.yml    # Release: changes -> read-only DMG build; v* tags publish GitHub Release + Homebrew tap, pushes to main refresh the "Latest (main)" pre-release
  workflows/codeql.yml     # CodeQL security analysis for Swift & GitHub Actions
  workflows/secret-scan.yml # Gitleaks secret scan & local machine path check on PRs and pushes to main
  workflows/pr-title.yml   # Enforces Conventional Commits on PR titles
  workflows/dependabot-auto-merge.yml # Enables auto-merge for Dependabot patch/minor PRs
  workflows/issue-severity-labeler.yml # Auto-labels issue severity from template dropdown or keyword fallback
  scripts/build-release-notes.mjs # Generates descriptive stable release notes from PR Release note/Summary sections + install steps + merged PRs; warns on notes a later PR rewrote (tested with node --test)
  scripts/classify-issue-severity.mjs # Pure issue severity classifier (tested with node --test)
  scripts/sign-release.mjs # Writes <dmg>.sig, an Ed25519 signature of the DMG's SHA-256 digest, with the UPDATE_SIGNING_KEY secret (tested with node --test)
  scripts/ci-workflows.test.mjs # Workflow permission & coverage-export checks (node --test, not run in CI)
.codecov.yml               # Soft-gated Codecov coverage reporting config
.agents/skills/verify-bartune/ # Verification skill (Codex and Claude Code): SKILL.md, scripts/bartune-verify + ax.swift, fixture.json, features/ map
.claude/
  settings.json            # Project Claude Code hooks (PostToolUse/Stop Swift lint; Stop also runs lint.sh --repo-only)
  hooks/swift-lint.sh      # Runs lint.sh --files on edited/changed Swift files for Claude Code hooks
  skills/verify-bartune    # Symlink to .agents/skills/verify-bartune, where Claude Code looks for project skills
```

## Pipeline

```
Spotify / Apple Music (AppleScript + distributed notifications)
  ↳ Fallback when idle: BrowserMediaMonitor (Chrome, Arc, Brave, Edge, Safari — Web Media Session + <video>/<audio>)
  → SpotifyMonitor (track metadata, position, AppleScript latency compensation, interpolation timer)
  → LyricsFetcher (NetEase YRC word-level sync → LRCLIB enhanced/standard LRC fallback; LRCLIB rows NetEase's LRC times within 0.15 s are marked corroborated, and unlocked alignment guesses on them yield to that timing; an instrumental version, marked by the title word or LRCLIB's `instrumental` flag on the exact match, gets no lyrics, while karaoke and off-vocal versions keep the original's)
  → Models (LRCParser / YRC) + Romanizer (CFStringTokenizer) + AlbumArtColorExtractor
  ↳ Audio sync (optional): Core Audio Process Taps stereo capture → optional Open-Unmix vocal isolation (full-mix fallback) → Lyrics Alignment words + VocalWaveform loudness + VocalPitch harmonicity + AudioChroma profiles → word refinement → LyricsAudioAligner → vocal onset locking & repeat timing recovery
  ↳ Visualizer (optional, Reacts to Music): the same shared tap (`ProcessTapHub`, one tap per player) → VisualizerMeterSink (mono mix at the tap's rate) → VisualizerLevelAnalyzer → VisualizerLevelStore → overlay visualizer, drawn one output latency late; Animated loop while it can't hear the player
  → LyricsState (observable state, lyrics offset (fetched lyrics only; Custom lyrics are never shifted), hover/theme/precision/browser prefs)
  → OverlayWindowController + LyricsOverlayView (left-of-notch menu bar karaoke sweep)
```

## Setup

```bash
# Build, package, and install to /Applications/BarTune.app
chmod +x build.sh
./build.sh --install
open -a BarTune

# Enable the local git hooks once per clone (Conventional Commits, lint of staged Swift files)
git config core.hooksPath scripts/hooks
```

## Key Commands

```bash
# Build & run tests
# Never pipe a test run into `tail`/`head`/`grep` to shorten it: the shell reports
# the *last* command's status, so `... | tail -60` exits 0 on a red suite.
# Redirect to a file (`> /tmp/run.log 2>&1`) or enable `set -o pipefail` instead.
swift build
swift test

# Score audio sync against annotated songs (opt-in, skipped without the env var; needs the
# Lyrics Alignment model installed). Run it on main and on a branch to compare an audio sync change.
scripts/fetch-jamendolyrics.sh <dir> English
BARTUNE_EVAL_DIR=<dir> swift test --filter AlignmentEvalTests > <log> 2>&1

# Lint & format check (matches CI)
bash scripts/lint.sh

# Same check on the given Swift files only; with no paths, the ones changed since HEAD (staged, unstaged, untracked)
bash scripts/lint.sh --files [path ...]

# Auto-format Swift sources & tests
swiftformat Sources Tests

# Run diff-scoped mutation check locally against origin/main
python3 scripts/mutation-check.py --base origin/main --head HEAD

# Build release BarTune.app
./build.sh

# Build and install to /Applications/BarTune.app
./build.sh --install

# Build release DMG + SHA-256 in dist/
./build.sh --dmg
```

## Distribution

- `VERSION` is the single source of truth for the stable release version (read by `build.sh` and `release.yml`); only `BARTUNE_RELEASE=1` builds (stable `v*` releases) report it. Every other build follows the newest `vX.Y.Z` tag: `X.Y.(Z + commits since that tag)`, e.g. `v0.4.0` + 15 commits = `0.4.15`, restarting at `0.5.0` once `v0.5.0` is tagged. Because PATCH numbers belong to builds from main, stable releases bump MINOR or MAJOR (`X.Y.0`); a stable patch release would make later main builds sort below builds already shipped. `build.sh` also stamps `CFBundleVersion` (total commit count), `BarTuneGitCommit` (short hash) and `BarTuneReleaseChannel` (`stable`/`dev`); never hand-edit those Info.plist values.
- Stable releases are on-demand only via `.github/workflows/release.yml`: either push a `vX.Y.Z` tag (matching `VERSION`, or the job fails) or run **Build & Release DMG** via `workflow_dispatch` with `publish: true`. This builds `BarTune-X.Y.Z.dmg` + `.sha256` + `.sig` (see the signing rule below), generates descriptive release notes via `.github/scripts/build-release-notes.mjs` (pulling each merged PR's `## Release note`, else `## Summary`, install/upgrade steps, and full merged PR list), creates the GitHub Release, and updates `Casks/bartune.rb` in `TrigrD3/homebrew-tap` (using `HOMEBREW_TAP_TOKEN`; without that secret the tap step is skipped, so `brew upgrade` won't see the release). A tag with a nonzero PATCH fails the job (see the rule above). PR bodies are read at release time, and a note goes stale when a later PR in the same release rewrites that PR's code, so the release job emits a `Release note may be stale` warning for any PR with under half its added source lines left; before tagging, check those (and any later PR that changed earlier behaviour) and add a `## Release note` section to the merged PR to correct its line.
- Pushes to `main` build `BarTune-X.Y.Z.dmg` (version per the rule above) and replace the assets of the rolling `dev` pre-release ("Latest (main)"), moving the `dev` tag to that commit. A queued run superseded by a newer push may be skipped, and a rerun of a commit older than the current `dev` tag publishes nothing. Being a pre-release, it never becomes `/releases/latest` and never reaches Homebrew; the in-app updater reads it only on the *Latest from main* channel.
- The in-app updater keeps only DMGs signed by the project's release key, because the SHA-256 comes from the same release and an ad-hoc `codesign` signature proves nothing. `publish-stable` and `publish-main` run `.github/scripts/sign-release.mjs`, which signs the DMG's 32-byte SHA-256 digest with the Ed25519 private key (PEM) in the `UPDATE_SIGNING_KEY` secret and writes `BarTune-X.Y.Z.dmg.sig` (one base64 line), uploaded beside the `.dmg` and `.sha256`. Both jobs fail without that secret; the `build` job runs PR code and never gets it. Before keeping a download, the app checks the `.sig` against the public key in `AppUpdateService.releasePublicKey` and refuses a missing or invalid one. An install accepts only the key it was built with, so to rotate the key, first ship a release signed with the old key that carries the new public key, then change the secret.
- Raising the minimum macOS needs a prior release whose installer already refuses bundles with a newer `LSMinimumSystemVersion`: `AppInstaller.install` throws `requiresNewerSystem` before replacing anything, so on a Mac that is too old the update fails cleanly instead of leaving an app that won't open. Ship that guard (on the dev and stable channels) before the release that raises the minimum.
- The site (`docs/index.html`) describes the stable release in `VERSION`, not main: it names that release (hero line and JSON-LD `softwareVersion`) and states its minimum macOS; only the Build from Source panel, which builds main, states `Package.swift`'s. README follows the same rule: its badge and Homebrew line state the release's minimum, its Build from Source line `Package.swift`'s. `check-min-macos.sh` fails otherwise, and the stable release job runs it again, so the commit that bumps `VERSION` updates the site too. While a raised minimum is unreleased, the script's `RELEASE_MIN` list holds the site and README to the released one (v0.14.0 runs on macOS 13.0), and the next `VERSION` bump ends that entry.
- PRs targeting `main` run the DMG build as a CI check. Only the `publish-stable` and `publish-main` jobs get `contents: write`; the `build` job that runs PR code stays read-only.
- Users install via `brew install --cask TrigrD3/tap/bartune`.

## Git Workflow

- **Branch protection:** `main` is protected — never push directly to `main`. Always open a pull request and merge after required checks (`lint`, `test`, `Conventional PR Title`) pass.
- **Issue tracking:** before starting work on a new feature, create a GitHub issue for it and link the pull request to that issue (e.g., `Closes #<number>`).
- **Issue format:** follow the forms in `.github/ISSUE_TEMPLATE/` (blank issues are disabled; questions go to Discussions). Titles are `[Bug] <plain description>` or `[Feature] <plain description>`; Conventional Commits apply to PR titles and commits, not issues. When filing with `gh issue create`, reproduce the form's `### <Label>` headings so `issue-severity-labeler.yml` can read `### Severity`.
- **Issue labels:** one type (`bug`, `enhancement`, `documentation`), one `severity: *` for bugs, one or more `area: *` (audio-sync, aligner, playback-monitor, lyrics-fetch, parser, translation, overlay, settings, build, ci), plus `privacy`, `performance`, `needs-verification` (found by code reading, unconfirmed) or `needs-triage` (set by the forms; remove once reviewed) where they apply.
- **Conventional Commits:** `<type>(<scope>): <description>` — types: `feat`, `fix`, `docs`, `style`, `refactor`, `perf`, `test`, `chore`, `build`, `ci`, `revert`. Enforced in CI (`pr-title.yml`) and locally (`scripts/hooks/commit-msg`).
- **Scopes:** `app`, `test`, `build`, `ci`, `docs`, `deps`.
- **Atomic commits:** one logical change per commit. Fold review fixes into the commit they belong to (`git commit --fixup` + `git rebase --autosquash`).
- **Stage explicitly:** `git add <file1> <file2>` — avoid blanket `git add -A` on dirty trees.
- **Verify first:** run `swift test`, `bash scripts/lint.sh`, and `./build.sh` before committing Swift changes.
- **PR body:** follow `.github/PULL_REQUEST_TEMPLATE.md` for every PR, including ones opened with `gh pr create --body`: keep its headings (Summary, What changed and why, Tests, AI assistance, Checklist) and fill them per `CONTRIBUTING.md` → Tests.
- **Commit body:** document the *why* for non-trivial changes (architecture decisions, rejected alternatives).
- **Hygiene:** no AI tool trailers (`Co-Authored-By:` for assistants, session links) in commit messages; no local machine paths in code, tests, or PR text.
- **Contributor workflow:** before committing, read `CONTRIBUTING.md` if you haven't this session.

## Conventions

- All code and UI text in English.
- Keep implementations simple — avoid over-engineering and premature abstractions.
- **No comments:** code carries no comments: no `//`, `///` or `/* */` in Swift (`MARK`, doc comments and `TODO`s included) no `//` or `/* */` in JavaScript (`.js`, `.mjs`), no `#` comments in shell or Python scripts, and no Python docstrings (a string a script prints, such as usage text, is a named constant). YAML and other config files may keep comments. Say it with names, types and tests; put the why in the commit body or PR. Only these machine-read directives are allowed, written exactly so:
  - `#!/usr/bin/env bash`, `#!/usr/bin/env sh`, `#!/usr/bin/env python3`, `#!/usr/bin/env node`, `#!/bin/bash` or `#!/bin/sh` as a script's first line, with nothing after it
  - `// swift-tools-version: <version>` as `Package.swift`'s first line
  - `// swiftlint:disable <rule> [<rule> ...]`, `// swiftlint:disable:next|:this|:previous <rule> [<rule> ...]` and `// swiftlint:enable <rule> [<rule> ...]`, rule names only and only under `Sources/` and `Tests/`, where SwiftLint rejects a name that is not a rule; the reason goes in the PR body
  - `// mutation-exempt: <reason>, expires YYYY-MM-DD, approved by @TrigrD3`, only under `Sources/` (the only code `scripts/mutation-check.py` mutates), with a reason of at most 80 characters and no comma; the tool reads it only on lines a PR adds, and only the owner writes the approval

## Maintaining This File

- **Placement:** a line belongs here only if an agent working in any area needs it without being told to look.
- **Content:** state the current rule and why it holds. Incident stories belong in issues and commit messages.
- **Upkeep:** a change that alters documented behaviour updates this file in the same commit, rewriting or removing stale text in place. `scripts/check-claude-map.sh` fails on a file missing from the Project Structure map, not on a stale description. Keep each fact in one place and point to it from anywhere else (`AGENTS.md` is symlinked to `CLAUDE.md`).

## Cross-Cutting Rules

- Test each behaviour at the cheapest layer that can falsify it: pure parser/model/romanizer unit tests in `Tests/BarTuneTests/` first before manual UI verification.
- A new test must fail without the production change it verifies (enforced on PRs by `scripts/mutation-check.py` / CI `mutation` job; the owner exempts non-testable lines with `// mutation-exempt`, see No comments); use non-default inputs when verifying settings.
- **Prove it in the running app:** before saying a change to what users see or do works, run the `verify-bartune` skill (`.agents/skills/verify-bartune/SKILL.md`) and report its evidence. It runs BarTune Dev, an isolated debug copy, beside the owner's installed BarTune, which agents leave running and unchanged.
- **Destructive UI confirmation:** Any destructive or irreversible UI action (clearing caches, deleting saved files/entries, resetting multi-field configurations) must present a confirmation dialog (`.alert` / `.confirmationDialog`) explaining what will be removed before mutating state or disk.

## Critical Notes

- **Minimum OS & Swift:** `Package.swift` targets `.macOS("14.2")` with `swift-tools-version: 5.9`; `build.sh` sets `LSMinimumSystemVersion` to `14.2` (`scripts/check-min-macos.sh` checks `build.sh` and docs against `Package.swift`, and the site and README against the release `VERSION` names; see Distribution). CI and release workflows run on `macos-26` (Apple Silicon).
- **Linting:** CI runs `bash scripts/lint.sh --format-only` and `swiftlint lint --baseline .swiftlint-baseline.json`; `strict: true` in `.swiftlint.yml` makes warnings fail every run, so no `--strict` flag is needed. Run `bash scripts/lint.sh` locally before committing Swift changes. `swiftlint_version` in `.swiftlint.yml` pins SwiftLint (any other version refuses to run) and CI installs that release's checksum-verified binary, so a SwiftLint bump changes `.swiftlint.yml` and `SWIFTLINT_VERSION`/`SWIFTLINT_SHA256` in `ci.yml` together. `force_try` and `regex_literal_helper` are on, so build regexes written in source with `NSRegularExpression.literal(pattern:options:)` (`Models.swift`), which stops with a `fatalError` on an invalid pattern.
- **Permissions:** BarTune is an `LSUIElement` menu-bar utility that requires macOS Automation (`NSAppleEventsUsageDescription`) access to query Spotify, Apple Music, and supported browsers (browsers also need *Allow JavaScript from Apple Events* enabled).
- **Signing keeps permissions:** macOS ties System Audio Recording and Speech grants to the signing certificate (ad hoc: to the exact binary). `build.sh` re-signs with the certificate `/Applications/BarTune.app` already carries, else Developer ID, else Apple Development; CI DMGs (and the in-app updater's main-channel builds) are ad-hoc, so installing one over a locally signed app, or the reverse, asks for those permissions again.
- **Locale-safe AppleScript parsing:** Playback position parsing must handle comma-decimal locales (`en_ID`, `de_DE`, `uk_UA`, etc.).
- **Dependabot Auto-Merge:** `.github/workflows/dependabot-auto-merge.yml` enables GitHub auto-merge (`--rebase`) for patch and minor Dependabot PRs once required status checks pass.

## Enforced Rules

Each rule below fails a check instead of waiting for review. `bash scripts/lint.sh` runs them all. `--repo-only` runs in CI's `repo-checks` job (docs-only PRs too), in the pre-commit hook on the index, and in the Claude Code Stop hook. SwiftLint rules run in CI's `lint` job, the pre-commit hook and both Claude Code hooks. An exception goes on the offending line as `// swiftlint:disable:next <rule>` (no reason text; see No comments), with the reason in the PR body.

| Rule | Enforced by |
|---|---|
| Every file under `Sources/BarTune`, `scripts`, `.github/workflows` and `.github/scripts` has a Project Structure line, and the map names no missing Swift file | `scripts/check-claude-map.sh` (`lint.sh --repo-only`) |
| No doc states a macOS version below `Package.swift`'s minimum (`docs/index.html` and `README.md`: below the minimum of the release `VERSION` names, which the site must name), and `build.sh`'s `LSMinimumSystemVersion` equals it | `scripts/check-min-macos.sh` (`lint.sh --repo-only`, and the stable release job in `release.yml`) |
| BarTune never opens a microphone: no input APIs, no sub-device in the tap's aggregate device (`LiveProcessTapBackend.aggregateDeviceDescription`), no `NSMicrophoneUsageDescription` | SwiftLint `no_microphone_input` and `lint.sh --repo-only` |
| Code carries no comments other than the directives listed under No comments | `scripts/check-no-comments.py` (`lint.sh --repo-only`; self-tests in `scripts/test_check_no_comments.py`, run by CI's `lint` job) |
| Requests set the User-Agent only with `URLRequest.setBarTuneUserAgent(version:)` (`HTTPUserAgent.swift`) | SwiftLint `user_agent_owner` |
| No `SendableClosureCaptures` warnings in `Sources/` or `Tests/` | `-Xswiftc -Werror -Xswiftc SendableClosureCaptures` (`lint.sh`, `build.sh`, CI `test` job) |
| Regexes written in source use `NSRegularExpression.literal(pattern:options:)` (`Models.swift`) | SwiftLint `regex_literal_helper` |
| Only `WindowPresentation` activates BarTune, makes a window key or orders one front, so `swift test` never puts a window over the owner's app; tests that attach sheets host their window with `keepBehindOtherAppsWindows()` (`Tests/BarTuneTests/TestWindows.swift`), because `beginSheet` lifts its parent | SwiftLint `window_focus_owner` and `WindowPresentationTests` |
| Main-thread timers and Combine deliveries stay active while menus are open (`MainModeScheduling.swift`) | SwiftLint `menu_safe_scheduling` |
| Shared `waitUntil`/`assertStaysTrue` (`Tests/BarTuneTests/TestWaiting.swift`); no copied wait helpers or `Thread.sleep` in tests | SwiftLint `tests_shared_wait` (`.swiftlint.yml`, `--baseline .swiftlint-baseline.json`) |
| Tests inject `InMemoryUserDefaults()` and private `NotificationCenter()` instead of system defaults/notification centers | SwiftLint `tests_no_live_system` (`.swiftlint.yml`) and required `userDefaults`/`defaults` parameters on `LyricsState` and `AppUpdaterModel` |
| New/changed tests must fail without the added `guard`/`if`/early `return`/call lines they verify (and kill consistently on 3 isolated reruns) | `scripts/mutation-check.py` and CI `mutation` job (`.github/workflows/ci.yml`) |
