#!/bin/bash
# release.sh: build, sign, notarize, and package PresNewton for distribution.
#
# One-time setup (after Apple Developer Program approval):
#
#   1. Xcode → Settings → Accounts → add your Apple ID. Two certificates are
#      involved: the archive step signs with an "Apple Development"
#      certificate, and the export re-signs with "Developer ID Application:
#      FuelFoundry, Ltd.". With the account added, -allowProvisioningUpdates
#      below lets xcodebuild create both on demand (or create them at
#      developer.apple.com/account/resources/certificates).
#
#   2. Find your 10-character Team ID at developer.apple.com/account →
#      Membership details.
#
#   3. Store notarization credentials in the keychain, using an app-specific
#      password generated at account.apple.com → Sign-In and Security:
#
#        xcrun notarytool store-credentials presnewton-notary \
#          --apple-id you@example.com \
#          --team-id XXXXXXXXXX \
#          --password <app-specific-password>
#
#   4. Add a "Developer ID Application" certificate to the keychain, for
#      signing the disk image: Xcode → Settings → Accounts → your team →
#      Manage Certificates → + → Developer ID Application. (The export can
#      sign the app with Xcode's cloud-managed certificate instead, but the
#      disk image is signed with codesign, which needs one in the keychain.)
#
#   5. The first run asks to let your terminal control Finder, which lays
#      out the disk image window (see make_dmg.sh): allow it.
#
# Usage:
#   TEAM_ID=XXXXXXXXXX ./scripts/release.sh
#
# Optional environment:
#   NOTARY_PROFILE   keychain credentials profile name (default: presnewton-notary)
#   RELEASE_REMOTE   git remote the printed next steps push the tag to, i.e.
#                    the GitHub one (default: origin)
#   ALLOW_DIRTY=1    build from a dirty working tree (local experiments only)
#
# The script refuses to run while the copyright range in LICENSE or
# Info.plist does not end in the current year; see the check below.
#
# Output, all under dist/, which the NEXT run deletes wholesale before
# rebuilding; upload these before running the script again:
#   PresNewton-<version>.zip         signed, notarized, stapled app
#   PresNewton-<version>.zip.sha256  hash for release notes / a Homebrew cask
#   PresNewton-<version>.dmg         drag-to-Applications disk image of the
#                                    same app, itself signed, notarized, stapled
#   PresNewton-<version>.dmg.sha256  hash of the disk image
#   PresNewton-<version>.dSYM.zip    debug symbols for symbolicating crashes

set -euo pipefail

cd "$(dirname "$0")/.."

APP_NAME="PresNewton"
PROJECT="PresNewton.xcodeproj"
SCHEME="PresNewton"
DIST="dist"
ARCHIVE="$DIST/$APP_NAME.xcarchive"
EXPORT_DIR="$DIST/export"
NOTARY_PROFILE="${NOTARY_PROFILE:-presnewton-notary}"
RELEASE_REMOTE="${RELEASE_REMOTE:-origin}"

: "${TEAM_ID:?Set TEAM_ID to your 10-character Apple Developer Team ID (developer.apple.com/account → Membership details)}"

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP_NAME/Info.plist")
ZIP_NAME="$APP_NAME-$VERSION.zip"
ZIP="$DIST/$ZIP_NAME"
DMG_NAME="$APP_NAME-$VERSION.dmg"
DMG="$DIST/$DMG_NAME"
DSYM_ZIP="$DIST/$APP_NAME-$VERSION.dSYM.zip"

