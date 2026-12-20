# VideoClipper Project Rules

## Core Invariants

- **License**: Keep this repository strictly **MIT**. Do not copy code verbatim from GPL projects.
- **No Tracked Media**: Never commit video or audio files (`.mp4`, `.mov`, `.webm`, `.mkv`, `.avi`, `.mp3`, `.wav`, etc.). `.gitignore` blocks them; always inspect `git diff --cached --name-only` before committing.
- **Privacy & Personal Info Guardrails**:
  - Never include personal device names, model numbers, account identifiers, usernames, emails, or local personal file paths in source code, comments, README, or commit messages.
  - Refer to custom aspect ratios strictly by numeric dimensions/ratios (e.g., `9:19`, `946:2048`, `1080×2280`), never by device names.
  - Always audit `git diff --cached` for leaked personal info or media files before every commit and push.
- **No Bundled FFmpeg**: `MediaProxy` discovers a local `ffmpeg` executable on demand (`/opt/homebrew/bin/ffmpeg`, `/usr/local/bin/ffmpeg`, `PATH`). Keep the `.app` bundle small.
- **Keep History Clean**: Preserve upstream fork history; do not rewrite `main` history unless explicitly requested.

## Local Build & Install (No Xcode Required)

- Build only:
  ```bash
  ./scripts/build.sh
  ```
- Build, verify signature, back up previous version, and install to `/Applications/VideoClipper.app`:
  ```bash
  ./scripts/install.sh
  ```
- Target: `arm64-apple-macosx15.0`, Swift 6 (`-default-isolation MainActor`), Command Line Tools only.
