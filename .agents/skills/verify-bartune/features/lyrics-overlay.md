# Lyrics overlay

A dark bar over the left of the menu bar, beside the notch, shows the current lyric line while music plays: a visualizer on the left, the line with a karaoke sweep that fills each word as it is sung, and the scrolling track title with elapsed time on the right. It fades out on hover, while menus are open, and (by default) in full screen.

## Sub-features

- `overlay-line` shows the line due at the playback position and moves to the next line on time.
- `overlay-sweep` fills sung text word by word; Animation settings add Word Pop, Typing Caret and Sung Text Glow.
- `overlay-visualizer` draws the visualizer at the left edge (`Show Visualizer`): an Animated loop, or with Motion set to `Reacts to Music`, levels from the player's audio. BarTune Dev never taps a player; it draws a fixed fixture pattern instead.
- `overlay-track` scrolls `<artist> — <title>` and shows elapsed `m:ss` at the right edge (`Show Track Title in Bar`, `Show Elapsed Time`).
- `overlay-toggle` hides and shows with the status menu's `Show Lyrics`.
- `overlay-menu-hide` fades out while a menu is open.
- `overlay-hover` reacts to the pointer over the left menu bar per Hover Mode (`Cursor Spotlight`, `Hide Entire Bar`).
- `overlay-fullscreen` hides over full screen apps (`Hide in Fullscreen / auto-hidden menu bar`, on by default).

## How to get to it (user POV)

- Play a song with lyrics; the bar appears on the left of the menu bar.
- Settings tabs `General` (display, hover), `Appearance` (theme, bar, text, visualizer) and `Animation` (sweep, transitions) change how it looks.

## Driving it with bartune-verify

Preconditions:

- Baseline from the [map](./README.md); `$V doctor` reports `overlay visible`.

- **Line on time.** Run `$V wait-fixture 8` and `$V shot overlay-line-2`. The bar reads `Second fixture line sweeps word by word` with the first words filled, and the elapsed time reads about `0:07`.
- **Next line.** Run `$V wait-fixture 13` and `$V shot overlay-line-3`. The bar reads `Third line checks the karaoke caret`, partly filled, elapsed about `0:12`.
- **Track and visualizer.** The same screenshots show the visualizer bars at the left and part of `BarTune Dev — Verify Fixture` with the elapsed time at the right.
- **Reacts to Music.** Open Settings → `Appearance` and press `Reacts to Music`. `$V describe Appearance` shows `Status` reading `Following the music`. Run `$V shot overlay-live-1`, wait a second, run `$V shot overlay-live-2`: the bar heights differ between the two shots. Press `Animated` to restore the default.
- **Hide and show.** Run `$V click "Show Lyrics"`; `$V windows` no longer lists a layer `26` window with alpha above 0, and `$V shot x` fails with `no on-screen 'overlay' window`. Run `$V click "Show Lyrics"` again; `$V shot overlay-back` succeeds.
- **Menu open hides it.** Run `$V open-menu`, then `$V windows`: the layer `26` window is gone or at alpha 0 while a layer `101` menu window is listed. Run `$V close-menu`; the overlay returns.
- **A setting changes it.** Follow [Settings](./settings.md) `settings-appearance`, then compare `shot` before and after.

## Gotchas

- `shot overlay` captures BarTune Dev's own overlay window by ID. A full-screen or region capture would also show the installed BarTune's overlay, drawn in the same place.
- `describe` cannot read the overlay text: the bar exposes no accessibility text. The proof is the screenshot, timed with `wait-fixture`.
- The track title scrolls, so its visible part differs between screenshots.
- Hover drives need the pointer over the menu bar, which means moving the owner's pointer; leave `overlay-hover` unverified unless the owner agrees, and say so.
- BarTune Dev starts in `Animated`, so the fixture's levels show only after pressing `Reacts to Music`. Never pair `Reacts to Music` with `launch --live`: that taps the real player and asks the owner for System Audio Recording.
- The fixture plays even with every player closed. Proving that the overlay follows a real player's position needs `launch --live` ([Players and audio sync](./players-and-audio-sync.md)).
- `launch` refuses while any app is full screen, so every overlay recipe waits until none is. Before that guard existed, a BarTune Dev launched over a full-screen app showed its overlay there although `Hide in Fullscreen` is on by default, while the installed BarTune, launched earlier, stayed hidden; that launch case is unconfirmed.
