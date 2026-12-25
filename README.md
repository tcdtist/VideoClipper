<div align="center">

# VideoClipper

**Lightweight native macOS video utility — fast trim, custom-ratio crop, scale, rotate, mute, and full-resolution PNG frame capture.**

[![Platform](https://img.shields.io/badge/macOS-15%2B-000000?logo=apple&logoColor=white)](https://github.com/tcdtist/VideoClipper)
[![Swift](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)](https://swift.org)
[![Framework](https://img.shields.io/badge/Engine-AVFoundation-5A67D8)](https://developer.apple.com/av-foundation/)
[![Bundle](https://img.shields.io/badge/App_Size-~3.1_MB-2ea44f)](./scripts/build.sh)
[![License](https://img.shields.io/badge/License-MIT-blue.svg)](./LICENSE)

<img src="./assets/cover.png" alt="VideoClipper macOS window showing a cropped and scaled vertical video preview, transport controls, thumbnail trim strip, and minimal toolbar" width="880" />

[**Features**](#features) · [**Quickstart**](#quickstart) · [**Keyboard Shortcuts**](#keyboard-shortcuts) · [**Export Profiles**](#export-profiles) · [**Layout**](#repository-layout)

</div>

---

## Why This Fork

Forked from [tolkokolom/VideoClipper](https://github.com/tolkokolom/VideoClipper) (MIT) and focused on a calm, minimal, single-window workflow:

- **Zero heavy IDE requirement** — builds locally with macOS Command Line Tools (`swiftc`) in ~25s; no Xcode or `xcodegen` needed.
- **No bundled FFmpeg** — stays `~3.1 MB` by calling a local `ffmpeg` binary only when needed for non-native containers or CRF compression.
- **Non-destructive by default** — original videos stay untouched on `⌘S` (updates one remembered working copy atomically). If you batch-edit and want `⌘S` to overwrite originals directly, switch **Default `⌘S`** to `Overwrite Original` in **Export ▾** or **`⚙`** (or choose **Overwrite & Remember for `⌘S`** on the confirmation dialog).
- **Calm open behavior** — videos open paused on the first frame and muted by default; press `Space` to play and `M` to hear preview audio.

---

## Features

- **Crop & Custom Ratios (`C`)** — opens pre-selected to your default ratio (`9:19`, configurable in `⚙`) with **edge pill handles always visible** so you can drag any edge horizontally/vertically at any time (automatically unlocking to `Free` on edge drag, while corner drags keep the active ratio locked). Choose `Free`, `Original`, `9:16`, `9:19`, `1:1`, plus `More` (`9:18`, `9:19.5`, `9:20`, `16:9`, `4:5`) and saved custom `W:H` ratios (e.g., `946:2048`) stored in `UserDefaults`. Press `Return` / `Apply Crop` to snap the live preview, `Esc` to cancel. Rotating `+90°` swaps `W ↔ H`.
- **Output Scale (`S`)** — separate scale bar targeting `Original`, `1080p`, `2K (1440)`, or `4K (2160)`. When opened from `Original`, automatically suggests one tier above the current resolution (`<1080 → 1080p`, `<1440 → 2K`). Locked preset ratios snap exactly (e.g., `9:19` at `1080p` → `1080×2280`, at `2K` → `1440×3040`, at `4K` → `2160×4560`). Uses native AVFoundation bicubic scaling (fast, exact dimensions, not AI super-resolution).
- **Fast Lossless Trim (`T`)** — trim start/end with quick **Drop Intro** buttons (saved custom duration such as **`-1.1s`** / **`-1.2s`** editable inline or in `⚙`, plus `-1s / -3s / -5s`) or `I` / `O` with sub-second precision (`0.03s` minimum span). When Crop and Scale are `Original`, exports take an instant **`AVAssetExportPresetPassthrough`** fast-path (no re-encode, quiet fan, exact start cut via MP4 edit lists); when Scale/Crop forces re-encoding, Trim shows the exact reason with a 1-click **Use Lossless** reset button. Preserves fractional NTSC frame rates (`23.976`, `29.97`, `59.94`).
- **Rotate (`R` / `⌘R`)** — `90°` clockwise with a lossless passthrough `.mov` fast-path when rotation/mute is the only edit.
- **Preview Mute (`M` / `⌥M`)** — preview playback starts muted by default so videos never startle you; exported videos **always keep their original audio** unless you explicitly enable **Export ▾ → Remove Audio on Export**.
- **Full-Resolution PNG Capture (`⌘E`)** — saves lossless PNG frames at native resolution (optional crop toggle via `⇧⌘E`) or copies to clipboard (`⌥⌘C`). Configure naming mode (`Video name + time`, `Date + time`, `Video name + date`, `Prefix + number`) and destination folder in `⚙`.
- **Working-Copy Export (`⌘S`)** — asks once for folder, naming mode, and quality profile, then remembers your settings. Subsequent `⌘S` clicks update that working copy without creating `-2` / `-3` duplicates.
- **Automatic Proxy Fallback** — non-native formats/codecs (e.g., `.webm`, AV1, VP9, `.mkv`) transparently convert to a cached H.264/AAC proxy using local `ffmpeg` if installed.
- **Minimal UI** — `Mark` stays hidden by default (`⚙ → Show Advanced Tools`); `Timeline` is visible directly so you can **split** any clip into segments, **zoom/crop (`1×` → `4×`, drag to pan)** only a selected segment, and **speed-scale (`0.25×` → `4×`)** independently while leaving the rest untouched.

---

## Quickstart

Requires **macOS 15+** (Apple Silicon) and **Command Line Tools** (`xcode-select --install`). Optionally install `ffmpeg` for non-native containers and CRF compression profiles:

```bash
# Optional: enables .webm/AV1/VP9/MKV proxy playback and CRF export profiles
brew install ffmpeg

# Build, ad-hoc sign, back up previous version, and install to /Applications
./scripts/install.sh
```

Build only (outputs `build/VideoClipper.app`):

```bash
./scripts/build.sh
```

---

## Export Profiles

Available in the **Scale (`S`)** bar, **`⚙` Settings** popover, and first-time **Save Working Copy** dialog:

| Profile | Engine | Best For |
| --- | --- | --- |
| `MP4 · H.264 Balanced` *(default)* | `libx264 -crf 21` *(via local `ffmpeg`)* | Daily sharing — crisp quality, ~3× smaller than Apple Max |
| `MP4 · H.264 Compact` | `libx264 -crf 23` *(via local `ffmpeg`)* | Messaging and smaller uploads |
| `MP4 · HEVC Small` | `libx265 -crf 24 hvc1` *(via local `ffmpeg`)* | Smallest archive size with high visual clarity |
| `MP4 · H.264 Max` | Native `AVAssetExportPresetHighestQuality` | Fastest export when file size does not matter |

If `ffmpeg` is not installed, Balanced/Compact/HEVC profiles fall back cleanly to native `AVAssetExportSession` presets.

---

## Keyboard Shortcuts

| Key | Action |
| --- | --- |
| `Space` | Play / pause |
| `←` / `→` | Step one frame |
| `T` | Toggle Trim tool |
| `I` / `O` | Set trim in / out |
| `C` | Toggle Crop tool (`Return` apply · `Esc` cancel) |
| `S` | Toggle Scale tool (`Return` / `Esc` close) |
| `L` | Toggle Timeline tool (Split, Crop Box, Speed) |
| `X` | Split selected segment at playhead (inside Timeline) |
| `R` / `⌘R` | Rotate `90°` clockwise |
| `M` / `⌥M` | Toggle preview mute (export keeps audio unless enabled in Export ▾) |
| `⌘E` / `⇧⌘E` | Save current frame PNG (default / cropped) |
| `⌥⌘C` | Copy current frame PNG to clipboard |
| `⌘S` / `⇧⌘S` | Export or update working copy · Export As… |
| `⌘Z` / `⇧⌘Z` | Undo / Redo |
| `⌘←` / `⌘→` | Previous / next clip in bin |
| `⌘O` / `⌘⌫` | Open videos · Move active clip to Trash (advances to next clip or sibling) |
| `⌘W` / `⇧⌘T` | Close active clip (or window if empty) · Reopen closed clip |

*(Single-key shortcuts automatically disable while editing text fields.)*

---

## Repository Layout

```text
VideoClipper/
├── assets/
│   └── cover.png              # README cover screenshot
├── scripts/
│   ├── build.sh               # swiftc build + AppIcon.icns + ad-hoc codesign
│   ├── install.sh             # Safe install to /Applications with backup/rollback
│   ├── Info.plist             # Bundle metadata for CLI builds
│   └── generate-icon.swift    # Master app icon generator
├── VideoClipper/
│   ├── Export/                # ClipEditExporter, EditMath, ExportDestination, FramePngExporter, MediaProxy
│   ├── Models/                # AppModel, AppSettings, Clip, CropAspect
│   └── Views/                 # MainView, CropOverlay, TrimStrip, PlayerCanvasView, FilmstripView
├── VideoClipperTests/         # Unit tests (no media fixtures committed)
├── AGENTS.md                  # Repository invariants & privacy rules
├── project.yml                # Optional XcodeGen project configuration
└── LICENSE                    # MIT
```

---

## Privacy & License

- No personal video/audio files, local paths, or device identifiers are committed to this repository (enforced via `.gitignore` and [`AGENTS.md`](./AGENTS.md)).
- Licensed under [MIT](./LICENSE) — original upstream credit to [tolkokolom/VideoClipper](https://github.com/tolkokolom/VideoClipper).
