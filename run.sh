#!/usr/bin/env bash
# RUNSH_REV=2026-12-12a
# Ripwright launcher — bootstrap project venv if missing, then start GUI
# Prototype/dev path only. Final AppImage must bundle runtime (no user venv step).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
echo "Ripwright launcher RUNSH_REV=2026-12-12a"
VENV="$ROOT/.venv"
PY="$VENV/bin/python"
REQ="$ROOT/requirements.txt"

# Prefer a real distro Python. Never bind the venv to an agent/toolchain
# interpreter that happens to win on a polluted PATH (e.g. ~/.hermes/tools/…).
is_agent_python() {
  local p=$1
  case "$p" in
    */.hermes/*|*/hermes/tools/*|*/uv/python/*|*/.local/share/uv/python/*)
      return 0
      ;;
  esac
  return 1
}

python_ok() {
  local bin=$1
  [[ -x "$bin" ]] || return 1
  "$bin" -c "import venv, tkinter" 2>/dev/null
}

resolve_system_python() {
  local cand real
  for cand in /usr/bin/python3 /usr/local/bin/python3 /bin/python3; do
    if python_ok "$cand"; then
      printf '%s' "$cand"
      return 0
    fi
  done
  # Last resort: PATH python3, but reject agent/toolchain prefixes
  if cand=$(command -v python3 2>/dev/null); then
    real=$(readlink -f "$cand" 2>/dev/null || printf '%s' "$cand")
    if ! is_agent_python "$real" && python_ok "$cand"; then
      printf '%s' "$cand"
      return 0
    fi
  fi
  return 1
}

need_tk() {
  if ! "$1" -c "import tkinter" 2>/dev/null; then
    echo "Python tkinter missing. Install system package then re-run:" >&2
    echo "  Fedora/Nobara:  sudo dnf install -y python3-tkinter" >&2
    echo "  Mint/Ubuntu:    sudo apt install -y python3-tk" >&2
    return 1
  fi
}

install_reqs() {
  if command -v uv >/dev/null 2>&1; then
    uv pip install --python "$PY" -r "$REQ"
  elif [[ -x "$VENV/bin/pip" ]]; then
    "$VENV/bin/pip" install --upgrade pip
    "$VENV/bin/pip" install -r "$REQ"
  else
    "$PY" -m pip install --upgrade pip
    "$PY" -m pip install -r "$REQ"
  fi
}

# True when existing .venv points at a non-system / agent interpreter.
venv_is_poisoned() {
  local target
  [[ -e "$PY" || -L "$PY" ]] || return 1
  target=$(readlink -f "$PY" 2>/dev/null || true)
  [[ -n "$target" ]] || return 1
  if is_agent_python "$target"; then
    return 0
  fi
  # Also reject if it cannot import tkinter (broken for GUI)
  if ! "$PY" -c "import tkinter" 2>/dev/null; then
    return 0
  fi
  return 1
}

bootstrap_venv() {
  local SYS_PY
  if ! SYS_PY=$(resolve_system_python); then
    echo "Could not find a usable system Python (need venv + tkinter)." >&2
    echo "  Fedora/Nobara:  sudo dnf install -y python3 python3-pip python3-tkinter" >&2
    echo "  Mint/Ubuntu:    sudo apt install -y python3 python3-pip python3-venv python3-tk" >&2
    exit 1
  fi
  echo "Ripwright: first-run setup — creating .venv with $SYS_PY …"
  rm -rf "$VENV"

  # 1) uv (best) — pin absolute interpreter
  if command -v uv >/dev/null 2>&1; then
    uv venv "$VENV" --python "$SYS_PY"
    install_reqs
    echo "Ripwright: venv ready at $VENV (via uv · $SYS_PY)"
    return 0
  fi

  # 2) stdlib venv (Fedora/Nobara: no separate python3-venv package)
  if "$SYS_PY" -c "import venv" 2>/dev/null; then
    if "$SYS_PY" -m venv "$VENV"; then
      if ! "$PY" -m pip --version >/dev/null 2>&1; then
        "$PY" -m ensurepip --upgrade 2>/dev/null || true
      fi
      if ! "$PY" -m pip --version >/dev/null 2>&1; then
        echo "Ripwright: pip missing in venv — install python3-pip then re-run:" >&2
        echo "  sudo dnf install -y python3-pip" >&2
        echo "  (Mint/Ubuntu: sudo apt install -y python3-pip python3-venv)" >&2
        rm -rf "$VENV"
        exit 1
      fi
      install_reqs
      echo "Ripwright: venv ready at $VENV (via $SYS_PY -m venv)"
      return 0
    fi
  fi

  # 3) virtualenv package
  if command -v virtualenv >/dev/null 2>&1; then
    virtualenv -p "$SYS_PY" "$VENV"
    install_reqs
    echo "Ripwright: venv ready at $VENV (via virtualenv · $SYS_PY)"
    return 0
  fi

  echo "Could not create a Python venv automatically." >&2
  echo "" >&2
  echo "On Fedora/Nobara there is usually NO package named python3-venv." >&2
  echo "Install pip (and optional virtualenv), then re-run ./run.sh:" >&2
  echo "  sudo dnf install -y python3-pip python3-tkinter" >&2
  echo "  # optional: sudo dnf install -y python3-virtualenv" >&2
  echo "" >&2
  echo "Or install uv once, then re-run ./run.sh:" >&2
  echo "  curl -LsSf https://astral.sh/uv/install.sh | sh" >&2
  echo "" >&2
  echo "Mint/Ubuntu: sudo apt install -y python3-pip python3-venv python3-tk" >&2
  exit 1
}

if [[ -x "$PY" ]] && venv_is_poisoned; then
  echo "Ripwright: existing .venv points at a non-system Python — recreating…" >&2
  echo "  was: $(readlink -f "$PY" 2>/dev/null || echo "$PY")" >&2
  rm -rf "$VENV"
fi

if [[ ! -x "$PY" ]]; then
  bootstrap_venv
fi

if ! need_tk "$PY"; then
  exit 1
fi

if ! "$PY" -c "import customtkinter" 2>/dev/null; then
  echo "Ripwright: installing/repairing Python deps…"
  install_reqs
fi

# Test/CI hook: verify venv without opening the GUI
if [[ "${RIPWRIGHT_BOOTSTRAP_ONLY:-0}" == "1" ]]; then
  echo "BOOTSTRAP_DONE $(readlink -f "$PY")"
  exit 0
fi

exec "$PY" -m ripwright "$@"
