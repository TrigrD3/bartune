# Settings

The Settings window has a sidebar of seven tabs and is titled with the selected one: `General`, `Appearance`, `Animation`, `Lyrics`, `Audio Sync`, `Storage`, `About`. Most controls change the overlay at once; the selected tab is remembered.

## Sub-features

- `settings-open` opens the window from the status menu (`Settings…`), on the last selected tab (`General` in a new run).
- `settings-tabs` switches tabs from the sidebar; the window title follows.
- `settings-general` holds startup, media sources and Automation permissions, display and hover behaviour.
- `settings-appearance` holds theme, sung text colour, bar (opacity, corner radius, `Show Track Title in Bar`, `Show Elapsed Time`), text and visualizer settings (Show, Animate, Motion `Animated` / `Reacts to Music` with its status, Style, Color, Width), and Menu Bar Pet (`Show Menu Bar Pet`, then its preview, Pet, `Space for Icons` and Motion).
- `settings-animation` holds the karaoke sweep, line transitions and smoothness.
- `settings-lyrics` holds translation, romanization, the per-track lyrics offset and the `Open Editor…` button.
- `settings-audio-sync` turns audio sync on and manages its models.
- `settings-storage` summarizes and lists cached songs and clears caches behind a confirmation.
- `settings-about` shows the version, update channel and `Check for Updates`.

## How to get to it (user POV)

- Status menu → `Settings…`.
- Open BarTune again (Finder, Spotlight) while it runs.

## Driving it with bartune-verify

Preconditions:

- Baseline from the [map](./README.md); no full screen app in front (`$V doctor`).

- **Open.** Run `$V click "Settings…"`, then `$V windows`. A window titled `General` is listed. Run `$V shot settings-general General`.
- **Read a tab.** Run `$V describe General`. The outline lists the tab's controls with their values, such as `Hide in Fullscreen` = 1.
- **Switch tab.** Run `$V press General Appearance`. `$V windows` now lists the window as `Appearance`.
- **Change the overlay.** Run `$V shot settings-appearance-before` (the overlay), then `$V press Appearance "Show Track Title in Bar"`, then `$V shot settings-appearance-after`. The after screenshot has no track title, and `$V describe Appearance` shows the checkbox at 0. Press it again to restore it.
- **Storage lists the fixture.** Run `$V press Appearance Storage`, then `$V describe Storage`. The cached songs list holds `Verify Fixture` by `BarTune Dev`.
- **Destructive action confirms.** Run `$V press Storage "Clear Offline Cache"`. A confirmation explains what goes; `$V describe Storage` shows its `Clear Offline Cache` and `Cancel` buttons. Run `$V press Storage Cancel`; `Verify Fixture` is still listed.
- **About.** Run `$V press Storage About` and `$V describe About`. `Installed Version` shows the dev build's version.
- **Close.** Run `$V press About "close button"` or leave it for `$V cleanup`.

## Gotchas

- The window title is the tab name, never `Settings`; target `describe`, `press` and `shot` by the tab's name.
- While any app is full screen, the status menu is out of reach and `click "Settings…"` and `press` stop with `'<app>' is full screen`. Wait until no app is full screen. Opening BarTune Dev again would also show Settings, but it switches Spaces and pulls the owner out of their app, so it is never the fallback.
- `Launch BarTune at Login` would register BarTune Dev as a login item; leave it alone.
- `Install & Relaunch` in About would replace BarTune Dev's own bundle with a release download; stop at `Check for Updates`.
- Model downloads under `Audio Sync` land in the run's home folder and are deleted at cleanup; they are large.
- With the fixture, `Lyrics Offset` applies to `BarTune Dev — Verify Fixture`.
