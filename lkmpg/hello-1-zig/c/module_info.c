/*
 * Module metadata only (no entry-point code at all) for the Zig hello-1 example.
 *
 * Unlike hello-2, this example faithfully reproduces examples/hello-1.c's
 * legacy fixed-name style: Zig itself exports `init_module` and `cleanup_module`
 * (see zig/host.zig), and modpost's hello1.mod.c links against those symbols.
 * So there is no module_init()/module_exit() call and no C entry wrapper here.
 *
 * MODULE_LICENSE("GPL") must stay in C because it is a kernel macro emitting
 * .modinfo key=value strings; without it the kernel is tainted and GPL-only
 * exported symbols become unavailable.
 *
 * This file is deliberately named module_info.c (not main.c) to demonstrate
 * that Kbuild compiles whatever Kbuild lists in hello1-y — file names carry
 * no special meaning to the kernel build system.
 */
#include <linux/module.h>

MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("Zig implementation of lkmpg hello-1 (legacy init_module/cleanup_module)");
MODULE_AUTHOR("lkm-learn");
