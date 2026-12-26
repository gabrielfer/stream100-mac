#!/bin/zsh
# Builds "Stream 100.app" in this folder.
#   ./build.sh             build only
#   ./build.sh --install   build and copy to /Applications
#   ./build.sh --zip       build for Apple Silicon and Intel, without a certificate, and zip it for a release
# SIGN_ID=<identity> picks the signing certificate; SIGN_ID=- signs without one.
set -e
cd "${0:A:h}"
[[ -z "$DEVELOPER_DIR" && -d /Applications/Xcode.app ]] && export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
VERSION=0.2
FLAGS=(-c release --product Stream100App)
# A release must not carry the certificate, which has its owner's e-mail in it.
[[ "$1" == "--zip" ]] && { FLAGS+=(--arch arm64 --arch x86_64); SIGN_ID=-; }
swift build $FLAGS
APP="Stream 100.app"
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$(swift build $FLAGS --show-bin-path)/Stream100App" "$APP/Contents/MacOS/Stream100"
strip -S "$APP/Contents/MacOS/Stream100"   # the debug symbols contain the folder names of the Mac that built it
cp AppIcon.icns "$APP/Contents/Resources/"
# The accent color, for what macOS draws by itself: focus rings, menus, tabs. Only Xcode has this tool; without it, those follow the Mac's own color.
xcrun actool Assets.xcassets --compile "$APP/Contents/Resources" --platform macosx --minimum-deployment-target 14.4 --accent-color AccentColor --output-partial-info-plist /dev/null >/dev/null 2>&1 || echo "No Xcode: the system's accent color will be used."
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>local.stream100.app</string>
  <key>CFBundleName</key><string>Stream 100</string>
  <key>CFBundleExecutable</key><string>Stream100</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>NSAccentColorName</key><string>AccentColor</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array><string>en</string></array>
  <key>LSMinimumSystemVersion</key><string>14.4</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>Needed to make the microphone bar rise when you speak. The audio is never recorded or sent.</string>
  <key>NSAppleEventsUsageDescription</key><string>Needed for the Spotify buttons.</string>
  <key>NSAudioCaptureUsageDescription</key><string>Needed to control the volume of each app with the knobs. The audio is never recorded or sent.</string>
</dict></plist>
PLIST
# With a certificate, macOS keeps the permissions you granted when you rebuild. Without one, or with another one, it asks again.
# So the order is fixed: Apple Development first, even on a Mac that also has a Developer ID.
ID=${SIGN_ID:-$(security find-identity -v -p codesigning | awk '/Apple Development/ && !a {a=$2} /Developer ID Application/ && !d {d=$2} END {print a ? a : d}')}
codesign --force --sign "${ID:--}" "$APP"
if [[ "$1" == "--install" ]]; then
  pgrep -f "Stream 100.app/Contents/MacOS/Stream100" >/dev/null && { echo "Quit Stream 100 first, then run this again."; exit 1; }
  rm -rf "/Applications/$APP"; cp -R "$APP" /Applications/; APP="/Applications/$APP"
fi
if [[ "$1" == "--zip" ]]; then
  ZIP="Stream100-$VERSION.zip"; rm -f "$ZIP"; ditto -c -k --norsrc --keepParent "$APP" "$ZIP"; APP="$ZIP"
fi
echo "Done: $APP"
