from __future__ import annotations

import shutil
import subprocess
from pathlib import Path
from tkinter import filedialog

from .hostenv import host_env


def pick_directory(title: str = "Choose folder") -> str | None:
    """Native directory picker when possible; Tk filedialog as last resort.

    Tries in order: zenity, kdialog, then Tk askdirectory.
    Returns absolute path string or None if cancelled/failed.
    """
    path = _zenity_dir(title)
    if path is not None:
        return path
    path = _kdialog_dir(title)
    if path is not None:
        return path
    path = filedialog.askdirectory(title=title)
    return path or None


def _zenity_dir(title: str) -> str | None:
    if not shutil.which("zenity"):
        return None
    try:
        r = subprocess.run(
            [
                "zenity",
                "--file-selection",
                "--directory",
                f"--title={title}",
            ],
            capture_output=True,
            text=True,
            timeout=300,
            env=host_env(),
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if r.returncode != 0:
        return None
    out = (r.stdout or "").strip()
    return out or None


def _kdialog_dir(title: str) -> str | None:
    if not shutil.which("kdialog"):
        return None
    try:
        r = subprocess.run(
            [
                "kdialog",
                "--title",
                title,
                "--getexistingdirectory",
                str(Path.home()),
            ],
            capture_output=True,
            text=True,
            timeout=300,
            env=host_env(),
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if r.returncode != 0:
        return None
    out = (r.stdout or "").strip()
    return out or None
