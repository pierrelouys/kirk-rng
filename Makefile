TARGET = kirk-trng
OBJS = main.o kcall-loader.o psp-log.o kcall.o

PSPSDK = $(shell psp-config --pspsdk-path)

CFLAGS = -Os -G0 -Wall -fno-pic

PSP_EBOOT_TITLE = KIRK TRNG

# make            -> EBOOT.PBP
# make PSPLINK=1  -> kirk-trng.prx for PSPLink
ifeq ($(PSPLINK),1)
VARIANT = psplink
BUILD_PRX = 1
else
VARIANT = eboot
EXTRA_TARGETS = EBOOT.PBP
endif

include $(PSPSDK)/lib/build.mak

EXTRA_CLEAN += kcall.S kcall_prx.h .variant-psplink .variant-eboot

# Kernel helper PRX, embedded into the app as a C array.
kernel/kcall.prx: kernel/main.c kernel/kcall.h kernel/exports.exp
	$(MAKE) -C kernel

kcall_prx.h: kernel/kcall.prx
	bin2c $< $@ kcall_prx

# User-side import stubs for the helper's exports.
kcall.S: kernel/exports.exp
	psp-build-exports -s $< > $@

kcall-loader.o: kcall_prx.h

# The link differs per variant, so switching variants forces a relink.
.variant-$(VARIANT):
	rm -f .variant-psplink .variant-eboot $(TARGET).elf
	touch $@

$(TARGET).elf: .variant-$(VARIANT)

clean: clean-kernel
clean-kernel:
	$(MAKE) -C kernel clean

.PHONY: clean-kernel
