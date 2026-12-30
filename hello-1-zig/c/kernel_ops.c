/*
 * Thin C wrapper over the kernel logging API for hello-1 (the counterpart
 * of virtax's c/heap.c etc.). Kernel headers and the pr_info macro live here
 * in C; the module's logic lives in Zig.
 *
 * pr_info writes to the kernel log ring buffer, NOT to any terminal; read it
 * with `dmesg` or `journalctl -k`.
 */
#include <linux/kernel.h>
#include <linux/module.h>
#include <linux/printk.h>

#include "hello1.h"

void hello1_log_info(const char *msg)
{
	pr_info("hello1: %s", msg);
}