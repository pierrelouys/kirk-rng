#!/usr/bin/env bash
# Build the KIRK TRNG app as an unencrypted PRX and optionally load it through
# PSPLink/host0:. The app itself writes and loads the embedded kcall.prx.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
APP="kirk-trng"
MODE="${1:---push}"
PORT="${PSPLINK_PORT:-10000}"
BUILD_DIR="$ROOT/build-psplink"
STANDALONE_BUILD_DIR="$ROOT/build-standalone"
HOST_DIR="$ROOT/dist/psplink-$APP"
RUNTIME_LOG="$HOST_DIR/$APP.log"

say() { printf '\033[1;34m[psplink]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[error]\033[0m %s\n' "$*" >&2; exit 1; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*" >&2; }

# On WSL2, attach the PSP from Windows through usbipd-win before starting
# usbhostfs_pc. This uses the original project PowerShell helper and UAC flow.
# shellcheck source=scripts/wsl-usb.sh
source "$SCRIPT_DIR/wsl-usb.sh"

case "$MODE" in
  --push|--build-only) ;;
  *) die "Usage: $0 [--push|--build-only]" ;;
esac

# Resolve PSPDEV without requiring the user to export it. The common WSL
# install used by this project is $HOME/pspdev (for example /home/me/pspdev).
if [[ -z "${PSPDEV:-}" ]]; then
  for candidate in "${HOME:-}/pspdev" "/home/${USER:-}/pspdev" "/usr/local/pspdev" "/opt/pspdev"; do
    if [[ -n "$candidate" && -x "$candidate/bin/psp-gcc" ]]; then
      PSPDEV="$candidate"
      break
    fi
  done
fi

# Also infer the prefix from an already-visible PSPSDK compiler/config tool.
if [[ -z "${PSPDEV:-}" ]]; then
  PSP_TOOL="$(command -v psp-gcc || command -v psp-config || true)"
  if [[ -n "$PSP_TOOL" ]]; then
    PSPDEV="$(cd -- "$(dirname -- "$PSP_TOOL")/.." && pwd)"
  fi
fi

if [[ -n "${PSPDEV:-}" && -d "$PSPDEV" ]]; then
  PSPDEV="$(cd -- "$PSPDEV" && pwd)"
  export PSPDEV
  export PATH="$PSPDEV/bin:$PATH"
else
  die "Could not find PSPDEV. Looked for \$HOME/pspdev, /home/\$USER/pspdev, /usr/local/pspdev, and /opt/pspdev. Set PSPDEV explicitly only if it is installed elsewhere."
fi

for tool in psp-gcc psp-prxgen psp-build-exports psp-fixup-imports mksfoex pack-pbp xxd cmake; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool not found. Check PSPDEV=$PSPDEV and PATH."
done

say "Configuring $APP"
rm -rf "$BUILD_DIR" "$STANDALONE_BUILD_DIR"
cmake -S "$ROOT" -B "$BUILD_DIR" \
  -DCMAKE_TOOLCHAIN_FILE="$PSPDEV/psp/share/pspdev.cmake" \
  -DBUILD_PSPLINK=ON

say "Building the PSPLink PRX and the kernel helper PRX"
cmake --build "$BUILD_DIR" --parallel "${JOBS:-2}"

APP_BUILD="$BUILD_DIR/app"
APP_PRX="$(find "$APP_BUILD" -maxdepth 3 -type f -name '*.prx' -print -quit)"
KCALL_PRX="$BUILD_DIR/kernel/kcall.prx"
[[ -n "$APP_PRX" && -s "$APP_PRX" ]] || die "App PRX not found under $APP_BUILD. Inspect the CMake build output."
[[ -s "$KCALL_PRX" ]] || die "The kernel/kcall PRX was not produced."

say "Building a separate standalone EBOOT.PBP from the ELF (not the PSPLink PRX)"
cmake -S "$ROOT" -B "$STANDALONE_BUILD_DIR" \
  -DCMAKE_TOOLCHAIN_FILE="$PSPDEV/psp/share/pspdev.cmake" \
  -DBUILD_STANDALONE=ON
cmake --build "$STANDALONE_BUILD_DIR" --parallel "${JOBS:-2}"
STANDALONE_APP_BUILD="$STANDALONE_BUILD_DIR/app"
APP_PBP="$(find "$STANDALONE_APP_BUILD" -maxdepth 3 -type f -name 'EBOOT.PBP' -print -quit)"
[[ -n "$APP_PBP" && -s "$APP_PBP" ]] || die "Standalone EBOOT.PBP not found under $STANDALONE_APP_BUILD."

# Keep earlier test data (kirk-trng.log, kirk-trng-runNN.bin) across launches;
# only the build artifacts are replaced.
mkdir -p "$HOST_DIR"
rm -f "$HOST_DIR/$APP.prx" "$HOST_DIR/kcall.prx" "$HOST_DIR/EBOOT.PBP" \
      "$HOST_DIR/$APP.elf" "$HOST_DIR/LICENSE.md"
