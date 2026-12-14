# Side A

A tiny floating turntable for Spotify on macOS. The record spins while music plays, the tonearm tracks the song, and the album cover sits on the label and on the sleeve beside it.

## What it does

- **Drag the needle.** Drop it on the record to play, lift it off to pause, drop it partway in to jump to that point in the song.
- **Pill mode.** Drag any edge small enough (or double-click) and it shrinks to a slim pill with play/pause, skip and the title.
- **Resize from any edge or corner, to any shape.** The turntable stays in proportion and centered while the body stretches. Move it by grabbing anywhere else.
- **Recent records.** Your last five albums sit stacked behind the sleeve.
- **A deck with weight.** The platter takes a moment to come up to speed and coasts to a stop when you pause. The shine on the grooves points at an imaginary lamp above your screen, so it swings around as you move the player. The rim carries strobe dots, the label has the song printed around its edge, and each finish has its own mat (felt, cork, leather or rubber) and arm (straight or S-shaped).
- **Pressings.** Pick "Pressed from the album" and each album gets its own record in its cover's colors: marble, splatter, translucent, picture disc or half and half. The same album always gets the same pressing.
- **Dust cover.** After 20 seconds of silence a smoked lid lowers over the deck, and it lifts the moment music plays.
- **Controls on the arc.** Back, play and skip sit along the platter's curve and appear when you hover.
- **Settings:** four finishes (Graphite, Walnut, Cream, Matte Black), black, album-colored or pressed vinyl, controls always or on hover, the dust cover on or off, sleeve and recent-records stack on/off, spin speed, hide when paused or when Spotify is closed, stop spinning on battery, float above windows, launch at login and a show/hide shortcut.
- A music note in the menu bar, no Dock icon.

It talks to the Spotify desktop app with Apple Events, so there's no login or API key, and it waits for Spotify's own "playback changed" signal instead of polling. Idle CPU is close to zero.

## Build

Needs macOS 14+ on Apple silicon and Apple's Command Line Tools (`xcode-select --install`). No Xcode project.

```bash
./build.sh
open "Side A.app"
```

The first time it talks to Spotify, macOS asks for permission to control it. Say OK.
