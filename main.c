/*
 * KIRK hardware-TRNG sample EBOOT
 *
 * Kernel-mode PSP EBOOT.  This build deliberately uses
 * pspDebugScreenKprintf(): PSPSDK documents pspDebugScreenPrintf() as the
 * user-mode formatter and pspDebugScreenKprintf() as the kernel-mode path.
 *
 * The KIRK command semantics are documented in research/kirk-rom-analysis.md.
 * This program invokes only host command 0x0F.  The diagnostic log contains
 * complete request/response dumps, including the generated conditioned bytes.
 */

#include <pspkernel.h>
#include <pspdebug.h>
#include <pspiofilemgr.h>
#include <pspctrl.h>
#include <pspdisplay.h>
#include <psputils.h>
#include <psptypes.h>
#include <stdarg.h>

PSP_MODULE_INFO("KIRK TRNG SAMPLE", PSP_MODULE_KERNEL, 1, 0);
PSP_MAIN_THREAD_ATTR(0);
PSP_HEAP_SIZE_KB(128);

#define KIRK_CMD_SEED          0x0F
#define KIRK_SEED_IO_SIZE      0x1C
#define KIRK_SEED_OFFSET       0x08
#define KIRK_SEED_SIZE         0x14

#define SAMPLE_COUNT           32
#define OUTPUT_SIZE            (SAMPLE_COUNT * KIRK_SEED_SIZE)
#define OUTPUT_FILENAME        "KIRKTRNG.BIN"
#define LOG_FILENAME           "KIRKTRNG.LOG"
#define EXCEPTION_FILENAME     "exception.prx"
#define PATH_CAPACITY          512
#define LOG_BUFFER_CAPACITY    768

/* semaphore:semaphore, NID 0x4C537C72. */
extern int sceUtilsBufferCopyWithRange(void *outbuf, int outsize,
                                       void *inbuf, int insize, int cmd);

static __attribute__((aligned(64))) unsigned char g_seed_io[KIRK_SEED_IO_SIZE];
static __attribute__((aligned(64))) unsigned char g_samples[OUTPUT_SIZE];
static __attribute__((aligned(64))) PspDebugRegBlock g_exception_regs;
static SceUID g_log_fd = -1;
static char g_log_path[PATH_CAPACITY];
static unsigned int g_log_write_failures;
static int g_log_open_error;
static int g_log_preferred_open_error;
static SceSize g_module_start_args;
static void *g_module_start_argp;

static void bytes_zero(void *ptr, unsigned int length)
{
    unsigned char *p = (unsigned char *)ptr;
    while (length--)
        *p++ = 0;
}

static void bytes_copy(void *dst, const void *src, unsigned int length)
{
    unsigned char *d = (unsigned char *)dst;
    const unsigned char *s = (const unsigned char *)src;
    while (length--)
        *d++ = *s++;
}

static int bytes_equal(const void *a, const void *b, unsigned int length)
{
    const unsigned char *x = (const unsigned char *)a;
    const unsigned char *y = (const unsigned char *)b;
    while (length--) {
        if (*x++ != *y++)
            return 0;
    }
    return 1;
}

static int bytes_all_zero(const void *ptr, unsigned int length)
{
    const unsigned char *p = (const unsigned char *)ptr;
    while (length--) {
        if (*p++)
            return 0;
    }
    return 1;
}

static const char *find_last_separator(const char *path)
{
    const char *last = 0;
    const char *p;

    if (!path)
        return 0;

    for (p = path; *p; ++p) {
        if (*p == '/' || *p == '\\')
            last = p;
    }
    return last;
}

static int make_sibling_path(const char *eboot_path, const char *filename,
                             char *out, unsigned int out_capacity)
{
    const char *slash;
    unsigned int directory_length;
    unsigned int name_length;

    if (!eboot_path || !filename || !out || out_capacity == 0)
        return -1;

    slash = find_last_separator(eboot_path);
    if (!slash)
        return -2;

    directory_length = (unsigned int)(slash - eboot_path) + 1;
    name_length = 0;
    while (filename[name_length])
        ++name_length;
    ++name_length; /* include NUL */

    if (directory_length + name_length > out_capacity)
        return -3;

    bytes_copy(out, eboot_path, directory_length);
    bytes_copy(out + directory_length, filename, name_length);
    return 0;
}

static int make_output_path(const char *eboot_path, char *out,
                            unsigned int out_capacity)
{
    return make_sibling_path(eboot_path, OUTPUT_FILENAME, out, out_capacity);
}

static void cpu_sync(void)
{
    __asm__ volatile("sync" ::: "memory");
}

