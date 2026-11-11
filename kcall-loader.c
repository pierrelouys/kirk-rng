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

#include <pspsdk.h>
#include <pspkernel.h>
#include "kcall-loader.h"
#include "psp-log.h"

#if defined(KIRK_PSPLINK_HOST0)
  #define PRX_FILE "host0:/kcall.prx"
#elif defined(KIRK_STANDALONE)
  /* PSP sets the standalone application's CWD to its EBOOT.PBP folder. */
  #define PRX_FILE "./kcall.prx"
#else
  #define PRX_FILE "./kcall.prx"
#endif
extern unsigned char embedded_kcall[];
extern unsigned int embedded_kcall_len;

static int writePrx(void* start, int size) {
  SceUID fd;
  int bytes_written;
  int close_result;

  pspLogWrite("KCALL: opening %s for write (%d bytes)", PRX_FILE, size);
  fd = sceIoOpen(PRX_FILE,
                 PSP_O_WRONLY | PSP_O_CREAT | PSP_O_TRUNC,
                 0777);
  if (fd < 0) {
    pspLogWrite("KCALL: sceIoOpen failed: 0x%08X", (unsigned int)fd);
    return -1;
  }

  bytes_written = sceIoWrite(fd, start, size);
  pspLogWrite("KCALL: sceIoWrite returned %d (expected %d)", bytes_written, size);
  close_result = sceIoClose(fd);
  pspLogWrite("KCALL: sceIoClose returned %d", close_result);

  if (bytes_written != size) {
    return -1;
  }
  return 0;
}

int kcallLoadPrx(void) {
  int write_result;
  SceUID module_id;

  pspLogWrite("KCALL: embedded PRX size=%u", embedded_kcall_len);
  write_result = writePrx(embedded_kcall, (int)embedded_kcall_len);
  if (write_result < 0) {
    pspLogWrite("KCALL: write failed; kcallLoadPrx -> KCALL_ERROR_ON_WRITE_PRX (%d)", KCALL_ERROR_ON_WRITE_PRX);
    return KCALL_ERROR_ON_WRITE_PRX;
  }

  pspLogWrite("KCALL: calling pspSdkLoadStartModule(%s, KERNEL)", PRX_FILE);
  module_id = pspSdkLoadStartModule(PRX_FILE, PSP_MEMORY_PARTITION_KERNEL);
  pspLogWrite("KCALL: pspSdkLoadStartModule returned %d (0x%08X)",
              module_id, (unsigned int)module_id);
  if (module_id < 0) {
    pspLogWrite("KCALL: module load/start failed; kcallLoadPrx -> KCALL_ERROR_ON_LOAD_PRX (%d)", KCALL_ERROR_ON_LOAD_PRX);
    return KCALL_ERROR_ON_LOAD_PRX;
  }

  pspLogWrite("KCALL: kernel helper loaded and started; UID=%d", module_id);
  return 0;
}
