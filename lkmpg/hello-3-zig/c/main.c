/*
 * Module entry/exit glue and __initdata definition in C for Zig hello-3.
 *
 * Mirrors examples/hello-3.c:
 *   - `int hello3_data __initdata = 3;` in .init.data via the native macro.
 *     NOTE: upstream uses `static int hello3_data __initdata = 3;`; `static` is
 *     deliberately dropped here because Zig's host.c is a SEPARATE C translation
 *     unit that references hello3_data via extern. With `static`, `hello3_data`
 *     would have internal linkage in c/main.o and ld would fail with
 *     "undefined reference to 'hello3_data'".
 *   - custom function names hello_3_init / hello_3_exit;
 *   - `static` + __init / __exit section markers from <linux/init.h>;
 *   - module_init() / module_exit() called AFTER the function definitions;
 *   - MODULE_LICENSE("GPL").
 *
 * Division of labor:
 *   C owns the variable definition and __initdata attribute; Zig declares
 *   `extern var hello3_data: c_int;` and reads it inside hello3_start (which
 *   is itself in .init.text, so code and data are reclaimed together).
 *
 * Why module_init/module_exit stay in C: they expand to
 * __attribute__((alias(#fn))) + __attribute__((__copy__(fn))), both requiring
 * `fn` to be defined in THIS C translation unit (see hello-2-zig).
 */
#include <linux/init.h>
#include <linux/module.h>

#include "hello3.h"

int hello3_data __initdata = 3;

static int __init hello_3_init(void)
{
	return hello3_start();
}

static void __exit hello_3_exit(void)
{
	hello3_stop();
}

module_init(hello_3_init);
module_exit(hello_3_exit);

MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("Zig implementation of lkmpg hello-3 (__init, __initdata, __exit)");
MODULE_AUTHOR("lkm-learn");