static void log_raw(const char *data, unsigned int length)
{
    unsigned int done = 0;

    if (g_log_fd < 0 || !data || length == 0)
        return;

    while (done < length) {
        int n = sceIoWrite(g_log_fd, data + done, length - done);
        if (n <= 0) {
            ++g_log_write_failures;
            return;
        }
        done += (unsigned int)n;
    }
}

static void log_append_char(char *buffer, unsigned int capacity,
                            unsigned int *used, char c)
{
    if (*used + 1 < capacity)
        buffer[(*used)++] = c;
}

static void log_append_text(char *buffer, unsigned int capacity,
                            unsigned int *used, const char *text)
{
    if (!text)
        text = "(null)";
    while (*text)
        log_append_char(buffer, capacity, used, *text++);
}

static void log_append_number(char *buffer, unsigned int capacity,
                              unsigned int *used, unsigned int value,
                              unsigned int base, unsigned int width,
                              int zero_pad, int negative, int uppercase)
{
    char digits[16];
    unsigned int count = 0;
    const char *alphabet = uppercase ? "0123456789ABCDEF" : "0123456789abcdef";

    do {
        digits[count++] = alphabet[value % base];
        value /= base;
    } while (value && count < sizeof(digits));

    while (width > count + (negative ? 1U : 0U)) {
        log_append_char(buffer, capacity, used, zero_pad ? '0' : ' ');
        --width;
    }
    if (negative)
        log_append_char(buffer, capacity, used, '-');
    while (count)
        log_append_char(buffer, capacity, used, digits[--count]);
}

/*
 * Tiny formatter for kernel context.  Do not use vsnprintf/snprintf here:
 * normal libc formatting is not the kernel-mode debug formatter on PSP.
 * Supported conversions are %s, %d, %u, %x, %X, %c and %% with field width
 * and zero-padding (the formats used by this file).
 */
static void log_printf(const char *format, ...)
    __attribute__((format(printf, 1, 2)));
static void log_printf(const char *format, ...)
{
    char buffer[LOG_BUFFER_CAPACITY];
    unsigned int used = 0;
    unsigned int stamp;
    const char *p;
    va_list ap;

    if (g_log_fd < 0 || !format)
        return;

    stamp = sceKernelGetSystemTimeLow();
    log_append_char(buffer, sizeof(buffer), &used, '[');
    log_append_number(buffer, sizeof(buffer), &used, stamp, 10, 10, 0, 0, 0);
    log_append_text(buffer, sizeof(buffer), &used, " us] ");

    va_start(ap, format);
    for (p = format; *p; ++p) {
        unsigned int width = 0;
        int zero_pad = 0;
        int negative = 0;
        char conversion;

        if (*p != '%') {
            log_append_char(buffer, sizeof(buffer), &used, *p);
            continue;
        }
        ++p;
        if (*p == '%') {
            log_append_char(buffer, sizeof(buffer), &used, '%');
            continue;
        }
        if (*p == '0') {
            zero_pad = 1;
            ++p;
        }
        while (*p >= '0' && *p <= '9') {
            width = width * 10 + (unsigned int)(*p - '0');
            ++p;
        }
        conversion = *p;
        if (conversion == 's') {
            log_append_text(buffer, sizeof(buffer), &used, va_arg(ap, const char *));
        } else if (conversion == 'c') {
            log_append_char(buffer, sizeof(buffer), &used, (char)va_arg(ap, int));
        } else if (conversion == 'd') {
            int value = va_arg(ap, int);
            unsigned int magnitude;
            if (value < 0) {
                negative = 1;
                magnitude = 0U - (unsigned int)value;
            } else {
                magnitude = (unsigned int)value;
            }
            log_append_number(buffer, sizeof(buffer), &used, magnitude,
                              10, width, zero_pad, negative, 0);
        } else if (conversion == 'u' || conversion == 'x' || conversion == 'X') {
            unsigned int value = va_arg(ap, unsigned int);
            unsigned int base = (conversion == 'u') ? 10U : 16U;
            log_append_number(buffer, sizeof(buffer), &used, value, base,
                              width, zero_pad, 0, conversion == 'X');
        } else {
            log_append_char(buffer, sizeof(buffer), &used, '%');
            if (conversion)
                log_append_char(buffer, sizeof(buffer), &used, conversion);
        }
    }
    va_end(ap);

    log_append_char(buffer, sizeof(buffer), &used, '\n');
    log_raw(buffer, used);
}

static void copy_path(char *destination, unsigned int capacity,
                      const char *source)
{
    unsigned int i = 0;
    if (!capacity)
        return;
    while (i + 1 < capacity && source && source[i]) {
        destination[i] = source[i];
        ++i;
    }
    destination[i] = '\0';
}

