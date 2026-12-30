/*
 * Thin C wrapper over the kernel logging API for hello-2.
 * Kernel headers and the pr_info macro live here in C; the module's logic
 * lives in Zig.
 *
 * We use pr_info("%s", msg) rather than pr_info(msg): it forwards Zig's string
 * byte-for-byte (so dmesg shows exactly "Hello, world 2" like examples/hello-2.c)
 * and is safe even if msg ever contains '%' characters.
 * pr_info writes to the kernel log ring buffer, NOT to any terminal; read it
 * with `dmesg` or `journalctl -k`.
 */
#include <linux/kernel.h>
#include <linux/module.h>
#include <linux/printk.h>

#include "hello2.h"

void hello2_log_info(const char *msg)
{
	pr_info("%s", msg);
}
