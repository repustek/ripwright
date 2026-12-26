#!/usr/bin/env bash
# Headless-ish smoke: imports + readiness (no GUI mainloop required for this script)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PY="$ROOT/.venv/bin/python"
export PYTHONPATH="$ROOT${PYTHONPATH:+:$PYTHONPATH}"
"$PY" - <<'PY'
from ripwright.version import __version__
from ripwright.settings import load_settings, DEFAULT_BASE
from ripwright.readiness import (
    check_drive,
    check_makemkv,
    check_handbrake,
    check_rsync,
    check_destinations,
    detect_os_family,
    build_install_plan,
    probe_optical_access,
)
from ripwright.engine_runner import EngineRunner, ENGINE
from ripwright.progress import parse_engine_line, ProgressModel
from ripwright.folder_picker import pick_directory
from pathlib import Path

print("version", __version__)
assert Path(ENGINE).is_file(), ENGINE
s = load_settings()
print("settings base", s.base_dir)
family = detect_os_family()
print("os_family", family)
assert family in ("debian", "fedora", "arch", "unknown")
opt = probe_optical_access(0)
print("optical", opt)
plan = build_install_plan(disc_id=0)
for step in plan:
    print("plan", step.label, "->" , step.skip_reason or "RUN")
print("drive", check_drive(0))
print("makemkv", check_makemkv())
print("handbrake", check_handbrake())
print("rsync", check_rsync())
print("dest empty", check_destinations("", "", s.base_dir))
movies = str(Path(s.base_dir) / "_proto_movies")
tv = str(Path(s.base_dir) / "_proto_tv")
print("dest ok", check_destinations(movies, tv, s.base_dir))
r = EngineRunner()
s.movies_dir = movies
s.tv_dir = tv
s.force_movie = True
argv = r.build_argv(s)
env = r.build_env(s)
assert "RIPWRIGHT_BASE_DIR" in env
assert "--movie" in argv
print("argv", argv)
s.force_movie = False
s.show_name = "Example Show"
s.season = "1"
s.start_episode = 9
argv_show = r.build_argv(s)
assert "--show" in argv_show
assert "Example Show" in argv_show
assert "--season" in argv_show and "1" in argv_show
assert "--start" in argv_show and "9" in argv_show
assert "--movie" not in argv_show
print("argv_show", argv_show)
m = ProgressModel()
parse_engine_line(m, "Scanning disc 0...")
parse_engine_line(m, "=== All done! ===")
assert m.states["Scan"].value in ("active", "done")
print("progress ok", m.states["Done"], m.status)

m2 = ProgressModel()
parse_engine_line(m2, "Disc name: 'ROBOCOP'")
parse_engine_line(
    m2,
    "Encode path: NVENC H.264 · CQ 17 · encoder-preset slow (audio/subs from 'HQ 1080p30 Surround')",
)
assert m2.title == "ROBOCOP"
assert m2.encode_method == "GPU"
parse_engine_line(
    m2,
    "⚠ NVENC encode failed or output too small; falling back to x264 preset 'HQ 1080p30 Surround'",
)
assert m2.encode_method == "CPU"
parse_engine_line(m2, "Encoding: task 1 of 1, 42.50 %")
assert m2.percent == 42.0
parse_engine_line(m2, "Copying to /tmp/Movies...")
assert m2.percent is None  # new Save stage resets bar
parse_engine_line(m2, "  1.00G  55%  100MB/s")
assert m2.percent == 55.0
print("encode_method/percent ok", m2.encode_method, m2.percent)

# folder picker import only (no GUI dialog)
assert callable(pick_directory)
# engine fail-copy markers present
engine_txt = Path(ENGINE).read_text(encoding="utf-8", errors="ignore")
assert "did not see disc content" in engine_txt
assert "not a 60-minute title issue" in engine_txt
print("SMOKE_OK")
PY
