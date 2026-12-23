#!/bin/bash
# Builds the renderer with Vite, and the Swift bridge and the command-line tool, with the
# MLX Metal shaders and the Swift package's resource bundles, with Xcode, then packages the
# app. The shaders and bundles must be in the installed .app, not looked up in DerivedData.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ "$(uname -s)-$(uname -m)" == Darwin-arm64 ]] || { echo "Requires an Apple Silicon Mac." >&2; exit 1; }
mkdir -p build
# The renderer first: it takes a second, and a mistake in it should not wait for Xcode.
# Vite writes static files to build/renderer, the only renderer directory packaged.
echo "Building the renderer…"
npx vite build --logLevel warn
npx vite build --mode phone --logLevel warn
xcodegen generate --quiet
# Xcode resolves local packages independently of swift build. Use the checked-in lock.
lock=ElectronBridge.xcodeproj/project.xcworkspace/xcshareddata/swiftpm
mkdir -p "$lock"
cp ../core/Package.resolved "$lock/Package.resolved"
echo "Building the in-process Swift and Metal components. The first build in a new checkout takes a few minutes…"
xcodebuild -project ElectronBridge.xcodeproj -scheme ElectronBridge -configuration Release \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath build/DerivedData \
  -onlyUsePackageVersionsFromResolvedFile -skipMacroValidation -skipPackagePluginValidation \
  -quiet build >build/native.log 2>&1 || {
    grep -E 'error:|BUILD FAILED|unresolved|resolve package' build/native.log | head -40 >&2 || true
    echo "Full log: electron/build/native.log" >&2
    exit 1
  }
product=build/DerivedData/Build/Products/Release
mkdir -p build/resources
cp "$product/ElectronBridge.dylib" build/resources/LocalAgent.node
# Keep source filenames in the icon set unchanged so iconutil can match their sizes.
mkdir -p build/LocalAgent.iconset
cp assets/AppIcon.appiconset/*.png build/LocalAgent.iconset/
iconutil -c icns build/LocalAgent.iconset -o build/LocalAgent.icns
node scripts/package.mjs