static void log_hex_dump(const char *label, const unsigned char *data,
                         unsigned int length)
{
    unsigned int offset;

    log_printf("%s dump begin (%u bytes)", label, length);
    for (offset = 0; offset < length; offset += 16) {
        char line[LOG_BUFFER_CAPACITY];
        unsigned int used = 0;
        unsigned int i;
        unsigned int count = length - offset;
        unsigned int stamp = sceKernelGetSystemTimeLow();

        if (count > 16)
            count = 16;
        log_append_char(line, sizeof(line), &used, '[');
        log_append_number(line, sizeof(line), &used, stamp, 10, 10, 0, 0, 0);
        log_append_text(line, sizeof(line), &used, " us] ");
        log_append_text(line, sizeof(line), &used, label);
        log_append_text(line, sizeof(line), &used, " +0x");
        log_append_number(line, sizeof(line), &used, offset, 16, 4, 1, 0, 1);
        log_append_text(line, sizeof(line), &used, ":");
        for (i = 0; i < count; ++i) {
            log_append_char(line, sizeof(line), &used, ' ');
            log_append_number(line, sizeof(line), &used, data[offset + i],
                              16, 2, 1, 0, 1);
        }
        log_append_char(line, sizeof(line), &used, '\n');
        log_raw(line, used);
    }
    log_printf("%s dump end", label);
}

static int strings_equal(const char *left, const char *right)
{
    if (!left || !right)
        return 0;
    while (*left && *right && *left == *right) {
        ++left;
        ++right;
    }
    return *left == *right;
}

static void logger_init(const char *path)
{
    const char *fallback = "ms0:/KIRKTRNG.LOG";

    if (!path || !path[0])
        path = fallback;

    bytes_zero(g_log_path, sizeof(g_log_path));
    copy_path(g_log_path, sizeof(g_log_path), path);
    g_log_fd = sceIoOpen(g_log_path,
                         PSP_O_WRONLY | PSP_O_CREAT | PSP_O_APPEND,
                         0777);
    if (g_log_fd < 0 && !strings_equal(g_log_path, fallback)) {
        g_log_preferred_open_error = g_log_fd;
        copy_path(g_log_path, sizeof(g_log_path), fallback);
        g_log_fd = sceIoOpen(g_log_path,
                             PSP_O_WRONLY | PSP_O_CREAT | PSP_O_APPEND,
                             0777);
    }
    if (g_log_fd < 0) {
        g_log_open_error = g_log_fd;
        return;
    }

    log_printf("============================================================");
    log_printf("KIRK TRNG diagnostic session start");
    if (g_log_preferred_open_error < 0)
        log_printf("preferred log path open failed rc=%d; fallback selected",
                   g_log_preferred_open_error);
    log_printf("log_path=%s", g_log_path);
    log_printf("firmware_devkit=0x%08X", (unsigned int)sceKernelDevkitVersion());
    log_printf("thread_id=%d", sceKernelGetThreadId());
    log_printf("module is PSP_MODULE_KERNEL; renderer=pspDebugScreenKprintf");
}

static void print_counter(const char *label, const unsigned char *counter)
{
    log_printf("%s=%02X%02X%02X%02X%02X%02X%02X%02X",
                label,
                (unsigned int)counter[0], (unsigned int)counter[1],
                (unsigned int)counter[2], (unsigned int)counter[3],
                (unsigned int)counter[4], (unsigned int)counter[5],
                (unsigned int)counter[6], (unsigned int)counter[7]);
}

static void print_hex(const unsigned char *data, unsigned int length)
{
    unsigned int i;
    for (i = 0; i < length; ++i)
        pspDebugScreenKprintf("%02X", (unsigned int)data[i]);
}

/*
 * Kernel-mode exception callback.  The upstream PRX transfers the complete
 * PspDebugRegBlock to this callback.  Always persist the report immediately;
 * do not require the user to press X to save it.
 */
