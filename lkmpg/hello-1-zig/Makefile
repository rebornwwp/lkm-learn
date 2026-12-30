# Same flow as virtax worker/kernel/Makefile: the module's kernel build, for the
# kernel whose build directory is KERNELDIR, with the compiler that built that
# kernel (./compiler). Paths written into the module are relative to this
# directory (KCFLAGS -ffile-prefix-map), so where it is built changes no byte.
KERNELDIR ?= /lib/modules/$(shell uname -r)/build

modules:
	words=$$(sh ./compiler '$(KERNELDIR)') && \
	$(MAKE) -C '$(KERNELDIR)' M='$(CURDIR)' $$words \
		KCFLAGS='-ffile-prefix-map=$(CURDIR)=.' modules

.PHONY: modules
