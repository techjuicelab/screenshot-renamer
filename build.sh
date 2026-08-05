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

# Sparkle — the auto-updater, embedded in the bundle. If it cannot be fetched
# (offline, say) the build still succeeds: the Swift sources guard the updater on
# `#if canImport(Sparkle)`, so the app simply ships without update checking
# rather than failing to build.
SPARKLE_VERSION=2.9.5
SPARKLE_SHA256=015336b601493e05c237964954bff6191370003d94edefe663724c88840d73cc
# Only the signed archive is cached, never an extracted tree. ~/Library/Caches is
# ordinary user-writable space with no TCC protection — unlike the source repo,
# anything running as this user can write there without a consent prompt — and
# whatever comes out of it is re-signed with the release certificate and shipped.
# A tree cached between runs would therefore be a place to drop code that we then
# sign ourselves. Re-verifying costs 60ms and re-extracting 840ms.
SPARKLE_TARBALL="$HOME/Library/Caches/space.techjuicelab.sparkle/Sparkle-${SPARKLE_VERSION}.tar.xz"

SPARKLE_FRAMEWORKS=""

sparkle_fetch() {
  # An explicit override wins, so release.sh can hand down a copy it has already
  # verified instead of every build re-doing the work.
  if [ -n "${SPARKLE_DIR:-}" ] && [ -d "$SPARKLE_DIR/Sparkle.framework" ]; then
    print -r -- "$SPARKLE_DIR"
    return 0
  fi

  mkdir -p "$(dirname "$SPARKLE_TARBALL")"
  if [ ! -f "$SPARKLE_TARBALL" ]; then
    curl -fsSL -o "$SPARKLE_TARBALL" \
      "https://github.com/sparkle-project/Sparkle/releases/download/${SPARKLE_VERSION}/Sparkle-${SPARKLE_VERSION}.tar.xz" \
      || { rm -f "$SPARKLE_TARBALL"; return 1; }
  fi

  # Checked on every build, not once at download time. The pinned hash is the
  # trust anchor, so verifying a cached archive is exactly as strong as fetching
  # it again.
  local actual
  actual=$(shasum -a 256 "$SPARKLE_TARBALL" | awk '{print $1}')
  if [ "$actual" != "$SPARKLE_SHA256" ]; then
    print -u2 "error:     Sparkle archive failed verification (expected $SPARKLE_SHA256, got $actual)"
    rm -f "$SPARKLE_TARBALL"
    return 1
  fi

  local dir
  dir=$(mktemp -d "${TMPDIR:-/tmp}/sparkle-XXXXXX") || return 1
  if ! tar -xf "$SPARKLE_TARBALL" -C "$dir" || [ ! -d "$dir/Sparkle.framework" ]; then
    rm -rf "$dir"
    return 1
  fi
  print -r -- "$dir"
}

sparkle_embed() {
  local src
  if ! src=$(sparkle_fetch); then
    print "sparkle:   unavailable — building without the auto-updater"
    return 0
  fi
  mkdir -p "$APP/Contents/Frameworks"
  ditto "$src/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"
  SPARKLE_FRAMEWORKS="$APP/Contents/Frameworks"
  # Clean up here, via $src, and not through a variable set inside
  # sparkle_fetch: that function runs in a command substitution, so any
  # assignment it makes dies with the subshell and the extracted tree would
  # survive every build — which is exactly what "never cache a tree" forbids.
  # A SPARKLE_DIR handed down by release.sh belongs to the caller, so never
  # remove that one.
  if [ -n "$src" ] && [ "$src" != "${SPARKLE_DIR:-}" ]; then
    rm -rf "$src"
  fi
  print "sparkle:   ${SPARKLE_VERSION} embedded"
}

sparkle_embed

SPARKLE_FLAGS=()
if [ -n "$SPARKLE_FRAMEWORKS" ]; then
  SPARKLE_FLAGS=(-F "$SPARKLE_FRAMEWORKS" -framework Sparkle
                 -Xlinker -rpath -Xlinker @executable_path/../Frameworks)
fi

