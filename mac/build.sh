#!/bin/zsh
# Builds Crosswire.app into ~/Applications
set -e
cd "$(dirname "$0")"
APP="$HOME/Applications/Crosswire.app"
TMP=$(mktemp -d)
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O main.swift -o "$APP/Contents/MacOS/Crosswire" -framework Cocoa -framework WebKit -framework UserNotifications
cp Readability.js extract.js "$APP/Contents/Resources/"
swiftc icon.swift -o "$TMP/icon" -framework Cocoa && "$TMP/icon" "$TMP/icon.png"
mkdir "$TMP/AppIcon.iconset"
for s in 16 32 128 256 512; do
  sips -z $s $s "$TMP/icon.png" --out "$TMP/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) "$TMP/icon.png" --out "$TMP/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$TMP/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Crosswire</string>
  <key>CFBundleDisplayName</key><string>Crosswire</string>
  <key>CFBundleIdentifier</key><string>local.crosswire.reader</string>
  <key>CFBundleExecutable</key><string>Crosswire</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>LSMinimumSystemVersion</key><string>12.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict></plist>
PLIST
# Sign with a local "Crosswire Local Signing" certificate if there is one (macOS only lets signed apps ask
# for notification permission); otherwise ad-hoc. See README: Notifications.
IDENT="Crosswire Local Signing"
if security find-identity -p codesigning | grep -q "\"$IDENT\""; then
  codesign --force --deep -s "$IDENT" "$APP"
else
  codesign --force --deep -s - "$APP"
fi
rm -rf "$TMP"
echo "Built $APP"
