---
name: verify-bartune
description: Verify a BarTune change in the running app. Builds and launches BarTune Dev, an isolated debug copy that runs beside the owner's installed BarTune, drives the menu bar menu, lyrics overlay, Settings and Lyric Timing Editor, and captures window screenshots and logs. Use before saying a UI or behaviour change works, or when asked to run, screenshot or check BarTune.
---

# Verify BarTune in the running app

`swift test` proves the logic; this skill proves the user path in a running app. Every step goes through one helper, run from the repo root:

```bash
V=.agents/skills/verify-bartune/scripts/bartune-verify   # same file as .claude/skills/verify-bartune/...
$V            # usage
```

## BarTune Dev runs beside the owner's BarTune

The Mac's owner may be using the installed BarTune (bundle ID `com.arya.BarTune`) right now. BarTune Dev differs in three ways so both run at once:

- **Bundle ID `com.arya.BarTune.dev`**, packaged at `.verify-bartune/BarTuneDev.app` by `build.sh` with its verification overrides: its own defaults domain and LaunchServices, System Events and privacy identity.
- **Home folder `.verify-bartune/run/home`** (`CFFIXED_USER_HOME`): its own Caches and Application Support. The lyrics cache, Custom lyrics, audio sync cache and models live under hard-coded `com.arya.BarTune` paths there, which a bundle ID alone does not move.
- **The fixture track** (debug builds only; `BARTUNE_DEBUG_FIXTURE`, see `Sources/BarTune/DebugPlaybackFixture.swift`): it plays `BarTune Dev — Verify Fixture` from [`fixture.json`](fixture.json) in place of every player, with its lyrics seeded into BarTune Dev's lyrics cache. The real lyrics and overlay code runs; no AppleScript reaches the owner's Spotify or Music. Play/Pause pauses and resumes the fixture; skip and seek do nothing.

The helper acts only on the PID in `.verify-bartune/run/pid`, after checking that process runs BarTune Dev's executable. Reach BarTune Dev only through the helper. These commands hit the installed app instead, so they stay out of every run: `./build.sh --install`, `killall BarTune` / `pkill BarTune`, `open -a BarTune`, `osascript -e 'tell application "BarTune" …'`, and `defaults write|delete com.arya.BarTune`.

The owner may also be at the keyboard, so BarTune Dev never takes focus. `launch` starts it with `open -g` and `BARTUNE_BACKGROUND_WINDOWS=1` (debug builds only, `Sources/BarTune/WindowPresentation.swift`): Settings and the Lyric Timing Editor open behind the owner's app, and the Re-sync Audio and quit alerts open without taking focus (as modal panels they may draw over it); BarTune Dev is never activated. That changes what a run sees:

- `windows`, `describe`, `press` and `shot` reach a window by its ID or accessibility element, covered or not. Never bring a window forward to see it.
- `menu`, `click` and `quit` read and press the status menu's items without opening it. `open-menu` really opens it, and an open menu takes the owner's keystrokes, so open it only to screenshot it and `close-menu` straight after.
- Background windows draw their controls in inactive colours (grey selection, dimmed default button). Compare before and after shots from the same run, not with screenshots of the app in front.
- Keyboard input does not reach BarTune Dev: the editor's Space-key stamping and ⌘Z need a key window, so drive the editor with `press` on its buttons, and report keyboard-only behaviour as not verified here.
- Buttons that open another app (Show in Finder, links, System Settings) bring that app forward; leave them out of a run.
- `launch`, `click` and `press` stop with `BarTune Dev took focus` if it ever becomes the frontmost app, and `doctor` checks it. That is a bug in BarTune Dev: report it, and run `$V cleanup`.

While any app is full screen, macOS hides every status item from System Events; `doctor`, `launch` and the drivers then stop with `'<app>' is full screen`. That is the whole response: wait, recheck every few minutes with `$V doctor`, and continue once no app is full screen. Reaching the windows another way (opening the app again, `open`) switches Spaces and pulls the owner out of their full-screen app, so it is never a fallback. If the wait outlasts the task, report the drives as pending with that reason.

