"""Host-tool environment for AppImage / PyInstaller.

Frozen builds (Ubuntu 22.04 Docker → AppImage) inject bundled libs into
LD_LIBRARY_PATH. Spawning Fedora/Nobara host binaries (flatpak, rsync, …)
with that path loads the bundle's older libcrypto and fails (OPENSSL_3.3+
symbols missing) even when MakeMKV/HandBrake Flatpaks are installed.

On some AppImage runs LD_LIBRARY_PATH points at AppDir _internal while
LD_LIBRARY_PATH_ORIG is unset, so ORIG-only cleanup leaves the poison in
place. Strip LD when ORIG is missing under AppImage/frozen, or when LD
clearly references the bundle.
"""

from __future__ import annotations

import os
import sys


def _looks_like_bundle_ld(ld: str, env: dict[str, str]) -> bool:
    if not ld:
        return False
    markers = ("/_internal", "AppDir", ".mount_Ripwri", "squashfs-root")
    if any(m in ld for m in markers):
        return True
    appdir = (env.get("APPDIR") or "").rstrip("/")
    if appdir and appdir in ld:
        return True
    return False


def _is_frozen_or_appimage(env: dict[str, str]) -> bool:
    if getattr(sys, "frozen", False):
        return True
    if env.get("APPIMAGE") or env.get("APPDIR"):
        return True
    return False


def host_env(base: dict[str, str] | None = None) -> dict[str, str]:
    """Copy env suitable for host flatpak/rsync/eject/etc."""
    env = dict(base) if base is not None else os.environ.copy()
    orig = env.pop("LD_LIBRARY_PATH_ORIG", None)
    if orig is not None:
        # PyInstaller saved the real host value (may be empty string).
        if orig:
            env["LD_LIBRARY_PATH"] = orig
        else:
            env.pop("LD_LIBRARY_PATH", None)
    else:
        ld = env.get("LD_LIBRARY_PATH", "")
        # AppImage runtime often sets LD without ORIG. Scrub so host
        # flatpak uses system OpenSSL (probe: strip-LD → rc=0 on Nobara).
        if _is_frozen_or_appimage(env) or _looks_like_bundle_ld(ld, env):
            env.pop("LD_LIBRARY_PATH", None)
    # Bundled interpreter / Tk knobs must not leak into flatpak/rsync.
    for key in (
        "PYTHONHOME",
        "PYTHONPATH",
        "PYTHONEXECUTABLE",
        "TCL_LIBRARY",
        "TK_LIBRARY",
        "TKPATH",
    ):
        env.pop(key, None)
    return env
