#ifndef HELLO2_H
#define HELLO2_H

#include <linux/types.h>

/*
 * Functions crossing between the module's C and its Zig.
 * C identifiers cannot contain '-', so cross-boundary symbols use the
 * C-safe prefix "hello2_" even though the .ko file is named hello-2.ko.
 * tools/check_externs.py verifies that the prototypes here match the
 * widths of the extern/export functions in host.c.
 */

/* Implemented in Zig (zig/host.zig), called by C (c/main.c): */
int hello2_start(void);
void hello2_stop(void);

/* Implemented in C (c/kernel_ops.c), called by Zig (zig/kernel.zig):
 * this thin wrapper hides the kernel's pr_info macro from Zig, so Zig
 * never has to parse Linux kernel headers. */
void hello2_log_info(const char *msg);

#endif
