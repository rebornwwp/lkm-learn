/*
 * Module entry/exit glue and documentation metadata in C for Zig hello-4.
 *
 * Mirrors examples/hello-4.c ("Demonstrates module documentation"):
 *   - MODULE_LICENSE / MODULE_AUTHOR / MODULE_DESCRIPTION at the TOP of the
 *     file, with upstream's exact strings ("GPL", "LKMPG", "A sample driver"):
 *     these macros ARE the lesson here, so we keep them verbatim. Each expands
 *     to MODULE_INFO(tag, info), which emits a NUL-terminated "tag=info" string
 *     into the ELF .modinfo section (via a __UNIQUE_ID(tag##__LINE__) object).
 *   - custom function names init_hello_4 / cleanup_hello_4 (upstream's names,
 *     different from hello-2/hello-3's hello_N_init / hello_N_exit);
 *   - `static` + __init / __exit section markers from <linux/init.h>;
 *   - module_init() / module_exit() called AFTER the function definitions.
 *
 * Division of labor:
 *   C owns the metadata macros and the module_init/module_exit aliases; Zig
 *   owns the logic bodies hello4_start / hello4_stop. There is no __initdata
 *   in this example, so Zig needs no extern var and no formatting: both
 *   bodies just forward a fixed string to the thin C pr_info wrapper.
 *   hello4_start is still marked linksection(".init.text") in Zig so the
 *   init-only code is reclaimed after insmod, as learned in hello-3.
 *
 * Why module_init/module_exit stay in C: they expand to
 * __attribute__((alias(#fn))) + __attribute__((__copy__(fn))), both requiring
 * `fn` to be defined in THIS C translation unit (see hello-2-zig).
 *
 * Why MODULE_LICENSE must stay in C (and must be a compatible license):
 * modpost reads the license= string from .modinfo; without it the kernel is
 * tainted ('unspecified') at insmod, and GPL-only exported symbols cannot be
 * linked by a GPL-incompatible module.
 */
#include <linux/init.h>
#include <linux/module.h>

#include "hello4.h"

MODULE_LICENSE("GPL");
MODULE_AUTHOR("LKMPG");
MODULE_DESCRIPTION("A sample driver");

static int __init init_hello_4(void)
{
	return hello4_start();
}

static void __exit cleanup_hello_4(void)
{
	hello4_stop();
}

module_init(init_hello_4);
module_exit(cleanup_hello_4);
