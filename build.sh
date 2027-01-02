#!/bin/bash
# Builds "Mizzle Audio.app" (and Mizzle Audio.zip for sharing) next to this script.
# Needs the Xcode command line tools, the same ones that build Mizzle.
#
# Optional: put a file called AppIcon.icns (or Mizzle.icns) here and it becomes the Dock icon.

set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="Mizzle Audio"
EXEC_NAME="MizzleAudio"
BUNDLE_ID="com.example.MizzleAudio"
SOURCES=(main.swift Music.swift Party.swift ExclusiveDevice.swift DirectPCM.swift
         RemoteCore.swift RemoteLine.swift MacRemote.swift RemoteOptions.swift
         PlayLog.swift PickButtons.swift LibraryPages.swift ListeningCore.swift ListeningTools.swift Rewind.swift RewindView.swift
         SongLength.swift ListeningExtras.swift BookmarkTools.swift SmartPlaylistPage.swift PlayOrder.swift UpNext.swift CoverWall.swift)
VERSION="1.12.10"
MIN_MACOS="13.0"

for f in "${SOURCES[@]}"; do
    if [ ! -f "$f" ]; then echo "Error: $f not found next to this script." >&2; exit 1; fi
done

VLC_FW=""

ARCHS=(arm64 x86_64)
EXTRA=()

echo "Cleaning old build..."
rm -rf "$APP_NAME.app" "$APP_NAME.zip" .build_tmp
mkdir -p .build_tmp

for arch in "${ARCHS[@]}"; do
    echo "Compiling for $arch (this takes a minute)..."
    swiftc -O -swift-version 5 -target "$arch-apple-macos$MIN_MACOS" \
        ${EXTRA[@]+"${EXTRA[@]}"} \
        "${SOURCES[@]}" -o ".build_tmp/$EXEC_NAME-$arch"
done

echo "Creating the app..."
mkdir -p "$APP_NAME.app/Contents/MacOS" "$APP_NAME.app/Contents/Resources"
if [ "${#ARCHS[@]}" -eq 2 ]; then
    lipo -create ".build_tmp/$EXEC_NAME-arm64" ".build_tmp/$EXEC_NAME-x86_64" \
        -output "$APP_NAME.app/Contents/MacOS/$EXEC_NAME"
else
    cp ".build_tmp/$EXEC_NAME-${ARCHS[0]}" "$APP_NAME.app/Contents/MacOS/$EXEC_NAME"
    echo "  (built for ${ARCHS[0]} only, because that is all this VLCKit contains)"
fi

# --- app icon (optional) ---------------------------------------------------------------------
ICON_PLIST=""
for cand in "AppIcon.icns" "Mizzle.icns"; do
    if [ -f "$cand" ]; then
        echo "Adding app icon ($cand)..."
        cp "$cand" "$APP_NAME.app/Contents/Resources/AppIcon.icns"
        ICON_PLIST="    <key>CFBundleIconFile</key>
    <string>AppIcon</string>"
        break
    fi
done

echo "Writing Info.plist..."
cat > "$APP_NAME.app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>$APP_NAME</string>
    <key>CFBundleDisplayName</key>
    <string>$APP_NAME</string>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
    <key>CFBundleExecutable</key>
    <string>$EXEC_NAME</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>44</string>
$ICON_PLIST
    <key>LSMinimumSystemVersion</key>
    <string>$MIN_MACOS</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSLocalNetworkUsageDescription</key>
    <string>Lets an iPhone you have paired control Mizzle Audio over your own network.</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_mizzle-audio._tcp</string>
    </array>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
</dict>
</plist>
PLIST

echo "Signing (ad-hoc, no Apple Developer account needed)..."
codesign --force --deep --sign - "$APP_NAME.app"

echo "Zipping for sharing..."
ditto -c -k --keepParent "$APP_NAME.app" "$APP_NAME.zip"
rm -rf .build_tmp

echo
echo "Done."
echo "  App: $(pwd)/$APP_NAME.app"
echo "  Zip: $(pwd)/$APP_NAME.zip  (send this to other people)"

if [ "${1:-}" != "--no-open" ]; then open "$APP_NAME.app"; fi
