from __future__ import annotations

import subprocess
import threading
import tkinter as tk
from pathlib import Path
from tkinter import messagebox

import customtkinter as ctk

from .assets_util import asset_path
from .engine_runner import EngineRunner
from .folder_picker import pick_directory
from .hostenv import host_env
from .progress import STEPS, ProgressModel, StepState
from .stepper import StepperBar
from .readiness import (
    CheckResult,
    Light,
    build_install_plan,
    check_destinations,
    check_disc,
    check_drive,
    check_handbrake,
    check_makemkv,
    check_rsync,
    eject_disc,
)
from .settings import load_settings, save_settings
from .version import __version__

COLOR = {
    Light.GREEN: "#22c55e",
    Light.RED: "#ef4444",
    Light.AMBER: "#f59e0b",
    Light.GRAY: "#6b7280",
}


class RipwrightApp(ctk.CTk):
    def __init__(self) -> None:
        super().__init__()
        ctk.set_appearance_mode("dark")
        ctk.set_default_color_theme("dark-blue")

        self.title(f"Ripwright {__version__}")
        # Fixed start size (LOCKED) — same comfortable open on Mint/Nobara.
        # Do not auto-shrink to content; session drag-resize OK; no size memory.
        self.geometry("1100x860")
        self.minsize(900, 560)
        # Hide until first layout + readiness paint — avoids a broken flash
        self.withdraw()
        self._apply_window_icon()

        self.settings = load_settings()
        self.progress = ProgressModel()
        self.runner = EngineRunner()
        self._job_running = False
        self._spin_i = 0
        self._spin_after: str | None = None
        self._poll_tick = 0
        self._cached_mkv: CheckResult | None = None
        self._cached_hb: CheckResult | None = None
        self._cached_rs: CheckResult | None = None
        self._last_disc_full: CheckResult | None = None
        self._ui_ready = False
        self._user_cancelled = False
        self._cancel_delete = False
        self._overwrite_once = False
        self._log_popout: ctk.CTkToplevel | None = None
        self._log_popout_box: ctk.CTkTextbox | None = None
        self._log_lines: list[str] = []
        self._settings_win: ctk.CTkToplevel | None = None

        self._build_ui()
        self.refresh_readiness(full=True)
        self.update_idletasks()
        self._paint_steps()
        self._ui_ready = True
        self.deiconify()
        self.lift()
        self.after(15_000, self._poll_readiness)
        self._tick_spinner()

    def _apply_window_icon(self) -> None:
        """Taskbar / titlebar icon from assets/icon.png (AppImage + source)."""
        path = asset_path("icon.png")
        if path is None:
            return
        try:
            # Tk 8.6+ PhotoImage reads PNG on typical Linux builds.
            icon = tk.PhotoImage(file=str(path))
            self.iconphoto(True, icon)
            self._window_icon = icon  # keep reference
        except tk.TclError:
            return

    def _section_shell(self, row: int, title: str) -> ctk.CTkFrame:
        """Section header + soft divider; returns body frame for content."""
        wrap = ctk.CTkFrame(self, fg_color="transparent")
        wrap.grid(row=row, column=0, sticky="ew", padx=12, pady=(6, 0))
        wrap.grid_columnconfigure(0, weight=1)
        ctk.CTkLabel(
            wrap,
            text=title,
            anchor="w",
            font=ctk.CTkFont(size=16, weight="bold"),
            text_color="#f3f4f6",
        ).grid(row=0, column=0, sticky="w", padx=2)
        ctk.CTkFrame(wrap, height=2, fg_color="#6b7280").grid(
            row=1, column=0, sticky="ew", pady=(2, 4)
        )
        body = ctk.CTkFrame(wrap)
        body.grid(row=2, column=0, sticky="ew")
        body.grid_columnconfigure(0, weight=1)
        return body

    def _build_ui(self) -> None:
        self.grid_columnconfigure(0, weight=1)
        meta_font = ctk.CTkFont(size=13)
        meta_color = "#e5e7eb"
        # True square-ish; stack label text (LOCKED)
        sq_w, sq_h = 88, 88
        sq_font = ctk.CTkFont(size=12)

        ready = self._section_shell(0, "Readiness")
        ready.grid_columnconfigure(0, weight=1)
        lights = ctk.CTkFrame(ready, fg_color="transparent")
        lights.grid(row=0, column=0, sticky="nsew", padx=4, pady=4)
        lights.grid_rowconfigure(0, weight=1)
        for c in range(6):
            lights.grid_columnconfigure(c, weight=1)
        lights.grid_columnconfigure(6, weight=0)

        self.drive_dot = self._light_block(lights, 0, "Disc Drive")
        self.disc_dot = self._light_block(lights, 1, "Media Present")
        self.makemkv_dot = self._light_block(lights, 2, "MakeMKV")
        self.handbrake_dot = self._light_block(lights, 3, "HandBrake")
        self.rsync_dot = self._light_block(lights, 4, "rsync")
        self.dest_dot = self._light_block(lights, 5, "Save paths")

        # Vertically center the button pair in the readiness body
        side = ctk.CTkFrame(lights, fg_color="transparent")
        side.grid(row=0, column=6, rowspan=2, padx=8, pady=6, sticky="ns")
        side.grid_rowconfigure(0, weight=1)
        side.grid_rowconfigure(2, weight=1)
        btn_row = ctk.CTkFrame(side, fg_color="transparent")
        btn_row.grid(row=1, column=0)
        self.install_btn = ctk.CTkButton(
            btn_row,
            text="Install\nMissing",
            command=self._install_deps,
            width=sq_w,
            height=sq_h,
            font=sq_font,
        )
        self.install_btn.pack(side="left", padx=(0, 6))
        self.refresh_btn = ctk.CTkButton(
            btn_row,
            text="Refresh\nStatus",
            command=self.refresh_readiness,
            width=sq_w,
            height=sq_h,
            font=sq_font,
        )
        self.refresh_btn.pack(side="left", padx=(0, 6))
        self.settings_btn = ctk.CTkButton(
            btn_row,
            text="⚙",
            command=self._open_settings,
            width=sq_w,
            height=sq_h,
            font=ctk.CTkFont(size=28),
        )
        self.settings_btn.pack(side="left")

        dest = self._section_shell(1, "Save Folders")
        # Label col must not expand or the path entry starts mid-window
        dest.grid_columnconfigure(0, weight=0)
        dest.grid_columnconfigure(1, weight=1)
        dest.grid_columnconfigure(2, weight=0)

        ctk.CTkLabel(dest, text="Movies", anchor="w").grid(
            row=0, column=0, sticky="w", padx=(8, 6), pady=6
        )
        self.movies_var = tk.StringVar(value=self.settings.movies_dir)
        ctk.CTkEntry(dest, textvariable=self.movies_var).grid(
            row=0, column=1, sticky="ew", padx=(0, 4), pady=6
        )
        ctk.CTkButton(
            dest, text="Browse…", width=90, command=lambda: self._browse("movies")
        ).grid(row=0, column=2, padx=(4, 8), pady=6)

        ctk.CTkLabel(dest, text="TV", anchor="w").grid(
            row=1, column=0, sticky="w", padx=(8, 6), pady=6
        )
        self.tv_var = tk.StringVar(value=self.settings.tv_dir)
        ctk.CTkEntry(dest, textvariable=self.tv_var).grid(
            row=1, column=1, sticky="ew", padx=(0, 4), pady=6
        )
        ctk.CTkButton(
            dest, text="Browse…", width=90, command=lambda: self._browse("tv")
        ).grid(row=1, column=2, padx=(4, 8), pady=6)

        opts = self._section_shell(2, "Manual Overrides")
        opts.grid_columnconfigure(0, weight=0)
        opts.grid_columnconfigure(1, weight=1)

        self.force_movie = tk.BooleanVar(value=self.settings.force_movie)
        ctk.CTkCheckBox(
            opts, text="Force movie (skip show detect)", variable=self.force_movie
        ).grid(row=0, column=0, columnspan=2, sticky="w", padx=8, pady=4)

        ctk.CTkLabel(opts, text="Show name").grid(row=1, column=0, sticky="w", padx=8)
        self.show_var = tk.StringVar(value=self.settings.show_name)
        ctk.CTkEntry(opts, textvariable=self.show_var).grid(
            row=1, column=1, sticky="ew", padx=4, pady=4
        )
        ctk.CTkLabel(opts, text="Season").grid(row=1, column=2, padx=4)
        self.season_var = tk.StringVar(value=self.settings.season)
        ctk.CTkEntry(opts, textvariable=self.season_var, width=60).grid(
            row=1, column=3, padx=4
        )
        ctk.CTkLabel(opts, text="Start ep").grid(row=1, column=4, padx=4)
        self.start_ep_var = tk.StringVar(value=str(self.settings.start_episode))
        ctk.CTkEntry(opts, textvariable=self.start_ep_var, width=50).grid(
            row=1, column=5, padx=4
        )
        ctk.CTkLabel(
            opts,
            text="If the disc is a show and name/season can't be auto-filled, set them here.",
            anchor="w",
            font=ctk.CTkFont(size=11),
            text_color="#9ca3af",
        ).grid(row=2, column=0, columnspan=6, sticky="w", padx=8, pady=(0, 6))

        # Status: stepper + % bar + Title/Encode (LOCKED)
        status = self._section_shell(3, "Status")
        status.grid_columnconfigure(0, weight=1)

        self.stepper = StepperBar(status)
        self.stepper.grid(row=0, column=0, sticky="ew", padx=8, pady=(2, 2))

        self.step_progress = ctk.CTkProgressBar(status, height=12)
        self.step_progress.grid(row=1, column=0, sticky="ew", padx=10, pady=(0, 4))
        self.step_progress.set(0)

        meta = ctk.CTkFrame(status, fg_color="transparent")
        meta.grid(row=2, column=0, sticky="ew", padx=10, pady=(0, 4))
        meta.grid_columnconfigure(0, weight=0)
        meta.grid_columnconfigure(1, weight=0)
        meta.grid_columnconfigure(2, weight=1)
        self.title_line = ctk.CTkLabel(
            meta,
            text="Title: TBD",
            anchor="w",
            font=meta_font,
            text_color=meta_color,
        )
        self.title_line.grid(row=0, column=0, sticky="w", padx=(0, 24))
        self.encode_method_line = ctk.CTkLabel(
            meta,
            text="Encode Method: TBD",
            anchor="w",
            font=meta_font,
            text_color=meta_color,
        )
        self.encode_method_line.grid(row=0, column=1, sticky="w")

        # Log: fixed clipped tk.Text (CTkTextbox was painting outside its box)
        log_sec = self._section_shell(4, "Log")
        log_sec.grid_columnconfigure(0, weight=1)
        log_hdr = ctk.CTkFrame(log_sec, fg_color="transparent")
        log_hdr.grid(row=0, column=0, sticky="ew", padx=8, pady=(4, 2))
        log_hdr.grid_columnconfigure(0, weight=1)
        self.popout_log_btn = ctk.CTkButton(
            log_hdr,
            text="Pop Out Log",
            width=120,
            height=26,
            command=self._pop_out_log,
        )
        self.popout_log_btn.grid(row=0, column=1, sticky="e")

        log_wrap = tk.Frame(
            log_sec,
            height=96,
            bg="#1f1f1f",
            highlightthickness=1,
            highlightbackground="#3f3f46",
        )
        log_wrap.grid(row=1, column=0, sticky="ew", padx=8, pady=(0, 8))
        log_wrap.grid_propagate(False)
        self.log_box = tk.Text(
            log_wrap,
            height=5,
            wrap="word",
            bg="#1f1f1f",
            fg="#e5e7eb",
            insertbackground="#e5e7eb",
            relief="flat",
            borderwidth=0,
            highlightthickness=0,
            font=("TkDefaultFont", 11),
        )
        self.log_box.pack(fill="both", expand=True, padx=6, pady=4)
        # Keep a handle for pop-out mirror (CTk textbox API differs)
        self._log_tk = self.log_box

        # Ready/job line left of Start/Cancel/Eject (LOCKED)
        actions = ctk.CTkFrame(self, fg_color="transparent")
        actions.grid(row=5, column=0, sticky="ew", padx=12, pady=(4, 12))
        actions.grid_columnconfigure(0, weight=1)
        self.status_line = ctk.CTkLabel(
            actions, text="Ready", anchor="w", font=ctk.CTkFont(size=13)
        )
        self.status_line.grid(row=0, column=0, sticky="ew", padx=(4, 12))
        btns = ctk.CTkFrame(actions, fg_color="transparent")
        btns.grid(row=0, column=1, sticky="e")
        self.start_btn = ctk.CTkButton(
            btns, text="Start", width=120, command=self._start_job, fg_color="#16a34a"
        )
        self.start_btn.pack(side="left", padx=6)
        self.cancel_btn = ctk.CTkButton(
            btns,
            text="Cancel",
            width=120,
            command=self._cancel_job,
            state="disabled",
            fg_color="#78716c",
        )
        self.cancel_btn.pack(side="left", padx=6)
        self.eject_btn = ctk.CTkButton(
            btns, text="Eject", width=100, command=self._eject
        )
        self.eject_btn.pack(side="left", padx=6)

        self._paint_steps()
        self._refresh_idle_chrome()

    def _light_block(self, parent: ctk.CTkFrame, col: int, title: str):
        frame = ctk.CTkFrame(parent, fg_color="transparent")
        frame.grid(row=0, column=col, rowspan=2, padx=4, pady=4)
        ctk.CTkLabel(frame, text=title, font=ctk.CTkFont(size=11, weight="bold")).pack()
        dot = ctk.CTkLabel(
            frame,
            text=" ● ",
            font=ctk.CTkFont(size=26),
            text_color=COLOR[Light.GRAY],
        )
        dot.pack()
        return dot

    def _sync_settings_from_ui(self) -> None:
        self.settings.movies_dir = self.movies_var.get().strip()
        self.settings.tv_dir = self.tv_var.get().strip()
        self.settings.force_movie = bool(self.force_movie.get())
        self.settings.show_name = self.show_var.get().strip()
        self.settings.season = self.season_var.get().strip()
        try:
            self.settings.start_episode = int(self.start_ep_var.get().strip() or "1")
        except ValueError:
            self.settings.start_episode = 1
        save_settings(self.settings)

    def _browse(self, which: str) -> None:
        title = "Choose Movies folder" if which == "movies" else "Choose TV folder"
        path = pick_directory(title=title)
        if not path:
            return
        if which == "movies":
            self.movies_var.set(path)
        else:
            self.tv_var.set(path)
        self._sync_settings_from_ui()
        self.refresh_readiness()

    def _pick_base_dir(self) -> None:
        path = pick_directory(title="Work / temp folder")
        if not path:
            return
        self.settings.base_dir = path
        save_settings(self.settings)
        self.refresh_readiness()
        messagebox.showinfo("Work folder", f"Work tree set to:\n{path}")

    def refresh_readiness(self, full: bool = True) -> None:
        """full=True: probe disc media + re-check tools. full=False: quiet idle poll."""
        self._sync_settings_from_ui()
        d = check_drive(self.settings.disc_id)

        if full:
            disc = check_disc(self.settings.disc_id, probe_media=True)
            self._last_disc_full = disc
            self._cached_mkv = check_makemkv()
            self._cached_hb = check_handbrake()
            self._cached_rs = check_rsync()
        else:
            # Quiet: no blockdev; keep last full disc result if drive still there
            soft = check_disc(self.settings.disc_id, probe_media=False)
            if soft.light is Light.RED:
                disc = soft
                self._last_disc_full = soft
            elif self._last_disc_full is not None and self._last_disc_full.light is not Light.RED:
                disc = self._last_disc_full
            else:
                disc = soft
            if self._cached_mkv is None:
                self._cached_mkv = check_makemkv()
            if self._cached_hb is None:
                self._cached_hb = check_handbrake()
            if self._cached_rs is None:
                self._cached_rs = check_rsync()

        mkv = self._cached_mkv or check_makemkv()
        hb = self._cached_hb or check_handbrake()
        rs = self._cached_rs or check_rsync()
        dest = check_destinations(
            self.settings.movies_dir, self.settings.tv_dir, self.settings.base_dir
        )

        self._set_dot(self.drive_dot, d.light)
        self._set_dot(self.disc_dot, disc.light)
        self._set_dot(self.makemkv_dot, mkv.light)
        self._set_dot(self.handbrake_dot, hb.light)
        self._set_dot(self.rsync_dot, rs.light)
        self._set_dot(self.dest_dot, dest.light)

        blocking = any(x.light is Light.RED for x in (d, mkv, hb, rs, dest))
        self._sync_action_buttons(blocking=blocking)
        if not self._job_running:
            self._refresh_idle_chrome(blocking=blocking, disc_light=disc.light)

    def _sync_action_buttons(self, blocking: bool = False) -> None:
        """Job running: Start muted/disabled, Cancel hot. Idle: opposite."""
        if self._job_running:
            self.start_btn.configure(
                state="disabled",
                fg_color="#3f6212",
                text_color="#d4d4d4",
                text_color_disabled="#a3a3a3",
            )
            self.cancel_btn.configure(
                state="normal",
                fg_color="#b45309",
                text_color="#ffffff",
            )
        else:
            self.start_btn.configure(
                state="disabled" if blocking else "normal",
                fg_color="#16a34a",
                text_color="#ffffff",
                text_color_disabled="#a3a3a3",
            )
            self.cancel_btn.configure(
                state="disabled",
                fg_color="#78716c",
                text_color="#e7e5e4",
                text_color_disabled="#a8a29e",
            )

    def _set_dot(self, label: ctk.CTkLabel, light: Light) -> None:
        label.configure(text_color=COLOR.get(light, COLOR[Light.GRAY]))

    def _refresh_idle_chrome(
        self, blocking: bool | None = None, disc_light: Light | None = None
    ) -> None:
        """Honest idle status/title — never 'detecting' when no job is running."""
        if self._job_running:
            return
        if blocking is None:
            blocking = self.start_btn.cget("state") == "disabled"
        if blocking:
            self.status_line.configure(text="Not ready - fix red lights")
        elif disc_light is Light.GREEN:
            self.status_line.configure(text="Ready - disc present")
        elif disc_light is Light.RED:
            self.status_line.configure(text="Ready - insert a disc")
        else:
            self.status_line.configure(text="Ready")
        title = (self.progress.title or "").strip()
        self.title_line.configure(text=f"Title: {title}" if title else "Title: TBD")
        self._paint_encode_method()
        self._paint_step_progress()

    def _paint_encode_method(self) -> None:
        method = (self.progress.encode_method or "").strip()
        if method in {"GPU", "CPU"}:
            self.encode_method_line.configure(text=f"Encode Method: {method}")
        else:
            self.encode_method_line.configure(text="Encode Method: TBD")

    def _paint_step_progress(self) -> None:
        pct = self.progress.percent
        if pct is None:
            self.step_progress.set(0)
        else:
            self.step_progress.set(max(0.0, min(1.0, pct / 100.0)))

    def _clear_logs(self) -> None:
        self._log_lines.clear()
        self.log_box.delete("1.0", "end")
        if self._log_popout_box is not None:
            try:
                self._log_popout_box.delete("1.0", "end")
            except tk.TclError:
                self._log_popout = None
                self._log_popout_box = None

    def _pop_out_log(self) -> None:
        if self._log_popout is not None:
            try:
                if self._log_popout.winfo_exists():
                    self._log_popout.lift()
                    self._log_popout.focus_force()
                    return
            except tk.TclError:
                self._log_popout = None
                self._log_popout_box = None

        win = ctk.CTkToplevel(self)
        win.title(f"Ripwright log — {__version__}")
        win.geometry("900x560")
        win.minsize(640, 360)
        box = ctk.CTkTextbox(win)
        box.pack(fill="both", expand=True, padx=8, pady=8)
        if self._log_lines:
            box.insert("end", "\n".join(self._log_lines) + "\n")
            box.see("end")

        def on_close() -> None:
            self._log_popout = None
            self._log_popout_box = None
            try:
                win.destroy()
            except tk.TclError:
                pass

        win.protocol("WM_DELETE_WINDOW", on_close)
        self._log_popout = win
        self._log_popout_box = box

    def _poll_readiness(self) -> None:
        """~15s tick. Tools/media full probe every ~4 ticks (~60s). No poll during job."""
        if not self._job_running:
            self._poll_tick += 1
            # Every 4th tick (~60s): full tool + disc media probe; else quiet
            full = self._poll_tick % 4 == 0
            self.refresh_readiness(full=full)
        self.after(15_000, self._poll_readiness)

    def _start_job(self) -> None:
        self._sync_settings_from_ui()
        self.refresh_readiness(full=True)
        if self.start_btn.cget("state") == "disabled":
            messagebox.showwarning("Not ready", "Fix red readiness items first.")
            return
        if not self.settings.force_movie:
            sn, se = self.settings.show_name, self.settings.season
            if (sn and not se) or (se and not sn):
                messagebox.showwarning(
                    "Show fields",
                    "Set both show name and season, or leave both empty for auto movie path.",
                )
                return

        self._job_running = True
        self._sync_action_buttons(blocking=True)
        self._clear_logs()
        self._append_log("=== Ripwright job start ===")
        self.progress.title = ""
        self.progress.encode_method = ""
        self.title_line.configure(text="Title: TBD")
        self._paint_encode_method()
        self._paint_step_progress()
        self.status_line.configure(text="")  # idle-only status — quiet while job runs
        self.refresh_readiness(full=True)
        self._paint_steps()

        def on_line(line: str) -> None:
            self.after(0, lambda: self._on_engine_line(line))

        def on_done(code: int) -> None:
            self.after(0, lambda: self._on_engine_done(code))

        try:
            overwrite = self._overwrite_once
            self._overwrite_once = False
            if overwrite:
                self._append_log("Restarting with Overwrite…")
            self.runner.start(
                self.settings,
                self.progress,
                on_line=on_line,
                on_done=on_done,
                overwrite=overwrite,
            )
        except Exception as e:
            self._job_running = False
            self._overwrite_once = False
            self._sync_action_buttons(blocking=True)
            messagebox.showerror("Start failed", str(e))
            self.refresh_readiness()

    def _on_engine_line(self, line: str) -> None:
        self._append_log(line)
        self._paint_steps()
        # Bottom status is idle-only — do not mirror Log / tool % here
        title = self.progress.title.strip() if self.progress.title else ""
        self.title_line.configure(
            text=f"Title: {title}" if title else "Title: TBD"
        )
        self._paint_encode_method()
        self._paint_step_progress()

    def _idle_reset_chrome(self) -> None:
        """Full idle reset after cancel or successful Done (Title TBD, stepper idle)."""
        self.progress.reset()
        self._paint_steps()
        self._paint_encode_method()
        self._paint_step_progress()
        self.title_line.configure(text="Title: TBD")
        self.refresh_readiness(full=True)

    def _on_engine_done(self, code: int) -> None:
        was_cancel = self._user_cancelled or self.runner.cancelled
        delete_partials = self._cancel_delete
        self._user_cancelled = False
        self._cancel_delete = False
        self._job_running = False
        self._sync_action_buttons(blocking=True)
        self._paint_steps()
        self._append_log(f"=== Engine finished (code {code}) ===")
        self.refresh_readiness()
        if was_cancel:
            if delete_partials:
                removed = self._delete_temp_partials()
                self._append_log(
                    f"Cancelled by user - removed {removed} partial file(s) under Temp/"
                )
            else:
                self._append_log("Cancelled by user - kept temp/partial files.")
            # Full idle reset so the user can Start again (no stuck spinning step)
            self._idle_reset_chrome()
            if self.start_btn.cget("state") == "normal":
                self.status_line.configure(text="Cancelled - ready to start again")
            else:
                self.status_line.configure(text="Cancelled - fix red lights before retry")
            return
        if code == 0:
            messagebox.showinfo("Ripwright", "Job finished successfully.")
            # After OK → ready for next disc (same idle reset as Cancel)
            self._idle_reset_chrome()
            return

        # Movie file collision — friendly Overwrite / Cancel (vault 08)
        if self.progress.collision_paths:
            self._handle_collision_dialog()
            return

        detail = (self.progress.status or "").strip()
        if detail and detail.lower() not in {
            "idle",
            "starting engine…",
            "starting engine...",
            "cancelled",
            "file already exists",
        }:
            self.status_line.configure(text=detail)
            messagebox.showerror(
                "Ripwright",
                f"{detail}\n\n(exit {code} - see log for full output)",
            )
        else:
            messagebox.showerror(
                "Ripwright", f"Job failed (exit {code}). See log."
            )
        title = (self.progress.title or "").strip()
        if title:
            self.title_line.configure(text=f"Title: {title}")
        else:
            self.title_line.configure(text="Title: TBD")
        self._paint_encode_method()
        self._paint_step_progress()

    def _handle_collision_dialog(self) -> None:
        """Overwrite = delete listed paths + restart job; Cancel = leave files."""
        paths = list(self.progress.collision_paths)
        title = (self.progress.collision_title or "this title").strip()
        lines = [
            f"“{title}” already exists. Ripwright will not replace it unless you choose Overwrite.",
            "",
            "Found:",
        ]
        for label, path in paths:
            lines.append(f"• {label}: {path}")
        lines.extend(
            [
                "",
                "Overwrite — delete the file(s) above and continue this rip.",
                "Cancel — stop and leave those files alone.",
            ]
        )
        body = "\n".join(lines)

        result: dict[str, str | None] = {"value": None}
        dlg = ctk.CTkToplevel(self)
        dlg.title("File already exists")
        dlg.transient(self)
        dlg.grab_set()
        dlg.resizable(True, False)
        ctk.CTkLabel(
            dlg,
            text=body,
            justify="left",
            anchor="w",
            font=ctk.CTkFont(size=13),
            wraplength=520,
        ).pack(fill="x", padx=20, pady=(18, 12))
        row = ctk.CTkFrame(dlg, fg_color="transparent")
        row.pack(padx=16, pady=(4, 18))

        def finish(val: str) -> None:
            result["value"] = val
            dlg.destroy()

        ctk.CTkButton(
            row,
            text="Overwrite",
            width=120,
            fg_color="#b45309",
            command=lambda: finish("overwrite"),
        ).pack(side="left", padx=6)
        ctk.CTkButton(
            row, text="Cancel", width=120, command=lambda: finish("cancel")
        ).pack(side="left", padx=6)

        dlg.protocol("WM_DELETE_WINDOW", lambda: finish("cancel"))
        self.update_idletasks()
        x = self.winfo_rootx() + (self.winfo_width() - 560) // 2
        y = self.winfo_rooty() + (self.winfo_height() - 280) // 2
        dlg.geometry(f"560x280+{max(x, 0)}+{max(y, 0)}")
        self.wait_window(dlg)

        if result["value"] == "overwrite":
            for _label, path in paths:
                p = Path(path)
                try:
                    if p.is_file():
                        p.unlink()
                        self._append_log(f"Overwrite: removed {p}")
                except OSError as e:
                    self._append_log(f"Overwrite: could not remove {p}: {e}")
            self._overwrite_once = True
            self.status_line.configure(text="")
            self._start_job()
            return

        self.progress.reset()
        self._paint_steps()
        self._paint_encode_method()
        self._paint_step_progress()
        self.title_line.configure(text="Title: TBD")
        self.refresh_readiness(full=True)
        self.status_line.configure(text="Ready - existing file kept")

    def _delete_temp_partials(self) -> int:
        temp = Path(self.settings.base_dir).expanduser() / "Temp"
        removed = 0
        if temp.is_dir():
            for p in temp.glob("**/*"):
                if p.is_file() and p.suffix.lower() in {".mkv", ".mp4", ".part"}:
                    try:
                        p.unlink()
                        removed += 1
                    except OSError:
                        pass
        return removed

    def _ask_cancel_keep_temps(self) -> bool | None:
        """Yes=keep+stop, No=delete+stop. Closing the dialog aborts cancel.

        Returns True (keep), False (delete), or None (dismissed — don't stop).
        """
        result: dict[str, bool | None] = {"value": None}
        dlg = ctk.CTkToplevel(self)
        dlg.title("Cancel job")
        dlg.transient(self)
        dlg.grab_set()
        dlg.resizable(False, False)
        ctk.CTkLabel(
            dlg,
            text="Keep temporary or partial files?",
            justify="left",
            font=ctk.CTkFont(size=14),
        ).pack(padx=20, pady=(18, 12))

        row = ctk.CTkFrame(dlg, fg_color="transparent")
        row.pack(padx=16, pady=(4, 18))

        def finish(val: bool | None) -> None:
            result["value"] = val
            dlg.destroy()

        ctk.CTkButton(
            row, text="Yes", width=90, command=lambda: finish(True)
        ).pack(side="left", padx=6)
        ctk.CTkButton(
            row, text="No", width=90, fg_color="#b45309", command=lambda: finish(False)
        ).pack(side="left", padx=6)

        dlg.protocol("WM_DELETE_WINDOW", lambda: finish(None))
        dlg.update_idletasks()
        x = self.winfo_rootx() + (self.winfo_width() - dlg.winfo_reqwidth()) // 2
        y = self.winfo_rooty() + (self.winfo_height() - dlg.winfo_reqheight()) // 2
        dlg.geometry(f"+{max(x, 0)}+{max(y, 0)}")
        self.wait_window(dlg)
        return result["value"]

    def _cancel_job(self) -> None:
        if not self._job_running:
            return
        keep = self._ask_cancel_keep_temps()
        if keep is None:
            return
        self._user_cancelled = True
        self._cancel_delete = keep is False
        self.runner.cancel()
        self._append_log("Cancel requested…")
        self.status_line.configure(text="")  # stay quiet mid-job

    def _eject(self) -> None:
        ok, msg = eject_disc(self.settings.disc_id)
        self._append_log(msg)
        if ok:
            messagebox.showinfo("Eject", msg)
        else:
            messagebox.showwarning("Eject", msg)
        self.refresh_readiness()

    def _paint_steps(self) -> None:
        self.stepper.set_spin(self._spin_i)
        self.stepper.set_states(self.progress.states)

    def _tick_spinner(self) -> None:
        self._spin_i = (self._spin_i + 1) % 10
        # Always repaint while a step is active so the progress ring animates
        if self._ui_ready and (
            any(self.progress.states.get(s) is StepState.ACTIVE for s in STEPS)
            or self._job_running
        ):
            self._paint_steps()
        self.after(80, self._tick_spinner)

    def _append_log(self, line: str) -> None:
        self._log_lines.append(line)
        self.log_box.insert("end", line + "\n")
        self.log_box.see("end")
        if self._log_popout_box is not None:
            try:
                self._log_popout_box.insert("end", line + "\n")
                self._log_popout_box.see("end")
            except tk.TclError:
                self._log_popout = None
                self._log_popout_box = None

    def _install_deps(self) -> None:
        # LOCKED vault 08 — support-the-stack copy before any install
        if not messagebox.askokcancel(
            "Third-party tools required",
            "Ripwright needs a few programs that are not part of this AppImage. "
            "They do the real ripping and encoding.\n\n"
            "We will offer to install (via Flatpak, when available):\n\n"
            "1. MakeMKV — disc → MKV\n"
            "2. HandBrake — MKV → compressed files\n"
            "3. Flatpak (if missing) — installs those apps from Flathub\n\n"
            "Please support those projects:\n\n"
            "- MakeMKV is free during beta. If you use it regularly, buy a license "
            "from https://www.makemkv.com/ — that directly supports the authors. "
            "(Many of us did.)\n"
            "- HandBrake is free/open source. Contribute code, docs, or donations "
            "through https://handbrake.fr/ if you can.\n\n"
            "Ripwright only wires them together. Their work came first.\n\n"
            "Continue install? (may ask for a password for rsync/ffmpeg/mediainfo too)",
        ):
            return
        self._append_log("Installing dependencies…")
        disc_id = self.settings.disc_id
        plan = build_install_plan(disc_id=disc_id)
        needs_relogin = any(
            s.command and "usermod -aG" in s.command for s in plan
        )

        def work() -> None:
            ran = 0
            for step in plan:
                if step.skip_reason:
                    self.after(
                        0,
                        lambda s=step: self._append_log(
                            f"skip: {s.label} ({s.skip_reason})"
                        ),
                    )
                    continue
                if not step.command:
                    continue
                ran += 1
                self.after(
                    0,
                    lambda s=step: self._append_log(f"do: {s.label}\n$ {s.command}"),
                )
                try:
                    p = subprocess.run(
                        ["bash", "-lc", step.command],
                        capture_output=True,
                        text=True,
                        timeout=600,
                        env=host_env(),
                    )
                    out = (p.stdout or "") + (p.stderr or "")
                    for line in out.splitlines()[-40:]:
                        self.after(0, lambda L=line: self._append_log(L))
                except (OSError, subprocess.TimeoutExpired) as e:
                    self.after(0, lambda err=str(e): self._append_log(err))
            self.after(0, self.refresh_readiness)
            if ran == 0:
                msg = "Nothing to install — host tools and optical access already look good."
            else:
                msg = (
                    "Install attempt finished. Check Disc Drive / MakeMKV / "
                    "HandBrake / rsync lights."
                )
            if needs_relogin:
                msg += (
                    "\n\nYou were added to the optical drive group. "
                    "Log out and back in once so MakeMKV can use the drive "
                    "in this session."
                )
            self.after(0, lambda m=msg: messagebox.showinfo("Install", m))

        threading.Thread(target=work, daemon=True).start()

    def _open_work_folder(self) -> None:
        path = Path(self.settings.base_dir).expanduser()
        path.mkdir(parents=True, exist_ok=True)
        subprocess.Popen(["xdg-open", str(path)], env=host_env())

    def _open_logs(self) -> None:
        path = Path(self.settings.base_dir).expanduser() / "logs"
        path.mkdir(parents=True, exist_ok=True)
        subprocess.Popen(["xdg-open", str(path)], env=host_env())

    def _open_settings(self) -> None:
        """Dark CTk Settings dialog — replaces native File/Settings/About menubar."""
        if self._settings_win is not None:
            try:
                if self._settings_win.winfo_exists():
                    self._settings_win.lift()
                    self._settings_win.focus_force()
                    return
            except tk.TclError:
                self._settings_win = None

        win = ctk.CTkToplevel(self)
        win.title("Settings")
        win.geometry("420x360")
        win.minsize(360, 300)
        win.transient(self)
        body = ctk.CTkFrame(win, fg_color="transparent")
        body.pack(fill="both", expand=True, padx=16, pady=16)
        ctk.CTkLabel(
            body,
            text="Settings",
            font=ctk.CTkFont(size=18, weight="bold"),
            anchor="w",
        ).pack(fill="x", pady=(0, 12))

        def row(label: str, cmd) -> None:
            ctk.CTkButton(body, text=label, height=36, command=cmd).pack(
                fill="x", pady=4
            )

        row("Choose work / temp folder…", self._pick_base_dir)
        row("Open work folder", self._open_work_folder)
        row("Open logs folder", self._open_logs)
        row("About", self._about)

        def quit_app() -> None:
            try:
                win.destroy()
            except tk.TclError:
                pass
            self.destroy()

        ctk.CTkFrame(body, height=1, fg_color="#4b5563").pack(fill="x", pady=10)
        ctk.CTkButton(
            body,
            text="Quit Ripwright",
            height=36,
            fg_color="#b91c1c",
            command=quit_app,
        ).pack(fill="x", pady=4)

        def on_close() -> None:
            self._settings_win = None
            try:
                win.destroy()
            except tk.TclError:
                pass

        win.protocol("WM_DELETE_WINDOW", on_close)
        self._settings_win = win

    def _about(self) -> None:
        # LOCKED vault 08 copy · vault 07 smaller CTk About (not system messagebox)
        dlg = ctk.CTkToplevel(self)
        dlg.title("About Ripwright")
        dlg.transient(self)
        dlg.grab_set()
        dlg.resizable(False, False)
        dlg.geometry("480x420")
        wrap = ctk.CTkFrame(dlg, fg_color="transparent")
        wrap.pack(fill="both", expand=True, padx=18, pady=16)
        ctk.CTkLabel(
            wrap,
            text="Ripwright",
            font=ctk.CTkFont(size=16, weight="bold"),
            anchor="w",
        ).pack(fill="x")
        ctk.CTkLabel(
            wrap,
            text=f"Version {__version__}",
            font=ctk.CTkFont(size=12),
            text_color=("#6b7280", "#9ca3af"),
            anchor="w",
        ).pack(fill="x", pady=(0, 10))
        body = (
            "A Linux helper for ripping and encoding discs you own.\n"
            "Built as an AppImage that talks to tools you install on the host.\n\n"
            "This project stands on:\n"
            "• MakeMKV — https://www.makemkv.com/\n"
            "  Please purchase a MakeMKV license when you are past the free beta period.\n"
            "• HandBrake — https://handbrake.fr/\n"
            "  Open source; support the project if you can.\n"
            "• Flatpak / Flathub for clean Linux installs.\n\n"
            "Licensed under the MIT License.\n"
            "Not affiliated with MakeMKV, HandBrake, or Flathub.\n\n"
            "Use only with media you have the right to copy. "
            "You are responsible for following the law where you live.\n\n"
            "MakeMKV keys are never stored in-app."
        )
        ctk.CTkLabel(
            wrap,
            text=body,
            font=ctk.CTkFont(size=12),
            justify="left",
            anchor="nw",
            wraplength=440,
        ).pack(fill="both", expand=True)
        ctk.CTkButton(wrap, text="Close", width=100, command=dlg.destroy).pack(
            anchor="e", pady=(12, 0)
        )
        dlg.update_idletasks()
        x = self.winfo_rootx() + (self.winfo_width() - 480) // 2
        y = self.winfo_rooty() + (self.winfo_height() - 420) // 2
        dlg.geometry(f"480x420+{max(x, 0)}+{max(y, 0)}")


def main() -> None:
    app = RipwrightApp()
    app.mainloop()


if __name__ == "__main__":
    main()
