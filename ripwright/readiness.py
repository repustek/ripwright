from __future__ import annotations

import grp
import os
import pwd
import shlex
import shutil
import subprocess
from dataclasses import dataclass, field
from enum import Enum
from pathlib import Path

from .hostenv import host_env


class Light(str, Enum):
    GREEN = "green"
    RED = "red"
    AMBER = "amber"
    GRAY = "gray"


@dataclass
class CheckResult:
    light: Light
    label: str
    detail: str = ""


@dataclass
class OpticalAccess:
    """Host optical inventory — no root required."""

    sr_nodes: list[str] = field(default_factory=list)
    sg_nodes: list[str] = field(default_factory=list)
    sg_loaded: bool = False
    sg_persisted: bool = False
    device_group: str | None = None
    user_in_device_group: bool = False
    group_active_in_session: bool = False


@dataclass
class InstallStep:
    label: str
    command: str | None = None
    skip_reason: str | None = None


def _which(cmd: str) -> bool:
    return shutil.which(cmd) is not None


def _run_host(
    argv: list[str],
    *,
    timeout: float,
) -> subprocess.CompletedProcess[str]:
    """Run a host binary with AppImage-safe env (no bundled LD_LIBRARY_PATH)."""
    return subprocess.run(
        argv,
        capture_output=True,
        text=True,
        timeout=timeout,
        env=host_env(),
    )


def detect_os_family() -> str:
    """Map /etc/os-release to debian | fedora | arch | unknown.

    Package manager PATH is only a fallback when os-release is missing/odd.
    """
    data: dict[str, str] = {}
    try:
        text = Path("/etc/os-release").read_text(encoding="utf-8")
    except OSError:
        text = ""
    for line in text.splitlines():
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, _, raw = line.partition("=")
        data[key] = raw.strip().strip('"')
    blob = f"{data.get('ID', '')} {data.get('ID_LIKE', '')}".lower()
    if any(
        x in blob
        for x in ("arch", "cachyos", "endeavouros", "manjaro", "artix", "garuda")
    ):
        return "arch"
    if any(
        x in blob
        for x in ("fedora", "rhel", "centos", "nobara", "rocky", "alma", "bazzite")
    ):
        return "fedora"
    if any(
        x in blob
        for x in (
            "debian",
            "ubuntu",
            "linuxmint",
            "pop",
            "elementary",
            "zorin",
            "neon",
        )
    ):
        return "debian"
    if _which("pacman"):
        return "arch"
    if _which("dnf"):
        return "fedora"
    if _which("apt-get"):
        return "debian"
    return "unknown"


def _sg_module_loaded() -> bool:
    try:
        for line in Path("/proc/modules").read_text(encoding="utf-8").splitlines():
            if line.startswith("sg "):
                return True
    except OSError:
        pass
    return False


def _sg_persisted() -> bool:
    """True if any modules-load.d drop-in already loads sg (any filename)."""
    conf_dir = Path("/etc/modules-load.d")
    if not conf_dir.is_dir():
        return False
    for path in conf_dir.glob("*.conf"):
        try:
            for line in path.read_text(encoding="utf-8", errors="ignore").splitlines():
                stripped = line.split("#", 1)[0].strip()
                if stripped == "sg":
                    return True
        except OSError:
            continue
    return False


def _list_sr_nodes() -> list[str]:
    return sorted(
        str(p)
        for p in Path("/dev").iterdir()
        if p.name.startswith("sr") and p.name[2:].isdigit()
    )


def _list_sg_nodes() -> list[str]:
    return sorted(
        str(p)
        for p in Path("/dev").iterdir()
        if p.name.startswith("sg") and p.name[2:].isdigit()
    )


def _group_exists(name: str) -> bool:
    try:
        grp.getgrnam(name)
        return True
    except KeyError:
        return False


def _preferred_optical_group(family: str, device_group: str | None) -> str | None:
    """Prefer the group that owns /dev/sr*, else family default if it exists."""
    if device_group and _group_exists(device_group):
        return device_group
    if family == "arch":
        for name in ("optical", "cdrom"):
            if _group_exists(name):
                return name
    else:
        for name in ("cdrom", "optical"):
            if _group_exists(name):
                return name
    return None


