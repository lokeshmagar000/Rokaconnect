#!/bin/bash
set -e
cd "$(dirname "$0")"
swift build -c release
APP=build/Rokaconnect.app
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/Rokaconnect "$APP/Contents/MacOS/"
# SwiftPM stamps the binary as built with the 14.2 SDK (the minimum macOS). macOS 26+ then runs it as an old app:
# it reports Reduce transparency and Increase contrast as on, and all Liquid Glass draws flat grey.
# Stamp the SDK it was really built with (minimum macOS stays 14.2).
SDKV=$(xcrun --sdk macosx --show-sdk-version)
vtool -set-build-version macos 14.2 "$SDKV" -replace -output "$APP/Contents/MacOS/Rokaconnect" "$APP/Contents/MacOS/Rokaconnect"
cp AppIcon.icns "$APP/Contents/Resources/"
printf 'Share with Android uses message formats and constants from Google projects licensed under Apache License 2.0:\n  https://github.com/google/nearby\n  https://github.com/google/ukey2\n' > "$APP/Contents/Resources/NOTICE-Android-Sharing.txt"
cat > "$APP/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Rokaconnect</string>
<key>CFBundleExecutable</key><string>Rokaconnect</string>
<key>CFBundleIdentifier</key><string>com.rokaconnect.app</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleShortVersionString</key><string>1.6.0</string>
<key>CFBundleVersion</key><string>27</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
<key>NSLocalNetworkUsageDescription</key><string>Rokaconnect sends and receives files with your iPhone and Android phones over your local network.</string>
<key>NSBonjourServices</key><array><string>_rokaportal._tcp</string><string>_FC9F5ED42C8A._tcp</string></array>
<key>NSBluetoothAlwaysUsageDescription</key><string>Rokaconnect shows AirPods and Galaxy Buds battery.</string>
</dict></plist>
P
codesign --force --sign - -r="designated => identifier \"com.rokaconnect.app\"" "$APP"
echo "Built $APP"
