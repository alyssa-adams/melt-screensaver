#!/bin/bash
# Builds Melt.saver with Apple's Command Line Tools only (swiftc, lipo, codesign; no Xcode).
#
#   ./build.sh             build build/Melt.saver, for Apple Silicon and Intel Macs
#   ./build.sh install     build, then install it for this user (replaces an installed copy)
#   ./build.sh uninstall   remove the installed copy
#   ./build.sh zip         build, then zip it for a release (build/Melt.saver.zip)
set -euo pipefail
cd "$(dirname "$0")"

NAME=Melt
OUT="$PWD/build"
INSTALLED="$HOME/Library/Screen Savers/$NAME.saver"
MODCACHE="${TMPDIR:-/tmp}/melt-screensaver-module-cache"
FRAMEWORKS=(ScreenSaver ScreenCaptureKit AppKit Metal QuartzCore CoreGraphics)

build() {
  local bundle="$OUT/$NAME.saver" fw=() bins=()
  for f in "${FRAMEWORKS[@]}"; do fw+=(-framework "$f"); done
  rm -rf "$bundle" "$OUT/obj"
  mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources" "$OUT/obj"
  cp melt/Info.plist "$bundle/Contents/Info.plist"
  for arch in arm64 x86_64; do
    echo "compiling for $arch (this can take a few minutes)..."
    swiftc -swift-version 5 -O -parse-as-library -target "$arch-apple-macos14.0" \
      -module-cache-path "$MODCACHE-$arch" -module-name "$NAME" -Xlinker -bundle \
      -o "$OUT/obj/$NAME-$arch" melt/*.swift "${fw[@]}"
    bins+=("$OUT/obj/$NAME-$arch")
  done
  lipo -create "${bins[@]}" -output "$bundle/Contents/MacOS/$NAME"
  rm -rf "$OUT/obj"
  codesign --force --sign - "$bundle"          # ad-hoc signature: not notarized by Apple
  echo "built $bundle ($(lipo -archs "$bundle/Contents/MacOS/$NAME"))"
}

# Delete, then copy. Copying over an installed screensaver in place breaks its code signature in
# macOS's cache, and macOS then refuses to load it ("Code Signature Invalid").
install_saver() {
  killall legacyScreenSaver 2>/dev/null || true
  sleep 1
  rm -rf "$INSTALLED"
  mkdir -p "$HOME/Library/Screen Savers"
  ditto "$OUT/$NAME.saver" "$INSTALLED"
  killall legacyScreenSaver 2>/dev/null || true   # the next start loads the new copy
  echo "installed $INSTALLED"
}

case "${1:-build}" in
  build)     build ;;
  install)   build; install_saver ;;
  uninstall) killall legacyScreenSaver 2>/dev/null || true; rm -rf "$INSTALLED"; echo "removed $INSTALLED" ;;
  zip)       build; rm -f "$OUT/$NAME.saver.zip"
             (cd "$OUT" && ditto -c -k --keepParent "$NAME.saver" "$NAME.saver.zip")
             echo "wrote $OUT/$NAME.saver.zip" ;;
  *)         echo "usage: ./build.sh [build | install | uninstall | zip]"; exit 1 ;;
esac
