#!/usr/bin/env bash
# Run the auto-exit KIRK smoke test through PSPLink, preserve logs even when
# the app hangs/crashes, and optionally verify the exception callback itself.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"

PROBE=0
for arg in "$@"; do
    case "$arg" in
        --exception-probe) PROBE=1 ;;
        -h|--help)
            cat <<'USAGE'
Usage: ./scripts/test-psplink.sh [--exception-probe]

Starts usbhostfs_pc, waits for the PSP already running PSPLink, launches the
KIRK auto-test PRX, and checks the 32 KIRK calls plus the 640-byte output.

--exception-probe also launches a separate PRX that intentionally executes a
MIPS BREAK instruction, then verifies that the exception callback persisted
its register report. Press X or O on the PSP when the exception screen appears.

Linux USB permissions: by default the script runs usbhostfs_pc through sudo
(with one password prompt). Set USBHOSTFS_SUDO=0 to use current-user USB access
instead (for example, after installing the PSPLink udev rule).
USAGE
            exit 0
            ;;
        *) die "Unknown argument: $arg" ;;
    esac
done

need_cmd timeout
need_cmd tee
[[ -d "$DIST_DIR/host-run" ]] || die "No dist/host-run directory. Run ./scripts/build.sh first."
HOST_RUN="$DIST_DIR/host-run"
LOG_DIR="$DIST_DIR/test-logs"
mkdir -p "$LOG_DIR"

if [[ -f "$TOOLS_DIR/pspdev-root" ]]; then
    PSPDEV="$(cat "$TOOLS_DIR/pspdev-root")"
    export PSPDEV
    export PATH="$PSPDEV/bin:$PATH"
fi

USBHOSTFS_BIN="${USBHOSTFS_BIN:-}"
PSPSH_BIN="${PSPSH_BIN:-}"
if [[ -z "$USBHOSTFS_BIN" && -f "$TOOLS_DIR/usbhostfs-path" ]]; then USBHOSTFS_BIN="$(cat "$TOOLS_DIR/usbhostfs-path")"; fi
if [[ -z "$PSPSH_BIN" && -f "$TOOLS_DIR/pspsh-path" ]]; then PSPSH_BIN="$(cat "$TOOLS_DIR/pspsh-path")"; fi
USBHOSTFS_BIN="${USBHOSTFS_BIN:-$(command -v usbhostfs_pc 2>/dev/null || true)}"
PSPSH_BIN="${PSPSH_BIN:-$(command -v pspsh 2>/dev/null || true)}"
[[ -n "$USBHOSTFS_BIN" && -x "$USBHOSTFS_BIN" ]] || die "usbhostfs_pc not found. Re-run build.sh or set USBHOSTFS_BIN=/path/to/usbhostfs_pc."
[[ -n "$PSPSH_BIN" && -x "$PSPSH_BIN" ]] || die "pspsh not found. Re-run build.sh or set PSPSH_BIN=/path/to/pspsh."

[[ -s "$HOST_RUN/kirk-trng-test.prx" ]] || die "kirk-trng-test.prx missing; run build.sh"
[[ -s "$HOST_RUN/kirk-exception-probe.prx" ]] || die "kirk-exception-probe.prx missing; run build.sh"
[[ -s "$HOST_RUN/exception.prx" ]] || warn "exception.prx missing; the sample will run without exception capture"
# In WSL, a physically connected PSP is not automatically visible to Linux.
# Attach it through Windows usbipd before starting the Linux USB daemon.
if is_wsl; then
    ensure_wsl_psp_attached
fi

KIRK_LOG="$HOST_RUN/KIRKTRNG.LOG"
KIRK_BIN="$HOST_RUN/KIRKTRNG.BIN"
rm -f "$KIRK_LOG" "$KIRK_BIN"
rm -f "$LOG_DIR/usbhostfs_pc.log" "$LOG_DIR/pspsh-connect.log" "$LOG_DIR/pspsh-run.log" "$LOG_DIR/pspsh-module-cleanup.log" "$LOG_DIR/pspsh-exception-probe.log"

USBHOSTFS_PID=""
cleanup() {
    if [[ -n "$USBHOSTFS_PID" ]] && kill -0 "$USBHOSTFS_PID" 2>/dev/null; then
        kill "$USBHOSTFS_PID" 2>/dev/null || true
        wait "$USBHOSTFS_PID" 2>/dev/null || true
    fi
}
trap cleanup EXIT INT TERM

HOSTFS_SUDO=0
if [[ "$(uname -s)" == Linux && "${EUID:-$(id -u)}" -ne 0 && "${USBHOSTFS_SUDO:-1}" != 0 ]]; then
    need_cmd sudo
    say "Authorizing sudo for usbhostfs_pc (the daemon only)"
    sudo -v
    HOSTFS_SUDO=1
fi

