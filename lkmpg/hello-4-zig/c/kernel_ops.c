/*
 * Thin C wrapper over the kernel logging API for hello-4.
 * Kernel headers and the pr_info macro live here in C; the module's logic
 * lives in Zig.
 *
 * Why "%s" instead of passing Zig's text directly to pr_info(msg)?
 *   Zig passes a complete NUL-terminated string ("Hello, world 4\n"); C only
 *   forwards it. pr_info("%s", msg) forwards it byte-for-byte and is safe even
 *   if the text ever contains '%' characters.
 * pr_info writes to the kernel log ring buffer, NOT to any terminal; read it
 * with `dmesg` or `journalctl -k`.
 */
#include <linux/kernel.h>
#include <linux/module.h>
#include <linux/printk.h>

#include "hello4.h"

void hello4_log_info(const char *msg)
{
	pr_info("%s", msg);
}
