/*
 * Module entry/exit glue in C for the Zig hello-1 example.
 *
 * module_init()/module_exit() use an alias attribute, which must target a
 * function defined in THIS C translation unit. So the entry points
 * (hello1_init / hello1_exit) are defined here in C and simply call the Zig
 * exports (hello1_start / hello1_stop) where the actual logic lives.
 *
 * lkmpg's examples/hello-1.c uses the legacy init_module()/cleanup_module()
 * names; here we use the modern module_init/module_exit macros (the style
 * introduced in hello-2, and the preferred method). On this 5.15 kernel the
 * two forms are equivalent.
 *
 * MODULE_LICENSE("GPL") is required: without it the kernel is tainted and
 * GPL-only exported symbols become unavailable.
 */
#include <linux/init.h>
#include <linux/module.h>

#include "hello1.h"

static int __init hello1_init(void)
{
	return hello1_start();
}

static void __exit hello1_exit(void)
{
	hello1_stop();
}

module_init(hello1_init);
module_exit(hello1_exit);

MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("Zig implementation of lkmpg hello-1 (the simplest module)");
MODULE_AUTHOR("lkm-learn");