static void ExceptionHandler(PspDebugRegBlock *regs)
{
    static const char *cause_names[32] = {
        "Interrupt", "TLB modification", "TLB load / instruction fetch",
        "TLB store", "Address load / instruction fetch", "Address store",
        "Bus error (instruction)", "Bus error (data)", "Syscall",
        "Breakpoint", "Reserved instruction", "Coprocessor unusable",
        "Arithmetic overflow", "Trap", "Virtual coherency instruction",
        "Floating-point", "Reserved 16", "Reserved 17", "Reserved 18",
        "Reserved 19", "Reserved 20", "Reserved 21", "Reserved 22",
        "Watch", "Machine check", "Reserved 25", "Reserved 26",
        "Reserved 27", "Reserved 28", "Reserved 29", "Reserved 30",
        "Reserved 31"
    };
    static const char *reg_names[32] = {
        "zr", "at", "v0", "v1", "a0", "a1", "a2", "a3",
        "t0", "t1", "t2", "t3", "t4", "t5", "t6", "t7",
        "s0", "s1", "s2", "s3", "s4", "s5", "s6", "s7",
        "t8", "t9", "k0", "k1", "gp", "sp", "fp", "ra"
    };
    unsigned int i;
    SceCtrlData pad;
    unsigned int cause_code;

    bytes_zero(&pad, sizeof(pad));
    cause_code = regs ? ((regs->cause >> 2) & 31) : 31;
    log_printf("!!!!!!!!!!!!!!!! FATAL PSP EXCEPTION !!!!!!!!!!!!!!!!");
    if (!regs) {
        log_printf("exception callback received NULL register block");
    } else {
        log_printf("exception=%s code=%u", cause_names[cause_code], cause_code);
        log_printf("EPC=0x%08X Cause=0x%08X Status=0x%08X BadVAddr=0x%08X",
                   (unsigned int)regs->epc, (unsigned int)regs->cause,
                   (unsigned int)regs->status, (unsigned int)regs->badvaddr);
        log_printf("HI=0x%08X LO=0x%08X frame_ptr=0x%08X",
                   (unsigned int)regs->hi, (unsigned int)regs->lo,
                   (unsigned int)regs->frame_ptr);
        for (i = 0; i < 32; i += 4) {
            log_printf("GPR %02u %s=%08X %s=%08X %s=%08X %s=%08X",
                       i, reg_names[i], (unsigned int)regs->r[i],
                       reg_names[i + 1], (unsigned int)regs->r[i + 1],
                       reg_names[i + 2], (unsigned int)regs->r[i + 2],
                       reg_names[i + 3], (unsigned int)regs->r[i + 3]);
        }
        if (regs->status & 0x20000000U) {
            for (i = 0; i < 32; i += 4) {
                union { float f; unsigned int u; } f0, f1, f2, f3;
                f0.f = regs->fpr[i];
                f1.f = regs->fpr[i + 1];
                f2.f = regs->fpr[i + 2];
                f3.f = regs->fpr[i + 3];
                log_printf("FPR %02u=%08X %02u=%08X %02u=%08X %02u=%08X",
                           i, f0.u, i + 1, f1.u, i + 2, f2.u, i + 3, f3.u);
            }
            log_printf("FPU FSR=0x%08X FIR=0x%08X", (unsigned int)regs->fsr,
                       (unsigned int)regs->fir);
        } else {
            log_printf("FPU registers not captured: Status.CU1 is clear");
        }
        log_printf("Supplemental CP0 fields omitted: upstream PRX does not capture them");
        log_printf("Exception register dump complete; log=%s", g_log_path);
    }

    pspDebugScreenInit();
    pspDebugScreenSetBackColor(0x000000CC);
    pspDebugScreenSetTextColor(0xFFFFFFFF);
    pspDebugScreenClear();
    pspDebugScreenKprintf("KIRK TRNG: FATAL EXCEPTION\n\n");
    if (regs) {
        pspDebugScreenKprintf("Cause: %s (0x%08X)\n", cause_names[cause_code],
                              (unsigned int)regs->cause);
        pspDebugScreenKprintf("EPC:   0x%08X\n", (unsigned int)regs->epc);
        pspDebugScreenKprintf("BadVA: 0x%08X\n", (unsigned int)regs->badvaddr);
    }
    if (g_log_fd >= 0)
        pspDebugScreenKprintf("Full register dump saved to:\n%s\n\n", g_log_path);
    else
        pspDebugScreenKprintf("Could not persist register dump (log open rc=0x%08X).\n\n",
                              (unsigned int)g_log_open_error);
    pspDebugScreenKprintf("Press X or O to exit.\n");

    for (;;) {
        int read_rc = sceCtrlReadBufferPositive(&pad, 1);
        if (read_rc < 0)
            log_printf("exception-screen sceCtrlReadBufferPositive rc=0x%08X",
                       (unsigned int)read_rc);
        if (read_rc <= 0) {
            int delay_rc = sceKernelDelayThread(100000);
            if (delay_rc < 0)
                log_printf("exception-screen sceKernelDelayThread rc=0x%08X",
                           (unsigned int)delay_rc);
            continue;
        }
        if (pad.Buttons & (PSP_CTRL_CROSS | PSP_CTRL_CIRCLE))
            break;
        {
            int delay_rc = sceKernelDelayThread(100000);
            if (delay_rc < 0)
                log_printf("exception-screen sceKernelDelayThread rc=0x%08X",
                           (unsigned int)delay_rc);
        }
    }

    log_printf("exception screen exit requested");
    if (g_log_fd >= 0) {
        sceIoClose(g_log_fd);
        g_log_fd = -1;
    }
    /* The exception PRX transfers control to this callback from the
       exception vector. It is intentionally non-returning. */
    sceKernelExitGame();
}

