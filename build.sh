#!/bin/zsh
# Build ScreenshotRenamer.app (ad-hoc signed, no dependencies) and install it to
# ~/Applications.
#
# Override BUNDLE_ID if you are publishing your own build:
#   BUNDLE_ID=com.example.screenshotrenamer ./build.sh
set -e
cd "$(dirname "$0")"

APP=ScreenshotRenamer.app
BIN="$APP/Contents/MacOS/ScreenshotRenamer"
RESOURCES="$APP/Contents/Resources"
BUNDLE_ID="${BUNDLE_ID:-com.techjuicelab.screenshotrenamer}"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$RESOURCES"

# SwiftUI here needs macOS 14: Settings' openSettings environment action and the
# two-parameter onChange are both 14+. Apple Silicon only — a universal build
# would double compile time for machines this never targets.
swiftc -O -target arm64-apple-macos14.0 -o "$BIN" Sources/*.swift

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleExecutable</key><string>ScreenshotRenamer</string>
	<key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
	<key>CFBundleName</key><string>Screenshot Renamer</string>
	<key>CFBundleDisplayName</key><string>Screenshot Renamer</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>1.1</string>
	<key>CFBundleVersion</key><string>2</string>
	<key>CFBundleIconFile</key><string>AppIcon</string>
	<key>CFBundleDevelopmentRegion</key><string>en</string>
	<key>CFBundleLocalizations</key>
	<array>
		<string>en</string>
		<string>ko</string>
	</array>
	<key>LSMinimumSystemVersion</key><string>14.0</string>
	<key>NSHighResolutionCapable</key><true/>
	<key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST

# The in-app language switch cannot reach the name under the Dock icon or in the
# menu bar — macOS resolves that from the bundle before the process starts. So
# the display name is localized here and follows the *system* language, which is
# the behaviour every other Mac app has.
mkdir -p "$RESOURCES/en.lproj" "$RESOURCES/ko.lproj"
cat > "$RESOURCES/en.lproj/InfoPlist.strings" <<'STRINGS'
"CFBundleName" = "Screenshot Renamer";
"CFBundleDisplayName" = "Screenshot Renamer";
STRINGS
cat > "$RESOURCES/ko.lproj/InfoPlist.strings" <<'STRINGS'
"CFBundleName" = "스크린샷 이름 정리";
"CFBundleDisplayName" = "스크린샷 이름 정리";
STRINGS

# The analysis itself is Python. Shipping it inside the bundle is what makes the
# app work against a folder that has never been touched before; a copy sitting in
# the watched folder still wins at runtime, so anyone editing the prompt or the
# naming rules keeps that ability.
mkdir -p "$RESOURCES/pipeline"
cp pipeline/*.py "$RESOURCES/pipeline/"

if [ -f icon.png ]; then
  ICONSET=$(mktemp -d)/AppIcon.iconset
  mkdir -p "$ICONSET"
  for s in 16 32 128 256 512; do
    sips -z $s $s icon.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
    d=$((s * 2))
    sips -z $d $d icon.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$RESOURCES/AppIcon.icns"
  rm -rf "$(dirname "$ICONSET")"
else
  echo "warning:   icon.png missing — building without an app icon"
fi

# Prefer a stable local identity over ad-hoc. It is the difference between
# macOS asking for folder access once and asking after every single build:
# ad-hoc pins the designated requirement to the code hash itself
# (`designated => cdhash H"…"`), so a rebuilt binary is an app TCC has never
# seen. A certificate moves the requirement onto the certificate, which does
# not change when the code does. Run ./tools/make-signing-cert.sh to create one.
SIGN_IDENTITY="${SIGN_IDENTITY:-TechJuice Local Code Signing}"
if security find-identity -v -p codesigning 2>/dev/null | grep -qF "$SIGN_IDENTITY"; then
  codesign --force --sign "$SIGN_IDENTITY" "$APP"
  STABLE_IDENTITY=1
else
  codesign --force --sign - "$APP"
  STABLE_IDENTITY=0
fi

NEW_CDHASH=$(codesign -dvvv "$APP" 2>&1 | awk -F= '/^CDHash/{print $2}')
OLD_CDHASH=$(codesign -dvvv "$HOME/Applications/$APP" 2>&1 | awk -F= '/^CDHash/{print $2}')
mkdir -p "$HOME/Applications"
rm -rf "$HOME/Applications/$APP"
ditto "$APP" "$HOME/Applications/$APP"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
[ -x "$LSREGISTER" ] && "$LSREGISTER" -f "$HOME/Applications/$APP" || true

# Keep exactly one registered copy so `open -a` can never resolve ambiguously.
[ -x "$LSREGISTER" ] && "$LSREGISTER" -f -u "$PWD/$APP" || true
rm -rf "$APP"

echo "installed: $HOME/Applications/$APP"
echo "launch:    open \"\$HOME/Applications/$APP\""

if [ "$STABLE_IDENTITY" = "1" ]; then
  # Nothing to reset: the grant is tied to the certificate, so it outlives the
  # rebuild. Resetting here would recreate the very prompt the identity removes.
  echo "signed:    $SIGN_IDENTITY — 폴더 접근 권한이 재빌드를 넘어 유지됩니다"
else
  # Ad-hoc signing changes the CDHash whenever the binary changes, which
  # invalidates TCC grants (this app reads folders macOS protects) while System
  # Settings still shows them enabled. Reset only when the code actually changed.
  if [ "$NEW_CDHASH" != "$OLD_CDHASH" ]; then
    tccutil reset All "$BUNDLE_ID" >/dev/null 2>&1 || true
    echo "note:      binary changed — permissions reset, first run will prompt again"
    echo "hint:      ./tools/make-signing-cert.sh 를 한 번 실행하면 매번 묻지 않습니다"
  else
    echo "note:      binary unchanged — existing permissions kept"
  fi
fi
