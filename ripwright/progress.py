from __future__ import annotations

import re
from dataclasses import dataclass, field
from enum import Enum


class StepState(str, Enum):
    IDLE = "idle"
    ACTIVE = "active"
    DONE = "done"
    FAILED = "failed"


STEPS = ("Scan", "Select", "Rip", "Encode", "Save", "Done")
# UI chip text (internal keys above stay stable for parser / set_active)
STEP_LABELS = {
    "Scan": "Scanning Disc",
    "Select": "Selecting Media",
    "Rip": "Ripping",
    "Encode": "Encoding",
    "Save": "Saving Files",
    "Done": "Complete",
}


@dataclass
class ProgressModel:
    states: dict[str, StepState] = field(
        default_factory=lambda: {s: StepState.IDLE for s in STEPS}
    )
    status: str = "Idle"
    percent: float | None = None
    last_line: str = ""
    title: str = ""
    # "" unknown · "GPU" NVENC path · "CPU" x264 / NVENC fallback
    encode_method: str = ""
    # Movie collision (Completed / Movies) — GUI Overwrite dialog
    collision_title: str = ""
    collision_paths: list[tuple[str, str]] = field(default_factory=list)

    def reset(self) -> None:
        self.states = {s: StepState.IDLE for s in STEPS}
        self.status = "Idle"
        self.percent = None
        self.last_line = ""
        self.title = ""
        self.encode_method = ""
        self.collision_title = ""
        self.collision_paths = []

    def set_active(self, step: str) -> None:
        """Exactly one ACTIVE. Earlier ACTIVE → DONE; later ACTIVE → IDLE."""
        if step not in self.states:
            return
        idx = STEPS.index(step)
        changed = self.states.get(step) is not StepState.ACTIVE
        for i, s in enumerate(STEPS):
            st = self.states[s]
            if i < idx:
                if st is StepState.ACTIVE:
                    self.states[s] = StepState.DONE
            elif i == idx:
                self.states[s] = StepState.ACTIVE
            else:
                # Never leave a later chip ACTIVE while an earlier stage is live
                if st is StepState.ACTIVE:
                    self.states[s] = StepState.IDLE
        # Shared progress bar resets per stage
        if changed:
            self.percent = None

    def complete_through(self, step: str) -> None:
        for s in STEPS:
            self.states[s] = StepState.DONE
            if s == step:
                break

    def fail(self, step: str | None, message: str) -> None:
        if step and step in self.states:
            self.states[step] = StepState.FAILED
        # Prefer a concrete engine error already parsed (e.g. overwrite refuse)
        existing = (self.status or "").strip()
        if existing.startswith("❌") or "not overwriting" in existing.lower():
            return
        last = (self.last_line or "").strip()
        if last.startswith("❌") or "not overwriting" in last.lower():
            self.status = last
            return
        self.status = message


_PCT = re.compile(r"(\d{1,3})(?:\.\d+)?\s*%")
_DETECTED_NAME = re.compile(
    r"(?:Disc name|Detected name|Using name|Using title|Movie name|Show:)\s*[:\s]\s*(.+)$",
    re.IGNORECASE,
)
_SHOW_LINE = re.compile(r"Show:\s*(.+?)\s*[·|]\s*Season", re.IGNORECASE)
_FROM_RIPPED = re.compile(
    r"Using title from the ripped file:\s*(.+)$", re.IGNORECASE
)


def _apply_percent(model: ProgressModel, raw: str) -> None:
    m = _PCT.search(raw)
    if not m:
        return
    try:
        model.percent = min(100.0, float(m.group(1)))
    except ValueError:
        pass


