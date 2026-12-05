#!/bin/bash
# make_dmg.sh: package an app into a drag-to-install disk image: the app on
# the left, an Applications shortcut on the right, and the background from
# generate_dmg_background.swift drawing the arrow between them.
#
# Usage:
#   scripts/make_dmg.sh <path/to/App.app> <output.dmg>
#
# release.sh calls this with the notarized, stapled app, then signs,
# notarizes and staples the image itself. It needs only tools that ship
# with macOS (hdiutil, osascript). Finder lays out the window, so the first
# run asks to let your terminal control Finder: allow it.

set -euo pipefail

cd "$(dirname "$0")/.."

if [ $# -ne 2 ]; then
    echo "Usage: $0 <path/to/App.app> <output.dmg>" >&2
    exit 2
fi
APP=$1
DMG=$2
APP_BUNDLE=$(basename "$APP")
VOLUME_NAME=${APP_BUNDLE%.app}
BACKGROUND="scripts/dmg-background.tiff"

# The window layout, in points. generate_dmg_background.swift draws the
# arrow between these two icon positions; change both files together.
# Positions are icon centres, measured from the window's top-left corner.
DMG_WINDOW_WIDTH=600
DMG_WINDOW_HEIGHT=400
DMG_ICON_SIZE=128
DMG_ICON_Y=180
DMG_APP_X=150
DMG_APPLICATIONS_X=450

# Finder's window bounds are the whole frame, title bar included, so the
# frame is made taller than the layout by the bar's height: 32 points on
# macOS 26, measured as NSWindow's titled frame minus its content. Where the
# bar is shorter, the background's bleed fills the extra rows.
DMG_TITLE_BAR_HEIGHT=32

[ -d "$APP" ] || { echo "❌ No app at $APP" >&2; exit 1; }
[ -f "$BACKGROUND" ] || { echo "❌ $BACKGROUND is missing; run: swift generate_dmg_background.swift" >&2; exit 1; }

# Finder finds the window to lay out by volume name, so another volume with
# the same name (an older image left mounted) would get the layout instead.
MOUNT="/Volumes/$VOLUME_NAME"
if [ -e "$MOUNT" ]; then
    echo "❌ $MOUNT is already mounted; eject it and run again." >&2
    exit 1
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/make_dmg.XXXXXX")
STAGING="$WORK/staging"
RW_DMG="$WORK/layout.dmg"
# Runs on every exit: ejects the image if it is still mounted (a failure
# partway would otherwise leave it, and the next run would refuse) and
# removes the scratch folder.
cleanup() {
    if [ -d "$MOUNT" ]; then hdiutil detach "$MOUNT" -force -quiet 2>/dev/null || true; fi
    rm -rf "$WORK"
}
trap cleanup EXIT

mkdir -p "$STAGING/.background"
ditto "$APP" "$STAGING/$APP_BUNDLE"
ln -s /Applications "$STAGING/Applications"
cp "$BACKGROUND" "$STAGING/.background/background.tiff"
# The volume's own icon, shown on the desktop and in the Finder sidebar
# while the image is mounted; switched on by the Finder flag set below.
if [ -f "$APP/Contents/Resources/AppIcon.icns" ]; then
    cp "$APP/Contents/Resources/AppIcon.icns" "$STAGING/.VolumeIcon.icns"
fi

# hdiutil sizes an image made from a folder to fit it exactly; the extra
# 10 MB leaves room for the .DS_Store Finder writes the layout into.
SIZE_KB=$(( $(du -sk "$STAGING" | cut -f1) + 10240 ))
hdiutil create -srcfolder "$STAGING" -volname "$VOLUME_NAME" -fs HFS+ \
    -format UDRW -size "${SIZE_KB}k" -quiet "$RW_DMG"
hdiutil attach "$RW_DMG" -readwrite -noverify -noautoopen -quiet
[ -d "$MOUNT" ] || { echo "❌ The image did not mount at $MOUNT" >&2; exit 1; }

if [ -f "$MOUNT/.VolumeIcon.icns" ]; then
    # kHasCustomIcon (0x0400) in the Finder flags, bytes 8-9 of the volume
    # root's FinderInfo.
    xattr -wx com.apple.FinderInfo 0000000000000000040000000000000000000000000000000000000000000000 "$MOUNT"
fi

echo "▸ Laying out the disk image window in Finder"
osascript - "$VOLUME_NAME" "$APP_BUNDLE" "$DMG_WINDOW_WIDTH" "$((DMG_WINDOW_HEIGHT + DMG_TITLE_BAR_HEIGHT))" \
    "$DMG_ICON_SIZE" "$DMG_ICON_Y" "$DMG_APP_X" "$DMG_APPLICATIONS_X" <<'APPLESCRIPT'
on run argv
    set volumeName to item 1 of argv
    set appBundle to item 2 of argv
    set windowWidth to (item 3 of argv) as integer
    set frameHeight to (item 4 of argv) as integer
    set iconSize to (item 5 of argv) as integer
    set iconY to (item 6 of argv) as integer
    set appX to (item 7 of argv) as integer
    set applicationsX to (item 8 of argv) as integer
    tell application "Finder"
        tell disk volumeName
            open
            set current view of container window to icon view
            set toolbar visible of container window to false
            set statusbar visible of container window to false
            set the bounds of container window to {200, 120, 200 + windowWidth, 120 + frameHeight}
            set viewOptions to the icon view options of container window
            set arrangement of viewOptions to not arranged
            set icon size of viewOptions to iconSize
            set text size of viewOptions to 13
            set background picture of viewOptions to file ".background:background.tiff"
            set position of item appBundle of container window to {appX, iconY}
            set position of item "Applications" of container window to {applicationsX, iconY}
            -- Closing and reopening makes Finder commit the layout to .DS_Store.
            close
            open
            delay 1
            close
        end tell
    end tell
end run
APPLESCRIPT

# Finder writes .DS_Store on its own schedule after the window closes, and
# ejecting before then loses the layout: wait for it to appear, then give
# the final write a moment.
for _ in $(seq 1 20); do
    [ -f "$MOUNT/.DS_Store" ] && break
    sleep 0.5
done
if [ ! -f "$MOUNT/.DS_Store" ]; then
    echo "❌ Finder did not save the window layout (.DS_Store never appeared)." >&2
    exit 1
fi
sleep 2

rm -rf "$MOUNT/.fseventsd"
sync
# Finder can hold the volume for a moment after closing its window.
for attempt in 1 2 3 4 5; do
    if hdiutil detach "$MOUNT" -quiet; then break; fi
    if [ "$attempt" -eq 5 ]; then
        echo "❌ Could not eject $MOUNT" >&2
        exit 1
    fi
    sleep 2
done

# Compress into the read-only image that ships.
mkdir -p "$(dirname "$DMG")"
rm -f "$DMG"
hdiutil convert "$RW_DMG" -format UDZO -imagekey zlib-level=9 -o "$DMG" -quiet
echo "✅ $DMG"
