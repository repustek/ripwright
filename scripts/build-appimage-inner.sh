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
mkdir -p "$APPDIR/usr/bin" "$APPDIR/usr/share/applications" \
  "$APPDIR/usr/share/icons/hicolor/256x256/apps" \
  "$APPDIR/usr/share/icons/hicolor/128x128/apps"
cp -a "$BIN_DIR/." "$APPDIR/usr/bin/"
# Desktop + AppImage file icon (file managers read .DirIcon as a real PNG)
cp "$ROOT/assets/icon.png" "$APPDIR/usr/share/icons/hicolor/256x256/apps/ripwright.png"
# 128px for thumbnailers that prefer mid sizes (Pillow optional in builder)
if python3 -c 'import PIL' 2>/dev/null; then
  APPDIR="$APPDIR" ROOT="$ROOT" python3 - <<'PY'
import os
from pathlib import Path
from PIL import Image
appdir = Path(os.environ["APPDIR"])
src = Path(os.environ["ROOT"]) / "assets" / "icon.png"
out = appdir / "usr/share/icons/hicolor/128x128/apps/ripwright.png"
out.parent.mkdir(parents=True, exist_ok=True)
Image.open(src).convert("RGBA").resize((128, 128), Image.Resampling.LANCZOS).save(out)
print("wrote", out)
PY
fi
# Fallback if Pillow missing in builder: copy 256 into 128 slot (better than none)
if [[ ! -f "$APPDIR/usr/share/icons/hicolor/128x128/apps/ripwright.png" ]]; then
  cp "$ROOT/assets/icon.png" "$APPDIR/usr/share/icons/hicolor/128x128/apps/ripwright.png"
fi
cp "$ROOT/assets/icon.png" "$APPDIR/ripwright.png"
# Real file — not a symlink — so appimagetool embeds a usable thumbnail
cp -f "$ROOT/assets/icon.png" "$APPDIR/.DirIcon"
cp "$ROOT/packaging/Ripwright.desktop" "$APPDIR/ripwright.desktop"
cp "$ROOT/packaging/Ripwright.desktop" "$APPDIR/usr/share/applications/ripwright.desktop"
cp "$ROOT/packaging/AppRun" "$APPDIR/AppRun"
chmod +x "$APPDIR/AppRun" "$APPDIR/usr/bin/Ripwright"

# Rewrite desktop Icon= to AppDir-relative name
sed -i 's/^Icon=.*/Icon=ripwright/' "$APPDIR/ripwright.desktop"
sed -i 's/^Icon=.*/Icon=ripwright/' "$APPDIR/usr/share/applications/ripwright.desktop"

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
