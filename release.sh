#!/bin/sh
# Makes the two files of a GitHub release in build/release. Nothing is uploaded.
# Before: raise CFBundleShortVersionString and CFBundleVersion in Support/Info.plist.
set -eu
cd "$(dirname "$0")"
read_info() { plutil -extract "$1" raw Support/Info.plist; }
version=$(read_info CFBundleShortVersionString)
[ -n "$(read_info GlassMTPRepository)" ] || { echo "Set GlassMTPRepository in Support/Info.plist to owner/name first."; exit 1; }
key=$(read_info GlassMTPUpdateKey)
[ -n "$key" ] && [ "$key" = "$(swift Support/sign.swift key)" ] || { echo "GlassMTPUpdateKey in Support/Info.plist has to be what 'swift Support/sign.swift key' prints."; exit 1; }
# An Apple Development certificate would show its owner's email address to everyone.
identity=$(security find-identity -v -p codesigning | awk '/Developer ID Application/ { print $2; exit }')
GLASSMTP_IDENTITY=${identity:--} ./build.sh
rm -rf build/release && mkdir -p build/release
ditto -c -k --keepParent build/GlassMTP.app build/release/GlassMTP.zip
swift Support/sign.swift sign build/release/GlassMTP.zip > build/release/GlassMTP.zip.sig
echo "Make a release with the tag v$version on GitHub and add both files in build/release."
