#!/bin/zsh
# Build the touch preview app for the iOS simulator: tools/touch-preview/build.sh [background.png]
# Output: build/touch-preview/TouchPreview.app
set -euo pipefail
HERE=${0:A:h}; ROOT=${HERE:h:h}
OUT="$ROOT/build/touch-preview"; APP="$OUT/TouchPreview.app"
BG=${1:-"$HERE/background.png"}
rm -rf "$APP"; mkdir -p "$APP" "$OUT/src"
cp "$ROOT/shims/AppKit/TouchControls.m" "$OUT/src/"   # beside the stand-in AppKitShim.h, not the real one
cp "$HERE/AppKitShim.h" "$OUT/src/"
SDK=$(xcrun --sdk iphonesimulator --show-sdk-path)
xcrun --sdk iphonesimulator clang -target arm64-apple-ios26.0-simulator -isysroot "$SDK" -fobjc-arc -fmodules -O0 -g \
  -I"$ROOT/third_party/SDL2-2.32.10/include" \
  "$HERE/main.m" "$OUT/src/TouchControls.m" "$HERE/sdl_stub.c" \
  -framework UIKit -framework GameController -o "$APP/TouchPreview"
# Record the 27.1 SDK so the simulator gives the app the whole screen on a foldable, as the game gets.
xcrun vtool -set-build-version iossim 26.0 27.1 -replace -output "$APP/TouchPreview.tmp" "$APP/TouchPreview" && mv "$APP/TouchPreview.tmp" "$APP/TouchPreview"
[ -f "$BG" ] && cp "$BG" "$APP/background.png"   # optional: a game screenshot, kept out of git
cat > "$APP/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>dev.hades2ios.touchpreview</string>
<key>CFBundleExecutable</key><string>TouchPreview</string>
<key>CFBundleName</key><string>Touch Preview</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>MinimumOSVersion</key><string>26.0</string>
<key>UILaunchScreen</key><dict/>
<key>UIDeviceFamily</key><array><integer>1</integer></array>
<key>UISupportedInterfaceOrientations</key><array><string>UIInterfaceOrientationLandscapeLeft</string><string>UIInterfaceOrientationLandscapeRight</string></array>
<key>UIApplicationSceneManifest</key><dict><key>UIApplicationSupportsMultipleScenes</key><false/>
<key>UISceneConfigurations</key><dict><key>UIWindowSceneSessionRoleApplication</key><array><dict>
<key>UISceneConfigurationName</key><string>Default</string><key>UISceneDelegateClassName</key><string>PreviewScene</string>
</dict></array></dict></dict>
</dict></plist>
PLIST
codesign -s - --force "$APP" >/dev/null 2>&1
echo "$APP"