# notarize FILE: submits FILE to Apple's notary service and waits for the
# verdict; on anything but Accepted, prints the service's log and exits.
notarize() {
    local file=$1 output id status=0
    # Capture output AND exit status without tripping set -e: notarytool
    # exits non-zero on credential/upload errors and (on current versions) on
    # a terminal Invalid status, and pipefail would otherwise abort the script
    # here, before the log below could be fetched.
    output=$(xcrun notarytool submit "$file" \
        --keychain-profile "$NOTARY_PROFILE" \
        --wait 2>&1 | tee /dev/stderr) || status=$?
    if [ "$status" -ne 0 ] || ! echo "$output" | grep -q "status: Accepted"; then
        id=$(echo "$output" | awk '/id: /{print $2; exit}')
        echo "❌ Notarization of $file was not accepted. Full log:"
        [ -n "$id" ] && xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" || true
        exit 1
    fi
}

# staple FILE: attaches the notarization ticket to FILE and validates it.
# The ticket can take a moment to propagate after "Accepted"; a transient
# stapler failure right after a successful notarization is not a real error.
staple() {
    local file=$1 attempt
    for attempt in 1 2 3 4 5; do
        if xcrun stapler staple "$file"; then break; fi
        if [ "$attempt" -eq 5 ]; then
            echo "❌ stapler failed on $file after $attempt attempts" >&2
            exit 1
        fi
        echo "stapler failed (ticket may still be propagating); retrying in 15s ($attempt/5)"
        sleep 15
    done
    xcrun stapler validate "$file"
}

# A release must correspond to a commit; refuse to ship uncommitted changes
# (ALLOW_DIRTY=1 overrides for local experiments). git status runs as its own
# statement so set -e stops the script when git itself fails (not a checkout,
# "dubious ownership"): inside the test below, a failure would read as clean.
DIRTY=$(git status --porcelain)
if [ -n "$DIRTY" ] && [ "${ALLOW_DIRTY:-0}" != "1" ]; then
    echo "❌ Working tree has uncommitted changes; commit them first (or set ALLOW_DIRTY=1)." >&2
    exit 1
fi

# The copyright range must end in the year the release is cut. LICENSE and
# Info.plist carry it as static text; only the About panel moves its own copy
# forward at runtime (PopoverViewController.copyrightText, which holds the
# same two years). A clock that reads earlier than the first year is wrong,
# so the fallback year stands in for it.
COPYRIGHT_START_YEAR=2024
COPYRIGHT_FALLBACK_YEAR=2026
YEAR=$(date +%Y)
if [ "$YEAR" -lt "$COPYRIGHT_START_YEAR" ]; then
    YEAR=$COPYRIGHT_FALLBACK_YEAR
fi
EXPECTED_RANGE="$COPYRIGHT_START_YEAR-$YEAR"
if [ "$YEAR" -eq "$COPYRIGHT_START_YEAR" ]; then
    EXPECTED_RANGE="$YEAR"
fi
for file in LICENSE "$APP_NAME/Info.plist"; do
    if ! grep -q "Copyright.* $EXPECTED_RANGE FuelFoundry" "$file"; then
        echo "❌ $file: the copyright years should read $EXPECTED_RANGE. Update it (and commit) before releasing." >&2
        exit 1
    fi
done

# The disk image's needs, checked now rather than after minutes of building
# and notarizing: a Developer ID Application certificate for this team in
# the keychain (see setup step 4), and no volume already mounted under the
# app's name, since Finder finds the window to lay out by that name.
DMG_IDENTITY=$(security find-identity -v -p codesigning |
    awk -v team="($TEAM_ID)" '!found && /Developer ID Application:/ && index($0, team) { print $2; found = 1 }')
if [ -z "$DMG_IDENTITY" ]; then
    echo "❌ No Developer ID Application certificate for team $TEAM_ID in the keychain; the disk image is signed with it." >&2
    echo "   Xcode → Settings → Accounts → your team → Manage Certificates → + → Developer ID Application." >&2
    exit 1
fi
if [ -e "/Volumes/$APP_NAME" ]; then
    echo "❌ /Volumes/$APP_NAME is mounted (an older disk image?); eject it first." >&2
    exit 1
fi

echo "▸ Releasing $APP_NAME $VERSION (team $TEAM_ID, commit $(git rev-parse --short HEAD))"