PSPLINK_PORT="${PSPLINK_PORT:-10000}"
say "Starting usbhostfs_pc -v on port $PSPLINK_PORT with host0:/ rooted at $HOST_RUN"
(
    cd "$HOST_RUN"
    if [[ "$HOSTFS_SUDO" == 1 ]]; then
        exec sudo -n "$USBHOSTFS_BIN" -v -b "$PSPLINK_PORT"
    else
        exec "$USBHOSTFS_BIN" -v -b "$PSPLINK_PORT"
    fi
) > >(tee "$LOG_DIR/usbhostfs_pc.log") 2>&1 &
USBHOSTFS_PID=$!

say "Waiting for the PSPLink USB handshake and pspsh shell on localhost:$PSPLINK_PORT."
say "Keep the PSP on the PSPLink screen (not the XMB USB Connection screen)."

connected=0
for attempt in $(seq 1 45); do
    if ! kill -0 "$USBHOSTFS_PID" 2>/dev/null; then
        cat "$LOG_DIR/usbhostfs_pc.log" >&2 || true
        if [[ "$(uname -s)" == Linux && "${EUID:-$(id -u)}" -ne 0 && "$HOSTFS_SUDO" == 0 ]]; then
            warn "On Linux, usbhostfs_pc may need USB device permissions. Retry with USBHOSTFS_SUDO=1."
        fi
        die "usbhostfs_pc exited unexpectedly"
    fi
    if timeout 3 "$PSPSH_BIN" -p "$PSPLINK_PORT" -e "modlist" >"$LOG_DIR/pspsh-connect.log" 2>&1; then
        connected=1
        break
    fi
    sleep 1
done
if [[ "$connected" != 1 ]]; then
    cat "$LOG_DIR/usbhostfs_pc.log" >&2 || true
    cat "$LOG_DIR/pspsh-connect.log" >&2 || true
    if [[ "$(uname -s)" == Linux && "${EUID:-$(id -u)}" -ne 0 && "$HOSTFS_SUDO" == 0 ]]; then
        warn "Linux USB access may require sudo. Retry with USBHOSTFS_SUDO=1, or install the PSPLink udev rule."
    fi
    if is_wsl && ! psp_usb_visible_in_linux; then
        die "The PSP is not visible to this WSL distro after the attach attempt. Check usbipd list in elevated Windows PowerShell, then re-run scripts/test-psplink.sh."
    fi
    say "Last usbhostfs_pc output:"
    tail -n 30 "$LOG_DIR/usbhostfs_pc.log" >&2 || true
    say "Last pspsh connection attempt:"
    cat "$LOG_DIR/pspsh-connect.log" >&2 || true
    die "USB device is present, but PSPLink did not answer on TCP port $PSPLINK_PORT. Confirm the PSP displays the PSPLink USB screen and inspect dist/test-logs/."
fi

say "PSPLink connected. The modlist handshake succeeded:"
cat "$LOG_DIR/pspsh-connect.log"
say "Launching auto-exit KIRK test PRX (180-second timeout)."
(
    cd "$HOST_RUN"
    "$PSPSH_BIN" -p "$PSPLINK_PORT" -e "ldstart host0:/kirk-trng-test.prx"
) >"$LOG_DIR/pspsh-run.log" 2>&1 &
RUN_PID=$!
PSPSH_RC=0
RUN_FINISHED=0
RUN_TIMED_OUT=0
for attempt in $(seq 1 180); do
    if [[ -s "$KIRK_LOG" ]] && grep -q 'FATAL PSP EXCEPTION' "$KIRK_LOG"; then
        warn "Exception callback fired during the normal smoke test. Register report is being persisted."
        break
    fi
    if ! kill -0 "$RUN_PID" 2>/dev/null; then
        wait "$RUN_PID" || PSPSH_RC=$?
        RUN_FINISHED=1
        break
    fi
    sleep 1
done
if [[ "$RUN_FINISHED" != 1 ]] && kill -0 "$RUN_PID" 2>/dev/null; then
    RUN_TIMED_OUT=1
    warn "PSPLink launch command did not return within 180 seconds; stopping the PC shell client, not resetting the PSP."
    kill "$RUN_PID" 2>/dev/null || true
    wait "$RUN_PID" 2>/dev/null || true
fi

# Wait briefly for hostfs to flush a just-closed file handle to the PC.
for attempt in $(seq 1 30); do
    if [[ -s "$KIRK_LOG" ]] && { grep -q 'AUTOTEST: sample path complete; returning from PRX module_start' "$KIRK_LOG" || grep -q 'FATAL PSP EXCEPTION' "$KIRK_LOG"; }; then
        break
    fi
    sleep 1
done

if [[ ! -s "$KIRK_LOG" ]]; then
    warn "No KIRKTRNG.LOG appeared in host0:/"
    cat "$LOG_DIR/pspsh-run.log" >&2 || true
    cat "$LOG_DIR/usbhostfs_pc.log" >&2 || true
    die "The PRX did not create its host0 log. The PSPLink output is in dist/test-logs/."
fi

