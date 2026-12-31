#!/bin/sh
# Builds build/GlassMTP.app. Pass "debug" to include demo mode (GLASSMTP_DEMO=<folder>).
set -eu
cd "$(dirname "$0")"
config=${1:-release}
# Without this Mac's folder names in the app.
swift build -c "$config" --product GlassMTP -Xswiftc -file-prefix-map -Xswiftc "$PWD=."
app=build/GlassMTP.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$(swift build -c "$config" --show-bin-path)/GlassMTP" "$app/Contents/MacOS/"
strip -S "$app/Contents/MacOS/GlassMTP"
cp Support/Info.plist "$app/Contents/"
[ -f build/AppIcon.icns ] || { swift Support/icon.swift build/AppIcon.iconset && iconutil -c icns build/AppIcon.iconset -o build/AppIcon.icns; }
cp build/AppIcon.icns "$app/Contents/Resources/"
# The phone app always goes along in its newest version.
apk=Android/build/GlassMTP-Link.apk
if [ ! -f $apk ] || [ -n "$(find Android/src Android/res Android/libs Android/AndroidManifest.xml Android/build.sh -newer $apk -type f | head -1)" ]; then Android/build.sh; fi
plutil -insert GlassMTPLinkCode -string "$(sed -n 's/.*versionCode="\([0-9]*\)".*/\1/p' Android/AndroidManifest.xml)" "$app/Contents/Info.plist"
plutil -insert GlassMTPLinkVersion -string "$(sed -n 's/.*versionName="\([^"]*\)".*/\1/p' Android/AndroidManifest.xml)" "$app/Contents/Info.plist"
cp $apk "$app/Contents/Resources/"
echo "24c077cb675b72adfa759e9d46a561585201a999fba172e196de85c71aae7e56  Support/scrcpy-server" | shasum -a 256 -c -
cp Support/scrcpy-server Support/scrcpy-LICENSE.txt "$app/Contents/Resources/"
# With a certificate, macOS recognises the app after a rebuild and doesn't ask again for the keychain and local network.
identity=${GLASSMTP_IDENTITY:-$(security find-identity -v -p codesigning | awk '/Apple Development|Developer ID Application/ { print $2; exit }')}
codesign --force --timestamp=none --sign "${identity:--}" "$app"
echo "Built $app"
