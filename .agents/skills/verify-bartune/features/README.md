# BarTune verification map

The maintained source for checking BarTune's user-facing behaviour in a running app. Find the feature a change touches, then run its recipe with the helper `V=.agents/skills/verify-bartune/scripts/bartune-verify`.

## Baseline

- `$V build` from the change's worktree, then `$V launch`: BarTune Dev plays the fixture track `BarTune Dev — Verify Fixture`.
- `$V doctor` passes. While any app is full screen it stops with `'<app>' is full screen`; every recipe here then waits until no app is full screen.
- The fixture loops every 34 s. Its lines, in order: `Fixture line one for BarTune Dev` (0:01), `Second fixture line sweeps word by word` (0:06), `Third line checks the karaoke caret` (0:11), `Fourth line before the instrumental gap` (0:16), `Fifth line after the gap` (0:24, after a gap with no new line), `Last fixture line, then the loop restarts` (0:29). Each word carries its own timestamp.
- Settings start at their defaults in each run: the run's home folder and preferences are new.

## Driving conventions

- Start every recipe from the baseline unless its preconditions say otherwise; `$V cleanup` and `$V launch` restore it.
- Reach every window through the status menu, as a user does: `$V click "Settings…"`, `$V click "Edit Lyric Timing…"`.
- Address controls by accessible name with `$V press` and read state with `$V describe` or `$V menu`. Find a name with `$V describe "<window title>"` first; screen coordinates are never needed.
- After a drive changes a setting, wait for the next overlay frame (half a second) before `shot`.

## Proof

- Every proof pairs a screenshot with a text view of the same state (`menu`, `describe`, or a file under the run's home).
- Name each artifact after its feature and step, e.g. `status-menu-offset-after.png`.
- An unreachable path is reported with the command that failed and the missing precondition (full screen app, permission, model, network).

## Feature entry contract

Each feature file starts with an H1 and a paragraph on the user-visible behaviour, then four H2s in order: `Sub-features` (short IDs), `How to get to it (user POV)`, `Driving it with bartune-verify` (opens with `Preconditions:`, then labeled steps pairing the user action, the exact command and the observable result), and `Gotchas`.

## Features

- [Status menu](./status-menu.md): track line, transport, Show Lyrics, Hover Mode, lyrics offset, the window entry points, Quit.
- [Lyrics overlay](./lyrics-overlay.md): the left-of-notch bar with the karaoke sweep, visualizer, track title and elapsed time.
- [Settings](./settings.md): the seven-tab Settings window and settings that change the overlay.
- [Lyric Timing Editor](./lyric-timing-editor.md): per-song lyric source, tap timing, Save Custom, undo and redo.
- [Players and audio sync](./players-and-audio-sync.md): real Spotify, Music and browser playback, translation and audio sync, which need the owner's players, permissions, models or network.
