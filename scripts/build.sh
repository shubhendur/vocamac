#!/bin/bash
# build.sh — Build, bundle, and sign VocaMac
# Usage: ./scripts/build.sh [debug|release]
#
# This script:
# 1. Builds VocaMac with Swift Package Manager
# 2. Creates/updates the .app bundle
# 3. Ad-hoc code signs with a stable identifier + entitlements
#
# IMPORTANT: After the first build, grant Accessibility and Input Monitoring
# permissions to VocaMac.app. These permissions persist as long as you don't
# delete the app bundle.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
cd "$PROJECT_DIR"

CONFIG="${1:-release}"
BUNDLE_ID="com.vocamac.app"
APP_NAME="VocaMac"
APP_DIR="${APP_NAME}.app"
ENTITLEMENTS="VocaMac.entitlements"
# Must match `platforms: [.macOS(...)]` in Package.swift.
MIN_MACOS="14.0"

# Code-signing identity. A stable certificate keeps the app's designated
# requirement constant across builds, so macOS keeps Accessibility / Input
# Monitoring / Microphone grants after rebuilds and reinstalls. Ad-hoc
# signing ("-") pins the requirement to the cdhash, which changes every build.
# Create the local identity once with: ./scripts/setup-signing.sh
SIGN_IDENTITY_NAME="${VOCAMAC_SIGN_IDENTITY:-VocaMac Local Signing}"
if [ -z "${VOCAMAC_ADHOC:-}" ] && security find-certificate -c "$SIGN_IDENTITY_NAME" >/dev/null 2>&1; then
    SIGN_IDENTITY="$SIGN_IDENTITY_NAME"
else
    SIGN_IDENTITY="-"
fi

# Kill any running VocaMac instances before building
if pgrep -f "VocaMac" > /dev/null 2>&1; then
    echo "🛑 Stopping running VocaMac..."
    pkill -f "VocaMac" 2>/dev/null
    sleep 1
fi

echo "🔨 Building VocaMac ($CONFIG)..."
BUILD_STAMP="$(mktemp)"
trap 'rm -f "$BUILD_STAMP"' EXIT
swift build -c "$CONFIG"

# Ask SwiftPM where products went. Don't hard-code it: newer toolchains
# (Swift 6.4+ build system) use .build/out/Products/<Config> instead of
# .build/arm64-apple-macosx/<config>, and the old folder may still hold a
# stale binary from an earlier toolchain.
BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"
BINARY="${BIN_DIR}/${APP_NAME}"
if [ ! -f "$BINARY" ]; then
    echo "❌ Build failed — binary not found at $BINARY"
    exit 1
fi
# Guard against packaging a stale binary: it must be newer than this build.
if [ ! "$BINARY" -nt "$BUILD_STAMP" ] && [ -n "$(find Sources -newer "$BINARY" -name '*.swift' | head -1)" ]; then
    echo "❌ $BINARY is older than the sources — refusing to package a stale build."
    exit 1
fi
echo "📍 Binary: $BINARY"

# Check if this is a fresh bundle creation or an update
FIRST_TIME=false
if [ ! -d "${APP_DIR}" ]; then
    FIRST_TIME=true
fi

echo "📦 Updating app bundle..."

# Create bundle structure
mkdir -p "${APP_DIR}/Contents/MacOS"
mkdir -p "${APP_DIR}/Contents/Resources"

# Update binary
cp -f "$BINARY" "${APP_DIR}/Contents/MacOS/${APP_NAME}"

# Update resource bundles
find "${BIN_DIR}" -maxdepth 1 -name "*.bundle" | while read -r bundle; do
    cp -rf "$bundle" "${APP_DIR}/Contents/Resources/"
done

# Embed dynamic frameworks (ten-vad). WhisperKit/FluidAudio are statically
# linked into the binary, but ten_vad.framework is a dynamic library loaded via
# @rpath at runtime, so it must be copied into Contents/Frameworks and the
# binary must carry an rpath pointing there.
BUILT_FW="${BIN_DIR}/ten_vad.framework"
if [ -d "$BUILT_FW" ]; then
    mkdir -p "${APP_DIR}/Contents/Frameworks"
    cp -Rf "$BUILT_FW" "${APP_DIR}/Contents/Frameworks/"
    # Add the embedded-frameworks rpath (harmless/no-op if already present).
    install_name_tool -add_rpath "@executable_path/../Frameworks" \
        "${APP_DIR}/Contents/MacOS/${APP_NAME}" 2>/dev/null || true
fi

