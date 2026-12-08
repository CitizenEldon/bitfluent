#!/bin/sh
# Builds app/build/Bitfluent.app with Xcode's toolchain.
#
#   app/build.sh                 release build, ad-hoc signed, no engine inside
#   CONFIG=debug app/build.sh
#   ENGINE_DIR=/path/to/engine SIGN_IDENTITY="Developer ID Application: …" app/build.sh
#
# ENGINE_DIR is a relocatable Python with the engine installed (bin/python3 -I -m bitfluent must
# work from it). It is copied to Contents/Resources/engine. Without it the app runs the command
# named by the BITFLUENT_ENGINE environment variable (development).
set -eu
cd "$(dirname "$0")"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

CONFIG="${CONFIG:-release}"
BUNDLE_ID="${BUNDLE_ID:-io.github.citizeneldon.Bitfluent}"
VERSION="${VERSION:-$(sed -n 's/^version = "\(.*\)"/\1/p' ../pyproject.toml)}"
# CFBundleVersion: a build number that only goes up (About shows "Version 0.1.7 (108)"). Release
# builds pass BUILD, one more than the last release's; without it, one is derived from the version.
BUILD="${BUILD:-$(echo "$VERSION" | awk -F. '{ print $1 * 10000 + $2 * 100 + $3 }')}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}" # "-" signs ad hoc
# Hardened runtime and a secure timestamp only for Developer ID (notarization); a self-signed identity
# has no team ID, so library validation would stop the engine loading its own extension modules.
case "$SIGN_IDENTITY" in "Developer ID"*) HARDEN="--options runtime --timestamp" ;; *) HARDEN="" ;; esac
ENGINE_DIR="${ENGINE_DIR:-}"

swift build -c "$CONFIG"
swift build -c release --product bitfluent-keys
BIN="$(swift build -c "$CONFIG" --show-bin-path)/Bitfluent"

APP=build/Bitfluent.app
rm -rf "$APP" build/Bitfluent.iconset
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Bitfluent"
strip -S "$APP/Contents/MacOS/Bitfluent"  # debug symbols name the folder the app was built in

# The icon is drawn by the app's own code (Mark.swift).
"$BIN" --render-icon build/Bitfluent.iconset
iconutil -c icns -o "$APP/Contents/Resources/Bitfluent.icns" build/Bitfluent.iconset

# The turquoise accent colour (Assets.xcassets), so standard controls take it without custom code.
xcrun actool Assets.xcassets --compile "$APP/Contents/Resources" --platform macosx \
	--minimum-deployment-target 27.0 --output-partial-info-plist build/assets.plist >/dev/null

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleName</key><string>Bitfluent</string>
	<key>CFBundleDisplayName</key><string>Bitfluent</string>
	<key>CFBundleExecutable</key><string>Bitfluent</string>
	<key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
	<key>CFBundleIconFile</key><string>Bitfluent</string>
	<key>NSAccentColorName</key><string>AccentColor</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>$VERSION</string>
	<key>CFBundleVersion</key><string>$BUILD</string>
	<key>NSHumanReadableCopyright</key><string>Copyright © 2026 CitizenEldon</string>
	<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
	<key>LSMinimumSystemVersion</key><string>27.0</string>
	<key>LSUIElement</key><true/>
	<key>LSApplicationCategoryType</key><string>public.app-category.productivity</string>
	<key>NSHighResolutionCapable</key><true/>
	<key>NSPrincipalClass</key><string>NSApplication</string>
	<key>NSAppleEventsUsageDescription</key><string>Bitfluent reads the address of the front browser tab, or which terminal tab is in front, to tell which AI model your prompt is for.</string>
	<key>NSScreenCaptureUsageDescription</key><string>Bitfluent reads the front window from a screenshot, on this Mac, when an app exposes no text.</string>
	<key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict>
</plist>
PLIST

# --- Engine hook: embed the Python engine -------------------------------------------------------
if [ -n "$ENGINE_DIR" ]; then
	ditto "$ENGINE_DIR" "$APP/Contents/Resources/engine"
	# Nested code must be signed before the app: every Mach-O file in the engine, innermost first.
	if [ "$SIGN_IDENTITY" != "-" ]; then
		find "$APP/Contents/Resources/engine" -type f \( -name '*.dylib' -o -name '*.so' -o -path '*/bin/python3*' \) -print0 |
			xargs -0 -n 20 codesign --force $HARDEN --sign "$SIGN_IDENTITY"
	fi
fi

# --- Key helper: built and signed once per change of its source, then copied unchanged ------------
# The Keychain trusts the exact helper binary, so an unchanged helper means no Keychain prompt after
# an app update. The signed copy is kept in build/keys-helper/ (Git-ignored) next to its source hash.
HELPER_SRC_HASH=$(shasum -a 256 Sources/KeysHelper/main.swift | cut -c1-16)
HELPER_DIR=build/keys-helper
if [ ! -x "$HELPER_DIR/bitfluent-keys" ] || [ "$(cat "$HELPER_DIR/source-hash" 2>/dev/null)" != "$HELPER_SRC_HASH-$SIGN_IDENTITY" ]; then
	mkdir -p "$HELPER_DIR"
	cp "$(swift build -c release --product bitfluent-keys --show-bin-path)/bitfluent-keys" "$HELPER_DIR/bitfluent-keys"
	strip -S "$HELPER_DIR/bitfluent-keys"
	codesign --force $HARDEN --identifier "$BUNDLE_ID.keys" --sign "$SIGN_IDENTITY" "$HELPER_DIR/bitfluent-keys"
	echo "$HELPER_SRC_HASH-$SIGN_IDENTITY" > "$HELPER_DIR/source-hash"
fi
mkdir -p "$APP/Contents/Helpers"
cp -p "$HELPER_DIR/bitfluent-keys" "$APP/Contents/Helpers/bitfluent-keys"

# --- Signing hook -------------------------------------------------------------------------------
# A stable identity keeps the Accessibility and Screen Recording grants and Keychain access across
# rebuilds. Ad-hoc builds lose them on every rebuild.
if [ "$SIGN_IDENTITY" = "-" ]; then
	codesign --force --sign - --identifier "$BUNDLE_ID" "$APP"
else
	codesign --force $HARDEN --entitlements Bitfluent.entitlements \
		--identifier "$BUNDLE_ID" --sign "$SIGN_IDENTITY" "$APP"
fi
echo "Built $PWD/$APP"
