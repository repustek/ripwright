#!/usr/bin/env bash
# Optional source bootstrap for Fedora/Nobara (venv + deps).
# Preferred ship path is the AppImage; use this when hacking from a git checkout.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
echo "Ripwright setup in: $ROOT"

SYS_PY=""
for cand in /usr/bin/python3 /usr/local/bin/python3 /bin/python3; do
  if [[ -x "$cand" ]] && "$cand" -c "import venv, tkinter" 2>/dev/null; then
    SYS_PY=$cand
    break
  fi
done
if [[ -z "$SYS_PY" ]]; then
  echo "Need system Python with venv+tkinter:"
  echo "  sudo dnf install -y python3 python3-pip python3-tkinter"
  exit 1
fi
if ! "$SYS_PY" -c "import pip" 2>/dev/null && ! command -v pip3 >/dev/null; then
  echo "Need: sudo dnf install -y python3-pip"
  exit 1
fi

echo "Using $SYS_PY"
rm -rf .venv
if command -v uv >/dev/null 2>&1; then
  uv venv .venv --python "$SYS_PY"
  uv pip install --python .venv/bin/python -r requirements.txt
elif "$SYS_PY" -c "import venv" 2>/dev/null; then
  "$SYS_PY" -m venv .venv
  .venv/bin/python -m ensurepip --upgrade 2>/dev/null || true
  .venv/bin/python -m pip install --upgrade pip
  .venv/bin/python -m pip install -r requirements.txt
else
  echo "$SYS_PY cannot import venv — unexpected on Fedora. Try: sudo dnf install -y python3-pip python3-virtualenv"
  exit 1
fi

.venv/bin/python -c "import customtkinter, tkinter; print('SETUP_OK', customtkinter.__version__)"
echo "venv python -> $(readlink -f .venv/bin/python)"
echo "Now run: $ROOT/run.sh"
