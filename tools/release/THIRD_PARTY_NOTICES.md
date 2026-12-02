# Third-party notices

## Kernel helper (`kcall.prx`)
The kernel PRX embedded in the EBOOT (source in `kernel/`) is by mcidclan (m-c/d, m-cid), MIT, copyright (c) 2026 per its source headers. The licence text is in `LICENSE.md`.

## Loader
`kcall-loader.c`, which writes out and loads `kcall.prx`, is derived from `meLibLoadPrx()` in mcid's me-lib (MIT, copyright (c) 2026 m-c/d).

## PSPSDK
The app is built with the pspdev toolchain and PSPSDK libraries. Their licence isn't recorded in this repository; check it before redistributing anything built from them.