# SwiftUI here needs macOS 14: Settings' openSettings environment action and the
# two-parameter onChange are both 14+. Apple Silicon only — a universal build
# would double compile time for machines this never targets.
swiftc -O -target arm64-apple-macos14.0 "${SPARKLE_FLAGS[@]}" -o "$BIN" Sources/*.swift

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
	<key>CFBundleShortVersionString</key><string>1.2</string>
	<key>CFBundleVersion</key><string>3</string>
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
	<!-- Sparkle. SUPublicEDKey is what makes an update trustworthy: Sparkle
	     accepts a download only if its EdDSA signature verifies against the key
	     the *installed* copy shipped with. Changing either of these two values
	     strands everyone running an older build, so they are effectively
	     permanent once a version is out. -->
	<key>SUFeedURL</key><string>https://raw.githubusercontent.com/techjuicelab/screenshot-renamer/main/appcast.xml</string>
	<key>SUPublicEDKey</key><string>Efqk/yyyq+Br71amu6/POKoiYz6RH4cpOhE7cpva94Q=</string>
	<key>SUEnableAutomaticChecks</key><true/>
	<key>SUScheduledCheckInterval</key><integer>86400</integer>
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
#
# CODESIGN_IDENTITY takes precedence over SIGN_IDENTITY so a release script can
# inject its own certificate without disturbing the local-build convention that
# make-signing-cert.sh prints.
SIGN_IDENTITY="${CODESIGN_IDENTITY:-${SIGN_IDENTITY:-TechJuice Local Code Signing}}"
if security find-identity -v -p codesigning 2>/dev/null | grep -qF "$SIGN_IDENTITY"; then
  STABLE_IDENTITY=1
else
  SIGN_IDENTITY=-
  STABLE_IDENTITY=0
fi

# Sign inside out. codesign seals nested bundles into the outer signature, so
# Sparkle's updater app, helper tool and XPC services have to carry our
# signature before the app is signed over them. Getting this backwards builds
# and installs fine, then fails at the moment an update is applied.
#
# No --options runtime: the app is not notarized, so a hardened runtime buys
# nothing here and its library validation is what breaks loading an embedded
# framework signed by a local identity.
if [ -d "$APP/Contents/Frameworks/Sparkle.framework" ]; then
  for nested in \
      "$APP/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Downloader.xpc" \
      "$APP/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Installer.xpc" \
      "$APP/Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app" \
      "$APP/Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate"; do
    [ -e "$nested" ] || continue
    codesign --force --sign "$SIGN_IDENTITY" --timestamp=none "$nested"
  done
  codesign --force --sign "$SIGN_IDENTITY" --timestamp=none \
    "$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
fi
codesign --force --sign "$SIGN_IDENTITY" --timestamp=none "$APP"

# /Applications is the expected home for an app and needs no sudo for admin
# users; fall back to ~/Applications on a locked-down machine. Override with:
#   SR_INSTALL_DIR=~/Applications ./build.sh
INSTALL_DIR="${SR_INSTALL_DIR:-}"
if [ -z "$INSTALL_DIR" ]; then
  if [ -w /Applications ]; then
    INSTALL_DIR=/Applications
  else
    INSTALL_DIR="$HOME/Applications"
  fi
fi
INSTALL_DIR="${INSTALL_DIR%/}"
INSTALLED="$INSTALL_DIR/$APP"

NEW_CDHASH=$(codesign -dvvv "$APP" 2>&1 | awk -F= '/^CDHash/{print $2}')
# The previous install may sit at either Applications location (installs went to
# ~/Applications before the move to /Applications); whichever exists speaks for
# the permissions the user already granted.
OLD_CDHASH=""
for existing in "$INSTALLED" "/Applications/$APP" "$HOME/Applications/$APP"; do
  [ -e "$existing" ] || continue
  OLD_CDHASH=$(codesign -dvvv "$existing" 2>&1 | awk -F= '/^CDHash/{print $2}')
  break
done
mkdir -p "$INSTALL_DIR"
rm -rf "$INSTALLED"
ditto "$APP" "$INSTALLED"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
[ -x "$LSREGISTER" ] && "$LSREGISTER" -f "$INSTALLED" || true

# Keep exactly one registered copy so `open -a` can never resolve ambiguously —
# drop the build-tree bundle and any copy at the other Applications location.
[ -x "$LSREGISTER" ] && "$LSREGISTER" -f -u "$PWD/$APP" || true
rm -rf "$APP"
for other in /Applications "$HOME/Applications"; do
  [ "$other" = "$INSTALL_DIR" ] && continue
  [ -e "$other/$APP" ] || continue
  [ -x "$LSREGISTER" ] && "$LSREGISTER" -f -u "$other/$APP" || true
  rm -rf "$other/$APP"
  echo "cleanup:   removed the earlier install at $other/$APP"
done

echo "installed: $INSTALLED"
echo "launch:    open -a ScreenshotRenamer"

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
