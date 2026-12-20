# VideoClipper

Lightweight native macOS video utility — fast trim, crop with custom aspect ratios, rotate, mute/strip audio, and full-resolution PNG frame capture. Built with SwiftUI, AppKit (`AVPlayerLayer`), and AVFoundation.

MIT licensed fork of [tolkokolom/VideoClipper](https://github.com/tolkokolom/VideoClipper).

## Features

- **Trim** — drag handles on the strip or press `I` / `O` (minimum span `0.03s`, detects edits down to `5ms`).
- **Crop & Custom Ratios** — drag/resize locked to aspect presets (`Original`, `9:16`, `9:19`, `1:1`, plus `More ▾` with `9:18`, `9:19.5`, `9:20`, `16:9`, `4:5`, and saved custom ratios like `946:2048`), or enter and save custom `W:H` presets (`UserDefaults`). Rotating `+90°` swaps `W ↔ H`. Press `Return` / `Apply Crop` to snap the preview, `Esc` to cancel.
- **Scale & Export Quality** — separate `Scale` tool (`S`) to target exact output dimensions (`Original`, `1080p`, `2K (1440)` — snapped to exact locked preset ratios such as `1080×2280` for `9:19`). Choose compression profile (`H.264 Balanced`, `H.264 Compact`, `HEVC Small`, `H.264 Max`) using local `ffmpeg` CRF when installed to avoid bloated file sizes.
- **Working-Copy Export** — first `Export` (`⌘S`) asks once for folder & naming pattern and remembers your choice. Subsequent `⌘S` clicks atomically update that working copy without ever overwriting the original file.
- **Full-Resolution PNG Frame Capture** — one-click `Save PNG` (`⌘E`), cropped PNG (`⇧⌘E`), and clipboard copy (`⌥⌘C`). Configure naming mode (`Video name + time`, `Date + time`, `Video name + date`, `Prefix + number`), save folder (`Beside original` or custom), and crop toggle inside the `⚙` popover.
- **Mute / Strip Audio** — toggle mute per clip (`M` or `⌥M`). Preview mutes immediately and export removes the audio track completely (lossless passthrough `.mov` when mute/rotate is the only edit).
- **Rotate** — `90°` clockwise (`R` or `⌘R`). Lossless passthrough fast-path when rotating without trim/crop.
- **Precision Frame Stepping** — `←` / `→` seek deterministically by `1 / frameRate`. Preserves fractional NTSC rates (`23.976`, `29.97`, `59.94`).
- **Automatic Proxy Fallback (Optional Local `ffmpeg`)** — formats/codecs `AVFoundation` cannot play natively (e.g., `.webm`, AV1, VP9, `.mkv`) transparently convert to a cached H.264/AAC proxy using a local `ffmpeg` binary if installed (never bundled in `.app`).
- **Minimal UI** — `Mark` and `Timeline` tools are hidden by default and can be toggled on via `⚙ → Show Advanced Tools`.

## Keyboard Shortcuts

| Key | Action |
| --- | --- |
| `Space` | Play / pause |
| `←` / `→` | Step one frame |
| `T` | Toggle Trim tool |
| `I` / `O` | Set trim in / out |
| `C` | Toggle Crop tool (`Return` apply, `Esc` cancel) |
| `S` | Toggle Scale tool (`Return` / `Esc` close) |
| `R` / `⌘R` | Rotate 90° clockwise |
| `M` / `⌥M` | Toggle mute (strip audio on export) |
| `⌘E` | Save current frame as PNG |
| `⇧⌘E` | Save cropped frame as PNG |
| `⌥⌘C` | Copy current frame PNG to clipboard |
| `⌘S` / `⇧⌘S` | Export / Update working copy · Export As… |
| `⌘Z` / `⇧⌘Z` | Undo / Redo |
| `⌘←` / `⌘→` | Previous / next clip |
| `⌘⌫` | Remove clip from bin |
| `⌘O` | Open videos |

## Build & Install (No Xcode Required)

Requires macOS 15+ and Xcode Command Line Tools (`swiftc`). Optionally install `ffmpeg` via Homebrew (`brew install ffmpeg`) for non-native containers/codecs.

```bash
./scripts/install.sh
```

This compiles `arm64-apple-macosx15.0` with `swiftc -O`, generates `AppIcon.icns`, ad-hoc signs the bundle, backs up any existing `/Applications/VideoClipper.app`, and installs the fresh build (`~2.8 MB`).

## License

[MIT](LICENSE) — preserves original upstream attribution and commit history. No personal video or audio files are committed to this repository.
