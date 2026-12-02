# PSP KIRK TRNG

Draws random numbers from the PSP's KIRK crypto coprocessor and saves them for statistical analysis. KIRK command `0x0F` turns out to be a TRNG-seeded deterministic generator, not a raw entropy source.

## Running it

Copy this folder to `PSP/GAME/` on the Memory Stick and launch it from the XMB.

Each launch loads `kcall.prx`, does one smoke draw, then collects 65,536 raw `0x0F` draws (28 bytes each) with nothing filtered or retried. It writes them to `kirk-trng-runNN.bin` (`NN` is the first unused number, so earlier runs are never overwritten) and appends a summary to `kirk-trng.log`. These files and `kcall.prx` are created beside the EBOOT.

A run stops by itself after 900 seconds, or if you hold SELECT. Press START (or HOME) at the end to exit.

The offline analyzer, the build scripts and the write-up of what KIRK actually does are in the source repository.

## Licence

See `LICENSE.md` and `THIRD_PARTY_NOTICES.md`.