## Launch

```bash
$V build     # after every source change: debug configuration, ad hoc signed
$V launch    # plays the fixture track; prints the PID and this run's evidence folder
```

`launch` returns 0 only when BarTune Dev is ready: its overlay shows the fixture's lyrics and the status menu's first item reads `BarTune Dev — Verify Fixture`. It refuses to start a second BarTune Dev, and starts nothing while an app is full screen.

`launch --live` polls the real players instead of the fixture. Ask the owner first: macOS asks them for Automation access to each running player, and Play, Next Track and seeks then control their music.

## Doctor

```bash
$V doctor
```

Read-only; run it after launch, after any surprising result and after a failed drive. It first stops if an app is full screen, then checks the PID, that BarTune Dev is not the frontmost app, the bundle ID, the status item and its track line, overlay visibility, crash reports, stderr, the home redirect, that the installed app's Caches and Application Support hold no fixture data, and that the installed BarTune's PIDs are unchanged. Exit 1 means drive nothing: run `$V cleanup`, then `$V launch`.

## Drive

Drive the feature under change through the recipe in its [feature map](features/README.md) entry. A change that touches several features drives each one. The helper's drivers:

| Command | Use |
| --- | --- |
| `$V menu` | Status menu as text, submenus indented, `✓` checked, `(off)` disabled |
| `$V click "<item>" ["<submenu item>"]` | Choose a status menu item (pressed through accessibility, menu left closed) |
| `$V windows` | BarTune Dev's on-screen windows: id, layer, alpha, bounds, title |
| `$V describe ["<window title>"]` | Accessibility outline of a window: roles, names, values |
| `$V press "<window title>" "<name>"` | Press a button, checkbox, tab or row by its accessible name |
| `$V shot <name> [overlay\|menu\|"<window title>"]` | Window screenshot into the evidence folder |
| `$V logs [--all]` / `$V watch-logs start\|stop` | App log lines from BarTune Dev's PID only |

Window titles to target: Settings is titled with its selected tab (`General`, `Appearance`, `Animation`, `Lyrics`, `Audio Sync`, `Storage`, `About`), the editor is `Lyric Timing Editor`, and the overlay and menus are untitled (`shot` finds them by window layer). `describe` and `press` compile `scripts/ax.swift` into `.verify-bartune/bartune-ax` on first use so SwiftUI button labels and grouped-form toggles resolve by accessible name.

## Evidence

A proof shows the user's action and the state it produced:

- Drive the user's path: status menu items and window controls. The fixture stands in for the player only.
- Capture before and after: `shot <name>-before`, the action, `shot <name>-after`, plus `menu` or `describe` text for the same state.
- Check side effects where the change has them: files under `.verify-bartune/run/home/Library/` (Custom lyrics in `Application Support/com.arya.BarTune/custom-lyrics/`) and logs.
- Keep every screenshot window-sized. `shot` captures one BarTune Dev window by its ID, even behind other windows, so it never shows the owner's screen or the installed app's overlay, which sits in the same place as BarTune Dev's.

Evidence goes to `.verify-bartune/evidence/<run id>/` (gitignored) and survives cleanup. Report each artifact by absolute path, with the feature and entry point it proves. A recipe that cannot run is reported with the command that failed and the missing precondition, never as passed by another route.

## Cleanup

```bash
$V cleanup
```

Quits BarTune Dev (its menu's Quit BarTune, else a signal to its PID), stops the log stream, deletes `.verify-bartune/run/` and the `com.arya.BarTune.dev` defaults, confirms no process runs BarTune Dev's executable, and lists the evidence it kept. Run it after every run, failed iterations included.

## Keeping the map honest

A change that adds, renames or removes a status menu item, Settings control or window updates the matching file under `features/` in the same commit. `launch` asserts the fixture's title and artist, so a change to `fixture.json` updates `FIXTURE_SUMMARY` in the helper too.
