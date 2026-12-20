# Fusion 360 on CachyOS + KDE Plasma Wayland

Installer for Autodesk Fusion 360 built on top of the pinned upstream
`cryinkfly/Autodesk-Fusion-360-on-Linux` script, using a separate patched
Wine 11.23 build in `~/fusion-wine-build` so your system Wine installation stays untouched.

## Requirements

- **CachyOS only**, KDE Plasma 6 on Wayland with XWayland (`WAYLAND_DISPLAY` or
  `XDG_SESSION_TYPE=wayland`, and `DISPLAY` set). Other distros/desktops are
  refused by preflight.
- GPU selection with `--gpu auto|nvidia|igpu` (default `auto`):
  - `nvidia`: requires a detected Nvidia GPU, loaded Nvidia driver
    (`/proc/driver/nvidia/version`), `nvidia_drm.modeset=1` and 32-bit
    `lib32-nvidia-utils` (`/usr/lib32/libGLX_nvidia.so.0`). On a hybrid
    Nvidia + Intel/AMD system the launcher gets the PRIME offload environment
    (`__NV_PRIME_RENDER_OFFLOAD=1`, `__GLX_VENDOR_LIBRARY_NAME=nvidia`,
    `__VK_LAYER_NV_optimus=NVIDIA_only`).
  - `igpu`: Intel/AMD GPU; skips Nvidia checks. On a hybrid Nvidia system DXVK
    is filtered to the integrated vendor (`DXVK_FILTER_DEVICE_NAME`).
  - `auto`: Nvidia if detected, otherwise integrated Intel/AMD.
- System `wine` >= 11.1 (tested with 11.23). It is only used as a version check;
  Fusion runs on the patched build in `~/fusion-wine-build`.
- At least 20 GiB free in `$HOME` (Fusion prefix ~13 GiB, Wine source+build
  ~4 GiB).
- Packages checked by preflight:

  ```bash
  sudo pacman -S --needed base-devel pkgconf flex bison mingw-w64-gcc \
    curl lsb-release mesa-utils polkit p7zip cabextract samba systemd bc \
    xorg-xrandr mokutil xdg-utils desktop-file-utils qt5-tools wine \
    libx11 libxcomposite libxfixes libxrandr libxrender libxext libxi \
    libxcursor libxinerama libxxf86vm libxkbcommon freetype2 gnutls \
    alsa-lib libpulse libxml2 libxslt dbus wayland vulkan-headers
  ```

  If commands or pkg-config modules are missing, preflight prints **one**
  `sudo pacman -S --needed ...` line. It only runs that command with explicit
  `--install-deps` after a `[y/N]` confirmation; it never invokes `sudo`
  otherwise.

### Tested hardware matrix

| Hardware / path | Status | What was actually run |
| --- | --- | --- |
| Nvidia GTX 1660 Ti (desktop, CachyOS, KDE Wayland/XWayland, driver 620.85.02) | **Tested with this installer** | Patched Wine 11.23 + XWayland + DXVK; File menu/dialogs/palettes, sketch, extrude, orbit, save, open, export STL, clean exit with zero leftover processes. Home tab and Data Panel populate after `QTWEBENGINE_DISABLE_SANDBOX=1`. See the known intermittent startup hang below. |
| Intel Haswell HD 4400 (laptop) | **Untested by this installer** | Previously reported working on plain Arch + Wine-Staging 11.23 with WineD3D/OpenGL and `QTWEBENGINE_DISABLE_SANDBOX=1` (see `--profile intel-opengl`). |
| Nvidia RTX 3050 hybrid (PRIME offload) | **Untested** | Installer warns that hybrid/RTX 3050 is unverified; both GPUs must be tested on that machine before claiming support. |
| Other Nvidia models | **Untested** | Installer warns and continues when the model is not a GTX 1660 Ti. |
| Other Intel/AMD GPUs | **Untested** | Installer prints an untested warning and continues. |

Run the installer as your normal user, **never as root**, from a KDE Wayland
terminal.

## Usage

### Command line

```bash
bash fusion-install.sh                       # install + launch (first run: sign in, then close)
bash fusion-install.sh --gpu nvidia          # force Nvidia / PRIME offload path
bash fusion-install.sh --gpu igpu            # force Intel/AMD integrated path
bash fusion-install.sh --dry-run             # preflight + print plan, change nothing
bash fusion-install.sh --install-deps        # preflight; offer to install missing packages
bash fusion-install.sh --repair              # keep prefix, rebuild patched Wine if needed, re-apply fixes
bash fusion-install.sh --uninstall           # stop Fusion's wineserver and remove manifest-tracked files
bash fusion-install.sh --no-launch           # install/repair without starting Fusion
```

