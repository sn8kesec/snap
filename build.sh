#!/bin/bash
# Build the dependency-free Snap menu bar app.
# Optional: SIGN_ID="Snap Local Signing" ./build.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

APP_NAME="Snap"
BUNDLE_ID="local.costa.snap"
VERSION="1.3.0"
SIGN_ID="${SIGN_ID:--}"
BUILD_DIR="$SCRIPT_DIR/.build"
PRODUCT="$SCRIPT_DIR/$APP_NAME.app"
STAGING="$BUILD_DIR/staging/$APP_NAME.app"

if ! command -v swiftc >/dev/null 2>&1; then
    echo "error: Swift compiler not found. Run: xcode-select --install" >&2
    exit 1
fi

if [[ -n "${SDK_PATH:-}" ]]; then
    SDK="$SDK_PATH"
else
    HOST_MAJOR="$(sw_vers -productVersion | cut -d. -f1)"
    MATCHING_SDK="/Library/Developer/CommandLineTools/SDKs/MacOSX${HOST_MAJOR}.sdk"
    if [[ -d "$MATCHING_SDK" ]]; then
        SDK="$MATCHING_SDK"
    else
        SDK="$(xcrun --sdk macosx --show-sdk-path)"
    fi
fi

rm -rf "$BUILD_DIR/staging"
mkdir -p "$STAGING/Contents/MacOS" "$BUILD_DIR/module-cache" "$BUILD_DIR/clang-cache"

CLANG_MODULE_CACHE_PATH="$BUILD_DIR/clang-cache" swiftc \
    -sdk "$SDK" \
    -module-cache-path "$BUILD_DIR/module-cache" \
    -swift-version 5 \
    -parse-as-library \
    -target "$(uname -m)-apple-macosx13.0" \
    -O \
    -framework Cocoa \
    -framework Carbon \
    -framework CoreGraphics \
    -framework ServiceManagement \
    main.swift \
    -o "$STAGING/Contents/MacOS/$APP_NAME"

cat > "$STAGING/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
  <key>CFBundleName</key><string>${APP_NAME}</string>
  <key>CFBundleDisplayName</key><string>${APP_NAME}</string>
  <key>CFBundleExecutable</key><string>${APP_NAME}</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>5</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSScreenCaptureUsageDescription</key>
  <string>Snap captures a region you select so it can be saved as pentest evidence.</string>
</dict>
</plist>
EOF

plutil -lint "$STAGING/Contents/Info.plist" >/dev/null

if [[ "$SIGN_ID" != "-" ]] && ! security find-identity -v -p codesigning | grep -Fq "\"$SIGN_ID\""; then
    echo "error: Code-signing identity not found: $SIGN_ID" >&2
    exit 1
fi

codesign --force --sign "$SIGN_ID" --identifier "$BUNDLE_ID" "$STAGING"
codesign --verify --deep --strict "$STAGING"

rm -rf "$PRODUCT"
mv "$STAGING" "$PRODUCT"

echo "Built: $PRODUCT"
echo "SDK:   $SDK"
echo "Sign:  $SIGN_ID"
echo
echo "Install with: ditto '$PRODUCT' '/Applications/$APP_NAME.app'"
echo "Then open:     open '/Applications/$APP_NAME.app'"
