# Status menu

The `music.note` item in the menu bar opens BarTune's only menu: the current track, transport, lyrics visibility, hover behaviour, the per-track lyrics offset, the two windows and Quit. Its overlay fades out while this menu is open.

## Sub-features

- `menu-track` shows `<artist> — <title>`, or `Not Playing`, as a disabled first item.
- `menu-transport` offers Play or Pause (titled by the playback state), Next Track and Previous Track.
- `menu-show-lyrics` toggles the overlay; checked while lyrics show.
- `menu-hover` picks the Hover Mode: `Cursor Spotlight` or `Hide Entire Bar`, one checked.
- `menu-offset` shows `Lyrics Offset: <seconds to two decimals>` (`0.00s`, `+0.05s`, `-0.05s`) and changes it with `Lyrics 0.05s Earlier`, `Lyrics 0.05s Later` and `Reset Offset`.
- `menu-resync` offers `Re-sync Audio…`, enabled only while audio sync is on for the current track.
- `menu-windows` opens Settings (`Settings…`) and the editor (`Edit Lyric Timing…`).
- `menu-quit` quits with `Quit BarTune`.

## How to get to it (user POV)

- Click the `music.note` item in the menu bar.
- Show Lyrics also has ⌘L and Settings ⌘, while the menu is open.

## Driving it with bartune-verify

Preconditions:

- Baseline from the [map](./README.md); `$V doctor` shows `menu track: BarTune Dev — Verify Fixture`.

- **Read the menu.** Run `$V menu`. The first line is `BarTune Dev — Verify Fixture (off)`, then `Pause`, `Next Track`, `Previous Track`, `✓ Show Lyrics`, `Hover Mode` with `✓ Cursor Spotlight` indented, `Lyrics Offset: 0.00s (off)`, the offset items, `Re-sync Audio… (off)`, `Edit Lyric Timing…`, `Settings…`, `Quit BarTune`.
- **See the open menu.** Run `$V open-menu`, `$V shot status-menu-open menu`, then `$V close-menu`. The screenshot shows the items `$V menu` listed.
- **Nudge the offset.** Run `$V click "Lyrics 0.05s Later"`, then `$V menu`. The offset line reads `Lyrics Offset: -0.05s (off)` (later lyrics subtract from the lookup time). Run `$V click "Reset Offset"`; it reads `Lyrics Offset: 0.00s (off)` again.
- **Hide lyrics.** Run `$V shot status-menu-lyrics-on`, then `$V click "Show Lyrics"`. `$V menu` shows `Show Lyrics` without `✓`, and `$V shot status-menu-lyrics-off` fails with `no on-screen 'overlay' window`. Run `$V click "Show Lyrics"` again to restore it.
- **Hover Mode.** Run `$V click "Hover Mode" "Hide Entire Bar"`. `$V menu` shows `✓ Hide Entire Bar` under `Hover Mode`.
- **Open the windows.** Run `$V click "Settings…"`; `$V windows` lists a window titled `General`. Run `$V click "Edit Lyric Timing…"`; `$V windows` lists `Lyric Timing Editor`.
- **Quit.** Run `$V click "Quit BarTune"`, then `$V doctor`: it fails with `BarTune Dev is not running`, and `$V cleanup` reports `No BarTune Dev process left`.

## Gotchas

- Transport items do nothing with the fixture: it always plays. `Pause` stays `Pause`. Proving transport needs `$V launch --live` and the owner's consent ([Players and audio sync](./players-and-audio-sync.md)).
- While any app is full screen, macOS hides the status item from System Events, and `menu`, `open-menu` and `click` stop with `'<app>' is full screen`. Wait until no app is full screen; there is no other route to this menu.
- `Re-sync Audio…` asks for confirmation in a dialog; cancel it with `press`.
- Custom lyrics are never shifted: with Custom lyrics on screen the offset line reads `Lyrics Offset: Off for Custom Lyrics` and the nudge items are disabled.
