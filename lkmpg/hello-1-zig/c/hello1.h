#ifndef HELLO1_H
#define HELLO1_H

#include <linux/types.h>

/*
 * Module-internal functions crossing between C and Zig in this module.
 * Every such function name begins with hello1_ so that tools/check_externs.py
 * can verify that the prototypes here match the widths in host.c.
 *
 * Note: `init_module` and `cleanup_module` are NOT declared here. They are the
 * module's external entry points, exported directly from Zig (zig/host.zig)
 * and referenced by modpost-generated hello1.mod.c via <linux/module.h>.
 */

/* Implemented in C (c/kernel_ops.c), called by Zig (zig/kernel.zig):
 * this thin wrapper hides the kernel's pr_info macro from Zig, so Zig
 * never has to parse Linux kernel headers. */
void hello1_log_info(const char *msg);

#endif