say "Sample log captured: $KIRK_LOG"
if grep -q 'FATAL PSP EXCEPTION' "$KIRK_LOG"; then
    say "The exception callback captured a crash. Press X or O on the PSP to close its screen."
    for attempt in $(seq 1 90); do
        if grep -q 'exception screen exit requested' "$KIRK_LOG"; then
            break
        fi
        sleep 1
    done
    if [[ -n "${RUN_PID:-}" ]] && kill -0 "$RUN_PID" 2>/dev/null; then
        kill "$RUN_PID" 2>/dev/null || true
        wait "$RUN_PID" 2>/dev/null || true
    fi
    tail -n 100 "$KIRK_LOG"
    die "The normal sample raised a PSP exception. Register dump is saved in KIRKTRNG.LOG."
fi

sample_ok=1
grep -q 'sample\[31\] success' "$KIRK_LOG" || sample_ok=0
grep -q 'output complete .*bytes=640' "$KIRK_LOG" || sample_ok=0
grep -q 'AUTOTEST: sample path complete' "$KIRK_LOG" || sample_ok=0
grep -q 'AUTOTEST: sample path complete; returning from PRX module_start' "$KIRK_LOG" || sample_ok=0

if [[ -s "$KIRK_BIN" ]]; then
    bin_size="$(wc -c < "$KIRK_BIN" | tr -d '[:space:]')"
else
    bin_size=0
fi
[[ "$bin_size" == 640 ]] || sample_ok=0
[[ "$RUN_TIMED_OUT" == 0 ]] || sample_ok=0

if [[ "$sample_ok" == 1 ]]; then
    say "PASS: all 32 KIRK requests completed; output is exactly 640 bytes."
else
    warn "KIRK smoke test did not meet all success checks."
    tail -n 140 "$KIRK_LOG" >&2
    die "Smoke test failed (pspsh exit code $PSPSH_RC, timeout=$RUN_TIMED_OUT). Preserve dist/test-logs/ and dist/host-run/KIRKTRNG.LOG."
fi

# ldstart leaves a successfully started PRX resident. Unload the completed
# smoke-test module by the UID printed by PSPLink, before an optional second
# module is loaded for the exception probe. Do not guess a module name.
TEST_MODULE_UID="$(sed -nE 's/.*UID:[[:space:]]*(0[xX][0-9a-fA-F]+).*/\1/p' "$LOG_DIR/pspsh-run.log" | head -n 1)"
if [[ -n "$TEST_MODULE_UID" ]]; then
    if "$PSPSH_BIN" -p "$PSPLINK_PORT" -e "modstun $TEST_MODULE_UID" >"$LOG_DIR/pspsh-module-cleanup.log" 2>&1; then
        say "Unloaded smoke-test PRX $TEST_MODULE_UID"
    else
        warn "Could not unload smoke-test PRX $TEST_MODULE_UID; see dist/test-logs/pspsh-module-cleanup.log"
    fi
else
    warn "PSPLink did not print a module UID; the completed smoke-test PRX may remain loaded."
fi

if [[ "$PROBE" == 1 ]]; then
    if ! grep -q 'PSP-Archive exceptionHandler PRX installed' "$KIRK_LOG"; then
        tail -n 100 "$KIRK_LOG" >&2
        die "The upstream exceptionHandler PRX did not report successful registration; refusing to run an unhandled deliberate exception probe."
    fi
    say "Upstream exceptionHandler PRX registration confirmed."
    say "Launching the deliberate exception probe. The PSP should show the exception screen."
    (
        cd "$HOST_RUN"
        "$PSPSH_BIN" -p "$PSPLINK_PORT" -e "ldstart host0:/kirk-exception-probe.prx"
    ) >"$LOG_DIR/pspsh-exception-probe.log" 2>&1 &
    PROBE_PID=$!

    probe_seen=0
    for attempt in $(seq 1 60); do
        if grep -q 'FATAL PSP EXCEPTION' "$KIRK_LOG"; then
            probe_seen=1
            break
        fi
        if ! kill -0 "$PROBE_PID" 2>/dev/null; then
            break
        fi
        sleep 1
    done
    if [[ "$probe_seen" != 1 ]]; then
        cat "$LOG_DIR/pspsh-exception-probe.log" >&2 || true
        die "The deliberate exception was not recorded. PSPLINK may have intercepted it before the app handler."
    fi

    say "PASS: exception handler wrote the fatal register report to KIRKTRNG.LOG."
    say "Press X or O on the PSP to dismiss the exception screen. The probe may exit PSPLink."
    for attempt in $(seq 1 90); do
        if ! kill -0 "$PROBE_PID" 2>/dev/null; then
            break
        fi
        sleep 1
    done
    if kill -0 "$PROBE_PID" 2>/dev/null; then
        warn "pspsh remained blocked after the exception screen; stopping only the PC shell client."
        kill "$PROBE_PID" 2>/dev/null || true
    fi
    wait "$PROBE_PID" 2>/dev/null || true
fi

say "TEST COMPLETE"
say "  Diagnostic log: $KIRK_LOG"
say "  Binary output:  $KIRK_BIN"
say "  USB daemon:     $LOG_DIR/usbhostfs_pc.log"
say "  PSPLink output: $LOG_DIR/pspsh-run.log"
say "The diagnostic log includes generated random output; keep it private."
