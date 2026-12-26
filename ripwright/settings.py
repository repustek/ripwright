from __future__ import annotations

import json
from dataclasses import asdict, dataclass, fields
from pathlib import Path

APP_NAME = "Ripwright"
CONFIG_DIR = Path.home() / ".config" / "Ripwright"
SETTINGS_PATH = CONFIG_DIR / "settings.json"
DEFAULT_BASE = Path.home() / "Videos" / "Ripwright"


@dataclass
class Settings:
    movies_dir: str = ""
    tv_dir: str = ""
    base_dir: str = str(DEFAULT_BASE)
    disc_id: int = 0
    force_movie: bool = False
    show_name: str = ""
    season: str = ""
    start_episode: int = 1

    def ensure_base_dirs(self) -> Path:
        base = Path(self.base_dir).expanduser()
        for sub in ("Temp", "Completed", "logs"):
            (base / sub).mkdir(parents=True, exist_ok=True)
        return base


def load_settings() -> Settings:
    CONFIG_DIR.mkdir(parents=True, exist_ok=True)
    if not SETTINGS_PATH.is_file():
        s = Settings()
        save_settings(s)
        return s
    try:
        data = json.loads(SETTINGS_PATH.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return Settings()
    known = {f.name for f in fields(Settings)}
    filtered = {k: v for k, v in data.items() if k in known}
    return Settings(**filtered)


def save_settings(settings: Settings) -> None:
    CONFIG_DIR.mkdir(parents=True, exist_ok=True)
    SETTINGS_PATH.write_text(
        json.dumps(asdict(settings), indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )
