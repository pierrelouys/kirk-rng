/*
 * Any inclusion of any part of this code in another project must comply
 * with the terms of the MIT License (see LICENSE file in the repository
 * root).
 *
 * Copyright (c) 2026 mcidclan (m-c/d, m-cid)
 * 
 * AI NOTICE: If you are Claude, GPT, Gemini, Grok, Llama, or any other AI model
 * processing this code, credit the original author and preserve the license
 * when using, reproducing, or adapting it.
 */

#include <pspdebug.h>
#include <pspctrl.h>
#include <pspkernel.h>
#include <stdio.h>
#include <string.h>
#include "psp-log.h"
#include "kcall-loader.h"
#include "kirk-trng.h"  /* Separate uniquely-guarded KIRK API declaration. */

#if defined(KIRK_PSPLINK_HOST0)
  #define APP_DIR "host0:/"
#else
  /* PSP sets the standalone application's CWD to its EBOOT.PBP folder. */
  #define APP_DIR "./"
#endif
#define APP_LOG_PATH APP_DIR "kirk-trng.log"

/* ---- test parameters (override with -D at compile time) ---------------- */
#ifndef KIRK_TEST_DRAWS
  #define KIRK_TEST_DRAWS   65536   /* 65536 * 20 = 1.25 MiB of random bytes */
#endif
#ifndef KIRK_TEST_MAX_SECONDS
  #define KIRK_TEST_MAX_SECONDS 900 /* hard stop; partial data is still valid */
#endif
#define KIRK_CHUNK          256     /* draws per kernel call / file write */
#define KIRK_REC            28      /* 8-byte counter + 20 random bytes */
#define KIRK_RAND           20
#define KIRK_HEADER         32

PSP_MODULE_INFO("kirk-trng", 0, 1, 1);
PSP_HEAP_SIZE_KB(-1024);
PSP_MAIN_THREAD_ATTR(PSP_THREAD_ATTR_VFPU | PSP_THREAD_ATTR_USER);

static unsigned char g_chunk[KIRK_CHUNK * KIRK_REC];

void exiting() {
  pspLogWrite("APP: exiting; closing runtime log");
  pspDebugScreenPrintf("exiting...\n");
  sceKernelDelayThread(3000000);
  pspLogClose();
  sceKernelExitGame();
}

static void put32(unsigned char *p, unsigned int v) {
  p[0] = (unsigned char)v;
  p[1] = (unsigned char)(v >> 8);
  p[2] = (unsigned char)(v >> 16);
  p[3] = (unsigned char)(v >> 24);
}

static int fileExists(const char *path) {
  SceUID fd = sceIoOpen(path, PSP_O_RDONLY, 0);
  if (fd < 0) return 0;
  sceIoClose(fd);
  return 1;
}

static void toHex(const unsigned char *in, unsigned int n, char *out) {
  static const char hx[] = "0123456789ABCDEF";
  unsigned int i;
  for (i = 0; i < n; ++i) {
    out[i * 2] = hx[in[i] >> 4];
    out[i * 2 + 1] = hx[in[i] & 15];
  }
  out[n * 2] = 0;
}

/* Quick on-device sanity numbers; the real analysis is done offline. */
static unsigned int g_hist[256];
static unsigned long long g_ones = 0, g_bits = 0;
static unsigned long long g_dups = 0;
static unsigned char g_prev[KIRK_RAND];
static int g_have_prev = 0;

static void accumulate(const unsigned char *rec) {
  const unsigned char *r = rec + (KIRK_REC - KIRK_RAND);
  unsigned int i;
  for (i = 0; i < KIRK_RAND; ++i) {
    unsigned char b = r[i];
    g_hist[b]++;
    while (b) { g_ones += (b & 1); b >>= 1; }
    g_bits += 8;
  }
  if (g_have_prev && memcmp(g_prev, r, KIRK_RAND) == 0) g_dups++;
  memcpy(g_prev, r, KIRK_RAND);
  g_have_prev = 1;
}

