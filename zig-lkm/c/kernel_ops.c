/*
 * Thin C wrappers over Linux kernel APIs (the counterpart of virtax's
 * c/heap.c etc.). Kernel headers, printk wrappers and allocator flags live
 * here in C; the module's logic lives in Zig.
 */
#include <linux/kernel.h>
#include <linux/module.h>
#include <linux/printk.h>
#include <linux/slab.h>
#include <linux/types.h>

#include "hello_zig.h"

void hello_zig_log_info(const char *msg)
{
	pr_info("hello_zig: %s", msg);
}

void hello_zig_log_info_u64(const char *label, u64 value)
{
	pr_info("hello_zig: %s%llu\n", label, (unsigned long long)value);
}

void hello_zig_log_err(const char *msg, int err)
{
	pr_err("hello_zig: %s (err=%d)\n", msg, err);
}

void *hello_zig_kmalloc(u64 size)
{
	return kmalloc((size_t)size, GFP_KERNEL);
}

void hello_zig_kfree(void *ptr)
{
	kfree(ptr);
}
