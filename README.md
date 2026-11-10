# KIRK hardware-TRNG sample EBOOT

Standalone **kernel-mode EBOOT.PBP** plus PRX test variants for a real PSP/CFW environment. It calls stock KIRK host command `0x0F` and writes 32 returned 20-byte blocks (640 bytes) to `KIRKTRNG.BIN` beside the EBOOT (or into `host0:/` during PSPLink tests).

## Important display fix

The EBOOT declares `PSP_MODULE_KERNEL` and `PSP_MAIN_THREAD_ATTR(0)`. The original code used `pspDebugScreenPrintf()`, which PSPSDK documents as the normal **user-mode** formatter. The matching kernel-mode API is `pspDebugScreenKprintf()`. All on-screen output now uses the kernel formatter. This is the primary source-level issue consistent with the reported symptom: code and controller polling can continue while the user-mode debug-print path produces no visible text in a kernel-mode app.

The PRX build now defines the required `module_start()` entry point. The normal EBOOT uses the Memory Stick path and exits through `sceKernelExitGame()`; the automated PSPLink test PRX writes to `host0:/` and returns from `module_start()` instead of terminating PSPLink. The display initialization, screen mode query, banner, sampling steps, file operations, controller-state changes, and exit path are separately logged so a hardware run can confirm exactly how far execution gets.

## KIRK command behavior

The program calls the stock firmware export:

- module/library: `semaphore:semaphore`
- NID: `0x4C537C72`
- function: `sceUtilsBufferCopyWithRange`
- KIRK command: `0x0F` (SEED)

It does not invoke command `0x0E`, libc RNG, timer entropy, or a fallback entropy source.

The KIRK ROM analysis used to establish the command behavior is described in [research/kirk-rom-analysis.md](research/kirk-rom-analysis.md). The `ProximaV/kirk` reference is an IDA Pro KIRK processor module, not a runtime library:

- https://github.com/ProximaV/kirk

Each successful command returns 20 bytes of KIRK-conditioned state derived from the physical 256-bit TRNG sample. The program checks that the request counter and returned state changed before accepting the block.

## Diagnostic logging

The program appends to `KIRKTRNG.LOG` in the same directory as `EBOOT.PBP`. If `argv[0]` does not provide a usable directory, it falls back to `ms0:/KIRKTRNG.LOG`.

The log records:

- startup arguments, firmware devkit version, thread ID, buffer addresses and sizes;
- exception-handler lookup/load/start results;
- debug-screen initialization checkpoints and the active display mode;
- every KIRK command's start/end status, cache-maintenance checkpoints, request counter before/after, and buffer-validation results;
- output-file open/write/close/remove results and byte offsets;
- controller read failures and button-state transitions;
- an automatic exception report, including EPC, Cause, Status, BadVAddr, HI/LO, all GPRs, FPU register bit patterns, and an explicit note that the upstream PRX does not capture supplemental CP0 fields.

The log includes a hex dump of the complete 28-byte KIRK request and response for every sample, including the 20-byte conditioned state. Those bytes also go to `KIRKTRNG.BIN`; treat `KIRKTRNG.LOG` as sensitive diagnostic output and do not publish it if these samples are used as cryptographic entropy.

Logging uses PSP file I/O and a small in-file formatter. This is a kernel PRX and intentionally does not link Newlib `-lc`: that library pulls user-mode stdio, double-precision math, lock hooks, and syscall stubs (`_read`, `_write`, `_sbrk`, `_exit`, etc.) that the kernel module does not provide. `pspDebugScreenKprintf()` uses the kernel `prnt()` path rather than `vsnprintf()`. `pspDebugScreenInit()` imports `sceGeEdramGetAddr`, so `-lpspge_driver` (the kernel `sceGe_driver` import library, not user-mode `-lpspge`) is explicitly linked after the kernel defaults. If the EBOOT-directory log cannot be opened, it retries `ms0:/KIRKTRNG.LOG`. The build keeps debug symbols in `kirk-trng.elf` and emits `kirk-trng.map`; retain both when sharing a crash log so EPC/return addresses can be mapped back to code.

