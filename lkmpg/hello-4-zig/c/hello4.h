#ifndef HELLO4_H
#define HELLO4_H

#include <linux/types.h>

/*
 * Functions crossing between the module's C and its Zig.
 * C identifiers cannot contain '-', so cross-boundary symbols use the
 * C-safe prefix "hello4_" even though the .ko file is named hello-4.ko.
 * tools/check_externs.py verifies that the prototypes here match the
 * widths of the extern/export functions in host.c.
 */

/* Implemented in Zig (zig/host.zig), called by C (c/main.c):
 * - hello4_start lives in .init.text (linksection(".init.text")) and is
 *   reclaimed after module init finishes (no __initdata in this example);
 * - hello4_stop lives in normal .text and is called on module exit. */
int hello4_start(void);
void hello4_stop(void);

/* Implemented in C (c/kernel_ops.c), called by Zig (zig/kernel.zig):
 * this thin wrapper hides the kernel's pr_info macro from Zig, so Zig
 * never has to parse Linux kernel headers. */
void hello4_log_info(const char *msg);

#endif
