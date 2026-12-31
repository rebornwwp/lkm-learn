#ifndef HELLO3_H
#define HELLO3_H

#include <linux/types.h>

/*
 * Functions crossing between the module's C and its Zig.
 * C identifiers cannot contain '-', so cross-boundary symbols use the
 * C-safe prefix "hello3_" even though the .ko file is named hello-3.ko.
 * tools/check_externs.py verifies that the prototypes here match the
 * widths of the extern/export functions in host.c.
 */

/* Implemented in Zig (zig/host.zig), called by C (c/main.c):
 * - hello3_start lives in .init.text (linksection(".init.text")) and reads
 *   C's `int hello3_data __initdata = 3;` via extern; both it and hello3_data
 *   are reclaimed after module init finishes;
 * - hello3_stop lives in normal .text and is called on module exit. */
int hello3_start(void);
void hello3_stop(void);

/* Implemented in C (c/kernel_ops.c), called by Zig (zig/kernel.zig):
 * this thin wrapper hides the kernel's pr_info macro from Zig, so Zig
 * never has to parse Linux kernel headers. */
void hello3_log_info(const char *msg);

#endif
