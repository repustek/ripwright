# Contributing to Ripwright

Thanks for helping. This page is the short version of how to send a change.

## Code of conduct

Everyone taking part follows the [code of conduct](CODE_OF_CONDUCT.md).

## What Ripwright is

Ripwright is a Linux desktop helper that wires **MakeMKV** and **HandBrake** (host Flatpaks) into a rip → encode → save workflow. It does **not** ship those tools. Please keep that boundary in contributions.

## Intended use

Contributions should support **lawful personal use** with media the user has the right to copy. Do not add features aimed at unauthorized distribution, key generators, scrapers, or similar.

## Before you start

1. Use Linux for GUI/AppImage work (Windows/macOS ports are out of scope for now).
2. Read `README.md` and `NOTICE`.
3. Prefer small, focused pull requests over giant dumps.

## Dev setup (source)

```bash
git clone https://github.com/repustek/ripwright.git
cd ripwright
./run.sh
```

Optional Fedora/Nobara venv bootstrap: `./scripts/setup-fedora.sh`

Headless smoke (no GUI mainloop):

```bash
./scripts/smoke_proto.sh
```

AppImage builds use Docker (Ubuntu 22.04). See `scripts/build-appimage.sh`. Runtime still needs host MakeMKV + HandBrake Flatpaks.

## Pull requests

- Describe **what** changed and **why**.
- Keep MakeMKV / HandBrake as **host** tools — do not bundle them.
- Do not commit secrets, license keys, personal paths, or large binaries (AppImages belong on Releases, not git).
- Match existing style; leave unrelated renames for a separate PR.
- Update docs when behavior users see changes.

## Reporting bugs / ideas

Use the GitHub issue templates (Bug report / Feature request). Include distro, Ripwright version, and whether you used `./run.sh` or the AppImage.

## Security

Do **not** open a public issue for security problems. See [SECURITY.md](SECURITY.md).