# Copy app icon and compile Asset Catalog
if [ -f "Sources/VocaMac/Resources/AppIcon.icns" ]; then
    cp -f "Sources/VocaMac/Resources/AppIcon.icns" "${APP_DIR}/Contents/Resources/AppIcon.icns"

    # Extract PNGs from .icns and compile an Asset Catalog (Assets.car)
    # Modern macOS requires Assets.car for icons to render in Finder
    ICONSET_DIR="/tmp/vocamac-icon-build.iconset"
    XCASSETS_DIR="/tmp/vocamac-icon-build.xcassets"
    rm -rf "$ICONSET_DIR" "$XCASSETS_DIR"

    iconutil --convert iconset "Sources/VocaMac/Resources/AppIcon.icns" -o "$ICONSET_DIR" 2>/dev/null
    if [ -d "$ICONSET_DIR" ]; then
        mkdir -p "${XCASSETS_DIR}/AppIcon.appiconset"
        cp "$ICONSET_DIR"/*.png "${XCASSETS_DIR}/AppIcon.appiconset/"
        cat > "${XCASSETS_DIR}/AppIcon.appiconset/Contents.json" << 'ICONJSON'
{
  "images": [
    {"filename":"icon_16x16.png","idiom":"mac","scale":"1x","size":"16x16"},
    {"filename":"icon_16x16@2x.png","idiom":"mac","scale":"2x","size":"16x16"},
    {"filename":"icon_32x32.png","idiom":"mac","scale":"1x","size":"32x32"},
    {"filename":"icon_32x32@2x.png","idiom":"mac","scale":"2x","size":"32x32"},
    {"filename":"icon_128x128.png","idiom":"mac","scale":"1x","size":"128x128"},
    {"filename":"icon_128x128@2x.png","idiom":"mac","scale":"2x","size":"128x128"},
    {"filename":"icon_256x256.png","idiom":"mac","scale":"1x","size":"256x256"},
    {"filename":"icon_256x256@2x.png","idiom":"mac","scale":"2x","size":"256x256"},
    {"filename":"icon_512x512.png","idiom":"mac","scale":"1x","size":"512x512"},
    {"filename":"icon_512x512@2x.png","idiom":"mac","scale":"2x","size":"512x512"}
  ],
  "info": {"author":"xcode","version":1}
}
ICONJSON
        # Compile Asset Catalog — produces Assets.car which modern macOS needs
        xcrun actool "$XCASSETS_DIR" \
            --compile "${APP_DIR}/Contents/Resources" \
            --platform macosx \
            --minimum-deployment-target "$MIN_MACOS" \
            --app-icon AppIcon \
            --output-partial-info-plist /tmp/vocamac-icon-partial.plist 2>/dev/null && \
            echo "📎 App icon compiled (Assets.car)" || \
            echo "📎 App icon copied (.icns only — actool unavailable)"

        rm -rf "$ICONSET_DIR" "$XCASSETS_DIR" /tmp/vocamac-icon-partial.plist 2>/dev/null
    else
        echo "📎 App icon copied (.icns only)"
    fi
fi

# Create/update Info.plist
cat > "${APP_DIR}/Contents/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleVersion</key>
    <string>0.3.0</string>
    <key>CFBundleShortVersionString</key>
    <string>0.3.0</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>LSMinimumSystemVersion</key>
    <string>${MIN_MACOS}</string>
    <key>LSUIElement</key>
    <true/>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIconName</key>
    <string>AppIcon</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>VocaMac needs microphone access to capture your voice for transcription.</string>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
</dict>
</plist>
EOF

if [ "$SIGN_IDENTITY" = "-" ]; then
    echo "🔏 Code signing (${BUNDLE_ID}) — ad-hoc"
    echo "   ⚠️  Permissions will reset on every rebuild. Run ./scripts/setup-signing.sh once to fix."
else
    echo "🔏 Code signing (${BUNDLE_ID}) with \"${SIGN_IDENTITY}\" (permissions persist across rebuilds)"
fi

# Sign nested bundles first
find "${APP_DIR}/Contents/Resources" -name "*.bundle" -exec \
    codesign --force --sign "$SIGN_IDENTITY" {} \; 2>/dev/null || true

# Sign embedded frameworks before the app (nested code must be signed first).
find "${APP_DIR}/Contents/Frameworks" -name "*.framework" -exec \
    codesign --force --sign "$SIGN_IDENTITY" {} \; 2>/dev/null || true

# Sign the main app
codesign --force --sign "$SIGN_IDENTITY" \
    --identifier "$BUNDLE_ID" \
    --entitlements "$ENTITLEMENTS" \
    "${APP_DIR}"

echo "✅ Build complete!"
echo ""
echo "   App: $(pwd)/${APP_DIR}"
echo ""

# Verify
codesign -dv "${APP_DIR}" 2>&1 | grep -E "Identifier|CDHash|Authority"
codesign -d -r- "${APP_DIR}" 2>&1 | grep designated

echo ""
echo "🚀 To run:  open ${APP_DIR}"
echo "🔄 To rebuild: ./scripts/build.sh"

if [ "$FIRST_TIME" = true ]; then
    echo ""
    echo "⚠️  FIRST TIME SETUP:"
    echo "   1. Run: open ${APP_DIR}"
    echo "   2. System Settings → Privacy & Security → Accessibility → add VocaMac.app → ON"
    echo "   3. System Settings → Privacy & Security → Input Monitoring → add VocaMac.app → ON"
    echo "   4. Restart VocaMac: killall VocaMac && open ${APP_DIR}"
    echo ""
    if [ "$SIGN_IDENTITY" = "-" ]; then
        echo "   ⚠️  Ad-hoc signed: permissions reset on every rebuild."
        echo "   💡 Run ./scripts/setup-signing.sh once, then rebuild — grants will persist."
    fi
fi
