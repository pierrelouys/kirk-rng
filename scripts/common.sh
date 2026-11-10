#!/usr/bin/env bash
# Shared helpers for build.sh and test-psplink.sh.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd -- "$SCRIPT_DIR/.." && pwd)"
TOOLS_DIR="$ROOT_DIR/.tools"
DOWNLOADS_DIR="$TOOLS_DIR/downloads"
DIST_DIR="$ROOT_DIR/dist"

PSPLINK_VERSION="${PSPLINK_VERSION:-v3.2.1}"
PSPDEV_RELEASE="${PSPDEV_RELEASE:-v20261101}"

say()  { printf '\033[1;34m[psp]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[error]\033[0m %s\n' "$*" >&2; exit 1; }

need_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "Missing required host command: $1"
}

# WSL2 does not automatically expose a USB device that Windows has enumerated.
# Detect the PSP Type-B PID and use usbipd-win to attach it to the WSL VM.
is_wsl() {
    [[ -r /proc/sys/kernel/osrelease ]] && grep -qiE 'microsoft|wsl' /proc/sys/kernel/osrelease
}

psp_usb_visible_in_linux() {
    local root="${PSP_USB_SYSFS_ROOT:-/sys/bus/usb/devices}" dev vendor product
    [[ -d "$root" ]] || return 1
    for dev in "$root"/*; do
        [[ -r "$dev/idVendor" && -r "$dev/idProduct" ]] || continue
        vendor="$(tr '[:upper:]' '[:lower:]' < "$dev/idVendor" | tr -d '[:space:]')"
        product="$(tr '[:upper:]' '[:lower:]' < "$dev/idProduct" | tr -d '[:space:]')"
        if [[ "$vendor:$product" == "054c:01c9" ]]; then
            return 0
        fi
    done
    return 1
}

ensure_wsl_psp_attached() {
    local powershell output row busid state win_script attach_script ps1_path attempt

    is_wsl || return 0
    if psp_usb_visible_in_linux; then
        say "PSP Type-B USB device is visible inside WSL (054c:01c9)."
        return 0
    fi

    powershell="${POWERSHELL_BIN:-powershell.exe}"
    command -v "$powershell" >/dev/null 2>&1 || die "WSL cannot see the PSP USB device, and $powershell is unavailable. Install usbipd-win on Windows, then run this script again."

    say "WSL detected: checking Windows USB passthrough (usbipd-win)."
    # Do not assume usbipd-win is already installed or that this PowerShell
    # process inherited its updated PATH. Resolve the executable explicitly;
    # when missing, offer the official interactive winget installation.
    if ! output="$("$powershell" -NoProfile -ExecutionPolicy Bypass -Command '
$ErrorActionPreference = "Stop"
function Find-Usbipd {
    $cmd = Get-Command usbipd.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $candidates = @(
        (Join-Path $env:ProgramFiles "usbipd-win\usbipd.exe"),
        (Join-Path ${env:ProgramFiles(x86)} "usbipd-win\usbipd.exe"),
        (Join-Path $env:LOCALAPPDATA "Programs\usbipd-win\usbipd.exe")
    )
    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate -PathType Leaf)) { return $candidate }
    }
    return $null
}
$usbipd = Find-Usbipd
if (-not $usbipd) {
    $winget = Get-Command winget.exe -ErrorAction SilentlyContinue
    if (-not $winget) {
        Write-Error "usbipd-win is not installed and winget is unavailable. Install it from https://github.com/dorssel/usbipd-win/releases, then rerun this script."
        exit 127
    }
    Write-Host "[setup] usbipd-win is missing. Installing the official package with winget; approve any installer/UAC prompts..."
    & $winget.Source install --interactive --exact dorssel.usbipd-win
    if ($LASTEXITCODE -ne 0) {
        Write-Error "winget could not install usbipd-win (exit $LASTEXITCODE). Install it manually from https://github.com/dorssel/usbipd-win/releases."
        exit $LASTEXITCODE
    }
    $usbipd = Find-Usbipd
}
if (-not $usbipd) {
    Write-Error "usbipd-win installation finished, but usbipd.exe is still not on PATH or in its standard install directory. Close/reopen Windows terminals and rerun this script."
    exit 127
}
Write-Host "[setup] Using usbipd at $usbipd"
& $usbipd list
exit $LASTEXITCODE
' 2>&1)"; then
        printf '%s\n' "$output" >&2
        die "Could not run usbipd. The diagnostic above explains whether installation failed or the Windows USBIPD service/tool is unavailable."
    fi
    output="$(printf '%s\n' "$output" | tr -d '\r')"
    row="$(printf '%s\n' "$output" | awk 'tolower($0) ~ /054c:01c9|psp type b|sony psp/ { print; exit }')"
    if [[ -z "$row" ]]; then
        printf '%s\n' "$output" >&2
        die "Windows usbipd does not list a PSP Type-B device (054c:01c9). Make sure the PSP is running PSPLink, install the PSP Type-B libusb-win32 driver with Zadig as described in the PSPDEV WSL guide, reconnect it, then rerun this script."
    fi

    busid="$(awk '{ for (i=1; i<=NF; i++) if ($i ~ /^[0-9]+-[0-9]+$/) { print $i; exit } }' <<< "$row")"
    [[ -n "$busid" ]] || { printf '%s\n' "$row" >&2; die "Found a PSP row in usbipd output but could not parse its BUSID."; }
    if grep -qiE '\bNot shared\b' <<< "$row"; then
        state="Not shared"
    elif grep -qiE '\bAttached\b' <<< "$row"; then
        state="Attached"
    elif grep -qiE '\bShared\b' <<< "$row"; then
        state="Shared"
    else
        state="Unknown"
    fi

    if [[ "$state" == "Attached" ]]; then
        warn "usbipd reports $busid as attached, but Linux cannot see it yet. Checking WSL USB/IP visibility..."
    else
        say "PSP found in Windows as BUSID $busid ($state). Requesting Windows elevation to attach it to WSL."
    fi

    ps1_path="$SCRIPT_DIR/attach-psp-wsl.ps1"
    [[ -f "$ps1_path" ]] || die "Missing WSL helper: $ps1_path"
    command -v wslpath >/dev/null 2>&1 || die "wslpath is required to invoke the WSL USB attach helper."
    win_script="$(wslpath -w "$ps1_path")"
    # The helper is run in one elevated PowerShell process so first-time bind
    # and attach need only one UAC confirmation.
    attach_script="$(cat <<PSCMD
\$argLine = '-NoProfile -ExecutionPolicy Bypass -File "$win_script" -BusId $busid'
\$p = Start-Process -FilePath 'powershell.exe' -ArgumentList \$argLine -Verb RunAs -Wait -PassThru
exit \$p.ExitCode
PSCMD
)"
    if ! "$powershell" -NoProfile -Command "$attach_script"; then
        die "Windows refused or failed to attach PSP BUSID $busid. See the elevated PowerShell error and usbipd list output."
    fi

    for attempt in $(seq 1 20); do
        if psp_usb_visible_in_linux; then
            say "PSP USB passthrough is now visible inside WSL."
            return 0
        fi
        sleep 1
    done

    printf '%s\n' "$output" >&2
    die "usbipd attach returned, but WSL still cannot see 054c:01c9. Check that usbipd shows Attached and that this WSL2 distro has USB/IP support."
}

sha256_file() {
    local file="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$file" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$file" | awk '{print $1}'
    else
        die "Need sha256sum or shasum to verify downloads"
    fi
}

verify_sha256() {
    local file="$1" expected="$2" actual
    actual="$(sha256_file "$file")"
    [[ "$actual" == "$expected" ]] || die "SHA-256 mismatch for $file (expected $expected, got $actual)"
}

download() {
    local url="$1" target="$2"
    mkdir -p "$(dirname -- "$target")"
    if [[ -s "$target" ]]; then
        say "Using cached $(basename -- "$target")"
        return
    fi
    local partial="$target.part"
    rm -f "$partial"
    say "Downloading $(basename -- "$target")"
    if command -v curl >/dev/null 2>&1; then
        curl --fail --location --retry 3 --retry-delay 2 --connect-timeout 20 "$url" -o "$partial"
    elif command -v wget >/dev/null 2>&1; then
        wget -O "$partial" "$url"
    else
        die "Need curl or wget to download dependencies"
    fi
    [[ -s "$partial" ]] || die "Download was empty: $url"
    mv -f "$partial" "$target"
}

fetch_verified() {
    local url="$1" target="$2" expected="$3"
    if [[ -s "$target" ]]; then
        local cached_hash
        cached_hash="$(sha256_file "$target")"
        if [[ "$cached_hash" == "$expected" ]]; then
            say "Verified cached $(basename -- "$target")"
            return
        fi
        warn "Cached archive failed SHA-256; deleting and downloading again"
        rm -f "$target"
    fi
    download "$url" "$target"
    verify_sha256 "$target" "$expected"
}

# Set PSPDEV to an already installed SDK, or bootstrap the official PSPDEV
# prebuilt toolchain bundle for this host. No PSPLINK source is compiled.
ensure_pspdev() {
    local discovered="" asset="" checksum="" archive work psp_gcc prefix os arch distro install_dir

    if [[ -z "${PSPDEV:-}" ]] && command -v psp-config >/dev/null 2>&1; then
        discovered="$(psp-config --pspdev-path 2>/dev/null || true)"
        [[ -n "$discovered" ]] && PSPDEV="$discovered"
    fi
    if [[ -z "${PSPDEV:-}" && -f "$TOOLS_DIR/pspdev-root" ]]; then
        PSPDEV="$(cat "$TOOLS_DIR/pspdev-root")"
    fi

    if [[ -n "${PSPDEV:-}" && -x "$PSPDEV/bin/psp-gcc" && -x "$PSPDEV/bin/psp-config" ]]; then
        export PSPDEV
        export PATH="$PSPDEV/bin:$PATH"
        say "Using PSPDEV at $PSPDEV"
    elif command -v psp-gcc >/dev/null 2>&1 && command -v psp-config >/dev/null 2>&1; then
        PSPDEV="$(psp-config --pspdev-path 2>/dev/null || true)"
        [[ -n "$PSPDEV" ]] || die "psp-gcc exists, but psp-config --pspdev-path returned nothing"
        export PSPDEV
        export PATH="$(dirname "$(command -v psp-gcc)"):$PATH"
        say "Using PSPDEV from PATH: $PSPDEV"
    else
        [[ "${PSPDEV_BOOTSTRAP:-1}" == "1" ]] || die "PSPDEV is missing. Set PSPDEV or allow PSPDEV_BOOTSTRAP=1."
        need_cmd tar
        os="$(uname -s)"
        arch="$(uname -m)"
        distro=""
        if [[ -r /etc/os-release ]]; then
            # shellcheck disable=SC1091
            . /etc/os-release
            distro="${ID:-}"
        fi

        case "$os/$arch" in
            Darwin/arm64|Darwin/aarch64)
                asset="pspdev-macos-latest-arm64.tar.gz"
                checksum="066a20cf743bcf9ff948cc8c2f1204ad705ad018e9f80ccd444e488f44bc22c8"
                ;;
            Darwin/x86_64)
                asset="pspdev-macos-15-intel-x86_64.tar.gz"
                checksum="bbe5d94b99c6baa6880a603d937caaa29b6544eee2b596c991ce911517db621a"
                ;;
            Linux/aarch64|Linux/arm64)
                asset="pspdev-ubuntu-24.04-arm-arm64.tar.gz"
                checksum="91d15c68b121ee23545ad5e7f3c72364c0ed4389ab937b9da8bb47dab606eafa"
                ;;
            Linux/x86_64)
                case "$distro" in
                    debian) asset="pspdev-debian-latest.tar.gz"; checksum="a5d688f7dd88f0bcb2e36336c62da7da718e28b562fed488c836e46d5ec337fa" ;;
                    fedora) asset="pspdev-fedora-latest.tar.gz"; checksum="53c0799ed986331f56be37df82ae9837780f8dd9bc0cf30788724ee799186a17" ;;
                    *) asset="pspdev-ubuntu-latest-x86_64.tar.gz"; checksum="5dc9d785a5fd490ee9d5204b90f715efb6c46940ba3944036bbef9c993c17713" ;;
                esac
                ;;
            *)
                die "No PSPDEV prebuilt bundle is configured for $os/$arch. Install PSPDEV manually and set PSPDEV=/path/to/pspdev. On Windows, use WSL2 Ubuntu for the build."
                ;;
        esac

        archive="$DOWNLOADS_DIR/$asset"
        fetch_verified "https://github.com/pspdev/pspdev/releases/download/$PSPDEV_RELEASE/$asset" "$archive" "$checksum"

        work="$TOOLS_DIR/pspdev-extract"
        # PSPDEV explicitly recommends a prefix without spaces. Keep the SDK
        # outside the project tree so a project path containing spaces is OK.
        install_dir="${PSPDEV_INSTALL_DIR:-${HOME:?HOME is not set}/.local/pspdev-kirk}"
        [[ "$install_dir" != *" "* ]] || die "PSPDEV_INSTALL_DIR must not contain spaces: $install_dir"
        rm -rf "$work"
        mkdir -p "$work" "$install_dir"
        say "Extracting the official PSPDEV prebuilt toolchain (no source build)"
        tar -xzf "$archive" -C "$work"
        psp_gcc="$(find "$work" -name psp-gcc -type f -print -quit)"
        [[ -n "$psp_gcc" ]] || psp_gcc="$(find "$work" -name psp-gcc -print -quit)"
        [[ -n "$psp_gcc" ]] || die "PSPDEV archive did not contain psp-gcc"
        prefix="$(dirname -- "$(dirname -- "$psp_gcc")")"
        cp -a "$prefix/." "$install_dir/"
        rm -rf "$work"
        PSPDEV="$install_dir"
        export PSPDEV
        export PATH="$PSPDEV/bin:$PATH"
        say "Installed prebuilt PSPDEV under $PSPDEV"
    fi

    command -v psp-config >/dev/null 2>&1 || die "psp-config not found after PSPDEV setup"
    command -v psp-gcc >/dev/null 2>&1 || die "psp-gcc not found after PSPDEV setup"
    command -v psp-prxgen >/dev/null 2>&1 || die "psp-prxgen not found after PSPDEV setup"
    command -v make >/dev/null 2>&1 || die "make is required"

    mkdir -p "$TOOLS_DIR"
    printf '%s\n' "$PSPDEV" > "$TOOLS_DIR/pspdev-root"
    export PSPSDK="$(psp-config --pspsdk-path)"
    [[ -d "$PSPSDK" ]] || die "PSPSDK path from psp-config does not exist: $PSPSDK"
    say "PSPSDK: $PSPSDK"
}

# Locate prebuilt PC-side PSPLINK binaries. The PSP-side release ZIP is
# downloaded separately by build.sh. PSPDEV's prebuilt Unix bundles contain
# the host tools; upstream publishes a separate Windows PC-tools ZIP.
ensure_psplink_host_tools() {
    local os psplink_pc_dir="$TOOLS_DIR/psplink-pc"
    USBHOSTFS_BIN="$(command -v usbhostfs_pc 2>/dev/null || true)"
    PSPSH_BIN="$(command -v pspsh 2>/dev/null || true)"
    if [[ -n "$USBHOSTFS_BIN" && -n "$PSPSH_BIN" ]]; then
        export USBHOSTFS_BIN PSPSH_BIN
        say "Prebuilt PSPLINK host tools found in PATH"
        return
    fi

    os="$(uname -s)"
    case "$os" in
        MINGW*|MSYS*|CYGWIN*)
            local archive="$DOWNLOADS_DIR/pspsh-windows.zip"
            fetch_verified "https://github.com/pspdev/psplinkusb/releases/download/$PSPLINK_VERSION/pspsh-windows.zip" "$archive" "78c10ca9184366e84cf46204a289b0d0b4a0e65b1322c60468121cef74e148e0"
            need_cmd unzip
            mkdir -p "$psplink_pc_dir"
            unzip -oq "$archive" -d "$psplink_pc_dir"
            USBHOSTFS_BIN="$(find "$psplink_pc_dir" -iname 'usbhostfs_pc.exe' -print -quit)"
            PSPSH_BIN="$(find "$psplink_pc_dir" -iname 'pspsh.exe' -print -quit)"
            ;;
        Linux*|Darwin*)
            # Official prebuilt PSPDEV distributions include already-built
            # pspsh and usbhostfs_pc. We deliberately do not build PSPLINK here.
            USBHOSTFS_BIN="$(find "$PSPDEV" \( -type f -o -type l \) -name usbhostfs_pc -print -quit)"
            PSPSH_BIN="$(find "$PSPDEV" \( -type f -o -type l \) -name pspsh -print -quit)"
            ;;
        *)
            die "Unsupported host OS $os. Use Linux/macOS, or WSL2 Ubuntu on Windows."
            ;;
    esac

    [[ -n "$USBHOSTFS_BIN" && -x "$USBHOSTFS_BIN" ]] || die "Prebuilt usbhostfs_pc is missing. Use the official PSPDEV prebuilt bundle for this OS or set USBHOSTFS_BIN=/path/to/usbhostfs_pc. This script will not compile PSPLINK."
    [[ -n "$PSPSH_BIN" && -x "$PSPSH_BIN" ]] || die "Prebuilt pspsh is missing. Use the official PSPDEV prebuilt bundle for this OS or set PSPSH_BIN=/path/to/pspsh."
    export USBHOSTFS_BIN PSPSH_BIN
    say "Using prebuilt PSPLINK host tools: $USBHOSTFS_BIN and $PSPSH_BIN"
}