def _user_in_group(group_name: str) -> tuple[bool, bool]:
    """Return (in_passwd_groups, active_in_this_session)."""
    try:
        g = grp.getgrnam(group_name)
    except KeyError:
        return False, False
    try:
        user = pwd.getpwuid(os.getuid()).pw_name
    except KeyError:
        user = ""
    in_list = False
    try:
        gids = os.getgrouplist(user, os.getgid())
        in_list = g.gr_gid in gids or user in g.gr_mem
    except OSError:
        in_list = user in g.gr_mem
    active = g.gr_gid in os.getgroups()
    return in_list, active


def probe_optical_access(disc_id: int = 0) -> OpticalAccess:
    sr_nodes = _list_sr_nodes()
    sg_nodes = _list_sg_nodes()
    sg_loaded = _sg_module_loaded() or bool(sg_nodes)
    sg_persisted = _sg_persisted()
    device_group: str | None = None
    preferred = Path(f"/dev/sr{disc_id}")
    probe_dev = preferred if preferred.exists() else (
        Path(sr_nodes[0]) if sr_nodes else None
    )
    if probe_dev is not None and probe_dev.exists():
        try:
            device_group = grp.getgrgid(probe_dev.stat().st_gid).gr_name
        except (KeyError, OSError):
            device_group = None
    family = detect_os_family()
    group_name = _preferred_optical_group(family, device_group)
    in_group, active = (False, False)
    if group_name:
        in_group, active = _user_in_group(group_name)
    return OpticalAccess(
        sr_nodes=sr_nodes,
        sg_nodes=sg_nodes,
        sg_loaded=sg_loaded,
        sg_persisted=sg_persisted,
        device_group=group_name or device_group,
        user_in_device_group=in_group,
        group_active_in_session=active,
    )


def _flatpak_app_ok(app_id: str) -> bool:
    # Bare info first, then explicit user/system — user Flathub installs are
    # common on Nobara; AppImage must not miss them after env sanitize.
    for argv in (
        ["flatpak", "info", app_id],
        ["flatpak", "info", "--user", app_id],
        ["flatpak", "info", "--system", app_id],
    ):
        try:
            r = _run_host(argv, timeout=30)
            if r.returncode == 0:
                return True
        except (OSError, subprocess.TimeoutExpired):
            continue
    return False


def _flathub_remote_ok() -> bool:
    if not _which("flatpak"):
        return False
    try:
        r = _run_host(["flatpak", "remotes"], timeout=30)
    except (OSError, subprocess.TimeoutExpired):
        return False
    return "flathub" in (r.stdout or "").lower()


def _pkg_installed(name: str, family: str) -> bool:
    try:
        if family == "arch":
            r = _run_host(["pacman", "-Q", name], timeout=30)
            return r.returncode == 0
        if family == "fedora":
            r = _run_host(["rpm", "-q", name], timeout=30)
            return r.returncode == 0
        if family == "debian":
            r = _run_host(
                ["dpkg-query", "-W", "-f=${Status}", name],
                timeout=30,
            )
            return "install ok installed" in (r.stdout or "")
    except (OSError, subprocess.TimeoutExpired):
        return False
    return shutil.which(name) is not None


def check_drive(disc_id: int = 0) -> CheckResult:
    opt = probe_optical_access(disc_id)
    want = f"/dev/sr{disc_id}"
    if want in opt.sr_nodes or Path(want).exists():
        if not opt.sg_nodes and not opt.sg_loaded:
            return CheckResult(
                Light.RED,
                "Drive",
                f"{want} present but SCSI generic (sg) missing — "
                "Install Missing can load it",
            )
        detail = f"{want} + sg OK"
        if (
            opt.device_group
            and opt.user_in_device_group
            and not opt.group_active_in_session
        ):
            detail += (
                f" · re-login for group {opt.device_group} "
                "(session not refreshed yet)"
            )
        return CheckResult(Light.GREEN, "Drive", detail)
    if opt.sr_nodes:
        return CheckResult(
            Light.AMBER,
            "Drive",
            f"sr{disc_id} missing; found {', '.join(Path(p).name for p in opt.sr_nodes)}",
        )
    return CheckResult(Light.RED, "Drive", "No optical drive (/dev/sr*) found")


