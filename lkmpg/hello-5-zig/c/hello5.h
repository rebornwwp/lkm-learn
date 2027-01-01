#ifndef HELLO5_H
#define HELLO5_H

#include <linux/types.h>

/*
 * Functions crossing between the module's C and its Zig.
 * C identifiers cannot contain '-', so cross-boundary symbols use the
 * C-safe prefix "hello5_" even though the .ko file is named hello-5.ko.
 * tools/check_externs.py verifies that the prototypes here match the
 * widths of the extern/export functions in host.c.
 */

/* Implemented in Zig (zig/host.zig), called by C (c/main.c):
 * - hello5_start lives in .init.text (linksection(".init.text")) and reads
 *   all six module parameter variables via `extern var` to log upstream's
 *   lines; the variables themselves stay in resident .data/.bss (they are
 *   NOT __initdata, because __param descriptors and sysfs still reference
 *   them after init), so init code reading them is section-clean;
 * - hello5_stop lives in normal resident .text and runs on module exit. */
int hello5_start(void);
void hello5_stop(void);

/* Implemented in C (c/kernel_ops.c), called by Zig (zig/kernel.zig):
 * this thin wrapper hides the kernel's pr_info macro from Zig, so Zig
 * never has to parse Linux kernel headers. */
void hello5_log_info(const char *msg);

#endif
