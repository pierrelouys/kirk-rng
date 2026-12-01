#ifndef KIRK_TRNG_PSP_LOG_H
#define KIRK_TRNG_PSP_LOG_H

/* Direct, unbuffered runtime logging to the caller-supplied PSP path. */
int pspLogOpen(const char *path);
/* Like pspLogOpen but keeps earlier content (falls back to truncate). */
int pspLogOpenAppend(const char *path);
int pspLogWrite(const char *format, ...);
void pspLogClose(void);

#endif
