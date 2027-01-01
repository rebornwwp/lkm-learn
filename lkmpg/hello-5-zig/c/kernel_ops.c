/*
 * Thin C wrapper over the kernel logging API for hello-5.
 * Kernel headers and the pr_info macro live here in C; the module's logic
 * lives in Zig.
 *
 * Why "%s" instead of passing Zig's formatted text directly to pr_info(msg)?
 *   Zig formats each exact line ("myint is an integer: 420\n", etc.) into a
 *   NUL-terminated stack buffer (std.mem.printSentinel), so C only forwards
 *   a string pointer. pr_info("%s", msg) forwards it byte-for-byte and is
 *   safe even if the text ever contains '%' characters.
 * pr_info writes to the kernel log ring buffer, NOT to any terminal; read it
 * with `dmesg` or `journalctl -k`.
 */
#include <linux/kernel.h>
#include <linux/module.h>
#include <linux/printk.h>

#include "hello5.h"

void hello5_log_info(const char *msg)
{
	pr_info("%s", msg);
}