### Graphical installer (KDE / PyQt6)

```bash
python3 fusion-installer-gui.py
```

Provides three tabs wrapping `fusion-install.sh`: **Install & Settings** (GPU mode, dry-run, no-launch, install/repair/uninstall/launch), **Updater** (local vs upstream build check and patched-Wine/config repair), and **Debugging & Diagnostics** (process/`--no-sandbox` check, scoped `wineserver -k`, redacted AppLog stage analyzer, diagnostic report export, and debug launch options).

- Re-running `fusion-install.sh` on an existing complete installation keeps the
  prefix and re-applies configuration fixes (including GPU mode changes via
  `--repair --gpu ...`).
- A partial/incomplete prefix without `Fusion360.exe` is moved to
  `~/.autodesk_fusion/wineprefixes/default.backup-YYYYmmdd-HHMMSS`; the patched
  upstream installer does the same instead of `rm -rf`.
- After installation, launch **Autodesk Fusion** from the KDE application menu.
  The first launch shows the Autodesk sign-in flow; enable the `adskidmgr`
  browser handler if the browser asks. Login persists across relaunches.
- When installing/repairing with launch enabled, the installer reads Fusion's
  newest AppLog after Fusion exits and logs the actual adapter Fusion used
  (`Graphics Adapter ... Name: ...`), appending to
  `${XDG_CACHE_HOME:-~/.cache}/fusion-install/logs/fusion-gpu.log`.
- `--uninstall` requires `~/.autodesk_fusion/.fusion-install-manifest`, prints
  the tracked paths, asks for `[y/N]` confirmation, removes only manifest
  tracked files (keeping `default.backup-*` prefixes and untracked
  `x-wine-extension-*.xml`), and removes the `adskidmgr` association.

## Pinned inputs

| Input | Pin |
| --- | --- |
| Upstream installer (`autodesk_fusion_installer_x86-64.sh`) | sha256 `1023902381ffc908fda99bb2119f3885cb869e5499f2ae0919afc2c8ed28991b` |
| Wine source `wine-11.23.tar.xz` | sha256 `b3eeee8837383b3eefb65e5b95851a2568d1dc54702cb100207dd0082b1a227f` |

The upstream installer downloads helper files (launcher, winetricks, DXVK,
WebView2 runtime, Fusion client installer, ...) from upstream `main` at install
time; those helpers are not individually hashed. The upstream installer and the
Wine source tarball are pinned above; the Wine patch is a local file in this
repository.

## What is patched and why

### 1. `wine-managed-popups.patch` (Wine 11.23, `dlls/winex11.drv/window.c`)

Fusion's owned captionless popup windows (File menu, dropdowns, dialog frames,
Browser/Comments palettes) were created as X11 override-redirect windows because
Wine's `is_window_managed()` returns FALSE for unactivated captionless
`WS_POPUP` windows. KWin stacked them above all managed windows, they
stole/blocked clicks, Save/Hide behaved erratically, and panels floated over
other applications. The patch makes owned captionless popups managed from
creation:

```c
if ((style & (WS_CAPTION|WS_POPUP)) == WS_POPUP && NtUserGetWindowRelative( hwnd, GW_OWNER )) return TRUE;
```

Result: File menu, dropdowns, Save/Open dialogs, sketch/extrude/orbit and
minimising/covering Fusion work normally; Browser/Comments palettes are normal
managed windows.

Rejected alternatives (evidence in `NOTES.md`): `Managed=N` (all Fusion windows
become override-redirect and fragmented), Wine's native Wayland driver
(`DISPLAY` unset -> black viewport), upstream GNOME `wine-captionless-popups`
(opposite direction), non-existent blog env vars, `GDK_BACKEND=x11`.

The patched Wine is built from the pinned Wine 11.23 source tarball with
`wine-managed-popups.patch` and `./configure --enable-archs=i386,x86_64
--disable-tests` (first x86_64-only build failed loading `syswow64\ntdll.dll`,
`c0000135`). `~/fusion-wine-build/.fusion-patch-sha256` records the patch hash;
a missing or mismatched marker triggers a rebuild. System Wine stays untouched.