/* Load the PSP-Archive exception PRX. There is deliberately no PSPSDK
 * default-handler fallback: its default exception dumper pulls in the
 * user-mode pspDebugScreenPrintf/Newlib path, which is not linkable in this
 * kernel PRX. The build workflow stages exception.prx beside the app. */
static int install_exception_handler(const char *prx_path)
{
    SceKernelLMOption option;
    int args[2];
    int status = 0;
    int modid = -1;
    int start_rc = -1;
    int fd;

    log_printf("exception handler install begin; requested_prx=%s",
               prx_path ? prx_path : "(null)");

    if (prx_path && prx_path[0]) {
        fd = sceIoOpen(prx_path, PSP_O_RDONLY, 0);
        log_printf("exception PRX existence check path=%s rc=%d", prx_path, fd);
        if (fd >= 0) {
            int close_rc = sceIoClose(fd);
            log_printf("exception PRX existence-check close rc=%d", close_rc);
            bytes_zero(&option, sizeof(option));
            option.size = sizeof(option);
            option.mpidtext = PSP_MEMORY_PARTITION_KERNEL;
            option.mpiddata = PSP_MEMORY_PARTITION_KERNEL;
            option.position = 0;
            option.access = 1;

            log_printf("sceKernelLoadModule begin");
            modid = sceKernelLoadModule(prx_path, 0, &option);
            log_printf("sceKernelLoadModule rc=%d", modid);
            if (modid >= 0) {
                args[0] = (int)ExceptionHandler;
                args[1] = (int)&g_exception_regs;
                log_printf("sceKernelStartModule begin modid=%d args=%u callback=0x%08X regs=0x%08X",
                           modid, (unsigned int)sizeof(args),
                           (unsigned int)args[0], (unsigned int)args[1]);
                start_rc = sceKernelStartModule(modid, sizeof(args), args,
                                                &status, 0);
                log_printf("sceKernelStartModule rc=%d status=%d", start_rc,
                           status);
                if (start_rc >= 0 && status >= 0) {
                    log_printf("PSP-Archive exceptionHandler PRX installed; module_start status=%d",
                               status);
                    return 0;
                }
                if (start_rc >= 0 && status < 0)
                    log_printf("exception PRX started but registration failed status=0x%08X",
                               (unsigned int)status);
            }
        }
    }

    log_printf("external exception PRX unavailable or failed; no kernel-safe fallback is configured");
    if (start_rc < 0)
        return start_rc;
    if (status < 0)
        return status;
    return -1;
}

static int kirk_trng_sample(unsigned int sample_index)
{
    unsigned char before[KIRK_SEED_IO_SIZE];
    int rc;

    bytes_copy(before, g_seed_io, sizeof(before));
    log_printf("sample[%u] begin; request_buffer=0x%08X size=%u",
               sample_index, (unsigned int)g_seed_io,
               (unsigned int)sizeof(g_seed_io));
    print_counter("counter_before", before);
    log_hex_dump("KIRK request", g_seed_io, sizeof(g_seed_io));
    log_printf("sample[%u] cache writeback+invalidate begin", sample_index);
    sceKernelDcacheWritebackInvalidateRange(g_seed_io, sizeof(g_seed_io));
    cpu_sync();
    log_printf("sample[%u] cache operation complete; KIRK 0x0F call begin",
               sample_index);

    rc = sceUtilsBufferCopyWithRange(g_seed_io, KIRK_SEED_IO_SIZE,
                                     g_seed_io, KIRK_SEED_IO_SIZE,
                                     KIRK_CMD_SEED);
    cpu_sync();
    log_printf("sample[%u] sceUtilsBufferCopyWithRange returned 0x%08X",
               sample_index, (unsigned int)rc);

    log_printf("sample[%u] cache invalidate begin", sample_index);
    sceKernelDcacheInvalidateRange(g_seed_io, sizeof(g_seed_io));
    cpu_sync();
    log_printf("sample[%u] cache invalidate complete", sample_index);

    print_counter("counter_after", g_seed_io);
    log_hex_dump("KIRK response", g_seed_io, sizeof(g_seed_io));
    log_printf("sample[%u] request_unchanged=%d counter_unchanged=%d seed_all_zero=%d",
               sample_index,
               bytes_equal(before, g_seed_io, KIRK_SEED_IO_SIZE),
               bytes_equal(before, g_seed_io, 8),
               bytes_all_zero(g_seed_io + KIRK_SEED_OFFSET, KIRK_SEED_SIZE));

    if (rc != 0) {
        log_printf("sample[%u] FAILED: KIRK returned 0x%08X",
                   sample_index, (unsigned int)rc);
        return rc;
    }

    if (bytes_equal(before, g_seed_io, KIRK_SEED_IO_SIZE)) {
        log_printf("sample[%u] FAILED: response buffer unchanged (-0x7101)",
                   sample_index);
        return -0x7101;
    }

    if (bytes_equal(before, g_seed_io, 8)) {
        log_printf("sample[%u] FAILED: request counter unchanged (-0x7102)",
                   sample_index);
        return -0x7102;
    }

    if (bytes_all_zero(g_seed_io + KIRK_SEED_OFFSET, KIRK_SEED_SIZE)) {
        log_printf("sample[%u] FAILED: returned state is all zero (-0x7103)",
                   sample_index);
        return -0x7103;
    }

    log_printf("sample[%u] success; all 20 conditioned bytes are present in the response dump",
               sample_index);
    return 0;
}

