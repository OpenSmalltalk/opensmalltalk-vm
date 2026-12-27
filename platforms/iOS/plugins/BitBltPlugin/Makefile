LIBSRC:=BitBltPlugin.c

LIBSRC += $(PLATDIR)/Cross/plugins/BitBltPlugin/BitBltDispatch.c \
            $(PLATDIR)/Cross/plugins/BitBltPlugin/BitBltGeneric.c

ifneq (,$(findstring arm64,$(CFLAGS) $(ARCH)))
    LIBSRC += $(PLATDIR)/Cross/plugins/BitBltPlugin/BitBltArm64.c
endif

include ../common/Makefile.plugin

XCFLAGS += -DENABLE_FAST_BLT
