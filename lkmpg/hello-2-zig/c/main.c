/*
 * Module entry/exit glue in C for the Zig hello-2 example.
 *
 * Mirrors examples/hello-2.c line for line:
 *   - custom function names hello_2_init / hello_2_exit (not the legacy fixed
 *     init_module / cleanup_module names);
 *   - `static` internal linkage (no external symbol pollution);
 *   - __init / __exit section markers from <linux/init.h>;
 *   - module_init() / module_exit() called AFTER the function definitions.
 *
 * The ONLY difference from examples/hello-2.c is inside the two bodies: they
 * call Zig's hello2_start()/hello2_stop() instead of calling pr_info directly.
 * Why does this glue have to exist in C?
 *   1. module_init()/module_exit() use __attribute__((alias(#fn))) and
 *      __attribute__((__copy__(fn))), both of which require `fn` to be
 *      defined in THIS C translation unit.
 *   2. __init/__exit are GCC __section(...) attributes from <linux/init.h>;
 *      placing the entry glue in C puts init_module/cleanup_module (via
 *      __copy) into .init.text/.exit.text cleanly.
 *
 * MODULE_LICENSE("GPL") is required: without it the kernel is tainted and
 * GPL-only exported symbols become unavailable.
 */
#include <linux/init.h>
#include <linux/module.h>

#include "hello2.h"

static int __init hello_2_init(void)
{
	return hello2_start();
}

static void __exit hello_2_exit(void)
{
	hello2_stop();
}

module_init(hello_2_init);
module_exit(hello_2_exit);

MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("Zig implementation of lkmpg hello-2 (module_init/module_exit macros)");
MODULE_AUTHOR("lkm-learn");
