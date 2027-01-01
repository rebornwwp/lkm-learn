/*
 * Module parameter definitions/registration and entry/exit glue in C for
 * Zig hello-5.
 *
 * Mirrors examples/hello-5.c ("Demonstrates command line argument passing"):
 *   - the six parameter variables with upstream's exact types and initializers;
 *   - module_param() / module_param_array() / MODULE_PARM_DESC() kept verbatim,
 *     including upstream's permissions:
 *       myshort   short      S_IRUSR|S_IWUSR|S_IRGRP|S_IWGRP  (0660)
 *       myint     int        S_IRUSR|S_IWUSR|S_IRGRP|S_IROTH  (0644)
 *       mylong    long       S_IRUSR                          (0400)
 *       mystring  charp      0000                             (no sysfs file)
 *       myintarray int[2]    0000, count in &arr_argc          (no sysfs file)
 *   - MODULE_LICENSE("GPL") (upstream hello-5.c has no MODULE_AUTHOR or
 *     MODULE_DESCRIPTION);
 *   - custom function names hello_5_init / hello_5_exit; `static` +
 *     __init / __exit from <linux/init.h>; module_init() / module_exit()
 *     called AFTER the function definitions.
 *
 * Two deliberate edits to upstream's variable declarations:
 *   1. `static` is REMOVED from all six variables so Zig's host.c (a separate
 *      C translation unit) can reference them with `extern var`; with
 *      `static` they would have internal linkage and ld would fail with
 *      "undefined reference". This also matches the book's prose ("declare
 *      the variables ... as global").
 *   2. NO `__initdata` on them: module_param() emits resident `struct
 *      kernel_param` records into `__param` whose `.arg` (and sysfs `.get`/
 *      `.set`) point at these variables for the WHOLE module lifetime, and
 *      module_param_array() emits a `struct kparam_array` holding &arr_argc
 *      and myintarray. Reading them from .init.text code is fine (init code
 *      may read resident data); freeing them as initdata would be use-after-free.
 *
 * Why module_param / MODULE_PARM_DESC stay in C:
 *   module_param expands to param_check_##type() type checks, a `static
 *   struct kernel_param` in `__section("__param")` with .ops = &param_ops_##type
 *   and .perm = VERIFY_OCTAL_PERMISSIONS(perm), and a `.modinfo` parmtype=
 *   string. module_param_array additionally builds `static const struct
 *   kparam_array` with ARRAY_SIZE(name). MODULE_PARM_DESC emits "parm=name:desc"
 *   into `.modinfo`. These are pure kernel-header macro dialect, so C owns
 *   them; Zig consumes the resulting variable values through extern var.
 *
 * Why module_init/module_exit stay in C: they expand to
 * __attribute__((alias(#fn))) + __attribute__((__copy__(fn))), both requiring
 * `fn` to be defined in THIS C translation unit (see hello-2-zig).
 */
#include <linux/init.h>
#include <linux/kernel.h> /* for ARRAY_SIZE(), used by module_param_array */
#include <linux/module.h>
#include <linux/moduleparam.h>
#include <linux/stat.h>

#include "hello5.h"

MODULE_LICENSE("GPL");

short int myshort = 1;
int myint = 420;
long int mylong = 9999;
char *mystring = "blah";
int myintarray[2] = { 420, 420 };
int arr_argc = 0;

module_param(myshort, short, S_IRUSR | S_IWUSR | S_IRGRP | S_IWGRP);
MODULE_PARM_DESC(myshort, "A short integer");
module_param(myint, int, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH);
MODULE_PARM_DESC(myint, "An integer");
module_param(mylong, long, S_IRUSR);
MODULE_PARM_DESC(mylong, "A long integer");
module_param(mystring, charp, 0000);
MODULE_PARM_DESC(mystring, "A character string");

module_param_array(myintarray, int, &arr_argc, 0000);
MODULE_PARM_DESC(myintarray, "An array of integers");

static int __init hello_5_init(void)
{
	return hello5_start();
}

static void __exit hello_5_exit(void)
{
	hello5_stop();
}

module_init(hello_5_init);
module_exit(hello_5_exit);
