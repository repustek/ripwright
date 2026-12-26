# -*- mode: python ; coding: utf-8 -*-
# PyInstaller onedir spec for Ripwright (CustomTkinter + engine scripts).
from pathlib import Path

from PyInstaller.utils.hooks import collect_all, collect_data_files

ROOT = Path(SPECPATH).resolve().parent  # packaging/ → repo root

datas = [
    (str(ROOT / "engine"), "engine"),
    (str(ROOT / "assets"), "assets"),
    (str(ROOT / "VERSION"), "."),
    (str(ROOT / "requirements.txt"), "."),
]
binaries = []
hiddenimports = ["customtkinter", "darkdetect", "packaging", "tkinter", "_tkinter"]

tmp_ret = collect_all("customtkinter")
datas += tmp_ret[0]
binaries += tmp_ret[1]
hiddenimports += tmp_ret[2]

try:
    datas += collect_data_files("darkdetect")
except Exception:
    pass

a = Analysis(
    [str(ROOT / "packaging" / "pyi_entry.py")],
    pathex=[str(ROOT)],
    binaries=binaries,
    datas=datas,
    hiddenimports=hiddenimports,
    hookspath=[],
    hooksconfig={},
    runtime_hooks=[],
    excludes=[],
    noarchive=False,
)
pyz = PYZ(a.pure)

exe = EXE(
    pyz,
    a.scripts,
    [],
    exclude_binaries=True,
    name="Ripwright",
    debug=False,
    bootloader_ignore_signals=False,
    strip=False,
    upx=False,
    console=False,  # GUI; use True temporarily if debugging a black screen
    disable_windowed_traceback=False,
)
coll = COLLECT(
    exe,
    a.binaries,
    a.datas,
    strip=False,
    upx=False,
    name="Ripwright",
)
