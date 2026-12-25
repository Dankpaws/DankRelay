#!/bin/sh
set -eu
cd "$(dirname "$0")"
app=DankRelay.app
flags=
if [ "${1:-}" = --plasma ]; then
    app="DankRelay Plasma.app"
    flags=-DPLASMA
fi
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
xcrun swiftc $flags -swift-version 5 -O Stream.swift Audio.swift Quic.swift Gamepad.swift Input.swift HostStore.swift Hub.swift Deploy.swift Updater.swift AutoTune.swift Diagnostics.swift main.swift -o "$app/Contents/MacOS/DankRelay"
if [ -f make-icon.swift ]; then
    tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/dr-icon.XXXXXX")
    trap 'rm -rf "$tmpdir"' EXIT
    iconset="$tmpdir/AppIcon.iconset"
    mkdir -p "$iconset"
    xcrun swift make-icon.swift "$iconset" && iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"
fi
cat > "$app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.dankrelay.preview</string>
<key>CFBundleName</key><string>DankRelay</string>
<key>CFBundleExecutable</key><string>DankRelay</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>3</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
EOF
if [ -n "$flags" ]; then
    plist="$app/Contents/Info.plist"
    plutil -replace CFBundleIdentifier -string local.dankrelay.plasma "$plist"
    plutil -replace CFBundleName -string "DankRelay Plasma" "$plist"
    plutil -replace CFBundleVersion -string 9 "$plist"
fi
codesign --force --sign - "$app"
codesign --verify --strict "$app"
