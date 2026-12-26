#!/usr/bin/env bash
# Arch userland smoke for a Ripwright AppImage (probe only — no product rebuild).
# Runs inside Docker image archlinux:latest on the build host.
#
# Usage:
#   ./scripts/smoke-appimage-arch.sh [/path/to/Ripwright-x.y.z-x86_64.AppImage]
#
# Default AppImage: dist/Ripwright-$(cat VERSION)-x86_64.AppImage (pass a path to override)
# PASS = extract OK, no missing .so on Arch, AppRun stays alive ≥8s under xvfb.
# Does NOT prove optical rip / Flatpak readiness (needs a real Arch desktop + host tools).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VER="$(tr -d '[:space:]' < "$ROOT/VERSION")"
AI="${1:-$ROOT/dist/Ripwright-${VER}-x86_64.AppImage}"

if [[ ! -f "$AI" ]]; then
  echo "AppImage not found: $AI" >&2
  exit 1
fi

if ! command -v docker >/dev/null 2>&1; then
  echo "Docker required on the build host for this smoke." >&2
  exit 1
fi

DOCKER=(docker)
if ! docker info >/dev/null 2>&1; then
  if sg docker -c 'docker info' >/dev/null 2>&1; then
    DOCKER=(sg docker -c)
    # sg form runs a shell string; handle below
    USE_SG=1
  else
    echo "Docker installed but not usable (daemon/permissions)." >&2
    exit 1
  fi
else
  USE_SG=0
fi

SCRATCH="${TMPDIR:-/tmp}/ripwright-arch-smoke-$$"
mkdir -p "$SCRATCH"
# Extract runs as root inside Docker → squashfs-root is root-owned; wipe via Docker.
docker_cmd() {
  if [[ "${USE_SG:-0}" -eq 1 ]]; then
    sg docker -c "$*"
  else
    # shellcheck disable=SC2086
    eval "$*"
  fi
}
cleanup() {
  if [[ -d "$SCRATCH/squashfs-root" ]]; then
    docker_cmd "docker run --rm -v '$SCRATCH:/work:rw' archlinux:latest rm -rf /work/squashfs-root" >/dev/null 2>&1 || true
  fi
  rm -rf "$SCRATCH" 2>/dev/null || true
}
trap cleanup EXIT

cp -L "$AI" "$SCRATCH/Ripwright.AppImage"
chmod +x "$SCRATCH/Ripwright.AppImage"

cat > "$SCRATCH/inside.sh" <<'EOS'
#!/usr/bin/env bash
set -euo pipefail
pacman -Sy --noconfirm --needed fuse2 xorg-server-xvfb libx11 libxext libxrender libxft fontconfig freetype2 >/tmp/pacman.log 2>&1
cd /work
./Ripwright.AppImage --appimage-extract >/tmp/extract.log
ENTRY=squashfs-root/usr/bin/Ripwright
test -x "$ENTRY"
test -f squashfs-root/usr/bin/_internal/engine/ripwright-engine.sh

echo "ARCH_PRETTY=$(grep PRETTY_NAME /etc/os-release | cut -d= -f2 | tr -d '"')"
echo "ARCH_GLIBC=$(ldd --version | head -1)"
echo "NEEDED_GLIBC=$(readelf -V "$ENTRY" | grep -o 'GLIBC_[0-9.]*' | sort -Vu | tail -1)"

ldd "$ENTRY" >/tmp/ldd.txt 2>&1 || true
if grep -q 'not found' /tmp/ldd.txt; then
  echo "MISSING_LIBS"
  grep 'not found' /tmp/ldd.txt
  exit 2
fi
echo "NO_MISSING_LIBS"

set +e
timeout 8s xvfb-run -a -s '-screen 0 1280x800x24' ./squashfs-root/AppRun >/tmp/gui.out 2>/tmp/gui.err
RC=$?
set -e
echo "GUI_EXIT=$RC"
# 124 = still alive when timeout fired (expected); 0 = clean exit
if [[ "$RC" -eq 124 || "$RC" -eq 0 ]]; then
  echo "ARCH_SMOKE_RESULT=PASS"
  exit 0
fi
echo "ARCH_SMOKE_RESULT=FAIL"
echo "--- gui.err ---"
tail -40 /tmp/gui.err || true
exit 3
EOS
chmod +x "$SCRATCH/inside.sh"

echo "==> Pulling archlinux:latest (if needed)"
if [[ "$USE_SG" -eq 1 ]]; then
  sg docker -c "docker pull archlinux:latest"
  sg docker -c "docker run --rm -v '$SCRATCH:/work:rw' -w /work archlinux:latest bash /work/inside.sh"
else
  "${DOCKER[@]}" pull archlinux:latest
  "${DOCKER[@]}" run --rm -v "$SCRATCH:/work:rw" -w /work archlinux:latest bash /work/inside.sh
fi