### 2. `upstream-installer.patch` (pinned upstream script)

- `create_data_structure`: moves an existing prefix to a timestamped backup
  instead of `rm -rf "$WINE_PFX"`.
- `download_files`: refuses third-party prebuilt
  `fusion-wine-build.tar.gz` and points to `fusion-install.sh` instead.
- `run_wine_autodesk_fusion`: honours `FUSION_SKIP_LAUNCH=1` so configuration
  fixes run before Fusion starts.
- `install_required_packages`: refuses to run `sudo` and exits clearly.
- Removes the `xdg-open https://cryinkfly.com/contributors/` side effect.

### 3. Post-install fixes in `fusion-install.sh`

- **QtWebEngine sandbox (real Home/Data Panel fix):** launcher sets
  `QTWEBENGINE_DISABLE_SANDBOX=1`, so every `QtWebEngineProcess.exe` renderer
  gets `--no-sandbox`. Without it, Wine 11.23's restricted alternate desktop
  handling leaves QtWebEngine renderers stalled (`ACCESS_DENIED` on the
  desktop), and Fusion's Home tab / Data Panel stay blank. QtWebEngine renders
  Home and Data Panel; WebView2 (`msedgewebview2.exe`) is used by Autodesk
  Identity Manager sign-in, not by Home. The earlier WebView2/DirectComposition
  theory for Home was wrong and is dropped; handoff 6 identified and proved the
  QtWebEngine sandbox cause, and it was re-verified on the live machine.
- **X11/XWayland:** launcher runs Wine with `env -u WAYLAND_DISPLAY` (Wine's
  native Wayland driver produced a black viewport). Upstream's launcher already
  runs scoped `WINEPREFIX=... wineserver -k` after Fusion exits.
- **GPU selection:** `fusion-install.sh` writes
  `~/.autodesk_fusion/bin/fusion-gpu.env` (PRIME offload for hybrid Nvidia,
  `DXVK_FILTER_DEVICE_NAME` for hybrid igpu, or comment-only for plain Nvidia)
  and makes the launcher source it.
- **Registry:** `HKCU\Software\Wine\X11 Driver` -> `Managed=Y`, `Decorated=Y`;
  removes the experimental `AppDefaults\msedgewebview2.exe` override if present.
- `~/.autodesk_fusion/logs/wineprefixes.log`: selects `Wine-fix` so the launcher
  uses `~/fusion-wine-build/bin/wine`.
- **Desktop entries:** `Autodesk Fusion.desktop` gets
  `Exec=~/.autodesk_fusion/bin/autodesk_fusion_launcher.sh`,
  `Path=~/.autodesk_fusion/bin`, `StartupWMClass=fusion360.exe`;
  `adskidmgr-opener.desktop` (`x-scheme-handler/adskidmgr`) invokes
  `AdskIdentityManager.exe` with patched Wine and X11, then re-registers
  `xdg-mime default`.
- The installer never reads/logs credentials or `adskidmgr:` URLs and never
  copies prefixes between machines.

### Files created/modified outside `~/.autodesk_fusion`

- `~/fusion-wine-source` (Wine 11.23 source + popup patch)
- `~/fusion-wine-build` (patched Wine install prefix)
- `${XDG_CACHE_HOME:-~/.cache}/fusion-install` (downloads, build logs, GPU log)
- `~/.local/share/applications/wine/Programs/Autodesk/...` (desktop entries)
- `~/.local/share/mime/packages/x-wine-extension-*.xml` and MIME/desktop caches
- `~/.config/mimeapps.list` (`adskidmgr` handler)

## Test summary (one variable at a time)

| Test | Variable | Result |
| --- | --- | --- |
| 1 | `WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS="--no-sandbox --disable-gpu"` | inherited, WebView2 args ignored; Home blank (later explained by QtWebEngine, not WebView2) |
| 2 | Baseline vanilla relaunch | login persists; Home/Data Panel blank; no sandbox fix yet |
| 3 | Wine X11 `Managed=N` | Save works but all Fusion windows override-redirect/fragmented; rejected |
| 4 | Native Wayland driver (`DISPLAY` unset) | black viewport; rejected |
| 5 | Patched Wine 11.23 (`wine-managed-popups.patch`) | menus, dialogs, palettes, sketch, extrude, orbit, minimise/cover work |
| 6 | WebView2 Edge args / `Version=win7` / Warp / Wine-Staging experiments | failed to fix Home; reverted; not the cause |
| 7 | Final launcher (patched Wine, XWayland, `Wine-fix`) | sketch, extrude, orbit, save, open, export STL passed; Home/Data Panel still blank |
| 8 | `QTWEBENGINE_DISABLE_SANDBOX=1` on final launcher | all `QtWebEngineProcess.exe` renderers get `--no-sandbox`; Home tab and Data Panel populated; folded into launcher/installer (2026-12-19) |

