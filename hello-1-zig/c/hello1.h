#ifndef HELLO1_H
#define HELLO1_H

#include <linux/types.h>

/*
 * Functions crossing between the module's C and its Zig.
 * Every cross-boundary function name begins with hello1_ so that
 * tools/check_externs.py can verify that the prototypes here match the
 * widths of the extern/export functions in host.c.
 */

/* Implemented in Zig (zig/host.zig), called by C (c/main.c): */
int hello1_start(void);
void hello1_stop(void);

/* Implemented in C (c/kernel_ops.c), called by Zig (zig/kernel.zig):
 * this thin wrapper hides the kernel's pr_info macro from Zig, so Zig
 * never has to parse Linux kernel headers. */
void hello1_log_info(const char *msg);

#endif