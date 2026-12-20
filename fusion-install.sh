#!/usr/bin/env bash
# Fusion 360 installer for CachyOS + KDE Wayland.
# Wraps a pinned upstream installer and a Fusion-only patched Wine 11.23.
set -Eeuo pipefail

# Ensure a UTF-8 locale so Wine can extract UTF-8 filenames in Fusion's installer (e.g. ngspice/examples/utf-8/стекло).
case "${LC_ALL:-${LANG:-}}" in
    *[Uu][Tt][Ff]-8*|*[Uu][Tt][Ff]8*) ;;
    *) export LANG="C.UTF-8" ;;
esac

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
INSTALL_DIR="$HOME/.autodesk_fusion"
WINE_PFX="$INSTALL_DIR/wineprefixes/default"
LAUNCHER="$INSTALL_DIR/bin/autodesk_fusion_launcher.sh"
WINE_SOURCE_DIR="$HOME/fusion-wine-source"
WINE_BUILD_DIR="$HOME/fusion-wine-build"
WORK_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/fusion-install"
APPS_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/applications"
AUTODESK_APPS_DIR="$APPS_DIR/wine/Programs/Autodesk"
MIME_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/mime"
MIMEAPPS="${XDG_CONFIG_HOME:-$HOME/.config}/mimeapps.list"
MANIFEST="$INSTALL_DIR/.fusion-install-manifest"

PATCH_FILE="$SCRIPT_DIR/wine-managed-popups.patch"
UPSTREAM_PATCH="$SCRIPT_DIR/upstream-installer.patch"
UPSTREAM_URL="https://codeberg.org/cryinkfly/Autodesk-Fusion-360-on-Linux/raw/branch/main/files/setup/autodesk_fusion_installer_x86-64.sh"
UPSTREAM_SHA256="1023902381ffc908fda99bb2119f3885cb869e5499f2ae0919afc2c8ed28991b"
WINE_TARBALL_URL="https://dl.winehq.org/wine/source/11.x/wine-11.23.tar.xz"
WINE_TARBALL_SHA256="b3eeee8837383b3eefb65e5b95851a2568d1dc54702cb100207dd0082b1a227f"

MODE="install"
MODE_SET=0
DRY_RUN=0
NO_LAUNCH=0
INSTALL_DEPS=0
GPU_CHOICE="auto"
GPU_MODE=""
PROFILE_CHOICE="auto"
GRAPHICS_PROFILE=""
HAS_NVIDIA=0
HAS_INTEL=0
HAS_AMD=0
IGPU_VENDOR=""
IGPU_MODEL=""
NV_MODEL=""
VULKAN_SUMMARY=""

log() { printf '[fusion-install] %s\n' "$*"; }
warn() { printf '[fusion-install] WARNING: %s\n' "$*" >&2; }
die() { printf '[fusion-install] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
Usage: bash fusion-install.sh [--dry-run] [--repair] [--uninstall] [--no-launch] [--gpu auto|nvidia|igpu] [--profile auto|dxvk|intel-opengl]

  (default)    Install Fusion with the pinned upstream installer and patched Wine.
               If Fusion is already installed, keep the prefix and apply fixes.
  --repair     Rebuild patched Wine if missing/broken and re-apply registry,
               launcher and desktop fixes to an existing Fusion install.
  --uninstall  Stop Fusion's Wine prefix and remove only files this project created.
  --no-launch  Do not start Fusion when the install/repair finishes.
  --gpu MODE   auto (Nvidia if present, otherwise Intel/AMD iGPU), nvidia, or igpu.
  --profile P  auto (DXVK if selected GPU supports Vulkan >= 1.3, else intel-opengl),
               dxvk, or intel-opengl (WineD3D/OpenGL + GLES Chromium, handoff 6).
  --install-deps
               Print the single pacman line for missing packages and, after
               confirmation, install them with sudo. Never runs sudo otherwise.
  --dry-run    Run preflight checks and print what would be done without changing anything.
  -h, --help   Show this help.

Supported target: CachyOS, KDE Plasma 6 Wayland + XWayland.
EOF
}

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --dry-run) DRY_RUN=1 ;;
            --no-launch) NO_LAUNCH=1 ;;
            --install-deps) INSTALL_DEPS=1 ;;
            --gpu)
                shift
                [[ $# -gt 0 ]] || die "--gpu requires auto, nvidia, or igpu"
                GPU_CHOICE="$1" ;;
            --gpu=*) GPU_CHOICE="${1#--gpu=}" ;;
            --profile|--graphics)
                shift
                [[ $# -gt 0 ]] || die "--profile requires auto, dxvk, or intel-opengl"
                PROFILE_CHOICE="$1" ;;
            --profile=*|--graphics=*) PROFILE_CHOICE="${1#*=}" ;;
            --repair)
                (( MODE_SET == 0 )) || die "Choose only one of --repair and --uninstall"
                MODE="repair"; MODE_SET=1 ;;
            --uninstall)
                (( MODE_SET == 0 )) || die "Choose only one of --repair and --uninstall"
                MODE="uninstall"; MODE_SET=1 ;;
            -h|--help) usage; exit 0 ;;
            *) usage >&2; die "Unknown option: $1" ;;
        esac
        shift
    done
    case "$GPU_CHOICE" in
        auto|nvidia|igpu) ;;
        *) die "Invalid --gpu value: $GPU_CHOICE (use auto, nvidia, or igpu)" ;;
    esac
    case "$PROFILE_CHOICE" in
        auto|dxvk|intel-opengl) ;;
        *) die "Invalid --profile value: $PROFILE_CHOICE (use auto, dxvk, or intel-opengl)" ;;
    esac
}

check_basic() {
    [[ ${EUID:-$(id -u)} -ne 0 ]] || die "Do not run this installer as root."
    command -v sha256sum >/dev/null 2>&1 || die "Missing required command: sha256sum (coreutils)"
    command -v patch >/dev/null 2>&1 || die "Missing required command: patch (patch)"
    command -v curl >/dev/null 2>&1 || die "Missing required command: curl (curl)"
    [[ -f "$PATCH_FILE" ]] || die "Missing $PATCH_FILE"
    [[ -f "$UPSTREAM_PATCH" ]] || die "Missing $UPSTREAM_PATCH"
}

