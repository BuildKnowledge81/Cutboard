# Cutboard

A video editor for iPhone and iPad (iOS 17+). No account, no watermark, no paywall; everything runs on the device.

- **Edit:** split, trim, reorder (Board), duplicate, speed and speed curves, reverse, cut silence, freeze frame, photos as clips, undo/redo, autosave
- **Hide things:** blur, pixelate or black out an area for any time range; follow a moving subject; blur all faces
- **Look:** 17 filters with strength, imported .cube looks, effects (glitch, VHS, glow, shake…), color adjustments, 12 transitions, framed screen recordings on gradient backdrops, crop/zoom/rotate/flip, 9:16 · 16:9 · 1:1 · 4:5
- **Layers:** video, photo, arrow and shape overlays with opacity, entrances, borders, blend modes and keyframed motion; green screen; background removal for people
- **Text and sound:** auto captions that light up word by word (on the device), text designs, read aloud, music, sound effects, voice changer, voiceover, sound from other videos, volume and fades
- **Compress:** shrink any video by quality level or to fit under a file size
- **Export:** 720p / 1080p / 4K at 24, 30 or 60 fps, H.264 or HEVC

## Run it

With a Mac: open `Cutboard.xcodeproj` in Xcode 16 or later, choose your team under Signing & Capabilities, then Run.

Without a Mac: push to GitHub, and the Build workflow produces `Cutboard-unsigned.ipa` under the run's artifacts;
sign it with a sideloading tool such as AltStore or Sideloadly.

## Layout

- `Cutboard/Core`: project model, timeline math and geometry. No Apple frameworks; tested with `swift test`.
- `Cutboard/Engine`: import, composition, the Core Image renderer shared by preview and export, tracking, export.
- `Cutboard/UI`: SwiftUI screens.

Blurs are stored in the source video's own time and coordinates, so they stay on target when a clip is
trimmed, split, moved, sped up or reframed.