static int write_all(SceUID fd, const void *data, unsigned int length)
{
    const unsigned char *p = (const unsigned char *)data;
    unsigned int written = 0;

    while (written < length) {
        int n;
        log_printf("sceIoWrite begin fd=%d offset=%u request=%u",
                   fd, written, length - written);
        n = sceIoWrite(fd, p + written, length - written);
        log_printf("sceIoWrite returned %d", n);
        if (n < 0)
            return n;
        if (n == 0)
            return -1;
        written += (unsigned int)n;
    }
    return 0;
}

static void wait_for_exit(void)
{
    SceCtrlData pad;
    unsigned int previous_buttons = 0xFFFFFFFFU;

    bytes_zero(&pad, sizeof(pad));
    log_printf("wait_for_exit begin");
    for (;;) {
        int rc = sceCtrlReadBufferPositive(&pad, 1);
        if (rc < 0) {
            log_printf("sceCtrlReadBufferPositive failed rc=0x%08X",
                       (unsigned int)rc);
        }
        if (rc <= 0) {
            int delay_rc = sceKernelDelayThread(30000);
            if (delay_rc < 0)
                log_printf("wait_for_exit sceKernelDelayThread rc=0x%08X",
                           (unsigned int)delay_rc);
            continue;
        }
        if (pad.Buttons != previous_buttons) {
            log_printf("controller state changed read_rc=%d buttons=0x%08X",
                       rc, (unsigned int)pad.Buttons);
            previous_buttons = pad.Buttons;
        }
        if (pad.Buttons & (PSP_CTRL_CROSS | PSP_CTRL_CIRCLE)) {
            log_printf("exit button pressed buttons=0x%08X",
                       (unsigned int)pad.Buttons);
            break;
        }
        {
            int delay_rc = sceKernelDelayThread(30000);
            if (delay_rc < 0)
                log_printf("wait_for_exit sceKernelDelayThread rc=0x%08X",
                           (unsigned int)delay_rc);
        }
    }
    log_printf("wait_for_exit end");
}

