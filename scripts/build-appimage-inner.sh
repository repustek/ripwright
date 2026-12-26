#!/usr/bin/env bash
# Runs INSIDE the Ubuntu 22.04 build container.
# Produces dist/Ripwright-<ver>-x86_64.AppImage
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
VER="$(tr -d '[:space:]' < VERSION)"
NAME="Ripwright"
ARCH="x86_64"
OUT_DIR="$ROOT/dist"
APPDIR="$OUT_DIR/${NAME}.AppDir"
SPEC="$ROOT/packaging/Ripwright.spec"

echo "==> Ripwright AppImage inner build · VERSION=$VER"

rm -rf "$OUT_DIR/pyi" "$APPDIR" "$OUT_DIR/${NAME}-${VER}-${ARCH}.AppImage"
mkdir -p "$OUT_DIR/pyi"

python3 -m pip install --upgrade pip
python3 -m pip install -r requirements.txt pyinstaller

# PyInstaller onedir into dist/pyi/Ripwright/
python3 -m PyInstaller \
  --noconfirm \
  --clean \
  --distpath "$OUT_DIR/pyi" \
  --workpath "$OUT_DIR/pyi/build" \
  "$SPEC"

BIN_DIR="$OUT_DIR/pyi/Ripwright"
test -x "$BIN_DIR/Ripwright" || test -f "$BIN_DIR/Ripwright"

# Assemble AppDir
mkdir -p "$APPDIR/usr/bin" "$APPDIR/usr/share/applications" "$APPDIR/usr/share/icons/hicolor/256x256/apps"
cp -a "$BIN_DIR/." "$APPDIR/usr/bin/"
cp "$ROOT/assets/icon.png" "$APPDIR/usr/share/icons/hicolor/256x256/apps/ripwright.png"
cp "$ROOT/assets/icon.png" "$APPDIR/ripwright.png"
cp "$ROOT/packaging/Ripwright.desktop" "$APPDIR/ripwright.desktop"
cp "$ROOT/packaging/Ripwright.desktop" "$APPDIR/usr/share/applications/ripwright.desktop"
cp "$ROOT/packaging/AppRun" "$APPDIR/AppRun"
chmod +x "$APPDIR/AppRun" "$APPDIR/usr/bin/Ripwright"

# Rewrite desktop Icon= to AppDir-relative name
sed -i 's/^Icon=.*/Icon=ripwright/' "$APPDIR/ripwright.desktop"

export ARCH
# Many CI/containers lack FUSE — extract-and-run appimagetool if needed
if ! appimagetool --appimage-extract-and-run "$APPDIR" "$OUT_DIR/${NAME}-${VER}-${ARCH}.AppImage" 2>/tmp/ait.err; then
  if grep -qi fuse /tmp/ait.err; then
    echo "appimagetool FUSE issue — trying APPIMAGE_EXTRACT_AND_RUN=1"
    APPIMAGE_EXTRACT_AND_RUN=1 appimagetool "$APPDIR" "$OUT_DIR/${NAME}-${VER}-${ARCH}.AppImage"
  else
    cat /tmp/ait.err >&2
    exit 1
  fi
fi

chmod +x "$OUT_DIR/${NAME}-${VER}-${ARCH}.AppImage"
ls -lh "$OUT_DIR/${NAME}-${VER}-${ARCH}.AppImage"
echo "==> DONE $OUT_DIR/${NAME}-${VER}-${ARCH}.AppImage"
