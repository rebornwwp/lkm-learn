#ifndef HELLO_ZIG_ABI_H
#define HELLO_ZIG_ABI_H

/*
 * The number of this ABI: shared by c/abi.h and zig/abi.zig (like virtax's
 * abi.h + zig/abi.zig). Change one, change the other; the module refuses to
 * load if they differ (checked in c/main.c on module_init).
 */
#define HELLO_ZIG_ABI 1

#endif