detect_gpus() {
    HAS_NVIDIA=0
    HAS_INTEL=0
    HAS_AMD=0
    IGPU_VENDOR=""
    NV_MODEL=""
    local line dev cls ven
    if command -v lspci >/dev/null 2>&1; then
        while IFS= read -r line; do
            case "$line" in
                *10de:*)
                    HAS_NVIDIA=1
                    [[ -n "$NV_MODEL" ]] || NV_MODEL="$(printf '%s\n' "$line" | sed -E 's/^.*NVIDIA Corporation //; s/ \[10de:[0-9a-f]+\].*$//')" ;;
                *8086:*)
                    HAS_INTEL=1
                    [[ -n "$IGPU_VENDOR" ]] || IGPU_VENDOR="Intel"
                    [[ -n "$IGPU_MODEL" ]] || IGPU_MODEL="$(printf '%s\n' "$line" | sed -E 's/^.*Intel Corporation //; s/ \[8086:[0-9a-f]+\].*$//')" ;;
                *1002:*)
                    HAS_AMD=1
                    [[ -n "$IGPU_VENDOR" ]] || IGPU_VENDOR="AMD"
                    [[ -n "$IGPU_MODEL" ]] || IGPU_MODEL="$(printf '%s\n' "$line" | sed -E 's/^.*Advanced Micro Devices, Inc\. \[AMD\/ATI\] //; s/ \[1002:[0-9a-f]+\].*$//')" ;;
            esac
        done < <(lspci -nn 2>/dev/null | grep -E '(VGA compatible|3D|Display) controller' || true)
    else
        for dev in /sys/bus/pci/devices/*; do
            [[ -r "$dev/class" && -r "$dev/vendor" ]] || continue
            cls="$(cat "$dev/class" 2>/dev/null || true)"
            case "$cls" in 0x03*) ;; *) continue ;; esac
            ven="$(cat "$dev/vendor" 2>/dev/null || true)"
            case "$ven" in
                0x10de) HAS_NVIDIA=1 ;;
                0x8086) HAS_INTEL=1; [[ -n "$IGPU_VENDOR" ]] || IGPU_VENDOR="Intel" ;;
                0x1002) HAS_AMD=1; [[ -n "$IGPU_VENDOR" ]] || IGPU_VENDOR="AMD" ;;
            esac
        done
    fi
}

choose_gpu_mode() {
    detect_gpus
    case "$GPU_CHOICE" in
        auto)
            if (( HAS_NVIDIA )); then
                GPU_MODE="nvidia"
            elif (( HAS_INTEL || HAS_AMD )); then
                GPU_MODE="igpu"
            else
                die "No supported GPU detected (need Nvidia, Intel, or AMD graphics)."
            fi ;;
        nvidia)
            (( HAS_NVIDIA )) || die "--gpu nvidia requested, but no Nvidia GPU was detected."
            GPU_MODE="nvidia" ;;
        igpu)
            (( HAS_INTEL || HAS_AMD )) || die "--gpu igpu requested, but no Intel or AMD GPU was detected."
            GPU_MODE="igpu" ;;
    esac
}

choose_graphics_profile() {
    if [[ "$PROFILE_CHOICE" != "auto" ]]; then
        GRAPHICS_PROFILE="$PROFILE_CHOICE"
        VULKAN_SUMMARY="explicitly selected via --profile $PROFILE_CHOICE"
        return 0
    fi
    if ! command -v vulkaninfo >/dev/null 2>&1; then
        if [[ "$GPU_MODE" == "nvidia" ]]; then
            GRAPHICS_PROFILE="dxvk"
            VULKAN_SUMMARY="vulkaninfo unavailable; defaulting to dxvk for Nvidia"
        else
            GRAPHICS_PROFILE="intel-opengl"
            VULKAN_SUMMARY="vulkaninfo unavailable; defaulting to intel-opengl for iGPU"
        fi
        return 0
    fi
    local vk_out vendor_re best_ver="" best_name="" cur_ver="" cur_name="" line major minor
    vk_out="$(vulkaninfo --summary 2>/dev/null || true)"
    if [[ "$GPU_MODE" == "nvidia" ]]; then
        vendor_re="NVIDIA"
    else
        vendor_re="Intel|AMD|Radeon"
    fi
    while IFS= read -r line; do
        if [[ "$line" =~ apiVersion[[:space:]]*=[[:space:]]*([0-9]+)\.([0-9]+) ]]; then
            cur_ver="${BASH_REMATCH[1]}.${BASH_REMATCH[2]}"
        elif [[ "$line" =~ deviceName[[:space:]]*=[[:space:]]*(.+)$ ]]; then
            cur_name="${BASH_REMATCH[1]}"
            if [[ "$cur_name" =~ $vendor_re ]] && [[ ! "$cur_name" =~ llvmpipe|lavapipe ]]; then
                best_ver="$cur_ver"
                best_name="$cur_name"
                break
            fi
        fi
    done <<< "$vk_out"
    if [[ "$best_ver" =~ ^([0-9]+)\.([0-9]+)$ ]]; then
        major="${BASH_REMATCH[1]}"
        minor="${BASH_REMATCH[2]}"
        if (( major > 1 || (major == 1 && minor >= 3) )); then
            GRAPHICS_PROFILE="dxvk"
            VULKAN_SUMMARY="Vulkan $best_ver on '$best_name' (>= 1.3 -> DXVK capable)"
            return 0
        fi
        GRAPHICS_PROFILE="intel-opengl"
        VULKAN_SUMMARY="Vulkan $best_ver on '$best_name' (< 1.3 -> WineD3D/OpenGL fallback)"
        return 0
    fi
    GRAPHICS_PROFILE="intel-opengl"
    VULKAN_SUMMARY="no hardware Vulkan >= 1.3 device matched for $GPU_MODE -> WineD3D/OpenGL fallback"
}

pkg_for_cmd() {
    case "$1" in
        curl) printf '%s\n' curl ;;
        lsb_release) printf '%s\n' lsb-release ;;
        glxinfo) printf '%s\n' mesa-utils ;;
        pkexec) printf '%s\n' polkit ;;
        wget) printf '%s\n' wget ;;
        awk) printf '%s\n' gawk ;;
        7z) printf '%s\n' p7zip ;;
        cabextract) printf '%s\n' cabextract ;;
        wbinfo) printf '%s\n' samba ;;
        systemctl) printf '%s\n' systemd ;;
        bc) printf '%s\n' bc ;;
        xrandr) printf '%s\n' xorg-xrandr ;;
        mokutil) printf '%s\n' mokutil ;;
        xdg-open|xdg-mime) printf '%s\n' xdg-utils ;;
        update-desktop-database) printf '%s\n' desktop-file-utils ;;
        qtpaths) printf '%s\n' qt5-tools ;;
        wine|wineserver) printf '%s\n' wine ;;
        make) printf '%s\n' make ;;
        gcc|g++) printf '%s\n' gcc ;;
        pkg-config) printf '%s\n' pkgconf ;;
        flex) printf '%s\n' flex ;;
        bison) printf '%s\n' bison ;;
        x86_64-w64-mingw32-gcc|i686-w64-mingw32-gcc) printf '%s\n' mingw-w64-gcc ;;
        *) printf '%s\n' "$1" ;;
    esac
}

pkg_for_pc() {
    case "$1" in
        x11) printf '%s\n' libx11 ;;
        xcomposite) printf '%s\n' libxcomposite ;;
        xfixes) printf '%s\n' libxfixes ;;
        xrandr) printf '%s\n' libxrandr ;;
        xrender) printf '%s\n' libxrender ;;
        xext) printf '%s\n' libxext ;;
        xi) printf '%s\n' libxi ;;
        xcursor) printf '%s\n' libxcursor ;;
        xinerama) printf '%s\n' libxinerama ;;
        xxf86vm) printf '%s\n' libxxf86vm ;;
        xkbcommon) printf '%s\n' libxkbcommon ;;
        freetype2) printf '%s\n' freetype2 ;;
        gnutls) printf '%s\n' gnutls ;;
        alsa) printf '%s\n' alsa-lib ;;
        libpulse) printf '%s\n' libpulse ;;
        libxml-2.0) printf '%s\n' libxml2 ;;
        libxslt) printf '%s\n' libxslt ;;
        dbus-1) printf '%s\n' dbus ;;
        wayland-client) printf '%s\n' wayland ;;
        vulkan) printf '%s\n' vulkan-headers ;;
        *) printf '%s\n' "$1" ;;
    esac
}

find_missing_deps() {
    MISSING_CMDS=()
    MISSING_PC=()
    local cmd mod
    for cmd in curl lsb_release glxinfo pkexec wget awk 7z cabextract wbinfo \
        systemctl bc xrandr mokutil xdg-open xdg-mime update-desktop-database qtpaths \
        wine wineserver make gcc g++ pkg-config flex bison \
        x86_64-w64-mingw32-gcc i686-w64-mingw32-gcc; do
        command -v "$cmd" >/dev/null 2>&1 || MISSING_CMDS+=("$cmd")
    done
    for mod in x11 xcomposite xfixes xrandr xrender xext xi xcursor xinerama xxf86vm \
        xkbcommon freetype2 gnutls alsa libpulse libxml-2.0 libxslt dbus-1 wayland-client vulkan; do
        pkg-config --exists "$mod" 2>/dev/null || MISSING_PC+=("$mod")
    done
}

check_install_env() {
    # Distro: CachyOS only
    # shellcheck disable=SC1091
    . /etc/os-release
    [[ "${ID:-}" == "cachyos" ]] || die "Unsupported distro (${PRETTY_NAME:-unknown}). This installer supports CachyOS only."

    # Session
    case "${XDG_CURRENT_DESKTOP:-}" in
        *KDE*) ;;
        *) die "KDE Plasma session required (XDG_CURRENT_DESKTOP=${XDG_CURRENT_DESKTOP:-unset})." ;;
    esac
    if [[ -z "${WAYLAND_DISPLAY:-}" && "${XDG_SESSION_TYPE:-}" != "wayland" ]]; then
        die "KDE Wayland session required (WAYLAND_DISPLAY/XDG_SESSION_TYPE not set)."
    fi
    [[ -n "${DISPLAY:-}" ]] || die "No XWayland DISPLAY found. Start Fusion from a KDE Wayland session with XWayland enabled."

    # GPU selection and driver checks
    choose_gpu_mode
    choose_graphics_profile
    log "GPU mode: $GPU_MODE (detected: Nvidia=${HAS_NVIDIA}${NV_MODEL:+ [$NV_MODEL]} Intel=${HAS_INTEL} AMD=${HAS_AMD}${IGPU_MODEL:+ [$IGPU_MODEL]})"
    log "Graphics profile: $GRAPHICS_PROFILE ($VULKAN_SUMMARY)"
    if [[ "$GPU_MODE" == "nvidia" ]]; then
        [[ -n "$NV_MODEL" && "$NV_MODEL" == *"GTX 1660 Ti"* ]] || [[ -z "$NV_MODEL" ]] || warn "Nvidia GPU '${NV_MODEL:-unknown}' is untested by this project (only GTX 1660 Ti is verified). Continuing."
        if (( HAS_INTEL || HAS_AMD )); then
            warn "Hybrid Nvidia + integrated GPU detected: using the PRIME offload path (untested; RTX 3050 hybrid is not verified)."
        fi
        if [[ ! -r /proc/driver/nvidia/version ]]; then
            warn "Nvidia driver is not loaded (/proc/driver/nvidia/version missing)."
            printf 'sudo chwd -a\n'
            if [[ "$INSTALL_DEPS" == "1" && "$DRY_RUN" == "0" ]]; then
                local nv_reply=""
                read -r -p "[fusion-install] Run sudo chwd -a to install Nvidia drivers (reboot required afterward)? [y/N] " nv_reply
                case "$nv_reply" in
                    [yY]|[yY][eE][sS])
                        if ! sudo chwd -a; then
                            die "Nvidia driver installation (chwd -a) failed."
                        fi
                        die "Nvidia drivers installed. Reboot your PC, then re-run fusion-install.sh." ;;
                    *) die "Nvidia driver not installed. Run 'sudo chwd -a' and reboot, or re-run with '--gpu igpu'." ;;
                esac
            elif [[ "$DRY_RUN" == "1" ]]; then
                die "Nvidia driver is not loaded (dry run: would run 'sudo chwd -a' and require reboot)."
            else
                die "Nvidia driver is not loaded. Run 'sudo chwd -a' and reboot, re-run with '--install-deps', or use '--gpu igpu'."
            fi
        fi
        local modeset
        modeset="$(cat /sys/module/nvidia_drm/parameters/modeset 2>/dev/null || true)"
        [[ "$modeset" == "Y" ]] || die "nvidia_drm modeset is not enabled (modeset=${modeset:-missing}). Add nvidia-drm.modeset=1 to kernel cmdline."
    else
        if (( HAS_NVIDIA )); then
            warn "Integrated GPU (${IGPU_VENDOR:-Intel/AMD}) selected on a hybrid Nvidia system: untested by this project. Continuing."
        else
            warn "Integrated GPU (${IGPU_VENDOR:-Intel/AMD}) detected (no Nvidia GPU): untested by this project. Continuing."
        fi
    fi

    # Disk space (Fusion prefix ~13 GiB, Wine build+source ~4 GiB)
    local avail_kb
    avail_kb="$(df -Pk "$HOME" | awk 'NR==2 {print $4}')"
    if [[ -z "$avail_kb" ]] || (( avail_kb < 20 * 1024 * 1024 )); then
        die "Not enough free disk space in $HOME: $(( ${avail_kb:-0} / 1024 / 1024 )) GiB available, need at least 20 GiB."
    fi

    # Commands required by upstream and by the patched Wine build
    find_missing_deps
    local -a extra_pkgs=()
    if [[ "$GPU_MODE" == "nvidia" && ! -e /usr/lib32/libGLX_nvidia.so.0 ]]; then
        warn "32-bit Nvidia GL library missing (/usr/lib32/libGLX_nvidia.so.0)."
        extra_pkgs+=(lib32-nvidia-utils)
    fi
    if (( ${#MISSING_CMDS[@]} > 0 || ${#MISSING_PC[@]} > 0 || ${#extra_pkgs[@]} > 0 )); then
        local -a pkgs=("${extra_pkgs[@]}")
        local item
        for item in "${MISSING_CMDS[@]}"; do pkgs+=("$(pkg_for_cmd "$item")"); done
        for item in "${MISSING_PC[@]}"; do pkgs+=("$(pkg_for_pc "$item")"); done
        mapfile -t pkgs < <(printf '%s\n' "${pkgs[@]}" | sort -u)
        (( ${#MISSING_CMDS[@]} == 0 )) || warn "Missing commands: ${MISSING_CMDS[*]}"
        (( ${#MISSING_PC[@]} == 0 )) || warn "Missing pkg-config modules: ${MISSING_PC[*]}"
        printf 'sudo pacman -S --needed %s\n' "${pkgs[*]}"
        if [[ "$INSTALL_DEPS" == "1" && "$DRY_RUN" == "0" ]]; then
            local reply=""
            read -r -p "[fusion-install] Run sudo pacman -S --needed ${pkgs[*]} ? [y/N] " reply
            case "$reply" in
                [yY]|[yY][eE][sS])
                    if ! sudo pacman -S --needed "${pkgs[@]}"; then
                        die "Dependency installation failed."
                    fi ;;
                *) die "Missing dependencies were not installed." ;;
            esac
            find_missing_deps
            if (( ${#MISSING_CMDS[@]} > 0 || ${#MISSING_PC[@]} > 0 )) || [[ "$GPU_MODE" == "nvidia" && ! -e /usr/lib32/libGLX_nvidia.so.0 ]]; then
                die "Dependencies still missing after pacman: ${MISSING_CMDS[*]} ${MISSING_PC[*]}"
            fi
        elif [[ "$DRY_RUN" == "1" ]]; then
            die "Missing dependencies (dry run: not installed)."
        else
            die "Missing dependencies. Re-run with --install-deps to install them (asks before sudo)."
        fi
    fi

    # System Wine must be >= 11.1 so upstream never tries to replace packages.
    local wine_ver major minor
    wine_ver="$(wine --version 2>/dev/null || true)"
    if [[ ! "$wine_ver" =~ ^wine-([0-9]+)\.([0-9]+) ]]; then
        die "Could not determine system Wine version (got '${wine_ver:-none}')."
    fi
    major="${BASH_REMATCH[1]}"
    minor="${BASH_REMATCH[2]}"
    if (( major < 11 || (major == 11 && minor < 1) )); then
        die "System Wine $wine_ver is too old; upstream requires >= 11.1 (tested with 11.23)."
    fi
    [[ "$wine_ver" == "wine-11.23" ]] || warn "System Wine is $wine_ver; patched Wine is built from pinned Wine 11.23 source."
}

fusion_installed() {
    [[ -x "$LAUNCHER" && -d "$WINE_PFX" ]] || return 1
    [[ -n "$(find "$WINE_PFX" -name Fusion360.exe -print -quit 2>/dev/null)" ]]
}

wine_build_ok() {
    local patch_sha
    patch_sha="$(sha256sum "$PATCH_FILE" | awk '{print $1}')"
    [[ -x "$WINE_BUILD_DIR/bin/wine" && -x "$WINE_BUILD_DIR/bin/wineserver" ]] || return 1
    [[ -f "$WINE_BUILD_DIR/.fusion-patch-sha256" ]] || return 1
    [[ "$(cat "$WINE_BUILD_DIR/.fusion-patch-sha256")" == "$patch_sha" ]] || return 1
    "$WINE_BUILD_DIR/bin/wine" --version >/dev/null 2>&1
}

download_verified() {
    local url="$1" dest="$2" sha="$3" tmp="${2}.part"
    log "Downloading $url"
    curl -fL --retry 3 --connect-timeout 20 -o "$tmp" "$url" || die "Download failed: $url"
    local got
    got="$(sha256sum "$tmp" | awk '{print $1}')"
    [[ "$got" == "$sha" ]] || { rm -f "$tmp"; die "sha256 mismatch for $url (got $got, expected $sha)"; }
    mv -f "$tmp" "$dest"
}

ensure_wine_source() {
    if [[ -d "$WINE_SOURCE_DIR" ]]; then
        if patch -s -p1 --dry-run -R -d "$WINE_SOURCE_DIR" < "$PATCH_FILE" >/dev/null 2>&1; then
            log "Wine source already patched: $WINE_SOURCE_DIR"
            return 0
        fi
        if patch -s -p1 --dry-run -d "$WINE_SOURCE_DIR" < "$PATCH_FILE" >/dev/null 2>&1; then
            log "Applying popup patch to existing Wine source"
            patch -s -p1 -d "$WINE_SOURCE_DIR" < "$PATCH_FILE" || die "Failed to patch $WINE_SOURCE_DIR"
            return 0
        fi
        local backup
        backup="$WINE_SOURCE_DIR.backup-$(date +%Y%m%d-%H%M%S)"
        warn "Existing $WINE_SOURCE_DIR does not match Wine 11.23 + patch; moving to $backup"
        mv "$WINE_SOURCE_DIR" "$backup"
    fi

    local tarball="$WORK_DIR/wine-11.23.tar.xz"
    download_verified "$WINE_TARBALL_URL" "$tarball" "$WINE_TARBALL_SHA256"
    rm -rf "$WORK_DIR/wine-extract"
    mkdir -p "$WORK_DIR/wine-extract"
    log "Extracting Wine 11.23 source"
    tar -xf "$tarball" -C "$WORK_DIR/wine-extract" || die "Failed to extract Wine source"
    [[ -d "$WORK_DIR/wine-extract/wine-11.23" ]] || die "Unexpected Wine tarball layout"
    mv "$WORK_DIR/wine-extract/wine-11.23" "$WINE_SOURCE_DIR"
    rm -rf "$WORK_DIR/wine-extract"
    log "Applying popup patch to Wine source"
    patch -s -p1 -d "$WINE_SOURCE_DIR" < "$PATCH_FILE" || die "Failed to patch Wine source"
}

ensure_wine_build() {
    local patch_sha
    patch_sha="$(sha256sum "$PATCH_FILE" | awk '{print $1}')"
    if wine_build_ok; then
        log "Patched Wine build present: $WINE_BUILD_DIR"
        return 0
    fi
    log "Building patched Wine 11.23 into $WINE_BUILD_DIR (takes several minutes)"
    mkdir -p "$WORK_DIR/logs"
    if [[ -e "$WINE_BUILD_DIR" ]]; then
        log "Removing old/incomplete patched Wine build at $WINE_BUILD_DIR"
        rm -rf "$WINE_BUILD_DIR"
    fi
    ensure_wine_source

    log "Configuring Wine (log: $WORK_DIR/logs/wine-configure.log)"
    if ! (cd "$WINE_SOURCE_DIR" && ./configure --prefix="$WINE_BUILD_DIR" --enable-archs=i386,x86_64 --disable-tests) >"$WORK_DIR/logs/wine-configure.log" 2>&1; then
        tail -20 "$WORK_DIR/logs/wine-configure.log" >&2
        die "Wine configure failed"
    fi
    log "Compiling Wine with $(nproc) jobs (log: $WORK_DIR/logs/wine-build.log)"
    if ! (cd "$WINE_SOURCE_DIR" && make -j"$(nproc)") >"$WORK_DIR/logs/wine-build.log" 2>&1; then
        tail -30 "$WORK_DIR/logs/wine-build.log" >&2
        die "Wine build failed"
    fi
    log "Installing patched Wine (log: $WORK_DIR/logs/wine-install.log)"
    if ! (cd "$WINE_SOURCE_DIR" && make install) >"$WORK_DIR/logs/wine-install.log" 2>&1; then
        tail -20 "$WORK_DIR/logs/wine-install.log" >&2
        die "Wine install failed"
    fi
    printf '%s\n' "$patch_sha" > "$WINE_BUILD_DIR/.fusion-patch-sha256"
    wine_build_ok || die "Patched Wine build verification failed"
    log "Patched Wine build installed: $("$WINE_BUILD_DIR/bin/wine" --version)"
}

fetch_upstream() {
    mkdir -p "$WORK_DIR/logs"
    local orig="$WORK_DIR/upstream-installer.orig.sh"
    download_verified "$UPSTREAM_URL" "$orig" "$UPSTREAM_SHA256"
    cp -f "$orig" "$WORK_DIR/upstream-installer.sh"
    patch -s -p1 -d "$WORK_DIR" < "$UPSTREAM_PATCH" || die "Failed to apply upstream-installer.patch"
}

apply_prefix_fixes() {
    fusion_installed || die "Fusion is not installed at $INSTALL_DIR"
    [[ -x "$WINE_BUILD_DIR/bin/wine" ]] || die "Patched Wine build missing at $WINE_BUILD_DIR"
    local wine="$WINE_BUILD_DIR/bin/wine"

    log "Applying Wine registry fixes to $WINE_PFX"
    WINEPREFIX="$WINE_PFX" "$wine" reg add 'HKCU\Software\Wine\X11 Driver' /v Managed /t REG_SZ /d Y /f >/dev/null 2>&1 || die "Failed to set Wine Managed=Y"
    WINEPREFIX="$WINE_PFX" "$wine" reg add 'HKCU\Software\Wine\X11 Driver' /v Decorated /t REG_SZ /d Y /f >/dev/null 2>&1 || die "Failed to set Wine Decorated=Y"
    # Ensure the WebView2 win7 experiment override is not left behind (it hangs Home).
    WINEPREFIX="$WINE_PFX" "$wine" reg delete 'HKCU\Software\Wine\AppDefaults\msedgewebview2.exe' /f >/dev/null 2>&1 || true
    WINEPREFIX="$WINE_PFX" "$WINE_BUILD_DIR/bin/wineserver" -w >/dev/null 2>&1 || true

    local pfx_log="$INSTALL_DIR/logs/wineprefixes.log"
    if [[ -f "$pfx_log" ]]; then
        local tmp
        tmp="$(mktemp)"
        awk 'NR==4 {print "Wine-fix"; next} {print}' "$pfx_log" > "$tmp"
        mv -f "$tmp" "$pfx_log"
    fi

    # The upstream launcher must force X11/XWayland; Wine's native Wayland driver breaks Fusion's viewport.
    # QtWebEngine must run without its sandbox, otherwise Home/Data Panel stay blank.
    if [[ -f "$LAUNCHER" ]]; then
        local launcher_changed=0
        if ! grep -q 'env -u WAYLAND_DISPLAY' "$LAUNCHER"; then
            log "Patching launcher to force X11/XWayland"
            sed -i '/^function run_autodesk_fusion_wine_fix()/,/^}/ s|^\(    \)DXVK_LOG_LEVEL=none \\$|\1env -u WAYLAND_DISPLAY \\\n\1DXVK_LOG_LEVEL=none \\|' "$LAUNCHER"
            launcher_changed=1
        fi
        if ! grep -q 'QTWEBENGINE_DISABLE_SANDBOX=1' "$LAUNCHER"; then
            log "Patching launcher to disable QtWebEngine sandbox (Home/Data Panel fix)"
            sed -i 's|^\(    DXVK_LOG_LEVEL=none \\\)$|\1\n    QTWEBENGINE_DISABLE_SANDBOX=1 \\|; s|^\(    PROTON_LOG=0 \\\)$|\1\n    QTWEBENGINE_DISABLE_SANDBOX=1 \\|' "$LAUNCHER"
            launcher_changed=1
        fi
        (( launcher_changed == 0 )) || chmod +x "$LAUNCHER"
        grep -q 'env -u WAYLAND_DISPLAY' "$LAUNCHER" || die "Failed to patch launcher for X11"
        grep -q 'QTWEBENGINE_DISABLE_SANDBOX=1' "$LAUNCHER" || die "Failed to patch launcher for QtWebEngine sandbox"

        # Selected GPU environment (PRIME offload for hybrid Nvidia; no offload for igpu).
        local gpu_env="$INSTALL_DIR/bin/fusion-gpu.env"
        {
            printf '# Generated by fusion-install.sh; GPU mode: %s; Graphics profile: %s\n' "$GPU_MODE" "$GRAPHICS_PROFILE"
            if [[ "$GPU_MODE" == "nvidia" ]] && (( HAS_INTEL || HAS_AMD )); then
                printf 'export __NV_PRIME_RENDER_OFFLOAD=1\n'
                printf 'export __GLX_VENDOR_LIBRARY_NAME=nvidia\n'
                printf 'export __VK_LAYER_NV_optimus=NVIDIA_only\n'
            elif [[ "$GPU_MODE" == "igpu" ]] && (( HAS_NVIDIA )); then
                printf 'export DXVK_FILTER_DEVICE_NAME=%s\n' "$IGPU_VENDOR"
            fi
        } > "$gpu_env"
        if ! grep -q 'fusion-gpu.env' "$LAUNCHER"; then
            # shellcheck disable=SC2016 # expanded by the launcher at runtime
            sed -i '/^AUTODESK_ROOT_DIRECTORY=/a if [ -f "$AUTODESK_ROOT_DIRECTORY/bin/fusion-gpu.env" ]; then . "$AUTODESK_ROOT_DIRECTORY/bin/fusion-gpu.env"; fi' "$LAUNCHER"
        fi
        grep -q 'fusion-gpu.env' "$LAUNCHER" || die "Failed to patch launcher for GPU environment"
    fi

    if [[ "$GRAPHICS_PROFILE" == "intel-opengl" ]]; then
        local opt_dir="$WINE_PFX/drive_c/users/${USER:-$(id -un)}/AppData/Roaming/Autodesk/Neutron Platform/Options"
        local opt_xml="$opt_dir/NMachineSpecificOptions.xml"
        mkdir -p "$opt_dir"
        log "Applying intel-opengl profile (WineD3D/OpenGL + GLES Chromium) to $opt_xml"
        cat > "$opt_xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8" standalone="no" ?>
<OptionGroups>
  <BootstrapOptionsGroup SchemaVersion="2" ToolTip="Special preferences that require the application to be restarted after a change." UserName="Bootstrap">
    <driverOptionId Tooltip="The driver used to display the graphics" UserName="Graphics driver" Value="VirtualDeviceGLCore"/>
    <graphicsApiOptionId Tooltip="The graphics API used to display the graphics" UserName="Graphics API" Value="OpenGL"/>
    <ChromiumGraphicsBackend Tooltip="Chromium graphics backend" UserName="Chromium Graphics Backend" Value="gles"/>
  </BootstrapOptionsGroup>
</OptionGroups>
EOF
    fi

    local handler_exec fusion_exec tmp f
    handler_exec="Exec=sh -c 'env -u WAYLAND_DISPLAY WINEPREFIX=$WINE_PFX \"$wine\" \"\$(find $WINE_PFX -name AdskIdentityManager.exe | head -1)\" \"%u\"'"
    fusion_exec="Exec=$LAUNCHER"
    shopt -s nullglob
    for f in "$AUTODESK_APPS_DIR"/*/adskidmgr-opener.desktop "$APPS_DIR"/adskidmgr-opener.desktop; do
        [[ -f "$f" ]] || continue
        tmp="$(mktemp)"
        awk -v line="$handler_exec" '/^Exec=/ {print line; found=1; next} {print} END {if (!found) print line}' "$f" > "$tmp"
        chmod u+w "$f" 2>/dev/null || true
        mv -f "$tmp" "$f"
        chmod 444 "$f"
    done
    for f in "$AUTODESK_APPS_DIR"/*/"Autodesk Fusion.desktop"; do
        [[ -f "$f" ]] || continue
        tmp="$(mktemp)"
        awk -v exec_line="$fusion_exec" -v path_line="Path=$INSTALL_DIR/bin" '
            /^Exec=/ {print exec_line; have_exec=1; next}
            /^Path=/ {print path_line; have_path=1; next}
            /^StartupWMClass=/ {print "StartupWMClass=fusion360.exe"; have_class=1; next}
            {print}
            END {
                if (!have_exec) print exec_line
                if (!have_path) print path_line
                if (!have_class) print "StartupWMClass=fusion360.exe"
            }' "$f" > "$tmp"
        chmod u+w "$f" 2>/dev/null || true
        mv -f "$tmp" "$f"
        chmod 444 "$f"
    done
    shopt -u nullglob

    mkdir -p "$APPS_DIR" "$(dirname "$MIMEAPPS")"
    update-desktop-database "$APPS_DIR" >/dev/null 2>&1 || true
    local handler_desktop="" handler_id=""
    shopt -s nullglob
    for f in "$AUTODESK_APPS_DIR"/*/adskidmgr-opener.desktop; do
        if [[ -f "$(dirname "$f")/location.log" && "$(head -n 1 "$(dirname "$f")/location.log" 2>/dev/null)" == "$INSTALL_DIR" ]]; then
            handler_desktop="$f"
            break
        fi
        [[ -n "$handler_desktop" ]] || handler_desktop="$f"
    done
    shopt -u nullglob
    if [[ -n "$handler_desktop" ]]; then
        handler_id="${handler_desktop#"$APPS_DIR"/}"
        handler_id="${handler_id//\//-}"
    elif [[ -f "$APPS_DIR/adskidmgr-opener.desktop" ]]; then
        handler_id="adskidmgr-opener.desktop"
    fi
    if [[ -n "$handler_id" ]]; then
        xdg-mime default "$handler_id" x-scheme-handler/adskidmgr >/dev/null 2>&1 || true
    fi
    record_manifest "$@"
    log "Configuration fixes applied."
}

