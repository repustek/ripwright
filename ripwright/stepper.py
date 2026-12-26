"""Sleek circle progress stepper (spirit of assets/stepper-mock.jpg)."""

from __future__ import annotations

import tkinter as tk

import customtkinter as ctk

from .progress import STEPS, STEP_LABELS, StepState

# Dark-theme adaptation of the light SaaS mock
_BG = "#1a2332"
_LINE = "#4b5563"
_IDLE_FILL = "#374151"
_IDLE_RING = "#6b7280"
_IDLE_TEXT = "#9ca3af"
_DONE_FILL = "#111827"
_DONE_CHECK = "#ffffff"
_DONE_LABEL = "#e5e7eb"
_ACTIVE_FILL = "#3b82f6"
_ACTIVE_RING = "#93c5fd"
_ACTIVE_LABEL = "#93c5fd"
_FAIL_FILL = "#ef4444"
_FAIL_LABEL = "#fca5a5"
_NUM_ON_DARK = "#ffffff"


class StepperBar(ctk.CTkFrame):
    """Horizontal circle stepper: idle / active / done / failed.

    Active: solid blue circle + white step number + thin arc spinning around
    the outside (progress ring). No braille glyphs, no full-height blue pill.
    """

    def __init__(self, master: ctk.CTk | ctk.CTkFrame, **kwargs) -> None:
        super().__init__(master, fg_color=_BG, corner_radius=8, **kwargs)
        self._states = {s: StepState.IDLE for s in STEPS}
        self._spin_i = 0
        self._canvas = tk.Canvas(
            self,
            height=58,
            bg=_BG,
            highlightthickness=0,
            bd=0,
        )
        self._canvas.pack(fill="x", expand=True, padx=10, pady=6)
        self._canvas.bind("<Configure>", self._on_resize)

    def set_spin(self, index: int) -> None:
        self._spin_i = index

    def set_states(self, states: dict[str, StepState]) -> None:
        self._states = {s: states.get(s, StepState.IDLE) for s in STEPS}
        self.redraw()

    def _on_resize(self, _event: tk.Event | None = None) -> None:
        self.redraw()

    def redraw(self) -> None:
        c = self._canvas
        c.delete("all")
        w = max(c.winfo_width(), 200)
        # Skip tiny first Configure flashes (width ~1)
        if c.winfo_width() < 80:
            return
        n = len(STEPS)
        pad_x = max(78, int(w * 0.09))
        usable = w - 2 * pad_x
        if n <= 1 or usable < 100:
            return
        step_w = usable / (n - 1)
        cy = 18
        r = 10
        ring_pad = 4
        xs = [pad_x + i * step_w for i in range(n)]

        for i in range(n - 1):
            c.create_line(
                xs[i] + r + 2,
                cy,
                xs[i + 1] - r - 2,
                cy,
                fill=_LINE,
                width=2,
            )

        for i, key in enumerate(STEPS):
            st = self._states.get(key, StepState.IDLE)
            x = xs[i]
            label = STEP_LABELS.get(key, key)
            fill, outline, mark, mark_fill, lab_fill = self._style(st, i)

            if st is StepState.ACTIVE:
                # Spinning progress arc outside the circle
                rr = r + ring_pad
                start = (-self._spin_i * 36) % 360
                c.create_arc(
                    x - rr,
                    cy - rr,
                    x + rr,
                    cy + rr,
                    start=start,
                    extent=110,
                    style=tk.ARC,
                    outline=_ACTIVE_RING,
                    width=2,
                )

            c.create_oval(
                x - r,
                cy - r,
                x + r,
                cy + r,
                fill=fill,
                outline=outline,
                width=2,
            )
            c.create_text(
                x,
                cy,
                text=mark,
                fill=mark_fill,
                font=("Segoe UI", 10, "bold"),
            )
            c.create_text(
                x,
                cy + 20,
                text=label,
                fill=lab_fill,
                font=("Segoe UI", 8, "bold"),
            )

    def _style(
        self, st: StepState, index: int
    ) -> tuple[str, str, str, str, str]:
        num = str(index + 1)
        if st is StepState.DONE:
            return _DONE_FILL, _DONE_FILL, "✓", _DONE_CHECK, _DONE_LABEL
        if st is StepState.ACTIVE:
            # Number stays put; motion is the outer arc only
            return _ACTIVE_FILL, _ACTIVE_FILL, num, _NUM_ON_DARK, _ACTIVE_LABEL
        if st is StepState.FAILED:
            return _FAIL_FILL, _FAIL_FILL, "✗", _NUM_ON_DARK, _FAIL_LABEL
        return _IDLE_FILL, _IDLE_RING, num, _IDLE_TEXT, _IDLE_TEXT
