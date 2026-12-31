#!/bin/sh
# Builds Android/build/GlassMTP-Link.apk with Android Studio's own tools. Nothing is downloaded.
set -eu
cd "$(dirname "$0")"
export JAVA_HOME=${JAVA_HOME:-/Applications/Android Studio.app/Contents/jbr/Contents/Home}
sdk=${ANDROID_HOME:-$HOME/Library/Android/sdk}
tools=$(ls -d "$sdk"/build-tools/36.* | tail -1)
platform=$(ls -d "$sdk"/platforms/android-36* | tail -1)/android.jar
PATH="$JAVA_HOME/bin:$PATH"
rm -rf build/app build/*.apk && mkdir -p build/app/classes build/app/gen
"$tools/aapt2" compile --dir res -o build/app/res.zip
"$tools/aapt2" link build/app/res.zip -I "$platform" --manifest AndroidManifest.xml --java build/app/gen -o build/app/base.apk
javac -Xlint:all,-options -source 17 -target 17 -classpath "$platform:libs/zxing-core-3.5.0.jar" -d build/app/classes $(find src build/app/gen -name '*.java')
# Only the QR reading part of ZXing (Apache License 2.0).
(cd build/app/classes && jar xf ../../../libs/zxing-core-3.5.0.jar && find com/google/zxing -name '*.class' \
    -not -path 'com/google/zxing/common/*' -not -path 'com/google/zxing/qrcode/*' -mindepth 2 -delete && rm -rf META-INF com/google/zxing/MultiFormat* com/google/zxing/qrcode/encoder com/google/zxing/qrcode/QRCodeWriter.class)
"$tools/d8" --release --min-api 34 --lib "$platform" --output build/app $(find build/app/classes -name '*.class')
(cd build/app && zip -q base.apk classes.dex)
"$tools/zipalign" -f 4 build/app/base.apk build/app/aligned.apk
# Android only installs updates signed with the same key, so keep this file and its password, which stays out of the project.
password="$HOME/Library/Application Support/GlassMTP/Signing key backup/password"
if [ ! -f signing.keystore ]; then
    [ -f "$password" ] || (umask 077; mkdir -p "$(dirname "$password")"; openssl rand -hex 24 > "$password")
    keytool -genkeypair -keystore signing.keystore -storepass:file "$password" -alias link -keyalg EC -validity 10000 -dname "CN=GlassMTP Link"
fi
"$tools/apksigner" sign --ks signing.keystore --ks-pass "file:$password" --out build/GlassMTP-Link.apk build/app/aligned.apk
echo "Built Android/build/GlassMTP-Link.apk"
