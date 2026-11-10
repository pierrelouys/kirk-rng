.DEFAULT_GOAL := all

# Build the normal EBOOT, a non-interactive PSPLINK smoke test, or an
# intentional exception probe. Distinct object/target names avoid stale flags.
ifeq ($(EXCEPTION_PROBE),1)
TARGET = kirk-exception-probe
OBJS = main-probe.o
CFLAGS += -DKIRK_EXCEPTION_PROBE=1
PSP_EBOOT = EBOOT-EXCEPTION-PROBE.PBP
PSP_EBOOT_SFO = PARAM-EXCEPTION-PROBE.SFO
PSP_EBOOT_TITLE = KIRK Exception Probe
else ifeq ($(AUTOTEST),1)
TARGET = kirk-trng-test
OBJS = main-test.o
CFLAGS += -DKIRK_AUTOTEST=1
PSP_EBOOT = EBOOT-TEST.PBP
PSP_EBOOT_SFO = PARAM-TEST.SFO
PSP_EBOOT_TITLE = KIRK TRNG Auto Test
else
TARGET = kirk-trng
OBJS = main.o
PSP_EBOOT = EBOOT.PBP
PSP_EBOOT_SFO = PARAM.SFO
PSP_EBOOT_TITLE = KIRK TRNG Sample
endif

PSPDEV ?= $(shell psp-config --pspdev-path 2>/dev/null)
PSPSDK ?= $(shell psp-config --pspsdk-path 2>/dev/null)

ifeq ($(strip $(PSPDEV)),)
$(error PSPDEV is unset; install PSPDEV/PSPSDK or set PSPDEV to its install directory)
endif
ifeq ($(strip $(PSPSDK)),)
$(error PSPSDK is unset; check your psp-config installation)
endif

PSP_FW_VERSION = 660
CFLAGS += -O2 -g -G0 -Wall -Wextra -std=gnu99 -fno-strict-aliasing
ASFLAGS = $(CFLAGS)

# This is a kernel PRX. Do not link Newlib (-lc): its stdio/math/locking
# objects require user-mode syscalls and retarget hooks that a kernel PRX does
# not provide. Keep this target on PSPSDK kernel imports only.
USE_KERNEL_LIBS = 1
LIBS += -lpspsemaphore_660

EXTRA_TARGETS = $(PSP_EBOOT)
EXCEPTION_HANDLER_DIR ?= third_party/exceptionHandler
EXCEPTION_HANDLER_MAKEFILE = $(EXCEPTION_HANDLER_DIR)/prx/makefile
EXCEPTION_HANDLER_PRX = $(EXCEPTION_HANDLER_DIR)/prx/exception.prx

ifneq ($(wildcard $(EXCEPTION_HANDLER_MAKEFILE)),)
EXTRA_TARGETS += exception.prx

.PHONY: exception.prx
exception.prx: $(EXCEPTION_HANDLER_PRX)
	cp "$<" "$@"

$(EXCEPTION_HANDLER_PRX):
	$(MAKE) -C "$(EXCEPTION_HANDLER_DIR)/prx"
	@test -f "$@" || { echo "exceptionHandler build did not produce $@" >&2; exit 1; }

$(PSP_EBOOT): exception.prx
else
.PHONY: exception-handler-notice fetch-exception-handler
exception-handler-notice:
	@echo "WARNING: $(EXCEPTION_HANDLER_DIR) not found; this build will have NO exception handler."

fetch-exception-handler:
	mkdir -p third_party
	git clone --depth 1 https://github.com/PSP-Archive/exceptionHandler.git "$(EXCEPTION_HANDLER_DIR)"

EXTRA_TARGETS += exception-handler-notice
endif

include $(PSPSDK)/lib/build.mak

# pspDebugScreenInit() imports sceGeEdramGetAddr from sceGe_driver, which is
# provided by libpspge_driver (not the user-mode libpspge). Keep this kernel
# import library after build.mak's kernel defaults for static archive order.
# Do not add -lc: it pulls Newlib and unresolved user-mode syscall/lock hooks.
LIBS += -lpspge_driver

# The variant-specific object must compile the same source with its own flag.
main-test.o: main.c
	$(CC) $(CFLAGS) -c -o "$@" "$<"

main-probe.o: main.c
	$(CC) $(CFLAGS) -c -o "$@" "$<"

LDFLAGS += -Wl,-Map,$(TARGET).map
EXTRA_CLEAN += $(TARGET).map main-test.o main-probe.o
