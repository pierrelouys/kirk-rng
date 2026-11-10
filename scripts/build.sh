#!/usr/bin/env bash
# Fetch prebuilt PSPLink + PSPDEV, build the KIRK sample and exception handler,
# and produce a ready-to-copy PSP Memory Stick tree plus PSPLINK host folder.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"

usage() {
    cat <<'USAGE'
Usage: ./scripts/build.sh [--no-bootstrap]

Downloads the official PSPLink v3.2.1 PSP release package, obtains the
PSPDEV prebuilt toolchain if missing, clones/builds PSP-Archive/exceptionHandler,
and builds:
  - kirk-trng.prx + EBOOT.PBP          normal app
  - kirk-trng-test.prx                 auto-exiting PSPLINK smoke test
  - kirk-exception-probe.prx           deliberate BREAK exception test

The PSP itself must still be booted into PSPLink manually; no PC script can
launch a PSP homebrew app before PSPLink is running on the console.

Set PSPDEV=/path/to/pspdev to use an existing SDK. Set PSPDEV_BOOTSTRAP=0
or pass --no-bootstrap to prevent downloading the official prebuilt SDK.
USAGE
}

for arg in "$@"; do
    case "$arg" in
        -h|--help) usage; exit 0 ;;
        --no-bootstrap) export PSPDEV_BOOTSTRAP=0 ;;
        *) die "Unknown argument: $arg" ;;
    esac
done

need_cmd git
need_cmd unzip
need_cmd make
need_cmd tee
mkdir -p "$TOOLS_DIR/logs"
exec > >(tee "$TOOLS_DIR/logs/build.log") 2>&1

ensure_pspdev
ensure_psplink_host_tools

# Fetch the PSP-side PSPLINK release archive; do not compile PSPLINK itself.
PSPLINK_ZIP="$DOWNLOADS_DIR/psplink-$PSPLINK_VERSION.zip"
fetch_verified "https://github.com/pspdev/psplinkusb/releases/download/$PSPLINK_VERSION/psplink.zip" "$PSPLINK_ZIP" "721be3c1dd4f82f9ac9b76183651af993de23cd8dfdcd0b85ece109697a92bec"

# The exception handler is source-only upstream, so build its PRX with PSPSDK.
EH_DIR="$ROOT_DIR/third_party/exceptionHandler"
if [[ ! -f "$EH_DIR/prx/makefile" ]]; then
    say "Fetching PSP-Archive/exceptionHandler"
    mkdir -p "$ROOT_DIR/third_party"
    rm -rf "$EH_DIR"
    git clone --depth 1 https://github.com/PSP-Archive/exceptionHandler.git "$EH_DIR"
fi
[[ -f "$EH_DIR/prx/makefile" ]] || die "exceptionHandler checkout is missing prx/makefile"

# Catch the obsolete/nonexistent import library before any compilation starts.
OBSOLETE_UTILS_LIB="-lpsp""utils"
if grep -R -F -- "$OBSOLETE_UTILS_LIB" "$ROOT_DIR/Makefile" "$EH_DIR/prx"; then
    die "A build file requests an unavailable legacy import library; remove it before building."
fi

say "Building upstream exceptionHandler PRX"
make -C "$EH_DIR/prx" clean >/dev/null 2>&1 || true
make -C "$EH_DIR/prx" PSP_FW_VERSION=660
[[ -s "$EH_DIR/prx/exception.prx" ]] || die "exceptionHandler build did not produce exception.prx"

# Build all three variants. Each variant uses a distinct object name so the
# preprocessor flags cannot be accidentally reused from another build.
JOBS=2
if command -v nproc >/dev/null 2>&1; then JOBS="$(nproc)"; elif command -v sysctl >/dev/null 2>&1; then JOBS="$(sysctl -n hw.ncpu 2>/dev/null || echo 2)"; fi

say "Cleaning all prior KIRK variants (including stale test PRXs/EBOOTs)"
make -C "$ROOT_DIR" clean BUILD_PRX=1
rm -f \
    "$ROOT_DIR/kirk-trng-test.prx" "$ROOT_DIR/kirk-trng-test.elf" "$ROOT_DIR/kirk-trng-test.map" "$ROOT_DIR/EBOOT-TEST.PBP" \
    "$ROOT_DIR/kirk-exception-probe.prx" "$ROOT_DIR/kirk-exception-probe.elf" "$ROOT_DIR/kirk-exception-probe.map" "$ROOT_DIR/EBOOT-EXCEPTION-PROBE.PBP" \
    "$ROOT_DIR/main-test.o" "$ROOT_DIR/main-probe.o" \
    "$ROOT_DIR/PARAM-TEST.SFO" "$ROOT_DIR/PARAM-EXCEPTION-PROBE.SFO"

say "Building the regular kernel-mode EBOOT/PRX"
make -C "$ROOT_DIR" -j"$JOBS" BUILD_PRX=1

say "Building the non-interactive PSPLINK smoke-test PRX"
make -C "$ROOT_DIR" -j"$JOBS" BUILD_PRX=1 AUTOTEST=1

say "Building the deliberate exception-probe PRX"
make -C "$ROOT_DIR" -j"$JOBS" BUILD_PRX=1 EXCEPTION_PROBE=1

if grep -F -- "$OBSOLETE_UTILS_LIB" "$TOOLS_DIR/logs/build.log"; then
    die "Build transcript shows an attempt to link an unavailable legacy import library."
fi
if ! grep -Fq -- '-lpspge_driver' "$TOOLS_DIR/logs/build.log"; then
    die "Build transcript does not show the kernel sceGe_driver import library."
fi
if grep -Eq -- '(^|[[:space:]])-lc([[:space:]]|$)' "$TOOLS_DIR/logs/build.log"; then
    die "Build transcript links Newlib libc into a kernel PRX; remove the -lc dependency."
