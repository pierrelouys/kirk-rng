# What was removed (and why it was safe)

## Removed (Media Engine only)
- `me-core*.{c,h}`, `me-core-mapping*`, `me-core-mapper.h`, `convert-mapping.awk`
  (ME core mapping tables and their converter)
- `me-lib.{c,h}`, `vme-lib.{c,h}`, `vme-*opcodes.h`, `dmacplus.h`,
  `hw-registers.h`, `context.S` (ME runtime, VME, DMAC, ME context switching)
- `samples/` except `poc`; `poc`'s ME code (`meLibOnProcess`, shared uncached
  memory, `meLibDefaultInit`, ME poll loop) removed, KIRK logic kept
- `kernel/main.c`: `kcall_2`/`kcall_3` (arbitrary kernel-call trampolines
  used only by the ME library) and `kinit` (patched the ME sysevent handler)
- `kernel/exports.exp`: the matching three exports
- old `README.md`, `PSPLINK-README.md`, `PATCH-NOTES.md`,
  `KIRK-ONE-SHOT-NOTES.md` (merged into the new `README.md`)
- CMake: `me-core`, `me-core-lib`, `me-core-mapper`, `vme-lib` targets and
  the install rules (nothing is installed to `$PSPDEV` any more, which also
  removes the stale-installed-header problem)

## Kept unchanged
- `kirk_trng_once()` and its resolver, byte-for-byte
- `kernel/CMakeLists.txt`, `kernel/gz4prx.py`, PRX generation/embedding flow
- `scripts/wsl-usb.sh`, `scripts/attach-psp-wsl.ps1` (byte-identical)
- `psp-log.c`, `LICENSE.md`, source copyright headers

## Renamed / adapted
- `meLibLoadPrx` -> `kcallLoadPrx` (same logic, same -3/-4 codes) in
  `kcall-loader.c`; macros `MECORE_*` -> `KIRK_*`
- CMake options `BUILD_PSPLINK_SAMPLE`/`BUILD_STANDALONE_SAMPLE`/`PSPLINK_SAMPLE`
  -> `BUILD_PSPLINK`/`BUILD_STANDALONE`; app target `kirk-trng`, log
  `kirk-trng.log`, memstick folder `KIRK-TRNG`
- `scripts/build-and-push.sh` and `build-samples.sh`: sample selector removed
- Kept the kernel module/library name `kcall` and `kcall.prx` on purpose

## Worth knowing
- `PSP_HEAP_SIZE_KB(-1024)` is kept as it was. The app no longer needs a big
  heap; if PSPLink ever returns 0x800200D9 (out of memory) while starting the
  PRX, shrinking it is the first thing to try.

## Added after the strip (statistical test)
- `kirk_trng_bulk()` kernel export (appended; `kirk_trng_once()` untouched)
- app collects 65,536 raw draws to `kirk-trng-runNN.bin`
- `pspLogOpenAppend()` in `psp-log.c`; `build-and-push.sh` keeps earlier
  `dist/` data and follows the appended log
- `tools/analyze.py`
