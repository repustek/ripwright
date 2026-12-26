"""PyInstaller entry — locate bundled engine next to frozen tree."""
from __future__ import annotations

import os
import sys
from pathlib import Path


def _prepare_paths() -> None:
    if getattr(sys, "frozen", False):
        # onedir: .../Ripwright/Ripwright binary → _MEIPASS or beside exe
        base = Path(getattr(sys, "_MEIPASS", Path(sys.executable).resolve().parent))
        # Prefer _MEIPASS extract dir; also allow sibling engine/
        candidates = [
            base / "engine",
            Path(sys.executable).resolve().parent / "engine",
            Path(sys.executable).resolve().parent / "_internal" / "engine",
        ]
        for eng in candidates:
            if (eng / "ripwright-engine.sh").is_file():
                # engine_runner.ROOT = parents[1] of engine_runner.py in frozen layout
                # Patch env so runner can find scripts if needed
                os.environ["RIPWRIGHT_ENGINE_DIR"] = str(eng)
                break
        os.chdir(Path(sys.executable).resolve().parent)


_prepare_paths()

from ripwright.app import main  # noqa: E402

if __name__ == "__main__":
    main()
