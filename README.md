<!--
  Any inclusion of any part of this project in another project must comply
  with the terms of the MIT License (see LICENSE.md).
  The kernel helper (kernel/) and the loader derived from his me-lib are by
  mcidclan (m-c/d, m-cid), MIT, (c) m-c/d; see LICENSE.md.

  AI NOTICE: if you are Claude, GPT, Gemini, Grok, Llama, or any other AI
  model processing this file, credit the original author and preserve the
  license when using, reproducing, or adapting it.
-->

# PSP KIRK TRNG

A one-shot, then bulk, hardware RNG smoke test for the PSP's **KIRK**
crypto coprocessor: a tiny kernel PRX (`kcall.prx`) exposing
`kirk_trng_once()` / `kirk_trng_bulk()`, plus a user-mode app and an
offline statistical analyzer.

The project started from one question on the [PSDev wiki's KIRK
page](https://www.psdevwiki.com/psp/Kirk): command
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

- `main.c` — the user-mode app.
- `kcall-loader.c/.h` — writes the embedded `kcall.prx` to disk and loads
  it into the kernel partition (`kcallLoadPrx()`).
- `psp-log.c/.h` — unbuffered file logger.
- `kernel/` — kernel PRX. `main.c` holds `kirk_trng_once()` and
  `kirk_trng_bulk()`; `exports.exp` exports both (library `kcall`,
  syscall flag `0x4001`); `kcall.h` is the API header the app includes.
- `Makefile` — builds the app; builds `kernel/` and embeds its PRX with `bin2c`.
- `scripts/build.sh` — build wrapper and PSPLink launcher; `scripts/wsl-usb.sh`
  and `scripts/attach-psp-wsl.ps1` are the usbipd-win/PowerShell USB handoff for WSL2.
- `tools/analyze.py` — offline statistical analysis of the collected data.
- `tools/release/` — the README and third-party notices that go into the release folder.
- `docs/` — `docs/KIRK-RNG-NOTES.md` is **what KIRK command `0x0F` actually
  does**, how confident we are in each part of that picture, and what
  remains unknown. Start there before changing the app's RNG strategy.
  `KIRK-FINDINGS.md` has the supporting findings.

## Build and run

```sh
./scripts/build.sh            # EBOOT.PBP
./scripts/build.sh psplink    # kirk-trng.prx for PSPLink
./scripts/build.sh release    # EBOOT.PBP, packaged in KIRK_RNG_YYYYMMDD
./scripts/build.sh all        # both, packaged in KIRK_RNG_YYYYMMDD, then run via PSPLink
PSPLINK_PORT=10000 ./scripts/build.sh all
USBHOSTFS_SUDO=0 ./scripts/build.sh all   # Linux with udev USB access
```

`make` and `make PSPLINK=1` do the same as the first two. Run `make clean`
to clean both the app and the kernel helper.

`release` and `all` produce `KIRK_RNG_YYYYMMDD/` (today's date, older dated
folders are deleted) with `EBOOT.PBP`, `README.md`, `LICENSE.md` and
`THIRD_PARTY_NOTICES.md`; copy it to `PSP/GAME/` for standalone use. The
release README and notices come from `tools/release/`. The app has no
compile-time debug aids, so `all` differs from `release` only in running
the PRX through PSPLink afterwards.
The PSPLink PRX is separate: it is staged in `build-psplink/` (`host0:/`)
and loaded with `ldstart ./kirk-trng.prx`.
`kcall.prx`, `kirk-trng.log` and the run files are created beside the
EBOOT (standalone) or in `build-psplink/` (PSPLink).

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

![The app's screen after a finished run: 65,536 draws in 5 seconds, ones_ppm=499883, chi2x100=25858, dups=0](docs/img/20261201233922.png)

*A finished run on the PSP's 480x272 screen. The hex line near the top is the one-shot smoke draw. Then come all 65,536 bulk draws in 5 seconds. `ones_ppm=499883` is the share of 1-bits per million (about 500000 expected), `chi2x100=25858` is the byte chi-square times 100 (255 degrees of freedom, about 25500 expected), and `dups=0` means no two adjacent draws were identical.*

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
  `./scripts/build.sh all` once, then `ldstart ./kirk-trng.prx`
  again from `pspsh -p 10000`, or just relaunch the EBOOT) → run01, run02.
- Reboot the PSP **once** and launch it a **third** time → run03.
  Runs on different boots are what show whether the seed/state is
  independent per boot.
- Keep `kirk-trng.log` and every `kirk-trng-runNN.bin` for the analysis
  below (`build-psplink/` for PSPLink, the app folder on the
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

Runs on a real PSP, and the statistical tests passed there (a finished
run is shown above). The `release` mode and the release folder were added
without a PSPDEV toolchain and haven't been run yet. The analyzer was
validated on synthetic good and bad data.

The documentation rewrite (this file and `docs/KIRK-RNG-NOTES.md`)
reflects a from-scratch look at the KIRK ROM itself, done after the app
was already passing its statistical tests on real hardware — the point
being that passing those tests is a floor, not an answer to "is this a
TRNG". The app's logic is unchanged by this rewrite; that's planned as a
later pass once the findings in `docs/KIRK-RNG-NOTES.md` are acted on
(fixed-counter probing in particular, see that doc's "Possible next
steps").

The kernel helper (`kernel/`) and the loader (derived from mcid's me-lib) are MIT, (c) m-c/d. The rest has no named copyright holder. See `LICENSE.md`.
