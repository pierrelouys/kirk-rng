TARGET = kcall
OBJS = main.o exports.o

PSPSDK = $(shell psp-config --pspsdk-path)

CFLAGS = -Os -G0 -Wall
USE_KERNEL_LIBS = 1

include $(PSPSDK)/lib/build_prx.mak
