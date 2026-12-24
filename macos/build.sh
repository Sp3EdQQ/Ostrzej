#!/bin/sh
# Buduje Ostrzej.app dla Maców z procesorem Apple (arm64). Wynik: macos/build/Ostrzej.app
set -eu
cd "$(dirname "$0")"

swift build -c release --arch arm64

APP=build/Ostrzej.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/Shaders"
cp .build/arm64-apple-macosx/release/Ostrzej "$APP/Contents/MacOS/Ostrzej"
cp Info.plist "$APP/Contents/Info.plist"
cp ../Ostrzej/Shaders/*.glsl ../Ostrzej/Shaders/LICENSE-Anime4K.txt "$APP/Contents/Resources/Shaders/"
# Ikona z pliku Windows; bez niej program działa dalej.
sips -s format icns ../Ostrzej/ikona.ico --out "$APP/Contents/Resources/Ostrzej.icns" >/dev/null 2>&1 || echo "Uwaga: nie udało się przerobić ikony."

# Podpis lokalny. System wiąże z nim zgodę na nagrywanie ekranu, więc po każdym budowaniu trzeba ją nadać od nowa.
codesign --force --sign - "$APP"
echo "Gotowe: $(pwd)/$APP"
