/*
 * Thin C wrapper over the kernel logging API for hello-3.
 * Kernel headers and the pr_info macro live here in C; the module's logic
 * lives in Zig.
 *
 * Why "%s" instead of passing Zig's formatted text directly to pr_info(msg)?
 *   pr_info("Hello, world %d\n", hello3_data) needs a format string plus a vararg.
 *   Zig already formats the exact bytes "Hello, world 3\n" into its own stack
 *   buffer (std.mem.printSentinel), so C only needs to forward a NUL-terminated
 *   string. Using pr_info("%s", msg) forwards it byte-for-byte and is safe even
 *   if the formatted text ever contains '%' characters.
 * pr_info writes to the kernel log ring buffer, NOT to any terminal; read it
 * with `dmesg` or `journalctl -k`.
 */
#include <linux/kernel.h>
#include <linux/module.h>
#include <linux/printk.h>

#include "hello3.h"

void hello3_log_info(const char *msg)
{
	pr_info("%s", msg);
}
