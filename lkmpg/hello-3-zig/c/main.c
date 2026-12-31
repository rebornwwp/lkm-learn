/*
 * Module entry/exit glue in C for the Zig hello-3 example.
 *
 * Mirrors examples/hello-3.c:
 *   - custom function names hello_3_init / hello_3_exit;
 *   - `static` internal linkage;
 *   - __init / __exit section markers from <linux/init.h>;
 *   - module_init() / module_exit() called AFTER the function definitions;
 *   - MODULE_LICENSE("GPL").
 *
 * Where is `hello3_data __initdata`? In Zig (zig/host.zig):
 *   var hello3_data: c_int linksection(".init.data") = 3;
 * That is faithful because <linux/init.h> defines __initdata simply as
 * __section(".init.data"), and Zig's linksection emits the very same GCC
 * section attribute without needing kernel headers.
 *
 * Why module_init/module_exit stay in C: they expand to
 * __attribute__((alias(#fn))) + __attribute__((__copy__(fn))), both requiring
 * `fn` to be defined in THIS C translation unit (see hello-2-zig).
 */
#include <linux/init.h>
#include <linux/module.h>

#include "hello3.h"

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
