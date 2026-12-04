#!/bin/zsh
# Archives the iOS app and uploads it to App Store Connect for TestFlight (docs/TESTFLIGHT.md).
#
#   scripts/testflight.sh            archive (Release) and upload
#   scripts/testflight.sh --no-upload   archive and export an .ipa only (a dry run)
#
# Signing is automatic (team DS9LN4472U); the upload uses the Apple account signed in to Xcode. The build
# number is the UTC time (yyyyMMddHHmm), so every upload is newer than the last without editing the project.
# The version shown in TestFlight is MARKETING_VERSION from the project.

set -euo pipefail

ROOT="${0:A:h:h}"
OUT="$ROOT/build/testflight"
ARCHIVE="$OUT/RemoteDesktop.xcarchive"
BUILD_NUMBER=$(date -u +%Y%m%d%H%M)
destination=upload
[[ "${1:-}" == "--no-upload" ]] && destination=export

say() { print -r -- "testflight: $*"; }

rm -rf "$OUT"
mkdir -p "$OUT"

say "archiving build $BUILD_NUMBER"
xcodebuild -quiet archive \
    -project "$ROOT/Apps/iOS/RemoteDesktop.xcodeproj" -scheme RemoteDesktop -configuration Release \
    -destination "generic/platform=iOS" -archivePath "$ARCHIVE" \
    -allowProvisioningUpdates CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
    > "$OUT/archive.log" 2>&1 || { tail -30 "$OUT/archive.log"; say "archive failed (full log: $OUT/archive.log)"; exit 1; }

cat > "$OUT/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key><string>app-store-connect</string>
    <key>destination</key><string>$destination</string>
    <key>teamID</key><string>DS9LN4472U</string>
    <key>signingStyle</key><string>automatic</string>
    <key>manageAppVersionAndBuildNumber</key><false/>
    <key>uploadSymbols</key><true/>
</dict>
</plist>
PLIST

say "$([[ $destination == upload ]] && print "exporting and uploading" || print "exporting (no upload)")"
xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportOptionsPlist "$OUT/ExportOptions.plist" \
    -exportPath "$OUT/export" -allowProvisioningUpdates > "$OUT/export.log" 2>&1 \
    || { tail -30 "$OUT/export.log"; say "export failed (full log: $OUT/export.log)"; exit 1; }

if [[ $destination == upload ]]; then
    say "uploaded build $BUILD_NUMBER; it shows in TestFlight after Apple finishes processing (usually 5–15 min)"
else
    say "exported to $OUT/export"
fi
