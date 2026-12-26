from __future__ import annotations

import os
import shlex
import signal
import subprocess
import threading
from collections.abc import Callable
from pathlib import Path

from .hostenv import host_env
from .progress import ProgressModel, StepState, parse_engine_line
from .settings import Settings

ROOT = Path(__file__).resolve().parents[1]
_ENGINE_NAME = "ripwright-engine.sh"
_ENGINE_ENV = os.environ.get("RIPWRIGHT_ENGINE_DIR", "").strip()
if _ENGINE_ENV and (Path(_ENGINE_ENV) / _ENGINE_NAME).is_file():
    ENGINE = Path(_ENGINE_ENV) / _ENGINE_NAME
else:
    ENGINE = ROOT / "engine" / _ENGINE_NAME


class EngineRunner:
    def __init__(self) -> None:
        self._proc: subprocess.Popen[str] | None = None
        self._thread: threading.Thread | None = None
        self.running = False
        self.cancelled = False

    def build_env(self, settings: Settings, *, overwrite: bool = False) -> dict[str, str]:
        # Strip AppImage/PyInstaller library poison so engine flatpak/rsync
        # calls work on Fedora/Nobara the same as in a normal shell.
        env = host_env()
        base = str(Path(settings.base_dir).expanduser())
        env["RIPWRIGHT_BASE_DIR"] = base
        env["RIPWRIGHT_MOVIES_DIR"] = str(Path(settings.movies_dir).expanduser())
        env["RIPWRIGHT_TV_DIR"] = str(Path(settings.tv_dir).expanduser())
        env["RIPWRIGHT_EJECT_WHEN_DONE"] = "1"
        env["RIPWRIGHT_OVERWRITE"] = "1" if overwrite else "0"
        return env

    def build_argv(self, settings: Settings) -> list[str]:
        if not ENGINE.is_file():
            raise FileNotFoundError(f"Engine missing: {ENGINE}")
        cmd = ["bash", str(ENGINE)]
        if settings.force_movie:
            cmd.append("--movie")
        elif settings.show_name.strip() and settings.season.strip():
            cmd.extend(
                [
                    "--show",
                    settings.show_name.strip(),
                    "--season",
                    str(settings.season).strip(),
                    "--start",
                    str(settings.start_episode),
                    "--yes",
                ]
            )
        cmd.append(str(settings.disc_id))
        return cmd

    def start(
        self,
        settings: Settings,
        progress: ProgressModel,
        on_line: Callable[[str], None] | None = None,
        on_done: Callable[[int], None] | None = None,
        *,
        overwrite: bool = False,
    ) -> None:
        if self.running:
            raise RuntimeError("Job already running")
        settings.ensure_base_dirs()
        argv = self.build_argv(settings)
        env = self.build_env(settings, overwrite=overwrite)
        progress.reset()
        progress.set_active("Scan")
        progress.status = "Starting engine…"
        self.cancelled = False

        # Always surface effective engine argv (show vs movie vs auto) in the job log.
        argv_line = "Engine argv: " + " ".join(shlex.quote(a) for a in argv)
        if on_line:
            on_line(argv_line)

        self._proc = subprocess.Popen(
            argv,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            bufsize=1,
            env=env,
            cwd=str(ROOT),
            start_new_session=True,
        )
        self.running = True

        def _reader() -> None:
            assert self._proc is not None
            try:
                assert self._proc.stdout is not None
                for line in self._proc.stdout:
                    parse_engine_line(progress, line)
                    if on_line:
                        on_line(line.rstrip("\n"))
            finally:
                code = self._proc.wait()
                self.running = False
                if code == 0:
                    progress.complete_through("Done")
                    progress.states["Done"] = StepState.DONE
                    progress.status = "All done"
                    progress.percent = 100.0
                elif self.cancelled:
                    progress.status = "Cancelled"
                    # Leave step states as-is (active stays for paint); app clears job flag
                else:
                    active = next(
                        (
                            s
                            for s, st in progress.states.items()
                            if st is StepState.ACTIVE
                        ),
                        None,
                    )
                    progress.fail(active, f"Engine exited with code {code}")
                if on_done:
                    on_done(code)

        self._thread = threading.Thread(
            target=_reader, name="ripwright-engine", daemon=True
        )
        self._thread.start()

    def cancel(self) -> None:
        if not self._proc or not self.running:
            return
        self.cancelled = True
        try:
            os.killpg(self._proc.pid, signal.SIGTERM)
        except (OSError, ProcessLookupError):
            try:
                self._proc.terminate()
            except OSError:
                pass
