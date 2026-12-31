#!/usr/bin/env bash
# Host entry: build Ripwright AppImage via Ubuntu 22.04 Docker (build-only).
# Usage: ./scripts/build-appimage.sh
# Output: dist/Ripwright-<VERSION>-x86_64.AppImage
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
VER="$(tr -d '[:space:]' < VERSION)"
IMAGE="ripwright-appimage-builder:22.04"

if ! command -v docker >/dev/null 2>&1; then
  echo "Docker is required to build the AppImage (build host only)." >&2
  echo "  Ubuntu/Mint:  sudo apt install -y docker.io && sudo usermod -aG docker \$USER" >&2
  echo "  Fedora/Nobara: sudo dnf install -y docker && sudo systemctl enable --now docker" >&2
  echo "Then log out/in (or newgrp docker) and re-run." >&2
  exit 1
fi

DOCKER=(docker)
if ! docker info >/dev/null 2>&1; then
  if sudo docker info >/dev/null 2>&1; then
    DOCKER=(sudo docker)
  else
    echo "Docker is installed but not usable (daemon down or no permission)." >&2
    echo "Try: sudo systemctl start docker && sudo usermod -aG docker \$USER && newgrp docker" >&2
    exit 1
  fi
fi

echo "==> Building builder image $IMAGE"
"${DOCKER[@]}" build -t "$IMAGE" -f packaging/Dockerfile packaging/

echo "==> Running inner build (VERSION=$VER)"
mkdir -p dist
# Mount whole repo; write dist/ back to host
"${DOCKER[@]}" run --rm \
  -e HOME=/tmp \
  -e XDG_CACHE_HOME=/tmp/.cache \
  -v "$ROOT:/src:rw" \
  -w /src \
  "$IMAGE" \
  bash scripts/build-appimage-inner.sh

OUT="$ROOT/dist/Ripwright-${VER}-x86_64.AppImage"
test -f "$OUT"
# Public checksum: basename only — never lab paths (/mnt/…, /home/…)
SUM="$ROOT/dist/Ripwright-${VER}-x86_64.AppImage.sha256"
(
  cd "$ROOT/dist"
  sha256sum "Ripwright-${VER}-x86_64.AppImage" > "Ripwright-${VER}-x86_64.AppImage.sha256"
)
echo "==> Host result: $OUT"
ls -lh "$OUT" "$SUM"
echo "==> sha256 (public-safe basename form):"
cat "$SUM"