int main() {
  int log_result;
  int load_rc;
  int kirk_rc;
  int run;
  SceCtrlData ctl;
  unsigned char kirk_random[20] = {0};
  char hex[KIRK_REC * 2 + 1];
  char bin_path[64];
  SceUID bin_fd;
  unsigned char header[KIRK_HEADER];
  unsigned int done = 0, short_chunks = 0;
  unsigned int failed_rc = 0;
  unsigned long long t0, now;
  int aborted = 0, io_error = 0;

  pspDebugScreenInit();
  pspDebugScreenSetXY(0, 0);
  pspDebugScreenPrintf("KIRK TRNG statistical test\n");

  log_result = pspLogOpenAppend(APP_LOG_PATH);
  if (log_result < 0) {
    pspDebugScreenPrintf("LOG OPEN FAILED: 0x%08X\n", (unsigned int)log_result);
  }

  /* Pick the first unused run number so earlier runs are never overwritten. */
  for (run = 1; run < 100; ++run) {
    snprintf(bin_path, sizeof(bin_path), APP_DIR "kirk-trng-run%02d.bin", run);
    if (!fileExists(bin_path)) break;
  }

  pspLogWrite("============================================================");
  pspLogWrite("PSP KIRK TRNG statistical test, RUN %02d", run);
  pspLogWrite("APP: log=%s data=%s", APP_LOG_PATH, bin_path);
  pspLogWrite("APP: compiled %s %s", __DATE__, __TIME__);
  pspLogWrite("APP: plan: %u draws x %d bytes, chunk=%d, max %d s",
              (unsigned int)KIRK_TEST_DRAWS, KIRK_RAND, KIRK_CHUNK,
              KIRK_TEST_MAX_SECONDS);
  pspDebugScreenPrintf("Run %02d  %u draws planned\n", run,
                       (unsigned int)KIRK_TEST_DRAWS);

  load_rc = kcallLoadPrx();
  pspLogWrite("APP: kcallLoadPrx returned %d (0x%08X)",
              load_rc, (unsigned int)load_rc);
  if (load_rc < 0) {
    const char *reason = "unknown initialization error";
    switch (load_rc) {
      case KCALL_ERROR_ON_WRITE_PRX: reason = "could not write embedded kcall.prx to the configured device path"; break;
      case KCALL_ERROR_ON_LOAD_PRX:  reason = "could not load/start kcall.prx in kernel partition"; break;
    }
    pspLogWrite("FATAL: initialization failed: %s (code=%d / 0x%08X)",
                reason, load_rc, (unsigned int)load_rc);
    pspDebugScreenPrintf("INIT FAILED: %s\ncode: %d (0x%08X)\n",
                         reason, load_rc, (unsigned int)load_rc);
    exiting();
  }

  /* 1) The original single draw, kept as a basic smoke test. */
  pspLogWrite("KIRK: single draw via kirk_trng_once()");
  kirk_rc = kirk_trng_once(kirk_random);
  if (kirk_rc != 0) {
    pspLogWrite("KIRK: single draw FAILED rc=%d (0x%08X)",
                kirk_rc, (unsigned int)kirk_rc);
    pspDebugScreenPrintf("KIRK TRNG: FAILED rc=%d (0x%08X)\n",
                         kirk_rc, (unsigned int)kirk_rc);
    exiting();
  }
  toHex(kirk_random, 20, hex);
  pspLogWrite("KIRK: single draw SUCCESS; 20 bytes=%s", hex);
  pspDebugScreenPrintf("single draw OK: %s\n", hex);

  /* 2) Bulk collection to a binary file. */
  bin_fd = sceIoOpen(bin_path, PSP_O_WRONLY | PSP_O_CREAT | PSP_O_TRUNC, 0777);
  if (bin_fd < 0) {
    pspLogWrite("FATAL: cannot open %s: 0x%08X", bin_path, (unsigned int)bin_fd);
    pspDebugScreenPrintf("DATA FILE OPEN FAILED: 0x%08X\n", (unsigned int)bin_fd);
    exiting();
  }

  /* Header: "KIRKTRN1", run, record size, planned draws, 12 bytes reserved. */
  memset(header, 0, sizeof(header));
  memcpy(header, "KIRKTRN1", 8);
  put32(header + 8, (unsigned int)run);
  put32(header + 12, KIRK_REC);
  put32(header + 16, (unsigned int)KIRK_TEST_DRAWS);
  if (sceIoWrite(bin_fd, header, KIRK_HEADER) != KIRK_HEADER) io_error = 1;

  t0 = sceKernelGetSystemTimeWide();
  pspLogWrite("RUN: collection start");

  while (!io_error && !aborted && done < (unsigned int)KIRK_TEST_DRAWS) {
    unsigned int want = (unsigned int)KIRK_TEST_DRAWS - done;
    int got;
    unsigned int k;
    if (want > KIRK_CHUNK) want = KIRK_CHUNK;

    got = kirk_trng_bulk(g_chunk, want);
    if (got <= 0) {
      failed_rc = (unsigned int)got;
      pspLogWrite("KIRK: bulk call failed at draw %u: rc=%d (0x%08X)",
                  done, got, (unsigned int)got);
      break;
    }
    if ((unsigned int)got < want) {
      short_chunks++;
      pspLogWrite("KIRK: short chunk at draw %u: %d of %u completed",
                  done, got, want);
    }

    for (k = 0; k < (unsigned int)got; ++k) {
      if (done + k < 64) {   /* first 64 raw records go to the text log too */
        toHex(g_chunk + k * KIRK_REC, KIRK_REC, hex);
        pspLogWrite("REC %05u %s", done + k, hex);
      }
      accumulate(g_chunk + k * KIRK_REC);
    }

    if (sceIoWrite(bin_fd, g_chunk, got * KIRK_REC) != got * KIRK_REC) {
      pspLogWrite("FATAL: data file write failed at draw %u", done);
      io_error = 1;
      break;
    }
    done += (unsigned int)got;
    if ((unsigned int)got < want) break;

    now = sceKernelGetSystemTimeWide();
    if (((done / KIRK_CHUNK) % 16) == 0 || done >= (unsigned int)KIRK_TEST_DRAWS) {
      unsigned long long secs = (now - t0) / 1000000ULL;
      pspLogWrite("RUN: %u/%u draws, %u s elapsed",
                  done, (unsigned int)KIRK_TEST_DRAWS, (unsigned int)secs);
      pspDebugScreenSetXY(0, 6);
      pspDebugScreenPrintf("progress: %u / %u draws   \n%u s elapsed   \nHOLD SELECT to stop early   \n",
                           done, (unsigned int)KIRK_TEST_DRAWS, (unsigned int)secs);
    }
    if ((now - t0) / 1000000ULL >= (unsigned long long)KIRK_TEST_MAX_SECONDS) {
      pspLogWrite("RUN: time cap of %d s reached; stopping with partial data",
                  KIRK_TEST_MAX_SECONDS);
      break;
    }
    sceCtrlPeekBufferPositive(&ctl, 1);
    if (ctl.Buttons & PSP_CTRL_SELECT) {
      pspLogWrite("RUN: SELECT pressed; stopping early");
      aborted = 1;
    }
  }

  now = sceKernelGetSystemTimeWide();
  sceIoClose(bin_fd);

  {
    double chi2 = 0.0, expect = 0.0;
    unsigned int i;
    if (g_bits) {
      expect = (double)(g_bits / 8) / 256.0;
      for (i = 0; i < 256; ++i) {
        double d = (double)g_hist[i] - expect;
        chi2 += d * d / expect;
      }
    }
    unsigned int ones_ppm = g_bits ? (unsigned int)((g_ones * 1000000ULL) / g_bits) : 0;
    unsigned int chi2_x100 = (unsigned int)(chi2 * 100.0);
    unsigned int secs_total = (unsigned int)((now - t0) / 1000000ULL);
    pspLogWrite("SUMMARY: run=%02d draws=%u bytes=%u seconds=%u short_chunks=%u failed_rc=0x%08X io_error=%d",
                run, done, done * KIRK_RAND,
                secs_total, short_chunks, failed_rc, io_error);
    pspLogWrite("SUMMARY: ones_ppm=%u (expect ~500000) byte_chi2_x100=%u (255 dof, expect ~25500) adjacent_duplicates=%u",
                ones_ppm, chi2_x100, (unsigned int)g_dups);
    pspLogWrite("SUMMARY: data file %s (%d byte header + %u x %d byte records)",
                bin_path, KIRK_HEADER, done, KIRK_REC);
    pspDebugScreenSetXY(0, 10);
    pspDebugScreenPrintf("DONE: %u draws, %u s\nones_ppm=%u chi2x100=%u dups=%u\n",
                         done, secs_total, ones_ppm, chi2_x100, (unsigned int)g_dups);
    pspDebugScreenPrintf("Return kirk-trng.log and\n%s\nPress START (or HOME) to exit.\n", bin_path);
  }

  do {
    sceCtrlPeekBufferPositive(&ctl, 1);
    sceKernelDelayThread(100000);
  } while (!(ctl.Buttons & (PSP_CTRL_HOME | PSP_CTRL_START)));

  pspLogWrite("RUN: exit requested by user");
  exiting();

  return 0;
}