int main(int argc, char *argv[])
{
    char output_path[PATH_CAPACITY];
    char log_path[PATH_CAPACITY];
    char exception_path[PATH_CAPACITY];
    const char *eboot_path = 0;
    unsigned int i;
    int path_rc;
    int log_path_rc;
    int exception_path_rc;
    int kirk_rc = 0;
    int io_rc = 0;
    int exception_install_rc = -1;
    int display_mode = -1;
    int display_width = 0;
    int display_height = 0;
    SceUID fd = -1;

    /* Required before using stock kernel-library import stubs. */
    pspKernelSetKernelPC();

    eboot_path = (argc > 0 && argv) ? argv[0] : 0;
    log_path_rc = make_sibling_path(eboot_path, LOG_FILENAME,
                                    log_path, sizeof(log_path));
    if (log_path_rc != 0)
        log_path[0] = '\0';
    logger_init(log_path_rc == 0 ? log_path : 0);
    log_printf("pspKernelSetKernelPC returned successfully");
    log_printf("log path construction rc=%d", log_path_rc);
    log_printf("module_start args=%u argp=0x%08X",
               (unsigned int)g_module_start_args,
               (unsigned int)g_module_start_argp);
    log_printf("main entered argc=%d argv=0x%08X", argc, (unsigned int)argv);
    log_printf("argv[0]=%s", eboot_path ? eboot_path : "(null)");
    log_printf("main thread attr=kernel heap=128KB sample_count=%u output_size=%u",
               (unsigned int)SAMPLE_COUNT, (unsigned int)OUTPUT_SIZE);
    log_printf("aligned buffers seed_io=0x%08X samples=0x%08X exception_regs=0x%08X",
               (unsigned int)g_seed_io, (unsigned int)g_samples,
               (unsigned int)&g_exception_regs);

    exception_path_rc = make_sibling_path(eboot_path, EXCEPTION_FILENAME,
                                          exception_path,
                                          sizeof(exception_path));
    if (exception_path_rc != 0)
        exception_path[0] = '\0';
    log_printf("exception PRX path construction rc=%d path=%s",
               exception_path_rc,
               exception_path_rc == 0 ? exception_path : "(unavailable)");
    exception_install_rc = install_exception_handler(
        exception_path_rc == 0 ? exception_path : 0);
    log_printf("exception handler final install rc=%d", exception_install_rc);

#if defined(KIRK_EXCEPTION_PROBE)
    /* Deliberate BREAK exception used only by the PSPLINK handler test PRX. */
    log_printf("INTENTIONAL EXCEPTION PROBE: executing MIPS break 0 now");
    __asm__ volatile("break 0" ::: "memory");
    log_printf("ERROR: intentional BREAK unexpectedly returned from the handler");
    for (;;) {
        sceKernelDelayThread(1000000);
    }
#endif

    log_printf("debug screen init begin");
    pspDebugScreenInit();
    pspDebugScreenSetBackColor(0x00000000);
    pspDebugScreenSetTextColor(0xFFFFFFFF);
    pspDebugScreenClear();
    log_printf("debug screen init complete; kernel formatter test follows");
    if (g_log_fd < 0)
        pspDebugScreenKprintf("WARNING: cannot open KIRKTRNG.LOG (rc=0x%08X)\n",
                              (unsigned int)g_log_open_error);
    else if (g_log_preferred_open_error < 0)
        pspDebugScreenKprintf("NOTE: log fallback path selected: %s\n\n",
                              g_log_path);
    if (exception_install_rc < 0)
        pspDebugScreenKprintf("WARNING: exception handler install failed (rc=0x%08X)\n\n",
                              (unsigned int)exception_install_rc);

    /* This is the critical renderer fix: the app is a kernel-mode EBOOT. */
    pspDebugScreenKprintf("KIRK HARDWARE TRNG SAMPLE\n");
    pspDebugScreenKprintf("========================\n\n");
    pspDebugScreenKprintf("KIRK host command: 0x0F (SEED)\n");
    pspDebugScreenKprintf("Physical TRNG sample: 256 bits/call\n");
    pspDebugScreenKprintf("Returned conditioned bytes: 20/call\n");
    pspDebugScreenKprintf("Calls: %u; output: %u bytes\n\n",
                          (unsigned int)SAMPLE_COUNT,
                          (unsigned int)OUTPUT_SIZE);
    log_printf("kernel debug-screen formatter returned from initial banner");

    io_rc = sceDisplayGetMode(&display_mode, &display_width, &display_height);
    log_printf("sceDisplayGetMode rc=%d mode=%d width=%d height=%d",
               io_rc, display_mode, display_width, display_height);

    bytes_zero(g_seed_io, sizeof(g_seed_io));
    bytes_zero(g_samples, sizeof(g_samples));
    log_printf("sample buffers zeroed seed_io_size=%u samples_size=%u",
               (unsigned int)sizeof(g_seed_io),
               (unsigned int)sizeof(g_samples));

    path_rc = make_output_path(eboot_path, output_path, sizeof(output_path));
    if (path_rc == 0) {
        io_rc = sceIoRemove(output_path);
        log_printf("remove old output path=%s rc=%d", output_path, io_rc);
        pspDebugScreenKprintf("Output: %s\n\n", output_path);
    } else {
        output_path[0] = '\0';
        log_printf("output path construction failed rc=%d", path_rc);
        pspDebugScreenKprintf("Cannot obtain EBOOT directory (argv[0]).\n");
        pspDebugScreenKprintf("No output file will be written.\n\n");
    }

    for (i = 0; i < SAMPLE_COUNT; ++i) {
        log_printf("sampling loop entered index=%u", i);
        kirk_rc = kirk_trng_sample(i);
        if (kirk_rc != 0) {
            log_printf("sampling loop abort index=%u rc=0x%08X",
                       i, (unsigned int)kirk_rc);
            break;
        }

        bytes_copy(g_samples + (i * KIRK_SEED_SIZE),
                   g_seed_io + KIRK_SEED_OFFSET, KIRK_SEED_SIZE);
        log_printf("sample[%u] copied to output offset=%u length=%u",
                   i, i * KIRK_SEED_SIZE, (unsigned int)KIRK_SEED_SIZE);

        pspDebugScreenKprintf("%02u: ", i);
        print_hex(g_seed_io + KIRK_SEED_OFFSET, KIRK_SEED_SIZE);
        pspDebugScreenKprintf("\n");
    }

    if (kirk_rc != 0) {
        log_printf("sampling failed at index=%u status=0x%08X; no output file will be written",
                   i, (unsigned int)kirk_rc);
        pspDebugScreenKprintf("\nKIRK command 0x0F failed at sample %u\n", i);
        pspDebugScreenKprintf("Status: 0x%08X\n", (unsigned int)kirk_rc);
        pspDebugScreenKprintf("No data file written.\n");
    } else if (path_rc == 0) {
        log_printf("output open begin path=%s flags=WRONLY|CREAT|TRUNC", output_path);
        fd = sceIoOpen(output_path,
                       PSP_O_WRONLY | PSP_O_CREAT | PSP_O_TRUNC,
                       0777);
        log_printf("output sceIoOpen returned fd=%d", fd);
        if (fd < 0) {
            io_rc = (int)fd;
            pspDebugScreenKprintf("\nCannot open output: 0x%08X\n",
                                  (unsigned int)io_rc);
            log_printf("output open FAILED rc=0x%08X", (unsigned int)io_rc);
        } else {
            io_rc = write_all(fd, g_samples, OUTPUT_SIZE);
            log_printf("output write_all returned rc=%d", io_rc);
            log_printf("output close begin fd=%d", fd);
            {
                int close_rc = sceIoClose(fd);
                log_printf("output sceIoClose returned rc=%d", close_rc);
                if (io_rc == 0 && close_rc < 0)
                    io_rc = close_rc;
            }
            fd = -1;
            if (io_rc == 0) {
                log_printf("output complete path=%s bytes=%u", output_path,
                           (unsigned int)OUTPUT_SIZE);
                pspDebugScreenKprintf("\nSaved %u bytes to:\n%s\n",
                                      (unsigned int)OUTPUT_SIZE,
                                      output_path);
            } else {
                int remove_rc = sceIoRemove(output_path);
                log_printf("output write failed rc=0x%08X; cleanup remove rc=%d",
                           (unsigned int)io_rc, remove_rc);
                pspDebugScreenKprintf("\nWrite failed: 0x%08X\n",
                                      (unsigned int)io_rc);
            }
        }
    } else {
        log_printf("TRNG completed but no output path; no file written");
        pspDebugScreenKprintf("\nTRNG sampling completed, but output path unavailable.\n");
    }

    log_printf("main work complete kirk_rc=0x%08X io_rc=0x%08X path_rc=%d",
               (unsigned int)kirk_rc, (unsigned int)io_rc, path_rc);
    log_printf("log_write_failures=%u", g_log_write_failures);
    pspDebugScreenKprintf("\nDiagnostic log:\n%s\n", g_log_path);
    if (g_log_write_failures)
        pspDebugScreenKprintf("WARNING: log write failures=%u\n", g_log_write_failures);
#if defined(KIRK_AUTOTEST)
    log_printf("AUTOTEST: sample path complete; returning from PRX module_start");
    /* Let hostfs finish draining the final diagnostic writes. */
    sceKernelDelayThread(250000);
    log_printf("AUTOTEST: final status kirk_rc=0x%08X io_rc=0x%08X",
               (unsigned int)kirk_rc, (unsigned int)io_rc);
    if (g_log_fd >= 0) {
        sceIoClose(g_log_fd);
        g_log_fd = -1;
    }
    return (kirk_rc == 0 && io_rc == 0 && path_rc == 0) ? 0 : -1;
#else
    pspDebugScreenKprintf("Press X or O to exit.\n");
    wait_for_exit();
    log_printf("application exit requested; final log_write_failures=%u",
               g_log_write_failures);

    log_printf("sceKernelExitGame begin");
    if (g_log_fd >= 0) {
        sceIoClose(g_log_fd);
        g_log_fd = -1;
    }
    sceKernelExitGame();
    return 0;
#endif
}

/* PRX linker specs require module_start. This entry is used both by the
 * packaged EBOOT and by PSPLink's `ldstart` command. The test variants run on
 * host0: and return to PSPLink; the standalone EBOOT uses its Memory Stick
 * install path and calls sceKernelExitGame() after the user exits. */
int module_start(SceSize args, void *argp)
{
#if defined(KIRK_AUTOTEST)
    static char launch_path[] = "host0:/kirk-trng-test.prx";
#elif defined(KIRK_EXCEPTION_PROBE)
    static char launch_path[] = "host0:/kirk-exception-probe.prx";
#else
    static char launch_path[] = "ms0:/PSP/GAME/KIRKTRNG/EBOOT.PBP";
#endif
    char *argv[1];

    g_module_start_args = args;
    g_module_start_argp = argp;
    argv[0] = launch_path;
    return main(1, argv);
}

int module_stop(SceSize args, void *argp)
{
    (void)args;
    (void)argp;
    return 0;
}