record_manifest() {
    local -a new_mime_files=("$@")
    local -a entries=()
    local p d f

    mkdir -p "$INSTALL_DIR"
    if [[ -f "$MANIFEST" ]]; then
        while IFS= read -r p; do
            [[ -n "$p" ]] || continue
            if [[ "$p" == "$MIME_DIR/packages/x-wine-extension-"*.xml && -e "$p" ]]; then
                entries+=("$p")
            fi
        done < "$MANIFEST"
    fi

    for p in "$WINE_PFX" "$INSTALL_DIR/bin" "$INSTALL_DIR/downloads" "$INSTALL_DIR/logs" "$INSTALL_DIR/resources" "$WINE_BUILD_DIR" "$WINE_SOURCE_DIR" "$WORK_DIR"; do
        [[ -e "$p" ]] && entries+=("$p")
    done

    shopt -s nullglob
    for d in "$AUTODESK_APPS_DIR"/*/; do
        [[ -d "$d" ]] || continue
        if [[ -f "${d}location.log" && "$(head -n 1 "${d}location.log" 2>/dev/null)" == "$INSTALL_DIR" ]]; then
            entries+=("${d%/}")
        fi
    done
    shopt -u nullglob

    if [[ -f "$APPS_DIR/adskidmgr-opener.desktop" ]] && grep -qF "$INSTALL_DIR" "$APPS_DIR/adskidmgr-opener.desktop"; then
        entries+=("$APPS_DIR/adskidmgr-opener.desktop")
    fi

    for f in "${new_mime_files[@]}"; do
        [[ -e "$f" ]] && entries+=("$f")
    done

    local tmp
    tmp="$(mktemp)"
    if (( ${#entries[@]} > 0 )); then
        printf '%s\n' "${entries[@]}" | sort -u > "$tmp"
    fi
    mv -f "$tmp" "$MANIFEST"
}

perform_install() {
    local -a new_mime_files=()
    if fusion_installed; then
        log "Fusion is already installed in $INSTALL_DIR; keeping existing prefix."
    else
        if [[ -e "$WINE_PFX" ]]; then
            local backup
            backup="$WINE_PFX.backup-$(date +%Y%m%d-%H%M%S)"
            log "Existing incomplete prefix found; moving it to $backup"
            mkdir -p "$INSTALL_DIR/wineprefixes"
            mv "$WINE_PFX" "$backup"
        fi
        local -A pre_mime=()
        local f
        shopt -s nullglob
        for f in "$MIME_DIR"/packages/x-wine-extension-*.xml; do
            pre_mime["$f"]=1
        done
        shopt -u nullglob

        fetch_upstream
        mkdir -p "$WORK_DIR/logs"
        log "Running pinned upstream installer (--install-fix). Log: $WORK_DIR/logs/upstream-install.log"
        if ! FUSION_SKIP_LAUNCH=1 env -u WAYLAND_DISPLAY bash "$WORK_DIR/upstream-installer.sh" --install-fix "$INSTALL_DIR" >"$WORK_DIR/logs/upstream-install.log" 2>&1; then
            tail -30 "$WORK_DIR/logs/upstream-install.log" >&2 || true
            die "Upstream installer failed. See $WORK_DIR/logs/upstream-install.log"
        fi
        WINEPREFIX="$WINE_PFX" "$WINE_BUILD_DIR/bin/wineserver" -k >/dev/null 2>&1 || true
        fusion_installed || die "Upstream finished but Fusion360.exe was not found in $WINE_PFX"

        shopt -s nullglob
        for f in "$MIME_DIR"/packages/x-wine-extension-*.xml; do
            [[ -n "${pre_mime[$f]:-}" ]] || new_mime_files+=("$f")
        done
        shopt -u nullglob
    fi
    apply_prefix_fixes "${new_mime_files[@]}"
}

perform_uninstall() {
    [[ -f "$MANIFEST" ]] || die "No install manifest found at $MANIFEST; refusing to remove untracked files. Run --repair first to generate a manifest."

    local -a targets=()
    local p
    while IFS= read -r p; do
        [[ -n "$p" ]] || continue
        [[ "$p" != *.backup-* ]] || continue
        [[ -e "$p" ]] && targets+=("$p")
    done < "$MANIFEST"

    log "Manifest-tracked paths to remove:"
    if (( ${#targets[@]} == 0 )); then
        log "  (none present on disk)"
    else
        for p in "${targets[@]}"; do
            log "  $p"
        done
    fi
    log "Also cleans adskidmgr MIME association and $AUTODESK_APPS_DIR/installs.log (prefix backups are preserved)."

    if [[ "$DRY_RUN" == "1" ]]; then
        log "[dry-run] No files were removed."
        return 0
    fi

    local reply=""
    read -r -p "[fusion-install] Proceed with uninstall? [y/N] " reply
    case "$reply" in
        [yY]|[yY][eE][sS]) ;;
        *) log "Uninstall cancelled."; return 0 ;;
    esac

    local pfx="$WINE_PFX" ws=""
    if [[ -x "$WINE_BUILD_DIR/bin/wineserver" ]]; then
        ws="$WINE_BUILD_DIR/bin/wineserver"
    elif command -v wineserver >/dev/null 2>&1; then
        ws="$(command -v wineserver)"
    fi
    if [[ -n "$ws" && -d "$pfx" ]]; then
        log "Stopping Fusion's wineserver (scoped to $pfx)"
        WINEPREFIX="$pfx" "$ws" -k >/dev/null 2>&1 || true
    fi

    for p in "${targets[@]}"; do
        [[ "$p" != *.backup-* ]] || continue
        log "Removing $p"
        rm -rf -- "$p"
    done
    rm -f -- "$MANIFEST"
    rmdir "$INSTALL_DIR/wineprefixes" 2>/dev/null || true
    rmdir "$INSTALL_DIR" 2>/dev/null || true

    if [[ -f "$AUTODESK_APPS_DIR/installs.log" ]]; then
        local tmp
        tmp="$(mktemp)"
        awk -v keep_out="$INSTALL_DIR" '$0 != keep_out' "$AUTODESK_APPS_DIR/installs.log" > "$tmp"
        if [[ -s "$tmp" ]]; then
            mv -f "$tmp" "$AUTODESK_APPS_DIR/installs.log"
        else
            rm -f "$tmp" "$AUTODESK_APPS_DIR/installs.log"
        fi
    fi
    rmdir "$AUTODESK_APPS_DIR" 2>/dev/null || true
    rmdir "$(dirname "$AUTODESK_APPS_DIR")" 2>/dev/null || true

    if [[ -d "$MIME_DIR" ]] && command -v update-mime-database >/dev/null 2>&1; then
        update-mime-database "$MIME_DIR" >/dev/null 2>&1 || true
    fi
    if [[ -f "$MIMEAPPS" ]]; then
        sed -i '/^x-scheme-handler\/adskidmgr=/d' "$MIMEAPPS"
    fi
    if [[ -f "$APPS_DIR/mimeinfo.cache" ]]; then
        sed -i '/^x-scheme-handler\/adskidmgr=/d' "$APPS_DIR/mimeinfo.cache"
    fi
    update-desktop-database "$APPS_DIR" >/dev/null 2>&1 || true
    log "Uninstall complete. Remaining files outside the manifest were left untouched."
}

report_actual_gpu() {
    local log_file line
    log_file="$(find "$WINE_PFX/drive_c/users" -type f -path '*/AppData/Local/Autodesk/Autodesk Fusion 360/*/logs/AppLogFile*.log' -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -n 1 | cut -d' ' -f2- || true)"
    [[ -n "$log_file" ]] || return 0
    line="$(grep -m1 'Graphics Adapter [0-9]* - ' "$log_file" 2>/dev/null || true)"
    if [[ -n "$line" ]]; then
        line="${line#*Graphics Adapter }"
        log "Fusion used graphics adapter: $line"
        mkdir -p "$WORK_DIR/logs"
        printf '%s mode=%s adapter=%s\n' "$(date -Is)" "$GPU_MODE" "$line" >> "$WORK_DIR/logs/fusion-gpu.log" 2>/dev/null || true
    else
        warn "Could not read the graphics adapter Fusion used from $log_file"
    fi
}

print_plan() {
    log "Dry run: no changes will be made."
    if [[ "$MODE" == "uninstall" ]]; then
        perform_uninstall
        return 0
    fi
    if fusion_installed; then
        if [[ "$MODE" == "install" ]]; then
            log "Fusion is already installed in $INSTALL_DIR; would keep the prefix and apply fixes."
        else
            log "Fusion install found in $INSTALL_DIR; would re-apply configuration fixes."
        fi
    else
        [[ "$MODE" == "install" ]] || die "Fusion is not installed in $INSTALL_DIR; nothing to repair."
        log "Would download pinned upstream installer (sha256 $UPSTREAM_SHA256), patch it, and run --install-fix into $INSTALL_DIR."
    fi
    if wine_build_ok; then
        log "Patched Wine build present: $WINE_BUILD_DIR"
    else
        log "Would download Wine 11.23 source (sha256 $WINE_TARBALL_SHA256), apply wine-managed-popups.patch, build and install into $WINE_BUILD_DIR."
    fi
    log "Selected GPU mode: $GPU_MODE (detected: Nvidia=$HAS_NVIDIA Intel=$HAS_INTEL AMD=$HAS_AMD)"
    log "Selected graphics profile: $GRAPHICS_PROFILE ($VULKAN_SUMMARY)"
    log "Would set Wine X11 Managed=Y, Decorated=Y, force X11 in the launcher, write $INSTALL_DIR/bin/fusion-gpu.env, and normalize Fusion/adskidmgr desktop entries."
    if [[ "$NO_LAUNCH" == "0" ]]; then
        log "Would launch Fusion via $LAUNCHER after install/repair and log the graphics adapter it used."
    fi
}

main() {
    parse_args "$@"
    if [[ "$MODE" == "uninstall" ]]; then
        [[ ${EUID:-$(id -u)} -ne 0 ]] || die "Do not run this installer as root."
        perform_uninstall
        exit 0
    fi
    check_basic
    check_install_env
    if [[ "$DRY_RUN" == "1" ]]; then
        print_plan
        exit 0
    fi
    if [[ "$MODE" == "repair" ]]; then
        fusion_installed || die "Fusion is not installed in $INSTALL_DIR; run without --repair first."
        ensure_wine_build
        apply_prefix_fixes
    else
        ensure_wine_build
        perform_install
    fi
    if [[ "$NO_LAUNCH" == "0" ]]; then
        log "Starting Fusion (GPU mode: $GPU_MODE; close it to return to the shell)"
        "$LAUNCHER"
        report_actual_gpu
    fi
}

main "$@"