fi
if grep -Eq 'pspDebugInstallErrorHandler[[:space:]]*\(' "$ROOT_DIR/main.c"; then
    die "The PSPSDK default exception dumper pulls in the user-mode printf/Newlib path. Use the bundled exception PRX instead."
fi

for output in \
    "$ROOT_DIR/kirk-trng.prx" "$ROOT_DIR/kirk-trng.elf" "$ROOT_DIR/kirk-trng.map" "$ROOT_DIR/EBOOT.PBP" \
    "$ROOT_DIR/kirk-trng-test.prx" "$ROOT_DIR/kirk-trng-test.elf" "$ROOT_DIR/kirk-trng-test.map" "$ROOT_DIR/EBOOT-TEST.PBP" \
    "$ROOT_DIR/kirk-exception-probe.prx" "$ROOT_DIR/kirk-exception-probe.elf" "$ROOT_DIR/kirk-exception-probe.map" "$ROOT_DIR/EBOOT-EXCEPTION-PROBE.PBP" \
    "$ROOT_DIR/exception.prx"; do
    [[ -s "$output" ]] || die "Expected build output missing or empty: $output"
done

# Stage the complete PC-side test workspace. usbhostfs_pc must run with this
# directory as its current directory: PSPLINK exposes it as host0:/.
rm -rf "$DIST_DIR"
HOST_RUN="$DIST_DIR/host-run"
MEMSTICK="$DIST_DIR/psp-memory-stick"
mkdir -p "$HOST_RUN" "$MEMSTICK/PSP/GAME/KIRKTRNG"

cp "$ROOT_DIR/kirk-trng.prx" "$ROOT_DIR/kirk-trng.elf" "$ROOT_DIR/kirk-trng.map" "$HOST_RUN/"
cp "$ROOT_DIR/kirk-trng-test.prx" "$ROOT_DIR/kirk-trng-test.elf" "$ROOT_DIR/kirk-trng-test.map" "$HOST_RUN/"
cp "$ROOT_DIR/kirk-exception-probe.prx" "$ROOT_DIR/kirk-exception-probe.elf" "$ROOT_DIR/kirk-exception-probe.map" "$HOST_RUN/"
cp "$ROOT_DIR/exception.prx" "$HOST_RUN/exception.prx"
cp "$EH_DIR/README.txt" "$HOST_RUN/exceptionHandler-README.txt" 2>/dev/null || true

# Normal standalone EBOOT installation (not needed for PSPLINK execution).
cp "$ROOT_DIR/EBOOT.PBP" "$MEMSTICK/PSP/GAME/KIRKTRNG/EBOOT.PBP"
cp "$ROOT_DIR/exception.prx" "$MEMSTICK/PSP/GAME/KIRKTRNG/exception.prx"
# Also stage the optional standalone smoke-test and exception-probe EBOOTs.
mkdir -p "$MEMSTICK/PSP/GAME/KIRKTRNG-TEST" "$MEMSTICK/PSP/GAME/KIRKTRNG-EXCEPTION-PROBE"
cp "$ROOT_DIR/EBOOT-TEST.PBP" "$MEMSTICK/PSP/GAME/KIRKTRNG-TEST/EBOOT.PBP"
cp "$ROOT_DIR/exception.prx" "$MEMSTICK/PSP/GAME/KIRKTRNG-TEST/exception.prx"
cp "$ROOT_DIR/EBOOT-EXCEPTION-PROBE.PBP" "$MEMSTICK/PSP/GAME/KIRKTRNG-EXCEPTION-PROBE/EBOOT.PBP"
cp "$ROOT_DIR/exception.prx" "$MEMSTICK/PSP/GAME/KIRKTRNG-EXCEPTION-PROBE/exception.prx"

# Install the prebuilt PSP-side PSPLINK release in the Memory Stick tree.
unzip -oq "$PSPLINK_ZIP" -d "$MEMSTICK/PSP/GAME"
[[ -s "$MEMSTICK/PSP/GAME/psplink/EBOOT.PBP" ]] || die "PSPLINK archive did not contain PSP/GAME/psplink/EBOOT.PBP"

# Preserve exact source revision of the separately built exception PRX.
git -C "$EH_DIR" rev-parse HEAD > "$HOST_RUN/exceptionHandler.commit"
printf '%s\n' "$PSPLINK_VERSION" > "$HOST_RUN/PSPLINK_VERSION"
printf '%s\n' "$PSPDEV_RELEASE" > "$HOST_RUN/PSPDEV_RELEASE"

# Make a one-shot archive that can be extracted directly onto the Memory Stick.
(
    cd "$DIST_DIR"
    if command -v zip >/dev/null 2>&1; then
        zip -qr psp-memory-stick.zip psp-memory-stick/PSP
    else
        tar -czf psp-memory-stick.tar.gz -C psp-memory-stick PSP
    fi
)

# Record tool locations so the run script can use this same installation.
printf '%s\n' "$USBHOSTFS_BIN" 2>/dev/null > "$TOOLS_DIR/usbhostfs-path" || true
printf '%s\n' "$PSPSH_BIN" 2>/dev/null > "$TOOLS_DIR/pspsh-path" || true

say "BUILD COMPLETE"
say "Run directory: $HOST_RUN"
say "Memory Stick tree: $MEMSTICK"
say "Memory Stick archive: $DIST_DIR/psp-memory-stick.zip or .tar.gz"
say "Build log: $TOOLS_DIR/logs/build.log"
say "Copy the contents of dist/psp-memory-stick/ to the Memory Stick root once, then start PSPLink."
say "With PSPLink running and USB connected, execute: ./scripts/test-psplink.sh"