def check_disc(disc_id: int = 0, *, probe_media: bool = True) -> CheckResult:
    """probe_media=False: only check device node exists (no blockdev — quieter)."""
    dev = Path(f"/dev/sr{disc_id}")
    if not dev.exists():
        return CheckResult(Light.RED, "Disc", "No drive to hold a disc")
    if not probe_media:
        return CheckResult(
            Light.AMBER,
            "Disc",
            f"{dev} present (idle check — Refresh or Start for full media probe)",
        )
    try:
        r = _run_host(
            ["lsblk", "-no", "NAME,TYPE,SIZE,TRAN", str(dev)],
            timeout=10,
        )
        line = (r.stdout or "").strip()
    except (OSError, subprocess.TimeoutExpired):
        line = ""
    if "rom" in line.lower() or "sr" in line:
        try:
            sz = _run_host(["blockdev", "--getsize64", str(dev)], timeout=5)
            if sz.returncode == 0 and int((sz.stdout or "0").strip() or "0") > 0:
                return CheckResult(Light.GREEN, "Disc", f"Medium detected on {dev}")
        except (OSError, subprocess.TimeoutExpired, ValueError):
            pass
        return CheckResult(
            Light.AMBER,
            "Disc",
            f"Drive {dev} OK — insert a disc if empty (size unknown)",
        )
    return CheckResult(Light.AMBER, "Disc", f"Drive {dev} present; disc state unknown")


def probe_makemkv_license() -> tuple[Light, str]:
    if not _flatpak_app_ok("com.makemkv.MakeMKV"):
        return Light.RED, "MakeMKV Flatpak not installed (com.makemkv.MakeMKV)"
    try:
        r = _run_host(
            [
                "flatpak",
                "run",
                "--command=makemkvcon",
                "com.makemkv.MakeMKV",
                "-r",
                "info",
                "disc:9999",
            ],
            timeout=45,
        )
        out = (r.stdout or "") + (r.stderr or "")
    except (OSError, subprocess.TimeoutExpired) as e:
        return Light.AMBER, f"MakeMKV probe failed: {e}"

    low = out.lower()
    if "registration key" in low or "too old" in low or "enter a registration" in low:
        return (
            Light.RED,
            "MakeMKV needs update or Help→Register (beta/paid key). "
            "Ripwright does not store keys.",
        )
    if "makemkv" in low or r.returncode in (0, 1, 2, 3, 11):
        return Light.GREEN, "MakeMKV Flatpak responds"
    return Light.AMBER, "MakeMKV installed; probe inconclusive"


def check_makemkv() -> CheckResult:
    light, detail = probe_makemkv_license()
    return CheckResult(light, "MakeMKV", detail)


def check_handbrake() -> CheckResult:
    if _flatpak_app_ok("fr.handbrake.ghb"):
        return CheckResult(Light.GREEN, "HandBrake", "HandBrake Flatpak OK")
    return CheckResult(
        Light.RED, "HandBrake", "HandBrake Flatpak not installed (fr.handbrake.ghb)"
    )


def check_rsync() -> CheckResult:
    if _which("rsync"):
        return CheckResult(Light.GREEN, "rsync", "rsync OK")
    return CheckResult(Light.RED, "rsync", "rsync not found in PATH")


def optional_helpers_note() -> str:
    notes = []
    if not _which("ffprobe"):
        notes.append("ffprobe missing (optional)")
    if not _which("mediainfo"):
        notes.append("mediainfo missing (optional)")
    return "; ".join(notes)


def free_gb(path: Path) -> float | None:
    try:
        path.mkdir(parents=True, exist_ok=True)
        usage = shutil.disk_usage(path)
        return usage.free / (1024**3)
    except OSError:
        return None


