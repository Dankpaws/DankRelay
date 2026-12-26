#!/bin/sh
set -eu
cd "$(dirname "$0")"
app=DankRelay.app
# Keep --plasma working for older build commands. One viewer handles all hosts.
case "${1:-}" in
    ""|--plasma) ;;
    *) echo "Usage: sh mac/build.sh" >&2; exit 1 ;;
esac
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp ../LICENSE ../updater.py "$app/Contents/Resources/"
version=$(cat ../VERSION 2>/dev/null || echo 1.0.0)
if [ -f ../deploy-files.txt ]; then
    payload="$app/Contents/Resources/Host"
    mkdir -p "$payload"
    while IFS= read -r file; do
        cp "../$file" "$payload/"
    done < ../deploy-files.txt
fi
xcrun swiftc -target arm64-apple-macosx14.0 -swift-version 5 -O Stream.swift Audio.swift Quic.swift Gamepad.swift Input.swift HostStore.swift Theme.swift Hub.swift Session.swift Menus.swift Deploy.swift Updater.swift AutoTune.swift Diagnostics.swift main.swift -o "$app/Contents/MacOS/DankRelay"
cp icon/Assets.car icon/AppIcon.icns "$app/Contents/Resources/"
cat > "$app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.dankrelay.plasma</string>
<key>CFBundleName</key><string>DankRelay</string>
<key>CFBundleDisplayName</key><string>DankRelay</string>
<key>CFBundleExecutable</key><string>DankRelay</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>13</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleIconName</key><string>AppIcon</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
EOF
codesign --force --sign - "$app"
codesign --verify --strict "$app"