def parse_engine_line(model: ProgressModel, line: str) -> None:
    """Heuristic step/status/title updates from v2-9 / tool stdout."""
    raw = line.rstrip()
    if not raw:
        return
    model.last_line = raw
    low = raw.lower()

    if raw.startswith("COLLISION_TITLE:"):
        model.collision_title = raw.split(":", 1)[-1].strip()
        model.status = raw
        return
    if raw.startswith("COLLISION_PATH:"):
        rest = raw[len("COLLISION_PATH:") :]
        label, sep, path = rest.partition(":")
        if sep and path:
            pair = (label.strip(), path.strip())
            if pair not in model.collision_paths:
                model.collision_paths.append(pair)
        model.status = "File already exists"
        return

    # Encode Method from real path lines (not a blind GPU probe)
    if low.startswith("encode path:") and "nvenc" in low:
        model.encode_method = "GPU"
    elif "falling back to x264" in low:
        model.encode_method = "CPU"
    elif low.startswith("encode path:") and "x264" in low:
        model.encode_method = "CPU"

    # Title extraction (best-effort)
    sm = _SHOW_LINE.search(raw)
    if sm:
        model.title = sm.group(1).strip().strip("\"'")
    else:
        fr = _FROM_RIPPED.search(raw)
        if fr:
            model.title = fr.group(1).strip().strip("\"'")
        else:
            nm = _DETECTED_NAME.search(raw)
            if nm:
                model.title = nm.group(1).strip().strip("\"'")
            elif "disc name:" in low:
                model.title = raw.split(":", 1)[-1].strip().strip("\"'")
            elif "detected name:" in low:
                model.title = raw.split(":", 1)[-1].strip().strip("\"'")
            elif low.startswith("using name:") or low.startswith("using title:"):
                model.title = raw.split(":", 1)[-1].strip().strip("\"'")
            elif "rip completed:" in low:
                # …/Temp/ROBOCOP.mkv → ROBOCOP
                path_part = raw.split(":", 1)[-1].strip()
                base = path_part.rsplit("/", 1)[-1]
                if base.lower().endswith(".mkv"):
                    model.title = base[:-4]

    if "scanning disc" in low or "scan completed" in low:
        model.set_active("Scan")
        model.status = raw
        if "completed" in low:
            model.states["Scan"] = StepState.DONE
        _apply_percent(model, raw)
        return
    if "disc type:" in low or "decision:" in low or "analyzing titles" in low:
        model.set_active("Select")
        model.status = raw
        _apply_percent(model, raw)
        return
    if "show:" in low and ("folder:" in low or "season" in low):
        model.set_active("Select")
        model.status = raw
        _apply_percent(model, raw)
        return
    # Real engine lines only — ignore banner "=== Disc ripping + encoding ==="
    # and other incidental "ripping" chatter (Need … before ripping, Not ripping…).
    # Movie: "Ripping title 7..." · Show: "Ripping EpName (title 3)..."
    # Progress lines: "Ripping… 42%" (ellipsis, no space after Ripping)
    rip_start = (
        low.startswith("ripping title")
        or (low.startswith("ripping ") and "(title" in low)
        or low.startswith("ripping…")
        or low.startswith("ripping...")
    )
    rip_done = "rip completed" in low
    if rip_start or rip_done:
        model.set_active("Rip")
        model.status = raw
        if rip_done:
            model.states["Rip"] = StepState.DONE
        _apply_percent(model, raw)
        return
    # Real encode milestones only — ignore banner "... ripping + encoding ===",
    # pipeline chatter, and bare "HandBrake" / "encode" substrings.
    encode_start = (
        "encoding with preset" in low
        or ("encoding " in low and " with '" in low)
        or "encode worker: starting" in low
        or ("audio: track" in low and "preset" in low)
        or low.startswith("encode path:")
    )
    encode_done = "encoding successful" in low or "encode done" in low
    if encode_start or encode_done:
        model.set_active("Encode")
        model.status = raw
        if encode_done:
            model.states["Encode"] = StepState.DONE
        _apply_percent(model, raw)
        return
    # Save = destination copy only (not bare "nas" chatter).
    if "copying to" in low:
        model.set_active("Save")
        model.status = raw
        _apply_percent(model, raw)
        return
    if "uploaded and removed" in low or (
        "uploaded" in low and raw.startswith("✅")
    ):
        model.set_active("Save")
        model.states["Save"] = StepState.DONE
        model.status = raw
        _apply_percent(model, raw)
        return
    # Done only on engine terminal — never HandBrake "Finished work at:"
    # or show-path "All rips finished…".
    if "all done" in low:
        model.complete_through("Done")
        model.states["Done"] = StepState.DONE
        model.status = raw
        model.percent = 100.0
        return
    if raw.startswith("❌") or ("error" in low and "no error" not in low):
        model.status = raw
        _apply_percent(model, raw)
        return

    if any(model.states[s] is StepState.ACTIVE for s in STEPS):
        model.status = raw[:200]

    # Parse % last so a new ACTIVE step can clear, then same line can refill
    _apply_percent(model, raw)