def check_destinations(movies: str, tv: str, base_dir: str) -> CheckResult:
    if not movies.strip() or not tv.strip():
        return CheckResult(
            Light.RED,
            "Destinations",
            "Set both Movies and TV save folders",
        )
    mp, tp = Path(movies).expanduser(), Path(tv).expanduser()
    problems = []
    for label, p in (("Movies", mp), ("TV", tp)):
        try:
            p.mkdir(parents=True, exist_ok=True)
            test = p / ".ripwright_write_test"
            test.write_text("ok", encoding="utf-8")
            test.unlink(missing_ok=True)
        except OSError as e:
            problems.append(f"{label} not writable ({e})")
    if problems:
        return CheckResult(Light.RED, "Destinations", "; ".join(problems))

    gb = free_gb(Path(base_dir).expanduser())
    if gb is not None and gb < 100:
        if gb < 20:
            return CheckResult(
                Light.RED,
                "Destinations",
                f"Work tree free space ~{gb:.0f}GB (need room for rips; <20GB hard)",
            )
        return CheckResult(
            Light.AMBER,
            "Destinations",
            f"Folders OK; work tree free ~{gb:.0f}GB (engine prefers ≥100GB)",
        )
    return CheckResult(
        Light.GREEN,
        "Destinations",
        f"Movies + TV OK · work free ~{gb:.0f}GB" if gb else "Movies + TV OK",
    )


def _sudo_prefix() -> str:
    return "pkexec" if shutil.which("pkexec") else "sudo"


def _pkg_install_command(family: str, packages: list[str]) -> str | None:
    if not packages:
        return None
    sudo = _sudo_prefix()
    pkgs = " ".join(packages)
    if family == "debian":
        return f"{sudo} apt-get update -qq && {sudo} apt-get install -y {pkgs}"
    if family == "fedora":
        return f"{sudo} dnf install -y {pkgs}"
    if family == "arch":
        return f"{sudo} pacman -Sy --needed --noconfirm {pkgs}"
    return (
        f"( {sudo} apt-get update -qq && {sudo} apt-get install -y {pkgs} 2>/dev/null || "
        f"{sudo} dnf install -y {pkgs} 2>/dev/null || "
        f"{sudo} pacman -Sy --needed --noconfirm {pkgs} 2>/dev/null || true )"
    )


def _sg_ensure_command() -> str:
    """Load sg now and persist only if no modules-load.d drop-in already has it."""
    sudo = _sudo_prefix()
    script = (
        "set -e; "
        "modprobe sg 2>/dev/null || true; "
        "found=0; "
        "for f in /etc/modules-load.d/*.conf; do "
        '[ -e "$f" ] || continue; '
        "if grep -Eq '^[[:space:]]*sg([[:space:]]|$)' \"$f\"; then found=1; break; fi; "
        "done; "
        'if [ "$found" -eq 0 ]; then printf "sg\\n" > /etc/modules-load.d/ripwright-sg.conf; fi; '
        "modprobe sg 2>/dev/null || true; "
        "ls /dev/sg[0-9]* >/dev/null 2>&1 || true"
    )
    return f"{sudo} bash -c {shlex.quote(script)}"