cp "$APP_PRX" "$HOST_DIR/$APP.prx"
cp "$KCALL_PRX" "$HOST_DIR/kcall.prx"
cp "$APP_PBP" "$HOST_DIR/EBOOT.PBP"
# Ready-to-copy Memory Stick layout; standalone runtime files use paths relative to the EBOOT folder.
MEMSTICK_GAME_DIR="$ROOT/dist/memstick/PSP/GAME/KIRK-TRNG"
rm -rf "$MEMSTICK_GAME_DIR"
mkdir -p "$MEMSTICK_GAME_DIR"
cp "$APP_PBP" "$MEMSTICK_GAME_DIR/EBOOT.PBP"
# Keep the unstripped PSPLink app ELF next to the PRX for symbolization.
APP_ELF="$(find "$APP_BUILD" -maxdepth 3 -type f \( -name '*.elf' -o -name "$APP" \) -print -quit)"
if [[ -n "$APP_ELF" && -s "$APP_ELF" ]]; then cp "$APP_ELF" "$HOST_DIR/$APP.elf"; fi
cp "$ROOT/LICENSE.md" "$HOST_DIR/LICENSE.md"

say "Built PSPLink and standalone files:"
ls -lh "$HOST_DIR"
say "Standalone Memory Stick copy: $MEMSTICK_GAME_DIR/EBOOT.PBP"
if [[ "$MODE" == "--build-only" ]]; then
  say "Build-only requested; output is $HOST_DIR"
  exit 0
fi

USBHOSTFS="$(command -v usbhostfs_pc || true)"
PSPSH="$(command -v pspsh || true)"
[[ -n "$USBHOSTFS" ]] || die "usbhostfs_pc not found in PSPDEV/bin."
[[ -n "$PSPSH" ]] || die "pspsh not found in PSPDEV/bin."
command -v timeout >/dev/null 2>&1 || die "timeout command not found."

# This invokes Windows PowerShell/usbipd-win from WSL2, requests elevation
# when bind/attach is needed, and waits until the PSP USB device is visible.
if is_wsl; then ensure_wsl_psp_attached; fi

HOSTFS_LOG="$HOST_DIR/usbhostfs.log"
RUNTIME_LOG="$HOST_DIR/$APP.log"
# host0:/ maps directly to HOST_DIR. Pre-create the runtime log so tail can
# follow it immediately when the PSP process opens/truncates it.
touch "$RUNTIME_LOG"
# The app appends to the log; follow only what this launch adds.
LOG_START_LINE=$(( $(wc -l < "$RUNTIME_LOG") + 1 ))
SUDO=()
if [[ "$(uname -s)" == Linux && "${EUID:-$(id -u)}" -ne 0 && "${USBHOSTFS_SUDO:-1}" != 0 ]]; then
  command -v sudo >/dev/null 2>&1 || die "sudo is needed to access USB (or set USBHOSTFS_SUDO=0 if your udev rules allow it)."
  sudo -v
  SUDO=(sudo)
fi

say "Starting usbhostfs_pc on port $PORT (host0:/ = $HOST_DIR)"
( cd "$HOST_DIR" && exec "${SUDO[@]}" "$USBHOSTFS" -v -b "$PORT" ) >"$HOSTFS_LOG" 2>&1 &
HOSTFS_PID=$!
LOG_TAIL_PID=""
cleanup() {
  if [[ -n "$LOG_TAIL_PID" ]]; then
    kill "$LOG_TAIL_PID" 2>/dev/null || true
    wait "$LOG_TAIL_PID" 2>/dev/null || true
  fi
  kill "$HOSTFS_PID" 2>/dev/null || true
  wait "$HOSTFS_PID" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

say "Waiting for PSPLink on port $PORT; start PSPLink on the PSP and connect USB."
CONNECTED=0
for _ in $(seq 1 60); do
  if ! kill -0 "$HOSTFS_PID" 2>/dev/null; then
    cat "$HOSTFS_LOG" >&2 || true
    die "usbhostfs_pc exited before PSPLink connected."
  fi
  if timeout 3 "$PSPSH" -p "$PORT" -e "modlist" >/dev/null 2>&1; then
    CONNECTED=1
    break
  fi
  sleep 1
done
[[ "$CONNECTED" == 1 ]] || { cat "$HOSTFS_LOG" >&2 || true; die "PSPLink did not answer on port $PORT. Check USB passthrough and the PSPLink app."; }

say "Loading user PRX: host0:/$APP.prx"
LOAD_OUTPUT="$("$PSPSH" -p "$PORT" -e "ldstart host0:/$APP.prx" 2>&1 || true)"
printf '%s\n' "$LOAD_OUTPUT"
if grep -qiE '(^|[^a-z])(error|fail(ed)?)([^a-z]|$)' <<<"$LOAD_OUTPUT"; then
  "$PSPSH" -p "$PORT" -e "modlist" 2>&1 || true
  die "PSPLink reported a load failure. See the output above."
fi

say "App launched through PSPLink. This PRX writes its embedded helper to host0:/kcall.prx."
say "Runtime log on Windows/WSL: $RUNTIME_LOG (PSP path: host0:/$APP.log)"
say "Following $APP.log below; log lines are written directly by the PSP app."
say "Test data is written to $HOST_DIR/kirk-trng-runNN.bin (new NN each launch)."
tail -n "+$LOG_START_LINE" -F "$RUNTIME_LOG" &
LOG_TAIL_PID=$!
say "Leave this terminal open to keep hostfs available. Press HOME on the PSP, then Ctrl-C here."
say "For a live PSPLink prompt in another terminal: pspsh -p $PORT"
while kill -0 "$HOSTFS_PID" 2>/dev/null; do sleep 1; done
