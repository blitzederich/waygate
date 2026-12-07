#!/bin/bash
# Build Waygate.app (SwiftPM release build + bundle resources + code signing).
#   ./build.sh                     build native-arch Waygate.app
#   ./build.sh --install           build and copy to ~/Applications/Waygate.app
#   ./build.sh --universal         build Universal binary (arm64 + x86_64)
#   ./build.sh --universal --dmg   build Universal binary and package dist/Waygate-<ver>.dmg
set -euo pipefail
cd "$(dirname "$0")"
APP="Waygate.app"

INSTALL=0
UNIVERSAL=0
MAKE_DMG=0
for arg in "$@"; do
  case "$arg" in
    --install)   INSTALL=1 ;;
    --universal) UNIVERSAL=1 ;;
    --dmg)       MAKE_DMG=1 ;;
    *) echo "Unknown option: $arg" >&2; exit 2 ;;
  esac
done

bash -n Resources/gateway-core.sh
bash -n Resources/device-setup.sh
bash -n Resources/public-ip-probe.sh
sh -n Resources/askpass.sh
python3 tools/l10n.py --check
for lproj in Resources/*.lproj; do
  [ -d "$lproj" ] || continue
  plutil -lint "$lproj/Localizable.strings" >/dev/null
done
if [ ! -f Resources/AppIcon.icns ]; then
  T="$(mktemp -d)"; mkdir -p "$T/AppIcon.iconset"
  swift tools/make-icon.swift "$T/icon.png"
  for s in 16 32 128 256 512; do
    sips -z $s $s "$T/icon.png" --out "$T/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) "$T/icon.png" --out "$T/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$T/AppIcon.iconset" -o Resources/AppIcon.icns
  rm -rf "$T"
fi

SDK_PATH="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
SDK_VER=""
if [ -n "$SDK_PATH" ] && [ -f "$SDK_PATH/SDKSettings.plist" ]; then
  SDK_VER="$(/usr/libexec/PlistBuddy -c 'Print :Version' "$SDK_PATH/SDKSettings.plist" 2>/dev/null || true)"
fi
COMMON_FLAGS=(-c release)
if [ -n "$SDK_VER" ]; then
  COMMON_FLAGS+=(-Xlinker -platform_version -Xlinker macos -Xlinker 13.0 -Xlinker "$SDK_VER")
fi

plutil -lint Info.plist >/dev/null
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

if [ "$UNIVERSAL" = 1 ]; then
  TMP_BIN_DIR="$(mktemp -d)"
  swift build "${COMMON_FLAGS[@]}" --arch arm64
  BIN_ARM64="$(swift build "${COMMON_FLAGS[@]}" --arch arm64 --show-bin-path)/Waygate"
  cp "$BIN_ARM64" "$TMP_BIN_DIR/Waygate-arm64"
  swift build "${COMMON_FLAGS[@]}" --arch x86_64
  BIN_X86_64="$(swift build "${COMMON_FLAGS[@]}" --arch x86_64 --show-bin-path)/Waygate"
  lipo -create "$TMP_BIN_DIR/Waygate-arm64" "$BIN_X86_64" -output "$APP/Contents/MacOS/Waygate"
  rm -rf "$TMP_BIN_DIR"
else
  swift build "${COMMON_FLAGS[@]}"
  BIN="$(swift build "${COMMON_FLAGS[@]}" --show-bin-path)/Waygate"
  cp "$BIN" "$APP/Contents/MacOS/Waygate"
fi
cp Info.plist "$APP/Contents/Info.plist"
cp Resources/gateway-core.sh "$APP/Contents/Resources/gateway-core.sh"
chmod 755 "$APP/Contents/Resources/gateway-core.sh"
cp Resources/device-setup.sh "$APP/Contents/Resources/device-setup.sh"
cp Resources/askpass.sh "$APP/Contents/Resources/askpass.sh"
cp Resources/public-ip-probe.sh "$APP/Contents/Resources/public-ip-probe.sh"
chmod 755 "$APP/Contents/Resources/device-setup.sh" "$APP/Contents/Resources/askpass.sh" "$APP/Contents/Resources/public-ip-probe.sh"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
for lproj in Resources/*.lproj; do
  [ -d "$lproj" ] || continue
  cp -R "$lproj" "$APP/Contents/Resources/"
done

SIGN_ID="${SIGN_IDENTITY:--}"
if [ "$SIGN_ID" = "-" ]; then
  codesign --force --sign - "$APP"
else
  codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$APP"
fi
codesign --verify --verbose=1 "$APP"
lipo -info "$APP/Contents/MacOS/Waygate"
echo "Done: $(pwd)/$APP"

if [ "$INSTALL" = 1 ]; then
  mkdir -p "$HOME/Applications"
  rm -rf "$HOME/Applications/$APP"
  cp -R "$APP" "$HOME/Applications/$APP"
  echo "Copied to ~/Applications/$APP"
fi

if [ "$MAKE_DMG" = 1 ]; then
  VER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)"
  SUFFIX=""
  if [ "$UNIVERSAL" = 1 ]; then
    SUFFIX="-universal"
  else
    SUFFIX="-$(uname -m)"
  fi
  mkdir -p dist
  DMG_PATH="dist/Waygate-${VER}${SUFFIX}.dmg"
  STAGE="$(mktemp -d)"
  trap 'rm -rf "$STAGE"' EXIT
  cp -R "$APP" "$STAGE/$APP"
  ln -s /Applications "$STAGE/Applications"
  cp Resources/AppIcon.icns "$STAGE/.VolumeIcon.icns"
  if command -v SetFile >/dev/null 2>&1; then
    SetFile -a C "$STAGE" || true
  fi
  rm -f "$DMG_PATH"
  hdiutil create \
    -volname "Waygate" \
    -srcfolder "$STAGE" \
    -ov \
    -format UDZO \
    -imagekey zlib-level=9 \
    "$DMG_PATH" >/dev/null
  (cd dist && shasum -a 256 "$(basename "$DMG_PATH")" > SHA256SUMS.txt)
  echo "DMG: $(pwd)/$DMG_PATH ($(du -h "$DMG_PATH" | awk '{print $1}'))"
  cat dist/SHA256SUMS.txt
fi