def build_install_plan(*, disc_id: int = 0) -> list[InstallStep]:
    """Inventory gaps and return only the steps that still need work."""
    family = detect_os_family()
    opt = probe_optical_access(disc_id)
    steps: list[InstallStep] = []

    base_pkgs = ["rsync", "ffmpeg", "mediainfo", "zenity", "flatpak"]
    if family == "arch":
        base_pkgs = base_pkgs + ["fuse2"]
    missing_pkgs = []
    for p in base_pkgs:
        if _pkg_installed(p, family):
            continue
        if p in ("rsync", "ffmpeg", "mediainfo", "zenity", "flatpak") and _which(p):
            continue
        missing_pkgs.append(p)
    if missing_pkgs:
        cmd = _pkg_install_command(family, missing_pkgs)
        steps.append(
            InstallStep(
                label=f"Host packages ({family}): {', '.join(missing_pkgs)}",
                command=cmd,
            )
        )
    else:
        steps.append(
            InstallStep(
                label=f"Host packages ({family})",
                skip_reason="already installed",
            )
        )

    if _flathub_remote_ok():
        steps.append(
            InstallStep(label="Flathub remote", skip_reason="already configured")
        )
    else:
        steps.append(
            InstallStep(
                label="Add Flathub remote",
                command=(
                    "flatpak remote-add --if-not-exists flathub "
                    "https://dl.flathub.org/repo/flathub.flatpakrepo 2>/dev/null || "
                    "flatpak remote-add --user --if-not-exists flathub "
                    "https://dl.flathub.org/repo/flathub.flatpakrepo 2>/dev/null || true"
                ),
            )
        )

    if _flatpak_app_ok("com.makemkv.MakeMKV"):
        steps.append(
            InstallStep(label="MakeMKV Flatpak", skip_reason="already installed")
        )
    else:
        steps.append(
            InstallStep(
                label="Install MakeMKV Flatpak",
                command=(
                    "flatpak install -y flathub com.makemkv.MakeMKV 2>/dev/null || "
                    "flatpak install -y --user flathub com.makemkv.MakeMKV 2>/dev/null || "
                    "flatpak install -y com.makemkv.MakeMKV 2>/dev/null || true"
                ),
            )
        )

    if _flatpak_app_ok("fr.handbrake.ghb"):
        steps.append(
            InstallStep(label="HandBrake Flatpak", skip_reason="already installed")
        )
    else:
        steps.append(
            InstallStep(
                label="Install HandBrake Flatpak",
                command=(
                    "flatpak install -y flathub fr.handbrake.ghb 2>/dev/null || "
                    "flatpak install -y --user flathub fr.handbrake.ghb 2>/dev/null || "
                    "flatpak install -y fr.handbrake.ghb 2>/dev/null || true"
                ),
            )
        )

    # Optical sg — only when a drive exists and something is still missing.
    if not opt.sr_nodes:
        steps.append(
            InstallStep(
                label="SCSI generic (sg)",
                skip_reason="no optical drive present — skipped",
            )
        )
    elif opt.sg_nodes and opt.sg_persisted:
        steps.append(
            InstallStep(
                label="SCSI generic (sg)",
                skip_reason="sg already loaded and persisted",
            )
        )
    else:
        steps.append(
            InstallStep(
                label="Enable SCSI generic (sg) for MakeMKV",
                command=_sg_ensure_command(),
            )
        )

    # Group membership — only when a drive exists, group known, user not in it.
    group_name = opt.device_group
    if opt.sr_nodes and group_name and not opt.user_in_device_group:
        try:
            user = pwd.getpwuid(os.getuid()).pw_name
        except KeyError:
            user = ""
        if user and _group_exists(group_name):
            sudo = _sudo_prefix()
            steps.append(
                InstallStep(
                    label=f"Add user to {group_name} group",
                    command=f"{sudo} usermod -aG {group_name} {user}",
                )
            )
        else:
            steps.append(
                InstallStep(
                    label=f"Optical group ({group_name})",
                    skip_reason="could not resolve user/group",
                )
            )
    elif opt.sr_nodes and group_name and opt.user_in_device_group:
        note = f"already in {group_name}"
        if not opt.group_active_in_session:
            note += " (log out/in so this session picks it up)"
        steps.append(InstallStep(label="Optical group", skip_reason=note))
    else:
        steps.append(
            InstallStep(
                label="Optical group",
                skip_reason="no drive or no group action needed",
            )
        )

    return steps


def install_dependencies_commands(*, disc_id: int = 0) -> list[str]:
    """Ordered shell steps for Install Missing (only gaps)."""
    return [s.command for s in build_install_plan(disc_id=disc_id) if s.command]


def install_plan_needs_relogin(*, disc_id: int = 0) -> bool:
    """True when the plan includes a usermod group add."""
    for step in build_install_plan(disc_id=disc_id):
        if step.command and "usermod -aG" in step.command:
            return True
    return False


def eject_disc(disc_id: int = 0) -> tuple[bool, str]:
    dev = f"/dev/sr{disc_id}"
    if not Path(dev).exists():
        return False, f"{dev} not found"
    try:
        r = _run_host(["eject", dev], timeout=20)
        if r.returncode == 0:
            return True, f"Ejected {dev}"
        return False, (r.stderr or r.stdout or f"eject failed ({r.returncode})").strip()
    except (OSError, subprocess.TimeoutExpired) as e:
        return False, str(e)
