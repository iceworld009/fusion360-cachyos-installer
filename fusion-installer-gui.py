#!/usr/bin/env python3
"""Native KDE/PyQt6 GUI for the Fusion 360 CachyOS + KDE Wayland installer."""

import os
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

from PyQt6.QtCore import QProcess, QProcessEnvironment, Qt
from PyQt6.QtGui import QFont
from PyQt6.QtWidgets import (
    QApplication,
    QCheckBox,
    QComboBox,
    QFormLayout,
    QGroupBox,
    QHBoxLayout,
    QLabel,
    QMainWindow,
    QMessageBox,
    QPlainTextEdit,
    QProgressBar,
    QPushButton,
    QTabWidget,
    QVBoxLayout,
    QWidget,
)

SCRIPT_DIR = Path(__file__).resolve().parent
INSTALLER_SH = SCRIPT_DIR / "fusion-install.sh"
PATCH_FILE = SCRIPT_DIR / "wine-managed-popups.patch"

HOME = Path.home()
INSTALL_DIR = HOME / ".autodesk_fusion"
WINE_PFX = INSTALL_DIR / "wineprefixes" / "default"
LAUNCHER = INSTALL_DIR / "bin" / "autodesk_fusion_launcher.sh"
WINE_BUILD_DIR = HOME / "fusion-wine-build"
MANIFEST = INSTALL_DIR / ".fusion-install-manifest"
CACHE_LOGS = Path(os.environ.get("XDG_CACHE_HOME", str(HOME / ".cache"))) / "fusion-install" / "logs"

STAGE_PATTERNS = {
    "Begin Launch": re.compile(r"\[HomeTabBrowserController\] Begin Launch"),
    "PanelCreateAssistant": re.compile(r"\[ADP\] PanelCreateAssistant"),
    "team-switcher urlChanged": re.compile(r"urlChanged:.*team-switcher/index\.html"),
    "QTCDEWebViewer PID": re.compile(r"QTCDEWebViewer render process PID:"),
    "HomeTab PID": re.compile(r"SingleBrowserHomeTab render process PID:"),
    "First event": re.compile(r"\[HomeTab\] First event received by HomeTab"),
    "Bootstrap complete": re.compile(r"App data init complete"),
    "Hub switch": re.compile(r"\[hub-switch\]"),
    "Recents OK": re.compile(r"Recents load finished status=ok"),
    "Samples OK": re.compile(r"Samples project list load finished status=ok"),
    "Hang detected": re.compile(r"\[Hang Detection\] Hang detected"),
}


def run_quick(cmd: list[str], timeout: int = 8) -> tuple[int, str]:
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return p.returncode, (p.stdout + p.stderr).strip()
    except Exception as e:
        return 1, str(e)


def find_newest_applog() -> Path | None:
    users_dir = WINE_PFX / "drive_c" / "users"
    if not users_dir.exists():
        return None
    logs = list(users_dir.glob("*/AppData/Local/Autodesk/Autodesk Fusion 360/*/logs/AppLogFile*.log"))
    if not logs:
        return None
    return max(logs, key=lambda p: p.stat().st_mtime)


def detect_gpu_summary() -> str:
    rc, out = run_quick(["lspci", "-nn"])
    if rc != 0:
        return "Unknown (lspci unavailable)"
    gpus = []
    for line in out.splitlines():
        if re.search(r"(VGA compatible|3D|Display) controller", line):
            short = re.sub(r"^[0-9a-f:.]+\s+[^:]+:\s*", "", line)
            gpus.append(short)
    return " | ".join(gpus) if gpus else "None detected"


