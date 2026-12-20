#!/usr/bin/env bash
set -euo pipefail

# Build and install VideoClipper.app into /Applications with backup/rollback.
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_BUNDLE="$ROOT_DIR/build/VideoClipper.app"
DEST_APP="/Applications/VideoClipper.app"
BACKUP_DIR="$ROOT_DIR/build/backup"
BACKUP_APP="$BACKUP_DIR/VideoClipper.app.prev"

"$ROOT_DIR/scripts/build.sh"

if [[ -d "$DEST_APP" ]]; then
    echo "==> Backing up existing $DEST_APP..."
    rm -rf "$BACKUP_APP"
    mkdir -p "$BACKUP_DIR"
    ditto "$DEST_APP" "$BACKUP_APP"
fi

echo "==> Stopping any running VideoClipper instance..."
osascript -e 'tell application "VideoClipper" to quit' 2>/dev/null || true
sleep 0.5
pkill -x VideoClipper 2>/dev/null || true
sleep 0.3

echo "==> Installing to $DEST_APP..."
STAGING_APP="/Applications/.VideoClipper.app.staging.$$"
rm -rf "$STAGING_APP"
ditto "$APP_BUNDLE" "$STAGING_APP"

if ! codesign --verify --deep --strict "$STAGING_APP"; then
    echo "ERROR: Staged bundle verification failed. Rolling back." >&2
    rm -rf "$STAGING_APP"
    exit 1
fi

rm -rf "$DEST_APP"
mv "$STAGING_APP" "$DEST_APP"

if ! codesign --verify --deep --strict "$DEST_APP"; then
    echo "ERROR: Installed bundle verification failed." >&2
    if [[ -d "$BACKUP_APP" ]]; then
        rm -rf "$DEST_APP"
        ditto "$BACKUP_APP" "$DEST_APP"
        echo "==> Restored previous version from backup." >&2
    fi
    exit 1
fi

echo "==> Installed cleanly: $DEST_APP"
du -sh "$DEST_APP"
