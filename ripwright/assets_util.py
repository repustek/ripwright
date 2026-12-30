"""Resolve bundled asset paths for source runs and frozen AppImage."""
from __future__ import annotations

import sys
from pathlib import Path


def asset_path(name: str) -> Path | None:
    """Return the first existing assets/<name> for source or PyInstaller onedir."""
    roots: list[Path] = []
    roots.append(Path(__file__).resolve().parents[1] / "assets")
    if getattr(sys, "frozen", False):
        exe_dir = Path(sys.executable).resolve().parent
        meipass = Path(getattr(sys, "_MEIPASS", exe_dir))
        roots.extend(
            [
                meipass / "assets",
                exe_dir / "assets",
                exe_dir / "_internal" / "assets",
            ]
        )
    for root in roots:
        path = root / name
        if path.is_file():
            return path
    return None
