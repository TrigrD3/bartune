# Lyric Timing Editor

The `Lyric Timing Editor` window times lyrics by hand for the song that is playing: load its lines, stamp each line or word while listening, fine-tune, and save them as the song's Custom lyrics. A per-song `Source` picker chooses between Default, Custom and Automatic lyrics. Edits undo and redo with ⌘Z and ⇧⌘Z.

## Sub-features

- `editor-open` opens the window from the status menu or from Settings → `Lyrics` → `Edit Lyric Timing…`.
- `editor-load` keeps the playing song's lines loaded on open, offers `Load Now Playing` if a new track starts over an unsaved draft, or loads pasted text (`Paste Plain Lyrics…`).
- `editor-source` picks the song's lyric source (`Source`: Default, Custom, Automatic).
- `editor-save` saves Custom lyrics (`Save Custom`); the overlay then shows them and the lyrics offset turns off for them.
- `editor-delete` removes Custom lyrics (`Delete Custom…`) behind a confirmation.
- `editor-transport` offers Previous Track, Back 5 seconds, play and pause, Forward 5 seconds, Next Track and Loop.
- `editor-undo` undoes and redoes edits.

## How to get to it (user POV)

- Status menu → `Edit Lyric Timing…`.
- Settings → `Lyrics` → `Custom Timing` → `Edit Lyric Timing…`.

## Driving it with bartune-verify

Preconditions:

- Baseline from the [map](./README.md); no full screen app in front (`$V doctor`).

- **Open and read lines.** Run `$V click "Edit Lyric Timing…"`, then `$V windows`. A window titled `Lyric Timing Editor` is listed. Run `$V shot editor-open "Lyric Timing Editor"`, then `$V describe "Lyric Timing Editor"`: the outline lists `Lines (6)` with the six fixture lines and their timestamps.
- **Nudge and undo.** Run `$V press "Lyric Timing Editor" "Nudge line 1 later by 0.1 seconds"`; `$V describe "Lyric Timing Editor"` shows `0:01.10` for line 1. Press `Nudge line 1 earlier by 0.1 seconds` to restore `0:01.00`.
- **Save Custom.** Run `$V press "Lyric Timing Editor" "Save Custom"`. A file appears under `.verify-bartune/run/home/Library/Application Support/com.arya.BarTune/custom-lyrics/`, and `$V menu` shows `Lyrics Offset: Off for Custom Lyrics (off)`.
- **Delete Custom.** Run `$V press "Lyric Timing Editor" "Delete Custom…"`; a confirmation names what goes. Confirm it with `$V press "Lyric Timing Editor" Delete`. The file is gone and the offset line reads `Lyrics Offset: 0.0s (off)`.

## Gotchas

- With the fixture, transport and seek buttons do nothing: the fixture clock keeps running. Stamping still follows the fixture's position.
- Saving writes only inside the run's home folder; the installed app's Custom lyrics are elsewhere and untouched.
- Closing the window with unsaved changes asks to discard them; answer with `press`.
- While any app is full screen, the status menu is out of reach and `click` and `press` stop with `'<app>' is full screen`. Wait until no app is full screen; the editor has no other entry point that leaves the owner's Space alone.
