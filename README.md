# Ripwright

Standalone Linux desktop helper for disc rip → encode → deliver.
AppImage frontend that uses your host MakeMKV and HandBrake Flatpaks.

**License:** MIT (see `LICENSE`) · **Version:** see `VERSION`  
**Status:** Linux AppImage — download from [Releases](https://github.com/repustek/ripwright/releases). Source build: `./run.sh`.

![Ripwright main window](docs/screenshots/main-window.png)

## Quick start

```bash
cd /path/to/Ripwright
./run.sh
```

Smoke (no GUI): `./scripts/smoke_proto.sh`

## Requirements (host)

Ripwright does **not** ship MakeMKV or HandBrake. Install on the host:

- Flatpak + Flathub
- MakeMKV Flatpak (`com.makemkv.MakeMKV`)
- HandBrake Flatpak (`fr.handbrake.ghb`)
- `rsync` (and optionally `mediainfo` / `ffprobe` / `ffmpeg`)

Use **Install Missing** in the app, or install those yourself.

### Distro notes

| Family | AppImage runtime note |
| --- | --- |
| Ubuntu / Mint | Tested. If FUSE is missing: `./Ripwright-*.AppImage --appimage-extract-and-run` |
| Fedora / Nobara | Tested. Host tool calls scrub AppImage `LD_LIBRARY_PATH` so Flatpak is not poisoned. |
| Arch (and Arch-based) | AppImage runs on Arch glibc. **Install Missing** uses `pacman` for `rsync` / `ffmpeg` / `mediainfo` / `zenity` / `flatpak` / `fuse2`, then Flathub MakeMKV + HandBrake. Without FUSE, use `--appimage-extract-and-run`. Build-host probe: `./scripts/smoke-appimage-arch.sh`. |

**Install Missing** inventories the host first (os-release family + already-installed packages/Flatpaks). It only runs missing steps. If an optical drive is present but MakeMKV cannot see it, it also loads the **`sg`** kernel module and persists it via `/etc/modules-load.d/` when needed (skips when already configured, e.g. prior Mint/Nobara fixes). It may add you to the drive’s group (`optical` on Arch/Cachy, usually `cdrom` elsewhere) and ask for one logout/login.

Container smoke proves the frozen binary starts on Arch libraries. A real Arch/CachyOS desktop + Install Missing is the full readiness proof.

## Thanks / Support the stack

Ripwright is a small workflow shell. The hard work is done by other projects:

- **MakeMKV** — reads the disc and builds the raw MKV. Free while in beta; when that ends, please **buy a license** from the authors if you keep using it. That is how MakeMKV stays alive. https://www.makemkv.com/
- **HandBrake** — encodes the files you keep. Free and open source; if it helps your library, consider supporting the project through their usual channels. https://handbrake.fr/
- **Flatpak / Flathub** — how we install and update those apps on Linux. https://flathub.org/

Ripwright does not ship or sell those tools. If this app made your backup nights easier, support the people who made the tools under it.

See also `NOTICE`.

## Intended use

For lawful personal use with media you have the right to copy (for example, discs you own). You are responsible for following the law where you live. Ripwright is not for distributing copyrighted works you do not have rights to.

## Layout

- `ripwright/` — Python GUI, readiness, engine runner
- `engine/ripwright-engine.sh` — backend SSOT
- `scripts/` — smoke / AppImage build helpers
- `LICENSE` · `NOTICE` · `VERSION`
- `CONTRIBUTING.md` · `CODE_OF_CONDUCT.md` · `SECURITY.md`

## Engine env overrides

| Variable | Purpose |
| --- | --- |
| `RIPWRIGHT_BASE_DIR` | Work tree (default `~/Videos/Ripwright`) |
| `RIPWRIGHT_MOVIES_DIR` | Movies destination |
| `RIPWRIGHT_TV_DIR` | TV destination |
| `RIPWRIGHT_EJECT_WHEN_DONE` | `1` / `0` |

## Git

Public repo: https://github.com/repustek/ripwright  
AppImage binaries belong on **Releases**, not in git.
