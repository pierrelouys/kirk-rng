#!/usr/bin/env bash
# scripts/build.sh            build EBOOT.PBP
# scripts/build.sh psplink    build kirk-trng.prx for PSPLink
# scripts/build.sh release    build EBOOT.PBP, package KIRK_RNG_YYYYMMDD/
# scripts/build.sh all        build both, package KIRK_RNG_YYYYMMDD/ (EBOOT), run the PRX through PSPLink
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$SCRIPT_DIR")"
APP="kirk-trng"
MODE="${1:-eboot}"
PORT="${PSPLINK_PORT:-10000}"
HOST="$ROOT/build-psplink"

say()  { printf '\033[1;34m[build]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[error]\033[0m %s\n' "$*" >&2; exit 1; }

case "$MODE" in
  eboot|psplink|release|all) ;;
  *) die "Usage: $0 [eboot|psplink|release|all]" ;;
esac

# shellcheck source=wsl-usb.sh
source "$SCRIPT_DIR/wsl-usb.sh"

if [[ -z "${PSPDEV:-}" ]]; then
  for candidate in "$HOME/pspdev" /usr/local/pspdev /opt/pspdev; do
    if [[ -x "$candidate/bin/psp-gcc" ]]; then PSPDEV="$candidate"; break; fi
  done
fi
[[ -n "${PSPDEV:-}" && -d "$PSPDEV" ]] || die "PSPDEV not set and no pspdev install found."
export PSPDEV
export PATH="$PSPDEV/bin:$PATH"

for tool in psp-gcc psp-config psp-prxgen psp-build-exports psp-fixup-imports mksfoex pack-pbp bin2c make; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool not found in $PSPDEV/bin."
done

build() {
  say "Building $1"
  if [[ "$1" == psplink ]]; then
    make -C "$ROOT" -j"${JOBS:-2}" PSPLINK=1
  else
    make -C "$ROOT" -j"${JOBS:-2}"
  fi
}

# Release folder: KIRK_RNG_YYYYMMDD, flat, never longer than 31 characters.
# Holds the EBOOT, README, LICENSE and third-party notices. The PRX is for
# PSPLink only and is never in it.
package_release() {
  local name="KIRK_RNG" stamp
  stamp="$(date +%Y%m%d)"
  (( ${#name} + 9 <= 31 )) || die "Release folder name would be longer than 31 characters."
  DIST="$ROOT/${name}_${stamp}"
  rm -rf "$ROOT/$name" "$ROOT/${name}"_[0-9]*
  mkdir -p "$DIST"
  cp "$ROOT/EBOOT.PBP" "$ROOT/LICENSE.md" "$DIST/"
  cp "$ROOT/tools/release/README.md" "$ROOT/tools/release/THIRD_PARTY_NOTICES.md" "$DIST/"
  say "Packaged: $DIST"
}

if [[ "$MODE" == eboot || "$MODE" == psplink ]]; then
  build "$MODE"
  exit 0
fi

if [[ "$MODE" == release ]]; then
  build eboot
  package_release
  exit 0
fi

# all: the PRX goes to its own host0: folder, never into the release folder.
mkdir -p "$HOST"
rm -f "$HOST/$APP.prx"
build psplink
cp "$ROOT/$APP.prx" "$HOST/"
build eboot
package_release

# Run through PSPLink; host0:/ is build-psplink/.
USBHOSTFS="$(command -v usbhostfs_pc || true)"
PSPSH="$(command -v pspsh || true)"
[[ -n "$USBHOSTFS" ]] || die "usbhostfs_pc not found."
[[ -n "$PSPSH" ]] || die "pspsh not found."

if is_wsl; then ensure_wsl_psp_attached; fi

SUDO=()
if [[ "$(uname -s)" == Linux && "${EUID:-$(id -u)}" -ne 0 && "${USBHOSTFS_SUDO:-1}" != 0 ]]; then
  command -v sudo >/dev/null 2>&1 || die "sudo is needed for USB access (or set USBHOSTFS_SUDO=0)."
  sudo -v
  SUDO=(sudo)
fi

LOG="$HOST/$APP.log"
touch "$LOG"
LOG_START=$(( $(wc -l < "$LOG") + 1 ))

say "Starting usbhostfs_pc on port $PORT (host0:/ = $HOST)"
( cd "$HOST" && exec "${SUDO[@]}" "$USBHOSTFS" -v -b "$PORT" ) >"$HOST/usbhostfs.log" 2>&1 &
HOSTFS_PID=$!
TAIL_PID=""
cleanup() {
  [[ -z "$TAIL_PID" ]] || kill "$TAIL_PID" 2>/dev/null || true
  kill "$HOSTFS_PID" 2>/dev/null || true
  wait 2>/dev/null || true
}
trap cleanup EXIT INT TERM

say "Waiting for PSPLink on port $PORT; start PSPLink on the PSP and connect USB."
connected=0
for _ in $(seq 1 60); do
  kill -0 "$HOSTFS_PID" 2>/dev/null || { cat "$HOST/usbhostfs.log" >&2; die "usbhostfs_pc exited early."; }
  if timeout 3 "$PSPSH" -p "$PORT" -e "modlist" >/dev/null 2>&1; then connected=1; break; fi
  sleep 1
done
[[ "$connected" == 1 ]] || die "PSPLink did not answer on port $PORT."

say "Loading $APP.prx from host0:/"
"$PSPSH" -p "$PORT" -e "cd host0:/" >/dev/null 2>&1 || true
out="$("$PSPSH" -p "$PORT" -e "ldstart ./$APP.prx" 2>&1 || true)"
printf '%s\n' "$out"
if grep -qiE '(^|[^a-z])(error|fail(ed)?)([^a-z]|$)' <<<"$out"; then
  die "PSPLink reported a load failure."
fi

say "Following $LOG. Ctrl-C to stop; pspsh -p $PORT for a prompt."
tail -n "+$LOG_START" -F "$LOG" &
TAIL_PID=$!
while kill -0 "$HOSTFS_PID" 2>/dev/null; do sleep 1; done