rm -rf "$DIST"
mkdir -p "$DIST"

echo "▸ Archiving (Release, universal)"
xcodebuild -project "$PROJECT" -scheme "$SCHEME" -configuration Release \
    archive -archivePath "$ARCHIVE" \
    DEVELOPMENT_TEAM="$TEAM_ID" \
    CODE_SIGN_STYLE=Automatic \
    -allowProvisioningUpdates \
    -quiet

echo "▸ Exporting with Developer ID signing"
EXPORT_PLIST="$DIST/ExportOptions.plist"
cat > "$EXPORT_PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>method</key>
	<string>developer-id</string>
	<key>teamID</key>
	<string>$TEAM_ID</string>
	<key>signingStyle</key>
	<string>automatic</string>
	<key>destination</key>
	<string>export</string>
</dict>
</plist>
PLIST

xcodebuild -exportArchive \
    -archivePath "$ARCHIVE" \
    -exportOptionsPlist "$EXPORT_PLIST" \
    -exportPath "$EXPORT_DIR" \
    -allowProvisioningUpdates \
    -quiet

APP="$EXPORT_DIR/$APP_NAME.app"

echo "▸ Verifying code signature"
codesign --verify --strict --verbose=2 "$APP"

echo "▸ Notarizing the app (typically 1-5 minutes)"
NOTARIZE_ZIP="$DIST/$APP_NAME-notarize.zip"
ditto -c -k --keepParent "$APP" "$NOTARIZE_ZIP"
notarize "$NOTARIZE_ZIP"
rm "$NOTARIZE_ZIP"

echo "▸ Stapling notarization ticket to the app"
staple "$APP"

echo "▸ Gatekeeper assessment"
spctl --assess --type execute --verbose=2 "$APP"

echo "▸ Packaging"
ditto -c -k --keepParent "$APP" "$ZIP"
# Hash against the basename so `shasum -c` works in the directory where the
# user downloaded the zip (a dist/ prefix inside the file would always fail).
(cd "$DIST" && shasum -a 256 "$ZIP_NAME" | tee "$ZIP_NAME.sha256")
# Ship the dSYMs as a release artifact: without them a user's crash report
# can't be symbolicated. Upload it (see "Next steps" below) before rebuilding,
# since it lives in dist/ alongside the archive the next run deletes.
ditto -c -k --keepParent "$ARCHIVE/dSYMs" "$DSYM_ZIP"

# The disk image holds the app stapled above, so the copy a user drags out
# opens offline too; the image itself is then signed, notarized and stapled,
# so Gatekeeper accepts it before it is even opened.
echo "▸ Building the disk image"
bash scripts/make_dmg.sh "$APP" "$DMG"

echo "▸ Signing the disk image"
codesign --sign "$DMG_IDENTITY" --timestamp "$DMG"
codesign --verify --strict --verbose=2 "$DMG"

echo "▸ Notarizing the disk image (typically 1-5 minutes)"
notarize "$DMG"

echo "▸ Stapling notarization ticket to the disk image"
staple "$DMG"

echo "▸ Gatekeeper assessment (disk image)"
spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
(cd "$DIST" && shasum -a 256 "$DMG_NAME" | tee "$DMG_NAME.sha256")

echo ""
echo "✅ Done: $ZIP and $DMG (symbols: $DSYM_ZIP)"
echo ""
echo "Next steps:"
echo "  git tag v$VERSION && git push $RELEASE_REMOTE v$VERSION"
# --verify-tag: refuse unless the tag is already on GitHub. Without it, gh
# stops on a tag that exists only locally, but creates one missing locally
# too from the default branch's head, which need not be the commit built above.
echo "  gh release create v$VERSION \"$DMG\" \"$DMG.sha256\" \"$ZIP\" \"$ZIP.sha256\" \"$DSYM_ZIP\" --verify-tag --title \"$APP_NAME $VERSION\" --notes-file <notes.md>"
