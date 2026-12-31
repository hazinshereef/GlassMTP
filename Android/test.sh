#!/bin/sh
# Builds the phone app's server for the Mac, so that `swift test` can run against it.
set -eu
cd "$(dirname "$0")"
PATH="${JAVA_HOME:-/Applications/Android Studio.app/Contents/jbr/Contents/Home}/bin:$PATH"
mkdir -p build/test
javac -Xlint:all -classpath libs/zxing-core-3.5.0.jar -d build/test src/app/glassmtp/link/Server.java src/app/glassmtp/link/Responder.java src/app/glassmtp/link/Pairing.java src/app/glassmtp/link/Qr.java test/app/glassmtp/link/TestPhone.java test/app/glassmtp/link/TestQr.java
[ -f build/test/test.keystore ] || keytool -genkeypair -keystore build/test/test.keystore -storepass glassmtp -alias test -keyalg EC -groupname secp256r1 -dname "CN=Test" 2>/dev/null