## Known issues

- **Intermittent startup hang (~10–20% of launches).** Observed when the
  Fusion UI thread stalls right after `[ADP] PanelCreateAssistant` /
  team-switcher `loadUrl()`, before the HomeTab and team-switcher renderers are
  created; `[Hang Detection] Hang detected` fires at +30s/+90s. An interleaved
  N=10 A/B test on a copied prefix (`build-ntsync-on`: 8/10 OK, 2/10 HANG;
  `build-ntsync-off`: 9/10 OK, 1/10 HANG; identical ~49–52s startup time, 20/20
  with `6/6` `--no-sandbox`) showed that disabling `ntsync` does **not**
  eliminate the hang, so no ntsync patch is included in the installer. If it
  happens, close Fusion (`wineserver -k` is done by the launcher after exit)
  and relaunch.
- **Black artifact while resizing.** Resizing the Fusion window can briefly
  show a black artifact (reported by user); modelling/saving unaffected.
- **Wine build time/disk.** First install compiles Wine 11.23 (several minutes,
  ~4 GiB for source+build). `--repair` reuses the build when the patch marker
  matches.
- **Upstream helpers are fetched from `main`.** Only the upstream script and
  Wine source tarball are checksum-pinned; upstream helper downloads are not.
- **Logout/login survival not tested.** Login persists across Fusion
  relaunches, but a full KDE logout/login was not exercised.
- **Fresh-install via GUI + sign-in + large assembly verified on GTX 1660 Ti (2026-12-20).**
  Cold-start install from the release archive took ~35 minutes (`FusionClientInstaller.exe`
  succeeded on attempt 1/3), sign-in worked, and the large robot assembly loaded cleanly.
- **RTX 3050 hybrid, PRIME offload, `--gpu igpu` (Intel & AMD/Radeon), and
  `--profile intel-opengl` are untested on physical hardware by this installer.**
  Handoff 6 separately reports the Intel Haswell HD 4400 laptop on plain Arch
  (note: `fusion-install.sh` currently refuses non-CachyOS by default).

## Verification performed

- `bash -n fusion-install.sh` and `shellcheck fusion-install.sh` (ShellCheck 0.12.0) pass with no warnings.
- `python3 -m py_compile fusion-installer-gui.py` and offscreen PyQt6 smoke test pass.
- Live GTX 1660 Ti: `--dry-run`, `--gpu nvidia`, `--gpu igpu` refusal, `--repair --no-launch` (`fusion-gpu.env`, `.fusion-install-manifest`, `wine-Programs-Autodesk-1-adskidmgr-opener.desktop`, zero leftover processes), `--uninstall --dry-run`, and non-KDE / non-Wayland refusal gates all passed.
- `--uninstall` (including `--dry-run`, `n` abort, `y` removal, backup/untracked preservation, missing-manifest guard) was tested in isolated temporary `HOME`s; see `NOTES.md`.
- Interleaved N=10 A/B test (`ntsync-on` vs `ntsync-off`) + `bwrap` `/dev/ntsync` denial check completed on a copied prefix; see `NOTES.md`.
- Fresh isolated-HOME install (`~/fusion-fresh-test`): compiled Wine 11.23, ran `wineboot`, `winetricks`, WebView2, and DXVK; upstream's `FusionClientInstaller.exe --quiet` unpacked 9.6G into `webdeploy` without finishing `Fusion360.exe` deployment in pass 1+2. Cleaned up afterward.

## Files in this project

- `fusion-install.sh` - CLI installer/repair/uninstall wrapper.
- `fusion-installer-gui.py` - KDE/PyQt6 GUI installer, updater, and diagnostics wrapper.
- `wine-managed-popups.patch` - Wine 11.23 popup-management patch.
- `upstream-installer.patch` - patch applied to the pinned upstream installer.