class FusionInstallerWindow(QMainWindow):
    def __init__(self) -> None:
        super().__init__()
        self.setWindowTitle("Fusion 360 Installer & Manager (CachyOS + KDE Wayland)")
        self.resize(920, 700)

        self.proc: QProcess | None = None
        self._build_ui()
        self.refresh_status()

    def _build_ui(self) -> None:
        central = QWidget()
        self.setCentralWidget(central)
        root = QVBoxLayout(central)

        # Top status bar box
        status_group = QGroupBox("System & Installation Status")
        status_layout = QFormLayout(status_group)
        self.lbl_env = QLabel("Checking...")
        self.lbl_gpu = QLabel("Checking...")
        self.lbl_install = QLabel("Checking...")
        self.lbl_wine = QLabel("Checking...")
        self.lbl_disk = QLabel("Checking...")
        for lbl in (self.lbl_env, self.lbl_gpu, self.lbl_install, self.lbl_wine, self.lbl_disk):
            lbl.setTextInteractionFlags(Qt.TextInteractionFlag.TextSelectableByMouse)
            lbl.setWordWrap(True)

        status_layout.addRow("Session / Distro:", self.lbl_env)
        status_layout.addRow("Detected GPUs:", self.lbl_gpu)
        status_layout.addRow("Fusion Install:", self.lbl_install)
        status_layout.addRow("Patched Wine:", self.lbl_wine)
        status_layout.addRow("Free Disk ($HOME):", self.lbl_disk)

        btn_refresh = QPushButton("Refresh Status")
        btn_refresh.clicked.connect(self.refresh_status)
        status_layout.addRow("", btn_refresh)
        root.addWidget(status_group)

        # Tabs
        self.tabs = QTabWidget()
        self.tabs.addTab(self._build_install_tab(), "Install & Settings")
        self.tabs.addTab(self._build_updater_tab(), "Updater")
        self.tabs.addTab(self._build_debug_tab(), "Debugging & Diagnostics")
        root.addWidget(self.tabs)

        # Progress bar + stage label
        prog_row = QHBoxLayout()
        self.lbl_stage = QLabel("Idle")
        self.progress = QProgressBar()
        self.progress.setRange(0, 100)
        self.progress.setValue(0)
        self.progress.setTextVisible(True)
        prog_row.addWidget(self.lbl_stage, stretch=1)
        prog_row.addWidget(self.progress, stretch=2)
        root.addLayout(prog_row)

        # Live console output
        log_group = QGroupBox("Output Console")
        log_layout = QVBoxLayout(log_group)
        self.console = QPlainTextEdit()
        self.console.setReadOnly(True)
        self.console.setFont(QFont("Monospace", 9))
        log_layout.addWidget(self.console)

        ctl_row = QHBoxLayout()
        self.btn_stop = QPushButton("Stop Running Task")
        self.btn_stop.setEnabled(False)
        self.btn_stop.clicked.connect(self.stop_process)
        btn_copy = QPushButton("Copy Log")
        btn_copy.clicked.connect(self.copy_log)
        btn_clear = QPushButton("Clear Log")
        btn_clear.clicked.connect(self.console.clear)
        ctl_row.addWidget(self.btn_stop)
        ctl_row.addStretch()
        ctl_row.addWidget(btn_copy)
        ctl_row.addWidget(btn_clear)
        log_layout.addLayout(ctl_row)
        root.addWidget(log_group, stretch=1)

    def _build_install_tab(self) -> QWidget:
        w = QWidget()
        layout = QVBoxLayout(w)

        form = QFormLayout()
        self.cmb_gpu = QComboBox()
        self.cmb_gpu.addItem("Auto-detect GPU", "auto")
        self.cmb_gpu.addItem("Nvidia GPU", "nvidia")
        self.cmb_gpu.addItem("Integrated GPU (Intel / AMD)", "igpu")
        form.addRow("GPU:", self.cmb_gpu)

        self.cmb_profile = QComboBox()
        self.cmb_profile.addItem("Auto (recommended)", "auto")
        self.cmb_profile.addItem("DXVK (Vulkan)", "dxvk")
        self.cmb_profile.addItem("OpenGL (older Intel iGPUs)", "intel-opengl")
        form.addRow("Graphics:", self.cmb_profile)

        self.chk_dry_run = QCheckBox("Dry run (preview only)")
        self.chk_no_launch = QCheckBox("Do not launch Fusion when finished")
        self.chk_no_launch.setChecked(True)
        form.addRow("Options:", self.chk_dry_run)
        form.addRow("", self.chk_no_launch)
        layout.addLayout(form)

        btn_row = QHBoxLayout()
        self.btn_deps = QPushButton("Check / Install Deps & Drivers")
        self.btn_deps.clicked.connect(self.action_install_deps)
        self.btn_install = QPushButton("Install / Apply Fixes")
        self.btn_install.clicked.connect(self.action_install)
        self.btn_repair = QPushButton("Repair Installation")
        self.btn_repair.clicked.connect(self.action_repair)
        self.btn_uninstall = QPushButton("Uninstall Fusion...")
        self.btn_uninstall.clicked.connect(self.action_uninstall)
        self.btn_launch = QPushButton("Launch Fusion 360")
        self.btn_launch.clicked.connect(self.action_launch)

        for b in (self.btn_deps, self.btn_install, self.btn_repair, self.btn_uninstall, self.btn_launch):
            btn_row.addWidget(b)
        layout.addLayout(btn_row)
        layout.addStretch()
        return w

    def _build_updater_tab(self) -> QWidget:
        w = QWidget()
        layout = QVBoxLayout(w)

        self.lbl_update_status = QLabel(
            "Check for Updates fetches build-versions.txt (plain text, not executed) from upstream "
            "and compares it with your installed Fusion build.\n"
            "Rebuild / Repair re-runs fusion-install.sh --repair --no-launch (sha256-verified Wine source & patch, never runs sudo)."
        )
        self.lbl_update_status.setWordWrap(True)
        layout.addWidget(self.lbl_update_status)

        btn_row = QHBoxLayout()
        btn_check = QPushButton("Check for Updates")
        btn_check.clicked.connect(self.action_check_updates)
        btn_rebuild = QPushButton("Rebuild / Repair Patched Wine & Config")
        btn_rebuild.clicked.connect(self.action_repair_no_launch)
        btn_row.addWidget(btn_check)
        btn_row.addWidget(btn_rebuild)
        btn_row.addStretch()
        layout.addLayout(btn_row)
        layout.addStretch()
        return w

    def _build_debug_tab(self) -> QWidget:
        w = QWidget()
        layout = QVBoxLayout(w)

        row1 = QHBoxLayout()
        btn_procs = QPushButton("Check Running Processes")
        btn_procs.clicked.connect(self.action_check_procs)
        btn_kill = QPushButton("Stop Fusion Wineserver (-k)")
        btn_kill.clicked.connect(self.action_kill_wineserver)
        btn_applog = QPushButton("Analyze Latest AppLog")
        btn_applog.clicked.connect(self.action_analyze_applog)
        btn_diag = QPushButton("Export Diagnostic Report")
        btn_diag.clicked.connect(self.action_export_diag)
        for b in (btn_procs, btn_kill, btn_applog, btn_diag):
            row1.addWidget(b)
        layout.addLayout(row1)

        dbg_group = QGroupBox("Debug Launch Options")
        dbg_form = QFormLayout(dbg_group)
        self.cmb_winedebug = QComboBox()
        self.cmb_winedebug.addItem("Default (-all,+err)", "-all,+err")
        self.cmb_winedebug.addItem("Errors + DLL Loading (-all,+err,+loaddll)", "-all,+err,+loaddll")
        self.cmb_winedebug.addItem("Errors + Warnings (-all,+err,+warn)", "-all,+err,+warn")
        dbg_form.addRow("WINEDEBUG:", self.cmb_winedebug)

        self.chk_bwrap_no_ntsync = QCheckBox("Experimental: launch with /dev/ntsync hidden via bwrap")
        dbg_form.addRow("Sync debug:", self.chk_bwrap_no_ntsync)

        btn_dbg_launch = QPushButton("Launch Fusion with Debug Options")
        btn_dbg_launch.clicked.connect(self.action_debug_launch)
        dbg_form.addRow("", btn_dbg_launch)
        layout.addWidget(dbg_group)

        row2 = QHBoxLayout()
        btn_open_logs = QPushButton("Open Installer Logs Folder")
        btn_open_logs.clicked.connect(lambda: self._open_path(CACHE_LOGS))
        btn_open_applogs = QPushButton("Open Fusion AppLogs Folder")
        btn_open_applogs.clicked.connect(self._open_applogs_dir)
        row2.addWidget(btn_open_logs)
        row2.addWidget(btn_open_applogs)
        row2.addStretch()
        layout.addLayout(row2)
        layout.addStretch()
        return w

    def append_log(self, text: str) -> None:
        self.console.appendPlainText(text.rstrip("\n"))
        self._update_progress_from_output(text)

    def _update_progress_from_output(self, text: str) -> None:
        stages = [
            ("Downloading https://dl.winehq.org", 10, "Downloading Wine 11.23..."),
            ("Extracting Wine 11.23", 15, "Extracting Wine source..."),
            ("Configuring Wine", 22, "Configuring Wine..."),
            ("Compiling Wine", 35, "Compiling patched Wine (several minutes)..."),
            ("Installing patched Wine", 58, "Installing patched Wine..."),
            ("Patched Wine build present", 58, "Patched Wine ready"),
            ("Downloading https://codeberg.org", 62, "Downloading upstream installer..."),
            ("Running pinned upstream installer", 68, "Installing Windows runtimes & Fusion client..."),
            ("Applying Wine registry fixes", 92, "Applying configuration fixes..."),
            ("Configuration fixes applied", 98, "Finalizing..."),
        ]
        for needle, pct, label in stages:
            if needle in text:
                if self.progress.maximum() == 0:
                    self.progress.setRange(0, 100)
                if pct > self.progress.value():
                    self.progress.setValue(pct)
                self.lbl_stage.setText(label)

    def copy_log(self) -> None:
        QApplication.clipboard().setText(self.console.toPlainText())

    def refresh_status(self) -> None:
        # Distro + session
        distro = "unknown"
        os_rel = Path("/etc/os-release")
        if os_rel.exists():
            m = re.search(r'^PRETTY_NAME="?([^"\n]+)"?', os_rel.read_text(errors="replace"), re.M)
            if m:
                distro = m.group(1)
        desk = os.environ.get("XDG_CURRENT_DESKTOP", "unset")
        sess = os.environ.get("XDG_SESSION_TYPE", "unset")
        disp = os.environ.get("DISPLAY", "unset")
        self.lbl_env.setText(f"{distro} | Desktop: {desk} | Session: {sess} | DISPLAY: {disp}")

        # GPU
        self.lbl_gpu.setText(detect_gpu_summary())

        # Fusion install
        fusion_exes = list(WINE_PFX.glob("drive_c/Program Files/Autodesk/webdeploy/production/*/Fusion360.exe")) if WINE_PFX.exists() else []
        if LAUNCHER.exists() and fusion_exes:
            gpu_env = INSTALL_DIR / "bin" / "fusion-gpu.env"
            mode_txt = ""
            if gpu_env.exists():
                first = gpu_env.read_text(errors="replace").splitlines()[0] if gpu_env.stat().st_size > 0 else ""
                mode_txt = f" ({first.lstrip('# ').strip()})"
            self.lbl_install.setText(f"Installed at {INSTALL_DIR}{mode_txt} | Manifest: {'Yes' if MANIFEST.exists() else 'No'}")
        else:
            self.lbl_install.setText("Not installed")

        # Patched Wine
        marker = WINE_BUILD_DIR / ".fusion-patch-sha256"
        if (WINE_BUILD_DIR / "bin" / "wine").exists() and marker.exists():
            rc, ver = run_quick([str(WINE_BUILD_DIR / "bin" / "wine"), "--version"])
            want = run_quick(["sha256sum", str(PATCH_FILE)])[1].split()[0] if PATCH_FILE.exists() else ""
            got = marker.read_text(errors="replace").strip()
            match = "patch OK" if (want and got == want) else "patch mismatch (rebuild needed)"
            self.lbl_wine.setText(f"{ver if rc == 0 else 'present'} at {WINE_BUILD_DIR} ({match})")
        else:
            self.lbl_wine.setText("Not built yet")

        # Disk
        usage = shutil.disk_usage(HOME)
        free_gib = usage.free / (1024 ** 3)
        self.lbl_disk.setText(f"{free_gib:.1f} GiB free (20 GiB minimum required)")

    def _set_running(self, running: bool) -> None:
        self.btn_stop.setEnabled(running)
        for b in (self.btn_deps, self.btn_install, self.btn_repair, self.btn_uninstall, self.btn_launch):
            b.setEnabled(not running)

    def run_command_async(self, program: str, args: list[str], extra_env: dict[str, str] | None = None, stdin_text: str | None = None, skip_confirm: bool = False) -> None:
        if self.proc is not None and self.proc.state() != QProcess.ProcessState.NotRunning:
            QMessageBox.warning(self, "Busy", "A task is already running. Stop it or wait for it to finish.")
            return
        cmd_preview = f"{program} {' '.join(args)}"
        env_preview = ""
        if extra_env:
            env_preview = "\n\nEnvironment overrides:\n" + "\n".join(
                f"  {k}={v if v else '<unset>'}" for k, v in extra_env.items()
            )
        if not skip_confirm:
            reply = QMessageBox.question(
                self,
                "Confirm Command",
                f"About to run (as normal user, never root):\n\n{cmd_preview}{env_preview}\n\nProceed?",
                QMessageBox.StandardButton.Yes | QMessageBox.StandardButton.No,
                QMessageBox.StandardButton.Yes,
            )
            if reply != QMessageBox.StandardButton.Yes:
                self.append_log(f"Cancelled: {cmd_preview}")
                return
        self.append_log(f"\n>>> {cmd_preview}")
        proc = QProcess(self)
        proc.setProcessChannelMode(QProcess.ProcessChannelMode.MergedChannels)
        env = QProcessEnvironment.systemEnvironment()
        if extra_env:
            for k, v in extra_env.items():
                if v == "":
                    env.remove(k)
                else:
                    env.insert(k, v)
        proc.setProcessEnvironment(env)
        proc.readyReadStandardOutput.connect(lambda: self.append_log(bytes(proc.readAllStandardOutput()).decode(errors="replace")))
        proc.finished.connect(self._on_proc_finished)
        self.proc = proc
        self._set_running(True)
        self.progress.setRange(0, 100)
        self.progress.setValue(5)
        self.lbl_stage.setText("Starting...")
        proc.start(program, args)
        if stdin_text is not None:
            proc.write(stdin_text.encode())
            proc.closeWriteChannel()

    def _on_proc_finished(self, code: int, _status) -> None:
        self.append_log(f"<<< Process exited with code {code}")
        self._set_running(False)
        self.progress.setRange(0, 100)
        if code == 0:
            self.progress.setValue(100)
            self.lbl_stage.setText("Done")
        else:
            self.lbl_stage.setText(f"Failed (exit {code})")
        self.refresh_status()

    def stop_process(self) -> None:
        if self.proc and self.proc.state() != QProcess.ProcessState.NotRunning:
            self.append_log("Stopping running task...")
            self.proc.terminate()
            if not self.proc.waitForFinished(3000):
                self.proc.kill()

    def _installer_args(self, mode: str | None = None) -> list[str]:
        args = [
            str(INSTALLER_SH),
            "--gpu", self.cmb_gpu.currentData(),
            "--profile", self.cmb_profile.currentData(),
        ]
        if mode:
            args.append(mode)
        if self.chk_dry_run.isChecked():
            args.append("--dry-run")
        if self.chk_no_launch.isChecked():
            args.append("--no-launch")
        return args

    def action_install_deps(self) -> None:
        rc, out = run_quick(
            ["bash", str(INSTALLER_SH), "--dry-run", "--gpu", self.cmb_gpu.currentData(), "--profile", self.cmb_profile.currentData()],
            timeout=20,
        )
        self.append_log("\n=== Dependency & Driver Check ===\n" + out)
        if rc == 0:
            QMessageBox.information(self, "All Ready", "All required packages and GPU drivers are already installed.")
            return
        if not shutil.which("pkexec"):
            QMessageBox.warning(self, "pkexec Missing", "pkexec is not available. Run the command shown in the console in a terminal.")
            return
        for line in out.splitlines():
            s = line.strip()
            if s == "sudo chwd -a":
                self.run_command_async("pkexec", ["chwd", "-a"])
                return
            if s.startswith("sudo pacman -S --needed "):
                pkgs = s.split()[4:]
                self.run_command_async("pkexec", ["pacman", "-S", "--needed", "--noconfirm", *pkgs])
                return
        QMessageBox.warning(self, "Preflight Check Failed", out)

    def action_install(self) -> None:
        self.run_command_async("bash", self._installer_args())

    def action_repair(self) -> None:
        self.run_command_async("bash", self._installer_args("--repair"))

    def action_repair_no_launch(self) -> None:
        args = [
            str(INSTALLER_SH), "--repair", "--no-launch",
            "--gpu", self.cmb_gpu.currentData(),
            "--profile", self.cmb_profile.currentData(),
        ]
        self.run_command_async("bash", args)

    def action_uninstall(self) -> None:
        rc, preview = run_quick(["bash", str(INSTALLER_SH), "--uninstall", "--dry-run"], timeout=15)
        self.append_log(preview)
        if rc != 0:
            QMessageBox.warning(self, "Uninstall Blocked", preview)
            return
        if self.chk_dry_run.isChecked():
            return
        reply = QMessageBox.question(
            self,
            "Confirm Uninstall",
            f"Remove the following manifest-tracked Fusion 360 files?\n\n{preview}",
            QMessageBox.StandardButton.Yes | QMessageBox.StandardButton.No,
            QMessageBox.StandardButton.No,
        )
        if reply == QMessageBox.StandardButton.Yes:
            self.run_command_async("bash", [str(INSTALLER_SH), "--uninstall"], stdin_text="y\n")

    def action_launch(self) -> None:
        if not LAUNCHER.exists():
            QMessageBox.warning(self, "Not Installed", f"Launcher not found at {LAUNCHER}")
            return
        self.run_command_async("bash", [str(LAUNCHER)])

    def action_check_updates(self) -> None:
        self.append_log("\n>>> Checking Fusion & Wine patch status...")
        rc, out = run_quick(
            ["curl", "-fsSL", "--connect-timeout", "10",
             "https://codeberg.org/cryinkfly/Autodesk-Fusion-360-on-Linux/raw/branch/main/files/setup/data/build-versions.txt"],
            timeout=15,
        )
        lines = out.splitlines() if rc == 0 else []
        online = lines[0] if len(lines) >= 1 else "unavailable"
        insider = lines[1] if len(lines) >= 2 else "unavailable"

        local_ver = "not installed"
        if WINE_PFX.exists():
            vfiles = list(WINE_PFX.glob("**/fusion_version.txt"))
            if vfiles:
                local_ver = max(vfiles, key=lambda p: p.stat().st_mtime).read_text(errors="replace").strip()
            else:
                applog = find_newest_applog()
                if applog:
                    m = re.search(r"fusion360BuildNumber[\"':=\s]+([0-9.]+)", applog.read_text(errors="replace"))
                    if m:
                        local_ver = m.group(1)

        msg = f"Local Fusion build: {local_ver}\nUpstream build-versions.txt: {online} (insider: {insider})\nPatched Wine: {self.lbl_wine.text()}"
        self.lbl_update_status.setText(msg)
        self.append_log(msg)

    def action_check_procs(self) -> None:
        _, out = run_quick(["ps", "-eo", "pid,args"])
        qt = [l.strip() for l in out.splitlines() if "QtWebEngineProcess.exe" in l]
        no_sb = sum(1 for l in qt if "--no-sandbox" in l)
        fus = [l.strip() for l in out.splitlines() if "Fusion360.exe" in l]
        ws = [l.strip() for l in out.splitlines() if "wineserver" in l]
        self.append_log(
            f"\n=== Process Check ===\n"
            f"Fusion360.exe: {len(fus)}\n"
            f"QtWebEngineProcess.exe: {len(qt)} (with --no-sandbox: {no_sb}/{len(qt)})\n"
            f"wineserver: {len(ws)}"
        )

    def action_kill_wineserver(self) -> None:
        ws = WINE_BUILD_DIR / "bin" / "wineserver"
        if not ws.exists():
            QMessageBox.warning(self, "Missing wineserver", f"Patched wineserver not found at {ws}")
            return
        env = os.environ.copy()
        env["WINEPREFIX"] = str(WINE_PFX)
        p = subprocess.run([str(ws), "-k"], env=env, capture_output=True, text=True, timeout=15)
        self.append_log(f"Stopped Fusion wineserver (scoped to {WINE_PFX}): rc={p.returncode}")

    def action_analyze_applog(self) -> None:
        applog = find_newest_applog()
        if not applog:
            self.append_log("No Fusion AppLog found.")
            return
        text = applog.read_text(errors="replace")
        adapter_m = re.search(r"Graphics Adapter [0-9]* - ([^\r\n]+)", text)
        adapter = adapter_m.group(1) if adapter_m else "unknown"
        lines = [f"\n=== Latest AppLog: {applog.name} ===", f"Graphics Adapter: {adapter}"]
        for name, pat in STAGE_PATTERNS.items():
            lines.append(f"  {name:<26}: {'YES' if pat.search(text) else 'no'}")
        self.append_log("\n".join(lines))

    def action_export_diag(self) -> None:
        out_path = HOME / "fusion-diagnostic-report.txt"
        applog = find_newest_applog()
        stages_txt = "No AppLog found."
        if applog:
            text = applog.read_text(errors="replace")
            adapter_m = re.search(r"Graphics Adapter [0-9]* - ([^\r\n]+)", text)
            adapter = adapter_m.group(1) if adapter_m else "unknown"
            st = [f"AppLog: {applog.name}", f"Graphics Adapter: {adapter}"]
            for name, pat in STAGE_PATTERNS.items():
                st.append(f"  {name}: {'YES' if pat.search(text) else 'no'}")
            stages_txt = "\n".join(st)
        report = (
            f"Fusion 360 Diagnostic Report ({time.strftime('%Y-%m-%d %H:%M:%S')})\n"
            f"Session/Distro: {self.lbl_env.text()}\n"
            f"GPUs: {self.lbl_gpu.text()}\n"
            f"Install: {self.lbl_install.text()}\n"
            f"Patched Wine: {self.lbl_wine.text()}\n"
            f"Disk: {self.lbl_disk.text()}\n\n"
            f"{stages_txt}\n"
        )
        out_path.write_text(report)
        self.append_log(f"Exported sanitized diagnostic report to {out_path}")

    def action_debug_launch(self) -> None:
        if not WINE_PFX.exists():
            QMessageBox.warning(self, "Not Installed", f"Prefix not found at {WINE_PFX}")
            return
        exes = list(WINE_PFX.glob("drive_c/Program Files/Autodesk/webdeploy/production/*/Fusion360.exe"))
        if not exes:
            QMessageBox.warning(self, "Not Installed", "Fusion360.exe not found in prefix.")
            return
        fusion_exe = str(max(exes, key=lambda p: p.stat().st_mtime))
        wine_bin = str(WINE_BUILD_DIR / "bin" / "wine")
        ws_bin = str(WINE_BUILD_DIR / "bin" / "wineserver")
        extra_env = {
            "WAYLAND_DISPLAY": "",
            "DXVK_LOG_LEVEL": "none",
            "QTWEBENGINE_DISABLE_SANDBOX": "1",
            "WINEPREFIX": str(WINE_PFX),
            "WINESERVER": ws_bin,
            "WINEDEBUG": self.cmb_winedebug.currentData(),
        }
        if self.chk_bwrap_no_ntsync.isChecked():
            if not shutil.which("bwrap"):
                QMessageBox.warning(self, "Missing bwrap", "bubblewrap (bwrap) is not installed.")
                return
            self.run_command_async(
                "bwrap",
                ["--dev-bind", "/", "/", "--bind", "/etc/shadow", "/dev/ntsync", wine_bin, fusion_exe],
                extra_env=extra_env,
            )
        else:
            self.run_command_async(wine_bin, [fusion_exe], extra_env=extra_env)

    def _open_path(self, path: Path) -> None:
        if path.exists():
            subprocess.Popen(["xdg-open", str(path)])
        else:
            QMessageBox.information(self, "Not Found", f"Directory does not exist yet:\n{path}")

    def _open_applogs_dir(self) -> None:
        applog = find_newest_applog()
        if applog:
            self._open_path(applog.parent)
        else:
            QMessageBox.information(self, "Not Found", "No Fusion AppLogs found yet.")


def main() -> None:
    if os.geteuid() == 0:
        sys.exit("Do not run this GUI installer as root.")
    app = QApplication(sys.argv)
    win = FusionInstallerWindow()
    win.show()
    sys.exit(app.exec())


if __name__ == "__main__":
    main()