## Exception handler integration

The app first looks for `exception.prx` beside `EBOOT.PBP`. When present, it loads the PRX using the same kernel-partition loading convention as PSP-Archive's sample and passes this app's exception callback and register block. The callback immediately writes the full report to `KIRKTRNG.LOG`; it does not depend on pressing X to save a separate file.

Upstream reference:

- https://github.com/PSP-Archive/exceptionHandler

The upstream README describes building `exception.prx` from `prx/` and placing it beside the EBOOT. The app deliberately does not fall back to `pspDebugInstallErrorHandler()`: the PSPSDK default exception dumper references the user-mode `pspDebugScreenPrintf()`/Newlib path, which is not appropriate for this kernel PRX. If the upstream PRX is missing or fails to register, the app logs that fact and continues without exception capture. The automated build fetches and stages the upstream PRX. To build it automatically as part of this project, fetch the upstream source into the expected directory:

```sh
make fetch-exception-handler
make
```

Alternatively, clone it manually:

```sh
mkdir -p third_party
git clone https://github.com/PSP-Archive/exceptionHandler.git third_party/exceptionHandler
make
```

The upstream repository labels this handler for Kernel 3.71; its PRX selects the post-3.71 default-exception-handler registration path on newer firmware. That is source-level compatibility evidence, not hardware verification on 6.60. The app records loader and registration errors; it does not install a PSPSDK fallback if the upstream PRX is absent or fails to load/start.

## Automated build and PSPLINK test workflow

Two scripts do the setup/build and the hardware test. Run them from the project root:

```sh
./scripts/build.sh
./scripts/test-psplink.sh
```

`build.sh` does the following:

1. Uses an existing `PSPDEV` SDK if available. Otherwise, it downloads and SHA-256-verifies the official PSPDEV **prebuilt binary bundle** for Linux or macOS. It does not build the compiler toolchain from source.
2. Downloads and SHA-256-verifies the official PSPLink v3.2.1 `psplink.zip` release for the PSP. It does **not** compile PSPLINK. The PC-side `pspsh` and `usbhostfs_pc` executables are taken from the already-built PSPDEV prebuilt bundle; the dedicated upstream Windows PC-tools asset is fetched when using a native Windows SDK.
3. Clones `PSP-Archive/exceptionHandler` and builds its `prx/exception.prx` using the installed PSPDEV/PSPSDK.
4. Builds three distinct kernel-mode PRXs and EBOOTs: `kirk-trng` (normal app), `kirk-trng-test` (automatically exits after the smoke test), and `kirk-exception-probe` (intentionally executes a MIPS BREAK instruction to test exception capture).
5. Produces a ready-to-copy Memory Stick layout under `dist/psp-memory-stick/` and, when `zip` is installed, `dist/psp-memory-stick.zip`.
6. Saves the full build transcript to `.tools/logs/build.log`.

The normal EBOOT and `exception.prx` are staged at `dist/psp-memory-stick/PSP/GAME/KIRKTRNG/`. PSPLink is staged at `dist/psp-memory-stick/PSP/GAME/psplink/`.

### One unavoidable PSP-side action

A PC script cannot boot a PSP homebrew application before the PSP is running PSPLINK. After `build.sh` completes, copy the contents of `dist/psp-memory-stick/` to the Memory Stick root (or extract `dist/psp-memory-stick.zip` there), start **PSPLink** from Game → Memory Stick, and connect USB. This is the only manual startup step.

### Run the automated test

```sh
./scripts/test-psplink.sh
```

The test script:

- on WSL2, checks whether the PSP Type-B device (`054c:01c9`) is visible inside Linux; if Windows sees it but WSL does not, it queries `usbipd list`, requests one Windows UAC elevation, binds the device if necessary, and runs `usbipd attach --wsl --busid BUSID -a` automatically;
- starts `usbhostfs_pc -v` with `dist/host-run/` as the `host0:/` root and streams its connection output to the terminal as well as saving it;
- waits for the PSPLink USB connection and verifies it with `pspsh -p 10000 -e "modlist"`;
- loads `host0:/kirk-trng-test.prx` using PSPLINK's non-interactive `pspsh -e "ldstart host0:/kirk-trng-test.prx"` command mode;
- applies a 180-second timeout instead of hanging forever if the sample stops responding;
- checks for all 32 successful samples, the 640-byte output file, and the final log marker;
- saves PC-side output in `dist/test-logs/`.

On native Linux, the runner uses `sudo` for the USB daemon only (the rest of the script stays under your user) and prompts for your password once. To use a udev rule and avoid `sudo`, set `USBHOSTFS_SUDO=0`. The rule is documented in the [official Linux setup guide](https://pspdev.github.io/psplink/linux.html).

On WSL2, the USB cable being plugged into Windows is not enough: USB/IP passthrough must expose the PSP to the WSL Linux kernel. The runner first checks whether the PSP is already visible in Linux. If not, it resolves `usbipd.exe` (including its standard install location); when usbipd-win is missing and `winget` is available, it offers the official interactive `winget install --interactive --exact dorssel.usbipd-win` installation and then performs the bind/attach flow. If `winget` is unavailable, install usbipd-win from the [official releases](https://github.com/dorssel/usbipd-win/releases) and rerun. The Windows-side PSP Type-B driver setup (Zadig/libusb-win32) is still a one-time prerequisite; see the [official PSPDEV WSL instructions](https://pspdev.github.io/psplink/windows.html). If Windows `usbipd list` does not show `PSP Type B` / `054c:01c9`, fix that driver/device enumeration before running the test.

To deliberately test exception capture as well:

```sh
./scripts/test-psplink.sh --exception-probe
```

After the normal smoke test, this runs `kirk-exception-probe.prx`, which intentionally raises a BREAK exception. The callback should write the full register report to `dist/host-run/KIRKTRNG.LOG`; press X or O on the PSP to close the exception screen. The upstream handler exits the running app after the exception screen, so this final probe may disconnect PSPLink. This is an intentional crash of the probe PRX only, not the regular sample.

Important files after testing:

- `dist/host-run/KIRKTRNG.LOG` — full diagnostic log, including register report if the probe ran.
- `dist/host-run/KIRKTRNG.BIN` — 640-byte test output.
- `dist/test-logs/usbhostfs_pc.log` — USB host daemon output.
- `dist/test-logs/pspsh-run.log` — PSPLINK command output.
- `dist/host-run/kirk-trng-test.elf` and `kirk-trng-test.map` — symbols/map for address resolution.

The log includes generated random output; keep it private.

### Platform notes

- Linux/macOS: the script downloads the matching official PSPDEV prebuilt bundle, which includes the prebuilt `pspsh` and `usbhostfs_pc` host tools. PSPLINK itself is not compiled.
- Windows: use WSL2 Ubuntu for the whole workflow. The official v3.2.1 release has a separate Windows PC-tools zip, but the bootstrap script does not download or compile a native Windows PSPDEV toolchain.
- Set `PSPDEV=/path/to/pspdev` to use an existing installation. Set `PSPDEV_BOOTSTRAP=0` or pass `--no-bootstrap` to disable downloading PSPDEV.
- The scripts pin PSPLink to v3.2.1 and PSPDEV to v20261101 so a future upstream release cannot silently change the test environment. Override `PSPLINK_VERSION` or `PSPDEV_RELEASE` only if you also update the matching SHA-256 values in `scripts/common.sh`.

## Validation status

This environment does not contain `psp-gcc`/`psp-config` or a PSP, so I cannot produce or hardware-test `EBOOT.PBP` here. The source is instrumented and statically reviewed, but the primary display fix and exception path still need a real-device build/run to verify.
