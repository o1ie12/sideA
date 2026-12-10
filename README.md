# Side A

A tiny floating turntable for Spotify on macOS. The record spins while music plays, the tonearm tracks the song, and the album cover sits on the label and on the sleeve beside it.

## What it does

- **Drag the needle.** Drop it on the record to play, lift it off to pause, drop it partway in to jump to that point in the song.
- **Pill mode.** Drag any edge small enough (or double-click) and it shrinks to a slim pill with play/pause, skip and the title.
- **Resize from any edge or corner**, and move it by grabbing anywhere else.
- **The crate.** The last 50 albums you played stack up behind the sleeve. Flip through them and put one back on.
- **Settings:** four finishes (Graphite, Walnut, Cream, Matte Black), black or album-colored vinyl, sleeve and crate on/off, spin speed, hide when paused or when Spotify is closed, stop spinning on battery, float above windows, launch at login and a show/hide shortcut.
- A music note in the menu bar, no Dock icon.

It talks to the Spotify desktop app with Apple Events, so there's no login or API key, and it waits for Spotify's own "playback changed" signal instead of polling. Idle CPU is close to zero.

## Build

Needs macOS 14+ on Apple silicon and Apple's Command Line Tools (`xcode-select --install`). No Xcode project.

```bash
./build.sh
open "Side A.app"
```

The first time it talks to Spotify, macOS asks for permission to control it. Say OK.
