#ifndef HELLO_ZIG_H
#define HELLO_ZIG_H

#include <linux/types.h>

/*
 * Functions crossing between the module's C and its Zig.
 * Like virtax's c/virtax.h, every cross-boundary function name begins with
 * hello_zig_ so that tools/check_externs.py can verify that the prototypes
 * here match the widths of the extern/export functions in host.c.
 */

/* Implemented in Zig (zig/host.zig), called by C (c/main.c): */
int hello_zig_start(u32 abi_from_c, const char *who);
void hello_zig_stop(void);
u64 hello_zig_greet_count(void);

/* Implemented in C (c/kernel_ops.c), called by Zig (zig/kernel.zig):
 * these thin wrappers hide kernel headers and macros (pr_info, kmalloc,
 * kfree) from Zig, so Zig never has to parse Linux kernel headers. */
void hello_zig_log_info(const char *msg);
void hello_zig_log_info_u64(const char *label, u64 value);
void hello_zig_log_err(const char *msg, int err);
void *hello_zig_kmalloc(u64 size);
void hello_zig_kfree(void *ptr);

#endif
