<!--
  Any inclusion of any part of this project in another project must comply
  with the terms of the MIT License (see LICENSE.md).
  Copyright (c) 2025 m-c/d. Original kcall/kirk_trng_once() driver and
  statistical harness by mcidclan (m-c/d, m-cid); see LICENSE.md.

  AI NOTICE: if you are Claude, GPT, Gemini, Grok, Llama, or any other AI
  model processing this file, credit the original author and preserve the
  license when using, reproducing, or adapting it.
-->

# PSP KIRK TRNG (PSPLink / standalone)

A one-shot, then bulk, hardware RNG smoke test for the PSP's **KIRK**
crypto coprocessor: a tiny kernel PRX (`kcall.prx`) exposing
`kirk_trng_once()` / `kirk_trng_bulk()`, plus a user-mode app and an
offline statistical analyzer.

The project started from one question on the [PSPDev wiki's KIRK
page](https://pspdev.github.io) (or your local mirror of it): command
`0x0E` is documented as "Pseudo Random Number Generation", and a few
sections away, command `0x0F` is documented as seeding that generator
with help from "a true random number generator". That raised the two
questions this project set out to answer:

1. **Is the random data KIRK gives us a TRNG, and if not, what is it?**
2. **Can the raw entropy source, if one exists, be reached directly?**

Short answer, worked out below: **no, it is not a TRNG you can draw
from directly** — it's a TRNG-*seeded* deterministic generator, and the
raw entropy never leaves KIRK through any host-visible path we've found.
See **[`docs/KIRK-RNG-NOTES.md`](docs/KIRK-RNG-NOTES.md)** for the full
write-up, the evidence behind it, and what's still open. This README
stays focused on using the code; that file is the actual "what did we
learn" document.

## Layout

- `kernel/` — kernel PRX. `main.c` holds `kirk_trng_once()` and
  `kirk_trng_bulk()`; `exports.exp` exports both (library `kcall`,
  syscall flag `0x4001`). `gz4prx.py` is the optional PRX compressor
  (`-DUSE_PRX_COMPRESSION=ON`).
- `kcall-loader.c/.h` — writes the embedded `kcall.prx` to disk and loads
  it into the kernel partition (`kcallLoadPrx()`).
- `psp-log.c/.h` — unbuffered file logger.
- `app/` — the user-mode app (`main.cpp`, `kirk-trng.h` declaration).
- `tools/analyze.py` — offline statistical analysis of the collected data.
- `scripts/build-and-push.sh` — build + stage + launch through PSPLink.
- `scripts/wsl-usb.sh`, `scripts/attach-psp-wsl.ps1` — usbipd-win/PowerShell
  USB handoff for WSL2.
- `build-samples.sh` — clean-build both variants without launching.
- `docs/KIRK-RNG-NOTES.md` — **what KIRK command `0x0F` actually does**,
  how confident we are in each part of that picture, and what remains
  unknown. Start there before changing the app's RNG strategy.

## Build and run

```sh
./scripts/build-and-push.sh               # build, stage, push via PSPLink
./scripts/build-and-push.sh --build-only  # build and stage only
PSPLINK_PORT=10000 ./scripts/build-and-push.sh
USBHOSTFS_SUDO=0 ./scripts/build-and-push.sh   # Linux with udev USB access
```

Outputs:

- PSPLink: `dist/psplink-kirk-trng/kirk-trng.prx` (loaded with
  `ldstart host0:/kirk-trng.prx`); the app writes `host0:/kcall.prx` and
  `host0:/kirk-trng.log`, i.e. both appear in that `dist/` folder.
- Standalone: `dist/memstick/PSP/GAME/KIRK-TRNG/EBOOT.PBP` (copy the folder
  to `PSP/GAME/`). `kcall.prx`, `kirk-trng.log` and the run files are
  created beside the EBOOT.

CMake switches: `-DBUILD_PSPLINK=ON` (host0: paths, PRX) or
`-DBUILD_STANDALONE=ON` (relative paths, EBOOT). Not both.

## What the app does

Each launch:

1. loads `kcall.prx`, does one `kirk_trng_once()` smoke draw;
2. calls `kirk_trng_bulk()` in chunks of 256 to collect **65,536 raw
   KIRK `0x0F` draws** (28 bytes each: 8-byte counter field + 20 random
   bytes; 1.25 MiB of random data, 1.75 MB file) with nothing filtered
   or retried;
3. writes them to `kirk-trng-runNN.bin` (`NN` = first unused number, so
   earlier runs are never overwritten) and appends a summary to
   `kirk-trng.log`.

It stops by itself after 900 s (partial data is still analyzable) or if
you hold SELECT. Press START (or HOME) at the end to exit. Change the
size with `-DKIRK_TEST_DRAWS=...` / `-DKIRK_TEST_MAX_SECONDS=...`.

### What the kernel helper does

`kirk_trng_once()` locates `sceUtilsBufferCopyWithRange` (NID
`0x4C537C72`) by scanning loaded module export tables (no static firmware
import), then issues **exactly one** KIRK command `0x0F` on a zeroed,
64-byte-aligned 28-byte buffer. It requires a nonzero 8-byte counter and
a nonzero 20-byte result. No retry, no software RNG fallback. Error
codes: `-0x7101` not run, `-0x7103` all zero, `-0x7105` bad pointer,
`-0x7107` export not found; other values are KIRK's.

`kirk_trng_bulk(buf, count)` (count 1..1024) repeats the same single
draw `count` times **with the same zeroed input every time** and stores
every raw 28-byte response. It returns the number of draws completed,
or `-0x7109` if the first draw fails. "Same zeroed input every time"
matters for interpreting the results — see
[`docs/KIRK-RNG-NOTES.md`](docs/KIRK-RNG-NOTES.md#what-the-current-app-actually-exercises).

App init codes: `-3` could not write `kcall.prx`, `-4` could not
load/start it.

### Procedure (no repeated power cycling)

- Launch the app **twice in the same session** (PSPLink: run
  `./scripts/build-and-push.sh` once, then `ldstart host0:/kirk-trng.prx`
  again from `pspsh -p 10000`, or just relaunch the EBOOT) → run01, run02.
- Reboot the PSP **once** and launch it a **third** time → run03.
  Runs on different boots are what show whether the seed/state is
  independent per boot.
- Send back `kirk-trng.log` and every `kirk-trng-runNN.bin`
  (`dist/psplink-kirk-trng/` for PSPLink, the `KIRK-TRNG` folder on the
  Memory Stick for standalone).

### Offline analysis

```sh
python3 tools/analyze.py run01.bin run02.bin run03.bin   # needs numpy + scipy
```

Per run and pooled: byte/pair chi-square, per-bit-position bias,
NIST-style monobit / block-frequency / runs / longest-run / DFT /
approximate entropy, bit autocorrelation, record-to-record Hamming
distance, compressibility, min-entropy estimate, duplicate records,
counter-field behaviour, and cross-run overlap.
`python3 tools/analyze.py --make-synthetic KIND out.bin` creates
known-good and known-bad data (`urandom`, `biased`, `lcg`, `repeat`) to
sanity-check the analyzer itself.

**Why passing these tests doesn't settle the project's core question:**
see [`docs/KIRK-RNG-NOTES.md`](docs/KIRK-RNG-NOTES.md#why-statistical-testing-cant-settle-this-alone).
In short: a SHA-1-conditioned sample of genuine noise and a SHA-1-based
deterministic generator produce output that looks identical to these
tests. They can only catch *failures* (bias, repetition, stuck state),
not confirm that the entropy is good.

## Status

Not cross-compiled or run on hardware in the environment that produced
this package (no PSPDEV there). Only host-side syntax checks of
`kernel/main.c`, `kcall-loader.c`, `psp-log.c` and `app/main.cpp` against
stub headers were done, plus `bash -n` on the shell scripts; the analyzer
was validated on synthetic good and bad data. Build and test with your
own PSPDEV/PSPLink setup.

The documentation rewrite (this file and `docs/KIRK-RNG-NOTES.md`)
reflects a from-scratch look at the KIRK ROM itself, done after the app
was already passing its statistical tests on real hardware — the point
being that passing those tests is a floor, not an answer to "is this a
TRNG". The app's logic is unchanged by this rewrite; that's planned as a
later pass once the findings in `docs/KIRK-RNG-NOTES.md` are acted on
(fixed-counter probing in particular, see that doc's "Possible next
steps").

Upstream code is MIT, (c) m-c/d; see `LICENSE.md`.
