#!/bin/bash
# Builds build/Nimbus.app: the SwiftUI app with nimbus-helper inside it.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/Nimbus.app"
VERSION="${VERSION:-0.1.13}"

if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

echo "› Building nimbus-helper"
# Keeps the paths of the machine that builds Nimbus, with its user name, out of the app.
export RUSTFLAGS="${RUSTFLAGS:-} --remap-path-prefix=$HOME=~ --remap-path-prefix=$ROOT=nimbus"
cargo build --release --manifest-path "$ROOT/core/Cargo.toml"

echo "› Building Nimbus"
swift build -c release --package-path "$ROOT/mac"
SWIFT_BIN="$(swift build -c release --package-path "$ROOT/mac" --show-bin-path)"

echo "› Drawing the icons"
"$ROOT/scripts/make-icons.sh"

echo "› Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$ROOT/build/icons/Nimbus.icns" "$APP/Contents/Resources/Nimbus.icns"
cp "$SWIFT_BIN/Nimbus" "$APP/Contents/MacOS/Nimbus"
# SwiftPM records the deployment target as the SDK version too. macOS reads that number to
# decide how an app looks, and would show Nimbus in the old style, without Liquid Glass. So
# it gets the SDK it was really built with.
xcrun vtool -set-build-version macos "$(sed -n 's/.*\.macOS(\.v\([0-9]*\)).*/\1/p' "$ROOT/mac/Package.swift").0" \
    "$(xcrun --sdk macosx --show-sdk-version)" -replace -output "$APP/Contents/MacOS/Nimbus" "$APP/Contents/MacOS/Nimbus" 2> /dev/null
cp "$ROOT/core/target/release/nimbus-helper" "$APP/Contents/MacOS/nimbus-helper"
# The debugging tables name every source file with its full path, user name included.
strip -S -x "$APP/Contents/MacOS/Nimbus" "$APP/Contents/MacOS/nimbus-helper" 2> /dev/null

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>Nimbus</string>
    <key>CFBundleIconFile</key><string>Nimbus</string>
    <key>CFBundleIdentifier</key><string>io.github.daan-25.nimbus</string>
    <key>CFBundleName</key><string>Nimbus</string>
    <key>CFBundleDisplayName</key><string>Nimbus</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$VERSION</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
    <key>NSHighResolutionCapable</key><true/>
    <!-- Lets Finder open .ipa files with Nimbus. macOS has an app of its own for them, which stays
         the first choice until you change that in the settings of Nimbus. -->
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key><string>iOS app</string>
            <key>CFBundleTypeRole</key><string>Viewer</string>
            <key>LSHandlerRank</key><string>Alternate</string>
            <key>LSItemContentTypes</key><array><string>com.apple.itunes.ipa</string></array>
        </dict>
    </array>
</dict>
</plist>
PLIST

# Nimbus for iPhone goes inside the Mac app, which installs it. Skipped without the iOS toolchain.
if rustup target list --installed 2>/dev/null | grep -qx aarch64-apple-ios; then
    "$ROOT/scripts/build-ios.sh"
    cp "$ROOT/build/Nimbus-iOS.ipa" "$APP/Contents/Resources/Nimbus-iOS.ipa"
else
    echo "› Skipping Nimbus for iPhone (run: rustup target add aarch64-apple-ios)"
fi

# With a certificate, every build is the same app to macOS, which then keeps the permissions you
# gave it. Without one, the build is signed ad hoc and works the same otherwise. The Keychain asks
# for your password after every build either way. See scripts/make-signing-identity.sh.
IDENTITY="${NIMBUS_SIGN_IDENTITY:-Nimbus Code Signing}"
if security find-identity -v -p codesigning 2> /dev/null | grep -q "\"$IDENTITY\""; then
    echo "› Signing as \"$IDENTITY\""
else
    echo "› Signing (ad hoc)"
    IDENTITY="-"
fi
codesign --force --sign "$IDENTITY" --identifier io.github.daan-25.nimbus.helper "$APP/Contents/MacOS/nimbus-helper"
codesign --force --sign "$IDENTITY" "$APP"

echo "✓ $APP"
