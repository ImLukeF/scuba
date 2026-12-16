#!/bin/bash
# Builds Scuba.app into build/. With --install, puts it in /Applications and links the `scuba` command into
# ~/.local/bin. Signs with SCUBA_SIGN (a codesigning identity) when set, so macOS keeps its permissions between builds.
# With --release (needs SCUBA_SIGN set to a Developer ID identity), notarizes and staples it and writes
# build/Scuba-<version>.zip, using the App Store Connect key named in ~/.appstoreconnect/asc.env.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release
app=build/Scuba.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp .build/release/scuba "$app/Contents/MacOS/scuba"
icon=.build/AppIcon.icns
if [[ ! -f "$icon" || scripts/icon.swift -nt "$icon" || Sources/scuba/Mark.swift -nt "$icon" ]]; then
  swiftc -O -parse-as-library Sources/scuba/Mark.swift scripts/icon.swift -o .build/make-icon
  .build/make-icon "$icon"
fi
cp "$icon" "$app/Contents/Resources/AppIcon.icns"
version="1.0.$(git rev-list --count HEAD 2>/dev/null || echo 0)"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Scuba</string>
  <key>CFBundleDisplayName</key><string>Scuba</string>
  <key>CFBundleIdentifier</key><string>app.heyparley.scuba</string>
  <key>CFBundleExecutable</key><string>scuba</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$version</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSCameraUsageDescription</key><string>Scuba looks through the camera when you ask it to look at something you're showing it.</string>
  <key>NSMicrophoneUsageDescription</key><string>Scuba listens when you press Control+Space, so you can ask out loud.</string>
  <key>NSSpeechRecognitionUsageDescription</key><string>Scuba turns what you say into words on this Mac.</string>
</dict>
</plist>
PLIST
if [[ -n "${SCUBA_SIGN:-}" ]]; then
  codesign --force --options runtime --timestamp --entitlements scripts/entitlements.plist --sign "$SCUBA_SIGN" "$app"
else
  codesign --force --sign - "$app"
fi
echo "Built $app ($version)"
if [[ "${1:-}" == "--release" ]]; then
  [[ -n "${SCUBA_SIGN:-}" ]] || { echo "Set SCUBA_SIGN to a Developer ID identity to release." >&2; exit 1; }
  source "$HOME/.appstoreconnect/asc.env"
  zip="build/Scuba-$version.zip"
  rm -f "$zip"
  ditto -c -k --keepParent "$app" "$zip"
  xcrun notarytool submit "$zip" --wait \
    --key "$HOME/.appstoreconnect/private_keys/AuthKey_$ASC_KEY_ID.p8" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID"
  xcrun stapler staple "$app"
  rm -f "$zip"
  ditto -c -k --keepParent "$app" "$zip"
  echo "Released $zip"
fi
if [[ "${1:-}" == "--install" ]]; then
  osascript -e 'quit app id "app.heyparley.scuba"' 2>/dev/null || true
  sleep 0.5
  rm -rf /Applications/Scuba.app
  cp -R "$app" /Applications/Scuba.app
  mkdir -p "$HOME/.local/bin"
  ln -sf /Applications/Scuba.app/Contents/MacOS/scuba "$HOME/.local/bin/scuba"
  open -g /Applications/Scuba.app
  echo "Installed /Applications/Scuba.app; the scuba command is in ~/.local/bin."
fi
