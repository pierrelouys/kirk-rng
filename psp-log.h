#ifndef KIRK_TRNG_PSP_LOG_H
#define KIRK_TRNG_PSP_LOG_H

#ifdef __cplusplus
extern "C" {
#endif

/* Direct, unbuffered runtime logging to the caller-supplied PSP path. */
int pspLogOpen(const char *path);
/* Like pspLogOpen but keeps earlier content (falls back to truncate). */
int pspLogOpenAppend(const char *path);
int pspLogWrite(const char *format, ...);
void pspLogClose(void);
int pspLogIsOpen(void);

#ifdef __cplusplus
}
#endif

#endif
