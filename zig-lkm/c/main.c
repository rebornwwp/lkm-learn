/*
 * Module entry/exit glue in C, same role as virtax's worker/kernel/c/main.c:
 * module_init / module_exit / module_param / MODULE_LICENSE live in C;
 * the actual work is done by Zig (hello_zig_start / hello_zig_stop).
 */
#include <linux/init.h>
#include <linux/module.h>

#include "abi.h"
#include "hello_zig.h"

static char *who = "world";
module_param(who, charp, 0444);
MODULE_PARM_DESC(who, "Who the Zig module says hello to (default: world)");

extern const u32 hello_zig_abi_version;

static int __init hello_zig_init(void)
{
	int error;

	if (hello_zig_abi_version != HELLO_ZIG_ABI) {
		pr_err("hello_zig: abi.zig says ABI %u and abi.h %u: the module is not built from one ABI\n",
		       hello_zig_abi_version, HELLO_ZIG_ABI);
		return -EINVAL;
	}

	error = hello_zig_start(HELLO_ZIG_ABI, who);
	if (error) {
		pr_err("hello_zig: Zig hello_zig_start failed: %d\n", error);
		return error;
	}
	return 0;
}

static void __exit hello_zig_exit(void)
{
	hello_zig_stop();
}

module_init(hello_zig_init);
module_exit(hello_zig_exit);
MODULE_LICENSE("GPL");
MODULE_AUTHOR("reborn");
MODULE_DESCRIPTION("Hello world Linux kernel module written mainly in Zig 0.17.1 (Zig -> C via -ofmt=c, then Kbuild)");
