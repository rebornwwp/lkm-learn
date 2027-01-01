# hello-5（Zig 实现）—— 模块命令行参数（`module_param` / `module_param_array` / `MODULE_PARM_DESC`）

> 目标：在原装 QEMU Ubuntu 22.04 客户机（内核 `5.15.0-217-generic`，gcc `11.4.0`，**Zig 固定 `0.17.1`**）上，
> 按既定技术路线 `zig build-obj -ofmt=c` → C 包装（`zig.c`）→ 客户机 Kbuild（`./compiler` 选 gcc）复现
> `sysprog21/lkmpg` 的 `examples/hello-5.c`（`lkmpg.tex` `sec:modparam` *Passing Command Line Arguments to a Module*）。
>
> 本目录完全自包含，不引用兄弟例子的任何文件。上游 `/home/reborn/lkmpg` 只读未动。
>
> 模块文件名与内核模块名：`Kbuild` 里 `obj-m := hello-5.o` 产出 **`hello-5.ko`**（带连字符）；
> Kbuild 把 `-` 换成 `_`，内核内部模块名（`lsmod`、`rmmod`、`/sys/module/...`、kallsyms 第 4 列）都是 **`hello_5`**。

---

## 1. 原例在教什么

### 1.1 上游原例（`examples/hello-5.c`，68 行，逐字）

```c
/*
 * hello-5.c - Demonstrates command line argument passing to a module.
 */
#include <linux/init.h>
#include <linux/kernel.h> /* for ARRAY_SIZE() */
#include <linux/module.h>
#include <linux/moduleparam.h>
#include <linux/printk.h>
#include <linux/stat.h>

MODULE_LICENSE("GPL");

static short int myshort = 1;
static int myint = 420;
static long int mylong = 9999;
static char *mystring = "blah";
static int myintarray[2] = { 420, 420 };
static int arr_argc = 0;

/* module_param(foo, int, 0000)
 * The first param is the parameter's name.
 * The second param is its data type.
 * The final argument is the permissions bits,
 * for exposing parameters in sysfs (if non-zero) at a later stage.
 */
module_param(myshort, short, S_IRUSR | S_IWUSR | S_IRGRP | S_IWGRP);
MODULE_PARM_DESC(myshort, "A short integer");
module_param(myint, int, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH);
MODULE_PARM_DESC(myint, "An integer");
module_param(mylong, long, S_IRUSR);
MODULE_PARM_DESC(mylong, "A long integer");
module_param(mystring, charp, 0000);
MODULE_PARM_DESC(mystring, "A character string");

/* module_param_array(name, type, num, perm);
 * The first param is the parameter's (in this case the array's) name.
 * The second param is the data type of the elements of the array.
 * The third argument is a pointer to the variable that will store the number
 * of elements of the array initialized by the user at module loading time.
 * The fourth argument is the permission bits.
 */
module_param_array(myintarray, int, &arr_argc, 0000);
MODULE_PARM_DESC(myintarray, "An array of integers");

static int __init hello_5_init(void)
{
    int i;

    pr_info("Hello, world 5\n=============\n");
    pr_info("myshort is a short integer: %hd\n", myshort);
    pr_info("myint is an integer: %d\n", myint);
    pr_info("mylong is a long integer: %ld\n", mylong);
    pr_info("mystring is a string: %s\n", mystring);

    for (i = 0; i < ARRAY_SIZE(myintarray); i++)
        pr_info("myintarray[%d] = %d\n", i, myintarray[i]);

    pr_info("got %d arguments for myintarray.\n", arr_argc);
    return 0;
}

static void __exit hello_5_exit(void)
{
    pr_info("Goodbye, world 5\n");
}

module_init(hello_5_init);
module_exit(hello_5_exit);
```

### 1.2 核心机制一句话

Linux 模块没有用户态 `main(int argc, char **argv)` 那样的入口参数。`insmod hello-5.ko myint=7` 里写在 `.ko` 后面的
`name=value` 字符串，是内核模块加载器在**调用 `module_init` 之前**，拿着模块 ELF 的 **`__param` 节**（里面是若干
`struct kernel_param` 描述符）逐个查表，调用每个参数自己的 `ops->set`（如 `param_set_int`）把字符串解析并写进模块变量。

`module_param(name, type, perm)` 的三个参数各司其职：

| 宏参数 | 作用 | 本例取值 |
| --- | --- | --- |
| `name` | 参数名（`insmod` 用的 `name`、描述符名字、sysfs 文件名），同时 C 变量名默认同名 | `myshort`、`myint`、`mylong`、`mystring`、`myintarray` |
| `type` | 拼接到 `param_ops_##type` 与 `param_check_##type` 上，决定字符串怎么解析、写多宽，以及 `.modinfo` 里的 `parmtype` 字符串 | `short` / `int` / `long` / `charp` / `array of int`（数组宏拼 `"array of " #type`） |
| `perm` | **只决定 sysfs 参数文件的权限**（`perm == 0` 时干脆**不建 sysfs 文件**），不影响 `insmod` 能否传值 | `0660` / `0644` / `0400` / `0000` / `0000` |

`MODULE_PARM_DESC(name, "desc")` 只在 `.modinfo` 里写一条 `parm=name:desc` 字符串，给用户态 `modinfo` 看，内核加载逻辑不读它。

数组参数 `module_param_array(name, type, nump, perm)` 多一层 `struct kparam_array`：内层 `ops` 仍是单元素类型
（本例 `param_ops_int`），外层参数描述符的 `ops` 换成 `param_array_ops`，负责按逗号切分、检查元素个数不超过 `ARRAY_SIZE(name)`、
逐个交给内层 `ops` 写入数组元素，并把实际写入的个数写到 `*nump`（本例 `arr_argc`）。

### 1.3 与前几例的递进关系

| 例子 | 新增主题 | 关键节/数据结构 |
| --- | --- | --- |
| `hello-1-zig` | 固定入口 `init_module`/`cleanup_module` | 代码全在常驻 `.text` |
| `hello-2-zig` | `module_init`/`module_exit` 宏别名 | `.init.text` / `.exit.text` |
| `hello-3-zig` | `__init`/`__initdata`/`__exit` 初始化内存回收 | `.init.text` + `.init.data` 运行期释放 |
| `hello-4-zig` | `MODULE_LICENSE`/`AUTHOR`/`DESCRIPTION` | `.modinfo`（`license=` 等）与许可证 taint |
| **`hello-5-zig`** | **模块参数与 sysfs 参数文件** | **`__param`（200B）、`.rodata` 里的 `kparam_array`（32B）、`.modinfo` 的 `parm=`/`parmtype=`、常驻 `.data`/`.bss` 参数变量、`/sys/module/hello_5/parameters/`** |

注意与 `hello-3` 的一个**关键反差**：`hello-3` 里专门做 `__initdata` 的示例变量是“只在 init 用一次、用完释放”；
而 `hello-5` 的参数变量虽然也在 init 里被读取打印，却**绝不能标 `__initdata`**——因为 `__param` 描述符和 sysfs 文件在
模块整个生命周期里都引用它们（第 7、9 节有运行时 `page fault` oops 铁证）。但**读参数的那段代码** `hello5_start`
依然放在 `.init.text` 里，用完照样回收。

### 1.4 书稿预期输出核对

`lkmpg.tex` 中 `hello-5` 的两个示例命令是：

- `sudo insmod hello-5.ko mystring=bebop myintarray=-1` → `myintarray` 只有 1 个元素给了初值，第 2 个槽保持 `420`，`arr_argc = 1`；
- `sudo insmod hello-5.ko mystring=supercalifragilisticexpialidocious myintarray=-1,-1` → 两个槽都是 `-1`，`arr_argc = 2`。

本复现两组均逐行精确匹配（见 §6.2）。上游 `hello_5_init` 第一行 `pr_info("Hello, world 5\n=============\n")`
打出的分隔线是 **13 个 `=` 且行首无空格**（`\n` 后紧跟 `=`），实测 `dmesg -t` 里就是 `=============`。

---

## 2. 本复现的分层与完整源码

### 2.1 目录结构（完全自包含）

```text
lkmpg/hello-5-zig/
├── Makefile                 # Kbuild 入口（调用 ./compiler 选内核同主版本 gcc 并传 KCFLAGS）
├── compiler                 # 选与 /lib/modules/$(uname -r)/build 同版本 gcc 的包装脚本（前缀提示已改为 hello5:）
├── Kbuild                   # obj-m := hello-5.o；hello-5-y := c/main.o c/kernel_ops.o zig.o；zig.o 专属 CFLAGS
├── zig-as-c                 # zig build-obj -ofmt=c 的固定参数（禁 SSE/SSE2/MMX/x87、-mno-red-zone、ReleaseSmall 等）
├── zig-kernel/              # 与 Zig 0.17.1 配套的 zig.h 及标准头（供 Kbuild 编 host.c）
├── zig.c                    # 包装 host.c：<linux/types.h>、#undef noinline、#define __STDC_NO_ATOMICS__ 1（故意不含 c/hello5.h）
├── c/
│   ├── hello5.h             # 跨语言函数原型契约（前缀 hello5_，供 check_externs.py 校验）
│   ├── kernel_ops.c         # 唯一内核日志薄封装：hello5_log_info -> pr_info("%s", msg)
│   └── main.c               # 6 个参数变量（去 static、常驻）+ 原版 module_param/MODULE_PARM_DESC + 入口胶水 + MODULE_LICENSE
├── zig/
│   ├── host.zig             # extern var 声明 6 个参数 + .init.text 的 hello5_start + 常驻 .text 的 hello5_stop
│   └── kernel.zig           # extern fn hello5_log_info + pub const log.info 命名空间别名
├── tools/
│   ├── check_externs.py     # 比对 host.c 与 c/hello5.h 中 hello5_ 前缀函数原型（与 hello-3/4 同款通用检查器）
│   ├── check_frames.py      # 反汇编查栈帧上限（CONFIG_FRAME_WARN=1024，合并 .cold）与向量化情况
│   └── check_entry.py       # 本例专用 ELF 检查器：入口别名、6 变量初值/节、__param 5x40B、kparam_array 32B、.modinfo 精确集合（含 --self-test 14 例）
├── build.sh                 # 宿主 zig → host.c → 同步客户机（tar -m 消时钟差）→ 客户机 Kbuild → 4 道硬检查闸门
├── run-qemu.sh              # 一键端到端验收：调 build.sh --vm 后在客户机跑完整 Python 验证矩阵并清理现场
└── README.md                # 本文件
```

约定说明：
- 跨边界 C 符号统一用无连字符前缀 `hello5_`（C 标识符不能有 `-`）。
- `Kbuild` 只对 `zig.o` 屏蔽 unused/builtin/undef 等告警并加 `-I$(src)/zig-kernel`，手写 C（`c/main.o`、`c/kernel_ops.o`）保持内核默认严格告警：
  ```makefile
  obj-m := hello-5.o
  hello-5-y := c/main.o c/kernel_ops.o zig.o
  CFLAGS_zig.o := -I$(src)/zig-kernel
  CFLAGS_zig.o += $(foreach quiet,unused-variable unused-but-set-variable unused-const-variable unused-function \
  		declaration-after-statement \
  		builtin-declaration-mismatch incompatible-library-redeclaration undef,\
  	$(call cc-disable-warning,$(quiet)))
  ```

### 2.2 C 侧：参数定义、注册宏与入口胶水（`c/main.c`）

```c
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
```

（上面代码块省略了 `c/main.c` 顶部第 1–45 行共 45 行英文说明注释，因此原文件里 `module_param(myint, ...)` 实际在第 65 行——
与 §7.4 编译器报错中的 `c/main.c:65:1` 一致；代码语句本身逐字一致。）

这里相对上游原例**只有两处有意改动**，其余宏、类型、初值、权限表达式、`MODULE_LICENSE("GPL")` 全部逐字照抄
（上游本例本来就没有 `MODULE_AUTHOR` 和 `MODULE_DESCRIPTION`，本例也不加）：

1. **去掉 6 个变量的 `static`**（包括 `arr_argc`）：
   - 跨编译单元链接必需：`c/main.c` 与 `zig.c`（内嵌 `host.c`）是两个独立 `.o`。Zig 侧写 `extern var myshort: c_short;`
     经 `-ofmt=c` 生成的是 `extern short myshort;`，链接时要求 C 侧是**外部链接**符号。若保留 `static`，`myshort` 只在
     `c/main.o` 内部可见，MODPOST 会报 `ERROR: modpost: "myshort" [...] undefined!`（反向实验 R2 实测，见 §7.2）。
   - 防 GCC 常量折叠/私有化：非 `static` 全局变量可被外部模块外引用（也可被内核参数解析器改写），GCC `-O2` 不会把
     `hello5_start` 里的 `myint` 当成永远等于 `420`。Zig `extern var` 生成的 C 声明也不带初值，编译 `host.c` 时无从折叠。
   - 副作用（完全无害且被检查器利用）：C 侧这 6 个变量从 `LOCAL OBJECT` 变成 `GLOBAL OBJECT`（符号表可见），
     而 `__param_<name>`、`__param_str_<name>`、`__param_arr_myintarray` 因为宏里写了 `static` 仍是 `LOCAL`。
2. **绝不加 `__initdata`**：参数变量落在常驻 `.data`（5 个有非零初值的变量共 30B，外加 `mystring` 指针）与 `.bss`
   （`arr_argc` 4B），而不是 `.init.data`。原因与实验铁证见 §3.7、§7.1。

为什么这些留在 C：书稿正文明确说参数变量应声明为 global，而 `module_param*` / `MODULE_PARM_DESC` 展开后全是
内核头文件方言（`param_check_*` 静态断言式类型检查、`VERIFY_OCTAL_PERMISSIONS`、`__section("__param")`、`__MODULE_INFO`
字符串宏、`ARRAY_SIZE`），按项目既定“C 翻译内核宏方言，Zig 写业务逻辑”的分工，全部放在 C 拥有。

### 2.3 Zig 侧：读取参数与日志（`zig/host.zig` + `zig/kernel.zig`）

`zig/kernel.zig` 与前几例一样只有一行 `extern fn` 加一个命名空间别名：

```zig
extern fn hello5_log_info(msg: [*:0]const u8) void;

pub const log = struct {
    pub const info = hello5_log_info;
};
```

`zig/host.zig`（省略注释后的完整代码，所有语句逐字一致）：

```zig
const std = @import("std");
const kernel = @import("kernel.zig");

pub const panic = std.debug.no_panic;

extern var myshort: c_short;
extern var myint: c_int;
extern var mylong: c_long;
extern var mystring: [*:0]u8;
extern var myintarray: [2]c_int;
extern var arr_argc: c_int;

/// Format one line with a trailing NUL into `buf` and forward it via pr_info("%s").
/// If a caller passes an oversized mystring that does not fit in `buf`, log a
/// clear diagnostic instead of failing insmod or panicking (kernel has no stderr).
fn logFormatted(buf: []u8, comptime format: []const u8, args: anytype) void {
    const msg = std.mem.printSentinel(buf, format, args, 0) catch {
        kernel.log.info("hello5: formatted line too long for 256-byte stack buffer\n");
        return;
    };
    kernel.log.info(msg.ptr);
}

export fn hello5_start() linksection(".init.text") callconv(.c) c_int {
    var buf: [256]u8 = undefined;

    kernel.log.info("Hello, world 5\n=============\n");
    logFormatted(&buf, "myshort is a short integer: {d}\n", .{myshort});
    logFormatted(&buf, "myint is an integer: {d}\n", .{myint});
    logFormatted(&buf, "mylong is a long integer: {d}\n", .{mylong});
    logFormatted(&buf, "mystring is a string: {s}\n", .{std.mem.span(mystring)});

    for (0..myintarray.len) |i| {
        logFormatted(&buf, "myintarray[{d}] = {d}\n", .{ i, myintarray[i] });
    }
    logFormatted(&buf, "got {d} arguments for myintarray.\n", .{arr_argc});
    return 0;
}

export fn hello5_stop() callconv(.c) void {
    kernel.log.info("Goodbye, world 5\n");
}
```

要点逐条解释：

- **`extern var` 类型与 C 的 x86-64 ABI 一一对应**：

  | Zig 声明 | Zig 实际类型 | C 变量类型 | 宽度 | 所在节 |
  | --- | --- | --- | --- | --- |
  | `extern var myshort: c_short` | `i16` | `short int` | 2B | `.data`（`+0x1c`） |
  | `extern var myint: c_int` | `i32` | `int` | 4B | `.data`（`+0x18`） |
  | `extern var mylong: c_long` | `i64` | `long int`（x86-64 LP64） | 8B | `.data`（`+0x10`） |
  | `extern var mystring: [*:0]u8` | 非可选 NUL 结尾指针 | `char *`（指向 `.rodata` 中 `"blah"`） | 8B | 指针在 `.data`（`+0x08`），字符串在 `.rodata` |
  | `extern var myintarray: [2]c_int` | 2×`i32` 连续数组 | `int[2]` | 8B | `.data`（`+0x00`） |
  | `extern var arr_argc: c_int` | `i32` | `int` | 4B | `.bss`（`+0x00`，NOBITS 零初始化） |

  注：`zig build-obj -ofmt=c` 生成的 `host.c` 里，`myintarray` 的 C 类型是 Zig 为定长数组生成的 8 字节包装结构体
  `struct arr_2_c_int_1111`，在 x86-64 SysV ABI 下与 C `int[2]` 的内存布局和地址传递完全兼容（已由 `check_entry.py`
  的字节读取与全部运行结果证实）；`mystring` 生成为 `uint8_t *mystring;`，对应 `char *`。
  这里用 `extern var`（引用 C 已分配的存储）而**不是** `export var`（会另定义一个新变量，C 和 Zig 各一份，参数写到 C 那份、Zig 读另一份）。

- **格式化与 `%` 安全**：`std.mem.printSentinel(buf, fmt, args, 0)` 在栈上 `[256]u8` 里生成带末尾 `\0` 的完整字符串，
  返回的 `[:0]u8` 切片的 `.ptr` 正好传给 `kernel.log.info`（即 C `hello5_log_info(msg)`）。C 侧固定写 `pr_info("%s", msg)`：
  - Zig 不需要也不允许去碰内核 `printk` 宏和变参函数（向 C 可变参函数传 Zig 字面量还要处理默认参数提升）；
  - 即便 `mystring` 含 `%x%x%n` 这类格式串字符，因为 `msg` 只是 `%s` 的参数，内核 `printk` 也只当普通字节打印（§6.2 第 7 组实测）。
- **数组循环打满 2 个槽**：上游写的是 `for (i = 0; i < ARRAY_SIZE(myintarray); i++)`，不是 `i < arr_argc`！
  所以 `myintarray=-1` 时打印 `myintarray[0] = -1`、`myintarray[1] = 420`，然后才是 `got 1 arguments for myintarray.`
  Zig 里 `myintarray` 是 `[2]c_int`，`.len` 在编译期就是 2，等价于 `ARRAY_SIZE`。
- **`linksection(".init.text")` 只标在 `hello5_start` 上**：`hello5_stop` 留在普通 `.text`（`rmmod` 时 `.init.text` 早已释放）。
  `hello5_start` 读取的是常驻 `.data`/`.bss` 变量——**`.init.text` 代码读常驻数据是完全合法的**（MODPOST 禁止的是反方向：
  常驻代码/数据引用 `.init.*`），因此 MODPOST 0 警告。

### 2.4 `zig.c` 与 `c/kernel_ops.c`

`zig.c` 与前几例保持一致（不 include `c/hello5.h`，让 `host.c` 独立成编译单元，由 `check_externs.py` 交叉检查）：

```c
#include <linux/types.h>
#undef noinline
#define __STDC_NO_ATOMICS__ 1
#include "host.c"
```

`c/kernel_ops.c` 的核心只有 3 行函数体：

```c
void hello5_log_info(const char *msg)
{
	pr_info("%s", msg);
}
```

---

## 3. 宏展开与 ELF 数据结构（基于客户机 5.15.0-217 头文件原文 + 实测字节）

以下宏原文全部摘自客户机 `/lib/modules/$(uname -r)/build/include/linux/`（版本 `5.15.0-217-generic`），
ELF 数值全部来自本例实际编出的 `hello-5.ko`（BuildID `5989f5f3597d39f2bb6760e4810cb660204ad72d`）。

### 3.1 标量参数展开链（`linux/moduleparam.h`）

```c
/* line 126 */
#define module_param(name, type, perm)				\
	module_param_named(name, name, type, perm)

/* line 149 */
#define module_param_named(name, value, type, perm)			   \
	param_check_##type(name, &(value));				   \
	module_param_cb(name, &param_ops_##type, &value, perm);		   \
	__MODULE_PARM_TYPE(name, #type)

/* line 175 */
#define module_param_cb(name, ops, arg, perm)				      \
	__module_param_call(MODULE_PARAM_PREFIX, name, ops, arg, perm, -1, 0)

/* line 286 */
#define __module_param_call(prefix, name, ops, arg, perm, level, flags)	\
	static_assert(sizeof(""prefix) - 1 <= MAX_PARAM_PREFIX_LEN);	\
	static const char __param_str_##name[] = prefix #name;		\
	static struct kernel_param __moduleparam_const __param_##name	\
	__used __section("__param")					\
	__aligned(__alignof__(struct kernel_param))			\
	= { __param_str_##name, THIS_MODULE, ops,			\
	    VERIFY_OCTAL_PERMISSIONS(perm), level, flags, { arg } }

/* line 28 */
#define __MODULE_PARM_TYPE(name, _type)					  \
	__MODULE_INFO(parmtype, name##type, #name ":" _type)
```

因为本文件按模块编译（`#ifdef MODULE`），`MODULE_PARAM_PREFIX` 是空字符串（`KBUILD_MODNAME "."` 只在编进内核内置 `built-in.a` 时用），
`__MODULE_INFO_PREFIX` 也是空。所以 `module_param(myint, int, ...)` 展开后产生 4 样东西：

1. **编译期类型检查 `param_check_int(myint, &myint)`**：
   ```c
   /* line 402（param_check_int 在 line 423） */
   #define __param_check(name, p, type) \
   	static inline type __always_unused *__check_##name(void) { return(p); }
   #define param_check_int(name, p) __param_check(name, p, int)
   ```
   注意 `__param_check` 的形参是 `(void)`，`p`（即 `&(value)`）用在函数体里。`module_param(myint, int, ...)` 实际展开为
   `static inline int __always_unused *__check_myint(void) { return (&myint); }`——
   它**只检查 C 变量的 C 类型与宏声明的类型是否一致**（比如把变量声明成 `long myint` 却写 `module_param(myint, int, ...)`，
   `return (&myint);` 就会触发 `int *` 返回类型与 `long *` 不兼容的编译诊断）。它**不检查 `insmod` 传进来的字符串**（那是运行期 `param_ops_int.set` 的活）。
   由于 `static inline` + `__always_unused`，GCC 完全不发射这个函数：实测 `.ko` 符号表中 `__check_` 符号数为 **0**（`readelf -sW` 管道 `grep -c __check_` 输出 0）。
2. **`__param_str_myint` 字符串对象**：`static const char[]` 值为 `"myint"`，放在 `.rodata`（如 `myintarray` 对应
   `__param_str_myintarray` 大小 11B = `"myintarray\0"`），作为 `kernel_param.name` 的指向目标。
3. **`__param_myint` 描述符**：`static struct kernel_param __moduleparam_const __param_myint`，放进名为 `__param` 的 ELF 节
   （`__used` 防止 GCC 当未用静态变量删掉）。`__moduleparam_const` 在 x86-64 上是 `const`（`moduleparam.h` 第 275–283 行：
   只有 `CONFIG_ALPHA`/`CONFIG_IA64`/`CONFIG_PPC64` 因 UNIX ABI 重定位限制才不定义成 `const`）。实测 `readelf -SW` 中
   `__param` 节 flags 为 `A`（Alloc，**非 `W` 可写**）；参数值写的是 `.data`/`.bss` 里的变量，描述符本身不需要被改写。
4. **`.modinfo` 里一条 `parmtype=myint:int`**：来自 `__MODULE_PARM_TYPE(myint, "int")`。

其中 `THIS_MODULE` 在模块编译下是 `(&__this_module)`（定义在 Kbuild 生成的 `hello-5.mod.c` 里，位于 `.gnu.linkonce.this_module`），
`.ko` 里 `__param` 每条记录的 `+8` 偏移处都有一个指向 `__this_module` 的重定位项 `R_X86_64_64`。

### 3.2 `MODULE_PARM_DESC` 与 `__MODULE_INFO`（`linux/moduleparam.h`）

```c
/* moduleparam.h line 23-26 */
#define __MODULE_INFO(tag, name, info)					  \
	static const char __UNIQUE_ID(name)[]				  \
		__used __section(".modinfo") __aligned(1)		  \
		= __MODULE_INFO_PREFIX __stringify(tag) "=" info

/* moduleparam.h line 28-29, 33-34（省略中间注释） */
#define __MODULE_PARM_TYPE(name, _type)					  \
	__MODULE_INFO(parmtype, name##type, #name ":" _type)

#define MODULE_PARM_DESC(_parm, desc) \
	__MODULE_INFO(parm, _parm, #_parm ":" desc)
```

所以 `MODULE_PARM_DESC(myint, "An integer")` 展开后就是往 `.modinfo` 节塞一个 `__aligned(1)` 的 NUL 结尾字符串
`"parm=myint:An integer\0"`。注意：它**只产生 `.modinfo` 字符串，不产生 `__param` 描述符，也不碰任何变量**。
删掉一条 `MODULE_PARM_DESC` 不影响参数加载和运行（`insmod` 照样工作），只会让 `modinfo` 少一行说明——
这也是构建期反向实验 R3（§7.3）验证的点。

### 3.3 `struct kernel_param` 的 40B 布局（x86-64）

客户机 `moduleparam.h` 第 69–81 行原文：

```c
struct kernel_param {
	const char *name;
	struct module *mod;
	const struct kernel_param_ops *ops;
	const u16 perm;
	s8 level;
	u8 flags;
	union {
		void *arg;
		const struct kparam_string *str;
		const struct kparam_array *arr;
	};
};
```

逐字段偏移与大小（x86-64 LP64，8 字节对齐，`sizeof == 40`）：

| 偏移 | 字段 | 类型 | 宽度 | 本例值（由 `check_entry.py` 逐字节+重定位核验） |
| --- | --- | --- | --- | --- |
| `+0` | `name` | `const char *` | 8B | 重定位指向 `__param_str_<name>`（如 `"myint"`） |
| `+8` | `mod` | `struct module *` | 8B | 重定位指向 `__this_module + 0` |
| `+16` | `ops` | `const struct kernel_param_ops *` | 8B | 外部符号重定位：`param_ops_short` / `param_ops_int` / `param_ops_long` / `param_ops_charp` / `param_array_ops` |
| `+24` | `perm` | `const u16` | 2B | `0o660` / `0o644` / `0o400` / `0` / `0`（十进制 `432/420/256/0/0`） |
| `+26` | `level` | `s8` | 1B | `-1`（`0xff`；`module_param_cb` 传入的 level 就是 `-1`） |
| `+27` | `flags` | `u8` | 1B | `0`（`module_param` 非 `_unsafe` 版本 flags 为 0） |
| `+28` | （对齐填充） | — | 4B | 0 |
| `+32` | `arg` / `str` / `arr`（union） | 指针 | 8B | 标量与 `charp` 走 `.arg`：重定位指向变量本身（如 `myint+0`、`mystring+0`）；数组走 `.arr`：指向 `__param_arr_myintarray` |

注：`.arg` 对 `charp` 类型指向的是**指针变量 `mystring` 的地址**（`char **`），不是 `"blah"` 字符串的地址——
这样 `param_set_charp` 才能在用户改参数时把 `mystring` 这个指针改指到新分配的字符串缓冲区。

**重要实测细节：`__param` 节里 5 条描述的物理顺序是源码的反序！**
通过 `readelf -sW` 对 `__param` 节内局部符号按 `st_value` 排序（原版 C 与 Zig 版完全一致）：

```text
  +0x00 __param_myintarray size=40
  +0x28 __param_mystring   size=40
  +0x50 __param_mylong     size=40
  +0x78 __param_myint      size=40
  +0xa0 __param_myshort    size=40
```

`__param` 总大小 `0xc8 = 200B = 5 × 40B`。内核加载器 `parse_args` 遍历 `[__start___param, __stop___param)` 时按名字匹配参数，
顺序无关紧要；而 `tools/check_entry.py` 是**按符号名 `__param_<name>` 找到符号值（偏移）再解引用该 40B** 的，
不依赖物理顺序（反向实验 `--self-test` 覆盖了顺序无关性）。

### 3.4 为什么 `modinfo -F parm` 是正序、`modinfo -F parmtype` 是反序，且括号里多了 `(type)`？

直接看 `hello-5.ko` 的 `.modinfo` 节（实测 **405 字节**，以 `\0` 分隔共 **16 项**，按物理偏移顺序）：

```text
[ 0] parm=myintarray:An array of integers
[ 1] parmtype=myintarray:array of int
[ 2] parm=mystring:A character string
[ 3] parmtype=mystring:charp
[ 4] parm=mylong:A long integer
[ 5] parmtype=mylong:long
[ 6] parm=myint:An integer
[ 7] parmtype=myint:int
[ 8] parm=myshort:A short integer
[ 9] parmtype=myshort:short
[10] license=GPL
[11] srcversion=F3E2CD35C01B14F9FB64EE8
[12] depends=
[13] retpoline=Y
[14] name=hello_5
[15] vermagic=5.15.0-217-generic SMP mod_unload modversions 
```

（注：`srcversion` 哈希值随源码/编译版本而变，上面是本次构建的真实值；`vermagic` 末尾带一个空格。）

物理顺序规律非常清楚：`module_param` 行发的 `parmtype=` 与它**紧跟的下一行** `MODULE_PARM_DESC` 发的 `parm=` 相邻，
而且 GCC 对 `.modinfo` 这种 `__section` 同名静态字符数组的发射顺序相对源码是**逆序**的（`__param` 节也是同一个发射规律），
所以物理上是 `myintarray` 那对在最前面、`myshort` 那对在最后面。

用户态 `modinfo`（客户机实测 **kmod version 29**）怎么展示它们（均为实测结果）：
- 不带 `-F` 的 `modinfo ./hello-5.ko` 和 `modinfo -F parm ./hello-5.ko`：输出 5 行 `parm`，顺序是
  **`myshort`、`myint`、`mylong`、`mystring`、`myintarray`**（源码正序），并且自动把同名的 `parmtype` 值用括号拼在后面！
- `modinfo -F parmtype ./hello-5.ko`：直接按 `.modinfo` 里 `parmtype=` 出现的物理顺序输出，所以是
  **`myintarray`、`mystring`、`mylong`、`myint`、`myshort`**（源码反序），**不带括号**。

换句话说：**`parm=` 字符串里根本没有 `(short)` 或 `(array of int)`**——括号、空格和类型名是 `modinfo` 把 `parmtype=` 查出来拼上去的；
数组的 `parmtype` 值本身是字面量 `"array of int"`（因为数组宏写的是 `"array of " #type`），拼上后就是 `(array of int)`。
`run-qemu.sh` 验证时直接断言 `modinfo -F parm` 输出等于上述 5 行源码正序带括号列表、`modinfo -F parmtype` 输出等于上述
5 行反序不带括号列表，并用 `modinfo -F` 断言 `name=hello_5`、`license=GPL`、`author`/`description` 为空；`check_entry.py`
直接解析 ELF 的 `.modinfo` 原始字节，对 `parm=` 和 `parmtype=` 各自**排序后**与 5 条期望列表精确相等比对（多一条、少一条、
错一个字符都会失败），同时断言 `license=` 项恰为 `['license=GPL']` 且不含任何 `author=`/`description=`，不依赖物理顺序
（405B / 16 项是实测规模，会打印在检查输出里，检查器本身按前缀分类断言而不硬编码字节数或总条数）。

### 3.5 `module_param_array` 与 `kparam_array`（双层结构）

客户机 `moduleparam.h` 第 92–99 行（`struct kparam_array`）与第 508–518 行（`module_param_array_named`）原文
（外层 `module_param_array` 在第 494–495 行展开为 `module_param_array_named(name, name, type, nump, perm)`）：

```c
/* Special one for arrays */
struct kparam_array
{
	unsigned int max;
	unsigned int elemsize;
	unsigned int *num;
	const struct kernel_param_ops *ops;
	void *elem;
};

#define module_param_array_named(name, array, type, nump, perm)		\
	param_check_##type(name, &(array)[0]);				\
	static const struct kparam_array __param_arr_##name		\
	= { .max = ARRAY_SIZE(array), .num = nump,                      \
	    .ops = &param_ops_##type,					\
	    .elemsize = sizeof(array[0]), .elem = array };		\
	__module_param_call(MODULE_PARAM_PREFIX, name,			\
			    &param_array_ops,				\
			    .arr = &__param_arr_##name,			\
			    perm, -1, 0);				\
	__MODULE_PARM_TYPE(name, "array of " #type)
```

本例 `module_param_array(myintarray, int, &arr_argc, 0000)` 展开成：
1. `param_check_int(myintarray, &myintarray[0])`：检查数组首元素类型是 `int`；
2. `__param_arr_myintarray`：`static const struct kparam_array`（32B，对齐 8B），放在 **`.rodata`**（本例符号 `st_value=0x20`，
   大小 32B，LOCAL OBJECT）。通过重定位解析后的真实字段值（`check_entry.py` 逐项断言）：

   | 偏移 | 字段 | 类型 | 实测值 |
   | --- | --- | --- | --- |
   | `+0` | `max` | `unsigned int` | `2`（`ARRAY_SIZE(myintarray)`，编译期常量直接内嵌） |
   | `+4` | `elemsize` | `unsigned int` | `4`（`sizeof(int)`） |
   | `+8` | `num` | `unsigned int *` | 重定位指向 `arr_argc`（`.bss+0`） |
   | `+16` | `ops` | `const struct kernel_param_ops *` | 重定位指向外部符号 `param_ops_int` |
   | `+24` | `elem` | `void *` | 重定位指向 `myintarray`（`.data+0`） |

   注意类型细节：`arr_argc` 在 C 里声明的是 `int`，而 `kparam_array.num` 字段是 `unsigned int *`——内核头这里直接赋值，
   在 gcc 11 下没有报不兼容指针告警（`int` 与 `unsigned int` 同为 4B 同表示宽度，指针值不变，`check_entry.py` 只校验它指向 `arr_argc`）。
3. 外层 `__param_myintarray`（40B，仍在 `__param` 节）：
   - `.ops = &param_array_ops`（内核导出的数组操作表，`.ko` 符号表里是 UND 外部符号）；
   - union 用 `.arr` 初始化（与 `.arg` 同一偏移 `+32`），重定位指向 `__param_arr_myintarray`；
   - `.perm = 0`（0000），所以 sysfs 里**没有** `myintarray` 文件。
4. `.modinfo` 里多一条 `parmtype=myintarray:array of int`。

运行时 `param_array_ops.set`（内核侧）的分工是两层：
- **外层 `param_array_ops`**：拿到 `const char *val`（如 `"1,2,3"`）和 `kp->arg.arr`（指向上面这个 `kparam_array`），
  按 `,` 切分出 token，先数/限制个数不超过 `arr->max`（2），超了直接报错（实测 dmesg 打出 `myintarray: can only take 2 arguments`）；
- **内层 `arr->ops`（即 `param_ops_int`）**：对切出的每一个字符串片段（如 `"-1"`、`"1"`、`"2"`）调用 `param_set_int`，
  写到 `arr->elem + i * arr->elemsize` 指向的数组槽位；
- 全部成功后，若 `arr->num` 非空（本例是 `&arr_argc`），把实际参数个数写进 `*arr->num`。

书稿 `lkmpg.tex` 也特别说明第三参可以传 `NULL`（`int myintarray[2]; module_param_array(myintarray, int, NULL, 0);`）
表示只填数组值、不关心实际个数；本例照上游传 `&arr_argc`。

**为什么 `arr_argc` 在 `.bss` 而另外 5 个变量在 `.data`？**
`int arr_argc = 0;` 的初值是 `0`，GCC 对初值为全 0 的全局变量放进 NOBITS 类型的 `.bss` 节（不占 `.ko` 文件字节，
内核加载模块时为 `.bss` 分配内存并清零）；其余 5 个变量初值非零，落在 PROGBITS `.data` 节，初始字节直接存在 `.ko` 文件里。
所以每次 `insmod` 内核都会从 `.ko` 的 `.data` 镜像重新加载初值——这就是 `run-qemu.sh` 里“先用 sysfs `tee` 改掉参数、卸载、
再 `insmod` 不带参数，打印恢复成 `420`/`1`/`9999`/`blah`”实测能通过的底层原因。

### 3.6 权限位与 `VERIFY_OCTAL_PERMISSIONS`：编译期硬约束

`perm` 参数在宏里被包进 `VERIFY_OCTAL_PERMISSIONS(perm)`，它定义在客户机 `include/linux/kernel.h` 第 517–527 行（逐字）：

```c
#define VERIFY_OCTAL_PERMISSIONS(perms)						\
	(BUILD_BUG_ON_ZERO((perms) < 0) +					\
	 BUILD_BUG_ON_ZERO((perms) > 0777) +					\
	 /* USER_READABLE >= GROUP_READABLE >= OTHER_READABLE */		\
	 BUILD_BUG_ON_ZERO((((perms) >> 6) & 4) < (((perms) >> 3) & 4)) +	\
	 BUILD_BUG_ON_ZERO((((perms) >> 3) & 4) < ((perms) & 4)) +		\
	 /* USER_WRITABLE >= GROUP_WRITABLE */					\
	 BUILD_BUG_ON_ZERO((((perms) >> 6) & 2) < (((perms) >> 3) & 2)) +	\
	 /* OTHER_WRITABLE?  Generally considered a bad idea. */		\
	 BUILD_BUG_ON_ZERO((perms) & 2) +					\
	 (perms))
```

`BUILD_BUG_ON_ZERO(e)` 展开为 `((int)(sizeof(struct { int:(-!!(e)); })))`——用**负宽度位域**在编译期触发硬错误。
它强制了 6 条规则：
1. `perms >= 0`（且须为编译期常量表达式，因为 `sizeof` 位域宽度必须是常量）；
2. `perms <= 0777`；
3. owner 读权限 ≥ group 读权限（不能 owner 不可读而 group 可读）；
4. group 读权限 ≥ other 读权限；
5. owner 写权限 ≥ group 写权限；
6. **禁止 any write-by-other 位（`(perms) & 2`，即八进制第 3 位带 `2`/`6` 等 other-w 位，如 `0666`、`0002`）**——注释原话
   `OTHER_WRITABLE? Generally considered a bad idea.`。

实测本例权限与源码表达式的对应（`include/uapi/linux/stat.h` 的 `S_IR*`/`S_IWUSR` 宏在客户机 `sys/stat` 语义下即标准值）：

| 参数 | 源码表达式 | 八进制值 | sysfs 是否建文件 | `ls -l` 权限串 |
| --- | --- | --- | --- | --- |
| `myshort` | `S_IRUSR \| S_IWUSR \| S_IRGRP \| S_IWGRP` | `0660` | 是 | `-rw-rw----` |
| `myint` | `S_IRUSR \| S_IWUSR \| S_IRGRP \| S_IROTH` | `0644` | 是 | `-rw-r--r--` |
| `mylong` | `S_IRUSR` | `0400` | 是 | `-r--------` |
| `mystring` | `0000` | `0` | **否**（`perm==0` 时模块参数 sysfs 初始化跳过该项） | 文件不存在 |
| `myintarray` | `0000` | `0` | **否** | 文件不存在 |

把 `0666` 改成 `myint` 的 `perm` 时，GCC 在 `c/main.c` 编译阶段直接报错（完整实测输出见 §7.4）：
`./include/linux/build_bug.h:16:51: error: negative width in bit-field ‘<anonymous>’`，`note: in expansion of macro ‘VERIFY_OCTAL_PERMISSIONS’`。
如果权限本身合法但改错了（例如把 `0644` 改成合法的 `0444`），`VERIFY_OCTAL_PERMISSIONS` 不会管，Kbuild 也照常通过，
此时靠 `check_entry.py` 比对 `__param_<name>` 里 `.perm` 字段的原始 u16 值抓住（§7.4 R4b 实测）。

**再强调一次**：`perm` 只影响 sysfs 文件创建与打开权限，**完全不影响 `insmod` 传值**——`perm=0000` 的 `mystring` 和
`myintarray` 每次都能通过 `insmod hello-5.ko mystring=... myintarray=...` 正常传入并生效。

### 3.7 生命周期时序：为什么变量不能 `__initdata`，而 `hello5_start` 可以进 `.init.text`

把 `insmod` 到 `rmmod` 的时间轴摆出来，答案就一目了然：

```text
insmod ./hello-5.ko myint=7
  │
  ├─ 1. 内核读取 .ko（ET_REL），分配 init 内存与 core 内存两段 vmalloc 区域
  ├─ 2. move_module：把 SHF_ALLOC 的非 .init.* 节拷进 core 内存（.text/.rodata/.data/.bss/__param/...），
  │      .init.text/.exit.text/.init.data 等放进 init 内存；重定位表项写入符号最终地址
  ├─ 3. 参数解析（在内核模块加载器 load_module 里、调用 init 函数之前！）：
  │      parse_args 遍历常驻 __param 节的 5 个 kernel_param，按名字匹配 myint=7，
  │      调 param_ops_int.set("7", kp) 把 myint 变量（kp->arg）写成 7（写进 .data）。
  │      若已知参数解析返回错误 → insmod 失败回滚，根本不会调用 hello_5_init！
  │      若遇到未知参数名（如 foo=1）→ 打印 "unknown parameter 'foo' ignored" 警告并跳过，不失败。
  ├─ 4. 调用 init_module（== hello_5_init）→ hello5_start（在 .init.text）：
  │      读取 6 个参数变量打印当前值（此时已是解析后的新值或 C 初值），返回 0。
  ├─ 5. insmod 返回用户态之前，内核执行 free_initmem：释放 .init.* 内存并撤销页表映射！
  │      （/sys/module/hello_5/initsize 此时变为 0）
  │
  │   【模块 live 阶段，可持续任意久】
  │   - 用户可随时 cat/tee /sys/module/hello_5/parameters/myint（若 perm 允许）：
  │     内核 param_attr_show/param_attr_store 直接按 kp->ops->get/set 读写 kp->arg 指向的变量！
  │     因为 .data 在 core 内存里常驻，这个指针终身有效。
  │
  └─ rmmod hello_5
       └─ 调用 cleanup_module（== hello_5_exit，在 .exit.text）→ hello5_stop（在常驻 .text），
          打印 "Goodbye, world 5"，随后内核释放整个模块 core 内存并移除 sysfs 目录。
```

由此直接推出两条铁律：

1. **参数变量和 `arr_argc` 绝不能放 `.init.data`（`__initdata`）**：
   - `.arg` 是 `__param` 描述符里的一个**数据指针**，`parse_args` 在步骤 3 写它、sysfs 在步骤 4 之后的**任意时刻**读写它。
     步骤 5 一旦释放 `.init.data`，`kp->arg` 就成了指向已解除映射物理页的野指针！
   - 由于 `hello5_start` 只在步骤 4（释放前）读参数，**`insmod` 时完全不会崩、而且打印的值完全正确**——故障被完美地“推迟”了，
     直到后来某个普通用户执行 `cat /sys/module/hello_5/parameters/myint` 才触发内核 oops（§7.1 已实测复现全过程）。
   - 更反直觉的是：**给参数变量加 `__initdata`，MODPOST 连 section mismatch 警告都不报**（因为 MODPOST 只审查代码/特定数据
     对 `.init.*` 的重定位引用，不审查 `__param` 这种自定义节里的数据指针指向 `.init.data`）。所以本例 `check_entry.py`
     显式检查“不存在非空 `.init.data` 节”且“6 个变量都在常驻 `.data`/`.bss`”是必不可少的一道闸门。
2. **`hello5_start` 应该标 `linksection(".init.text")` 回收**：
   - 它只是读参数打印一次，方向是“`.init.text` → 常驻 `.data`”，合法且 0 节不匹配警告。
   - 同理 `__param` 描述符、`param_ops_*`（在内核核心里）、`kparam_array`（在模块 `.rodata`）、变量本身都必须在常驻内存：
     实测 `initsize=0` 后它们全部位于 live `move_module` 区间（§6.3）。

---

## 4. 构建产物与 ELF 实证

### 4.1 一键构建与四道构建期闸门（真实输出）

在宿主机（WSL2）执行 `./lkmpg/hello-5-zig/build.sh --vm`（或直接 `./run-qemu.sh` 自动调用），实测输出：

```text
[1/6] zig 0.17.1 build-obj -ofmt=c -> /home/reborn/qemu-lkm-demo/lkmpg/hello-5-zig/build/module/host.c
      flags: -target x86_64-linux-none -mcpu=x86_64-sse-sse2-mmx-x87 -mno-red-zone -fno-stack-check -O ReleaseSmall
[2/6] Checking Zig <-> C function signatures (/home/reborn/qemu-lkm-demo/lkmpg/hello-5-zig/build/module/host.c vs c/hello5.h, prefix hello5_)
3 functions between the module's Zig and its C, each as /home/reborn/qemu-lkm-demo/lkmpg/hello-5-zig/c/hello5.h has it
[3/6] Kbuild (QEMU guest via SSH): syncing /home/reborn/qemu-lkm-demo/lkmpg/hello-5-zig/build/module -> guest:/home/ubuntu/lkmpg_hello5
      running make inside guest against /lib/modules/$(uname -r)/build
make: Entering directory '/home/ubuntu/lkmpg_hello5'
words=$(sh ./compiler '/lib/modules/5.15.0-217-generic/build') && \
make -C '/lib/modules/5.15.0-217-generic/build' M='/home/ubuntu/lkmpg_hello5' $words \
	KCFLAGS='-ffile-prefix-map=/home/ubuntu/lkmpg_hello5=.' modules
make[1]: Entering directory '/usr/src/linux-headers-5.15.0-217-generic'
warning: the compiler differs from the one used to build the kernel
  The kernel was built by: gcc (Ubuntu 11.4.0-1ubuntu1~22.04.3) 11.4.0
  You are using:           gcc (Ubuntu 11.4.0-1ubuntu1~22.04.5) 11.4.0
  CC [M]  /home/ubuntu/lkmpg_hello5/c/main.o
  CC [M]  /home/ubuntu/lkmpg_hello5/c/kernel_ops.o
  CC [M]  /home/ubuntu/lkmpg_hello5/zig.o
  LD [M]  /home/ubuntu/lkmpg_hello5/hello-5.o
  MODPOST /home/ubuntu/lkmpg_hello5/Module.symvers
  CC [M]  /home/ubuntu/lkmpg_hello5/hello-5.mod.o
  LD [M]  /home/ubuntu/lkmpg_hello5/hello-5.ko
  BTF [M] /home/ubuntu/lkmpg_hello5/hello-5.ko
Skipping BTF generation for /home/ubuntu/lkmpg_hello5/hello-5.ko due to unavailability of vmlinux
make[1]: Leaving directory '/usr/src/linux-headers-5.15.0-217-generic'
make: Leaving directory '/home/ubuntu/lkmpg_hello5'
      MODPOST section-mismatch check: 0 warnings
[4/6] Checking .ko stack frames (max allowed: 1024 bytes, CONFIG_FRAME_WARN)
module.ko: 14 functions read, 13 with a frame, 13 of them moving the stack pointer, largest hello5_start 408
      FPU/SIMD instruction check: 0 vector instructions
[5/6] Checking module_init/exit aliases, extern parameter variables, __param and .modinfo
init_module == hello_5_init at value 0x0 in .init.text (ndx 5), hello_5_init bind=LOCAL
cleanup_module == hello_5_exit at value 0x0 in .exit.text (ndx 7), hello_5_exit bind=LOCAL
hello5_start in .init.text (ndx 5), hello5_stop in .text (ndx 3)
6 extern parameter variables (GLOBAL OBJECT, resident): myshort@.data+0x1c(2B), myint@.data+0x18(4B), mylong@.data+0x10(8B), mystring@.data+0x8(8B), myintarray@.data+0x0(8B), arr_argc@.bss+0x0(4B)
__param: 200 bytes (5 x 40), perms myshort=0o660, myint=0o644, mylong=0o400, mystring=0o0, myintarray=0o0
__param_arr_myintarray: size=32 max=2 elemsize=4 (.num->arr_argc, .elem->myintarray)
.modinfo (405 bytes, 16 entries): 5 parm= + 5 parmtype= verified; license=GPL
entry/parameter/section/modinfo check: PASS
[6/6] Done: /home/reborn/qemu-lkm-demo/lkmpg/hello-5-zig/build/hello-5.ko
/home/reborn/qemu-lkm-demo/lkmpg/hello-5-zig/build/hello-5.ko: ELF 64-bit LSB relocatable, x86-64, version 1 (SYSV), BuildID[sha1]=5989f5f3597d39f2bb6760e4810cb660204ad72d, with debug_info, not stripped
```

各检查器与闸门说明：

- **`check_externs.py`**：因为 `zig.c` 故意不 include `c/hello5.h`，这个脚本比对 `host.c` 和 `c/hello5.h` 中所有 `hello5_`
  前缀的函数原型返回类型与参数宽度（忽略参数名、`const`）。本例比对 3 个函数：`hello5_start`、`hello5_stop`（Zig 实现、C 调）
  和 `hello5_log_info`（C 实现、Zig 调）。它不检查全局变量声明，因此 `host.c` 里 `myshort` 等 `extern` 变量声明不会干扰它。
- **MODPOST section mismatch 硬闸门**：客户机 `.config` 有 `CONFIG_SECTION_MISMATCH_WARN_ONLY=y`，MODPOST 报
  `Section mismatch` 只是 WARNING，`make` 退出码仍是 **0**、照样产出 `.ko`（§7.5 实测裸 `make` 退出码为 0 且 `.ko` 照常产出）。
  `build.sh` 对保存的 `kbuild.log` 跑 `grep -qi "section mismatch"`，一旦命中立即 `exit 1`。
- **`check_frames.py` + FPU/SIMD 检查**：用 `objdump -d` 解析所有函数栈帧（合并 `.cold` 部分），最大是 `hello5_start` 的 **408B**
  （256B 栈缓冲 `buf` + 内联进来的 `printSentinel` writer 状态与参数保存区），远低于 `CONFIG_FRAME_WARN=1024`；`.ko` 反汇编中
  `xmm/ymm/zmm` 向量寄存器指令数为 **0**。
- **`check_entry.py`**（针对本例定制，直接解析 ELF 原始字节 + `readelf -sW/-SW/-rW` 重定位解析）：
  1. `.init.text`/`.exit.text`/`.text`/`.modinfo`/`__param`/`.data` 节存在且非空；**`.init.data` 不存在或为 0 字节**；
  2. `init_module` 为 `GLOBAL` 且与 `LOCAL` 的 `hello_5_init` 同地址同节（`.init.text`）；`cleanup_module` 与 `LOCAL`
     `hello_5_exit` 在 `.exit.text` 互为别名；`hello5_start` 在 `.init.text`、`hello5_stop` 在 `.text`；
  3. 6 个参数变量全部是 `GLOBAL OBJECT`（C 侧去掉了 `static`），`myshort`（2B，初值 1）、`myint`（4B，420）、`mylong`
     （8B，9999）、`mystring`（8B 指针，经 `.data` 重定位解析到字符串 `"blah"`）、`myintarray`（8B，两 `int` 均 420）都在
     `.data`，`arr_argc`（4B）在 `.bss`（NOBITS，初值即 0）；
  4. `__param` 精确 200B：每个 `__param_<name>` 都是 `LOCAL OBJECT`、40B、位于 `__param`，其 `+0`（名字字符串）、`+16`
     （`ops` 符号名）、`+24`（u16 `perm`）、`+26`（s8 `level == -1`）、`+27`（`flags == 0`）、`+32`（`arg`/`arr` 目标符号）
     全部精确匹配 `PARAM_SPECS`；
  5. `__param_arr_myintarray` 为 32B OBJECT，`max=2`、`elemsize=4`，`+8` 重定位指 `arr_argc`、`+16` 指 `param_ops_int`、
     `+24` 指 `myintarray`；
  6. `.modinfo`：解析全部 NUL 结尾字符串，`parm=` 排序后精确等于 5 条期望描述、`parmtype=` 排序后精确等于 5 条期望类型，
     `license=` 恰为 `['license=GPL']`，且不含 `author=`/`description=`（`name=hello_5`、`license=GPL` 等另由 `run-qemu.sh`
     在运行期用 `modinfo -F` 断言）。实测 `.modinfo` 为 405B、16 项，打印在上方 `[5/6]` 输出中。

`check_entry.py` 自带无需 QEMU 的反向夹具单测（构造合法 ELF 符号/节/重定位文本与原始字节缓冲区，再逐项注入 14 种典型错误），
实测全部 PASS：

```text
$ cd lkmpg/hello-5-zig && python3 tools/check_entry.py --self-test
check_entry.py self-test: PASS (14 negative cases)
```

`check_externs.py --self-test` 与 `check_frames.py --self-test` 也在本例目录实测 PASS。

### 4.2 与上游纯 C 版的体积对比（`size` 与 `readelf -SW` 实测）

对照组：上游未改动的 `examples/hello-5.c` 在同一客户机、同一 Kbuild/gcc 下编出的纯 C `hello-5.ko`（测后客户机基线目录已清理）。

`size`（Berkeley 格式，把所有 `alloc` 的代码/只读元数据/版本表都归入 `text` 口径）：

| 产物 | text | data | bss | dec | hex |
| --- | --- | --- | --- | --- | --- |
| 原版 C `hello-5.ko` | 1815 | 926 | 4 | 2745 | `0xab9` |
| 本例 Zig `hello-5.ko` | 5636 | 1236 | 4 | 6876 | `0x1adc` |

`readelf -SW` 非调试 `PROGBITS`/`NOBITS` 节精确字节数对比（`size` 的口径把 `.modinfo`/`__param`/`__versions` 等算进 text，
所以看**具体节**才能说清差异从哪来）：

| 节 | 原版 C（B） | Zig 版（B） | 差值 | 差异来源（全部经符号表/重定位核实） |
| --- | --- | --- | --- | --- |
| `.init.text` | 165 | 1266 | +1101 | Zig 版精确构成：`hello_5_init`（`init_module` 与之同地址 `0x0` 别名，只占一份）20B + 对齐填充 12B + `hello5_start` 1234B（偏移 `0x20`..`0x4f1`，内联了 `printSentinel` 格式化逻辑与边界检查代码）= 1266B；C 版只有 `hello_5_init`（含 `pr_info` 调用与循环）165B。`.init.text` 在 insmod 后**全部回收**，不占常驻内存！ |
| `.exit.text` | 22 | 15 | -7 | `hello_5_exit` 只调 `hello5_stop`，极短；常驻。 |
| `.text` | 0 | 1787 | +1787 | **常驻代码增量主力**：`hello5_stop` 仅 27B（在 `0x6e0`），8 个 `Io_Writer_*` 函数体共 **1691B**，其余 **69B 是函数间 16B 对齐填充**（`1691 + 27 + 69 = 1787`）。C 版业务代码全在 `.init.text`/`.exit.text`，`.text` 为 0。 |
| `.text.unlikely` | 0（不存在该节） | 250 | +250 | Zig 版为 `Io_Writer...cold`（220B，常驻）+ `hello5_log_info`（30B，因含 printk 冷路径被 gcc 放到 `.text.unlikely`，常驻） |
| `.rodata` | 96 | 466 | +370 | 两版的 `kparam_array`（32B）都在 `.rodata`（Zig 版实测符号在 `.rodata+0x20`）；C 版格式串放在 `.rodata.str1.8`/`.rodata.str1.1`（148B + 103B）；Zig 版格式串、`__param_str_*`、`kparam_array` 与 **`std.Io` writer vtable** 等集中在 `.rodata`（另有 `.rodata.str1.8` 33B、`.rodata.str1.1` 10B） |
| `.data` | 30（`0x1e`） | 340（`0x154`） | **+310** | **6 个参数变量本体在两版中占用和偏移完全相同**（前 30B `0x00..0x1d`：`myintarray`@0、`mystring`@8、`mylong`@0x10、`myint`@0x18、`myshort`@0x1c）！Zig 版多出的 310B 中，`0x1e..0x1f` 是 **2B 对齐填充**，`0x20..0x153` 共 **308B**（`0x154 - 0x20 = 308`）是匿名 **UBSan 源位置/类型描述符结构**（含重定位指针与行/列号、类型信息，引用 `'int [2]'`、`'long unsigned int'`、`'_Bool'` 等类型名串） |
| `.bss` | 4 | 4 | 0 | 两版都只有 `arr_argc`（4B） |
| `__param` | 200 | 200 | **0** | 完全相同：5 × 40B `kernel_param` 描述符（连物理顺序与每字段值都一致，见 §3.3） |
| `.modinfo` | 405 | 405 | **0** | 完全相同：5 `parm=` + 5 `parmtype=` + `license=GPL` 等 16 项，连字节数都一字不差（`srcversion` 哈希值不同但长度相同） |
| `__versions`（MODVERSIONS CRC） | 576（9 项 × 64B） | 960（15 项 × 64B） | +384（+6 项） | 每项对应一个未定义符号的 CRC（外加第 1 项 `module_layout`）。Zig 版多出 6 个外部符号依赖，见下 |

### 4.3 深挖：为什么 Zig 版常驻代码与 `.data` 更大（三个确切根因，不猜测）

1. **`std.Io` writer vtable 把回调函数“钉”在了常驻内存里（即使主格式化逻辑已内联进 `.init.text`）**

   `hello5_start` 标了 `linksection(".init.text")`，编译 `host.c` 时 GCC 也确实把 `logFormatted` / `std.mem.printSentinel`
   的主体内联进了 `hello5_start`（所以 `hello5_start` 自己有 1234B）。但是 `std.mem.printSentinel` 内部把缓冲区包装成
   `std.Io.Writer`（fixed writer），它的 **vtable 结构体被放在常驻 `.rodata` 中，vtable 的槽位里存着
   `Io_Writer_fixedDrain`、`writeAll`、`splatByteAll`、`alignBuffer` 等回调函数的地址**。

   链接器/编译器看到一个函数地址被常驻数据引用，就**不能把这个函数放进 `.init.text` 删掉，也不能内联后丢弃函数体**，
   于是这些回调函数体落进了常驻 `.text`（8 个 `Io_Writer_*` 函数体共 1691B，加 69B 对齐填充后连同 `hello5_stop` 一起占满 1787B）
   与 `.text.unlikely`（`Io_Writer_printIntAny...cold` 220B，紧邻 30B 的 `hello5_log_info` 共 250B，无填充）。
   这解释了为什么 MODPOST 0 警告（引用方向是“常驻 `.rodata` vtable → 常驻 `.text` 回调”，完全合法），也解释了
   运行期 kallsyms 实测：模块 `live` 时（`.init.text` 已释放、`hello5_start` 已消失），**常驻内存里仍有 9 个名字含
   `Io_Writer` 的符号**。`hello5_stop` 本身只占其中 27B。

2. **Kbuild 会对 `zig.o` 自动做内核 UBSan 插桩，多出 `__ubsan_*` 调用与 310B `.data` 描述符**

   客户机内核配置实测开启（`/lib/modules/$(uname -r)/build/.config`）：

   ```text
   CONFIG_UBSAN=y
   # CONFIG_UBSAN_TRAP is not set
   CONFIG_UBSAN_BOUNDS=y
   CONFIG_UBSAN_ONLY_BOUNDS=y
   CONFIG_UBSAN_SHIFT=y
   # CONFIG_UBSAN_DIV_ZERO is not set
   CONFIG_UBSAN_BOOL=y
   CONFIG_UBSAN_ENUM=y
   # CONFIG_UBSAN_ALIGNMENT is not set
   CONFIG_UBSAN_SANITIZE_ALL=y
   ```

   （另有 `CONFIG_STACKPROTECTOR=y` / `CONFIG_STACKPROTECTOR_STRONG=y`，对应 `__stack_chk_fail` 引用。）

   Kbuild 编译任何 `obj-m` 里的 `.o`（包括 `zig.o`，因为 `zig.o` 就是 `host.c` 用内核 gcc 编出来的 C！）都会带上内核的
   `-fsanitize=bounds` 等 UBSan 编译选项。C 版 `hello-5.c` 是简单的标量/`pr_info` 代码，没有触发 UBSan 的数组边界/枚举/布尔
   非法值插桩点（C-ref `.ko` 的 `__ubsan_*` 引用数为 **0**）；而 Zig 生成的 `host.c` 里有定长数组包装结构体下标访问、
   `bool`/`enum` 相关判断与边界运算，被内核 Kbuild 插入了 UBSan 检查调用和 `.data` 描述符：

   - 新增 `UND` 符号（两版 `readelf -sW` 未定义符号精确对比）：
     - C-ref 共 **8** 个 UND 函数/对象符号：`__fentry__`、`__x86_return_thunk`、`_printk`、`param_array_ops`、`param_ops_charp`、
       `param_ops_int`、`param_ops_long`、`param_ops_short`；
     - Zig 版共 **14** 个 UND 符号：上述 8 个全部都在（`param_array_ops`/`param_ops_int`/... 由 C `c/main.c` 的宏引用），
       另多 **`__ubsan_handle_out_of_bounds`、`__ubsan_handle_load_invalid_value`、`__stack_chk_fail`、`__x86_indirect_thunk_rax`、`memcpy`、`memset`**。
   - 这正好对应 `.ko` 里 `__versions`（`CONFIG_MODVERSIONS=y` 的 CRC 表）节：每项 `struct modversion_info` 占 **64B**
     （8B CRC + 56B 名字），外加首项 `module_layout`：C-ref 是 `8 + 1 = 9` 项 = `9×64 = 576B`；Zig 是 `14 + 1 = 15` 项 =
     `15×64 = 960B`。`960 - 576 = 384 = 6 × 64B`，与多出的 6 个 UND 符号**严丝合缝**（`_printk` 等外部符号也在 `Module.symvers` 里带 CRC）。
   - `.data` 中 6 个变量只占前 30B（偏移 `0x00..0x1d`），跳过 `0x1e..0x1f` 共 2B 对齐填充后，从 `+0x20` 到 `+0x153` 的 **308B**
     （`0x154 - 0x20 = 308`）就是这些 UBSan 检查所需的匿名源文件/类型描述结构（本例 `.data` 重定位表里 `+0x20` 往后出现的 `.rodata` 与
     `.data` 内部偏移指针正是这些描述符在指源文件名与类型名）。它们也是**常驻内存**。

3. **显式 256B 栈缓冲换来的好处与代价（设计取舍）**

   - 好处：Zig 不碰内核 `_printk` 的 C 可变参数（避免 C varargs 默认提升与格式串类型不匹配），格式化是纯 Zig 内存安全的
     `std.mem.printSentinel`，且格式串长度完全编译期可知；`c/kernel_ops.c` 固定 `pr_info("%s", msg)` 彻底免疫 `%` 注入。
   - 代价一：栈帧 `hello5_start` 为 **408B**（含 256B `buf` 及内联 writer 状态），仍远小于内核 `CONFIG_FRAME_WARN=1024` 上限。
   - 代价二：单行格式化结果受 **256B 栈缓冲**限制。因为 `"mystring is a string: "` 前缀长 **22B**，加末尾 `\n`（1B）和 NUL（1B）
     共 **24B** 固定开销，所以 `mystring` 内容 **≤ 232 字节**恰好能放进 256B（232 + 24 = 256）；**≥ 233 字节**时
     `printSentinel` 返回 `error.NoSpaceLeft`，走 `catch` 分支打印明确的诊断行，且 `hello5_start` 仍返回 0、`insmod` 仍成功。
     这是刻意的设计：格式化太长只是日志显示回退，绝不让模块加载失败或内核 panic。原版 C 用 `pr_info` 直接格式化进内核
     日志环形缓冲区，没有这 256B 上限（300B 字符串原版完整打印 322 字符一行）。两种行为均已实测（见 §6.2 与 §6.4）。

---

## 5. 运行期验收一键复现

在宿主机 `/home/reborn/qemu-lkm-demo` 下执行：

```bash
./lkmpg/hello-5-zig/run-qemu.sh
```

`run-qemu.sh` 做三件事：检查/启动 QEMU 客户机并确认内核头与编译环境 → 调 `build.sh --vm` 构建 `.ko` → 把一段自包含 Python
验证器通过 SSH 上传到客户机 `/home/ubuntu/lkmpg_hello5/.hello5_verify.py`，以 `python3 ... </dev/null` 执行并在结束后删除。
验证器所有 `sudo` 均带 `-n`（非交互免密），所有子进程显式 `stdin=subprocess.DEVNULL` 或用 `input=` 传 `tee` 数据，不会吃掉 SSH stdin。
最后断言模块已卸载、`lsmod` 与 `/sys/module/hello_5` 均无残留。

本次最终回归（含新增 232B/233B 边界用例后）实测末尾输出（完整日志逐字节跑通，退出码 0）：

```text
[OK] 232-byte mystring fits 256B stack buffer exactly: exact 9-line dmesg block matched
[OK] 232-byte mystring case: rmmod clean, 'Goodbye, world 5' logged, lsmod & /sys clean
[OK] 233-byte mystring documented overflow fallback (insmod rc=0): exact 9-line dmesg block matched
[OK] 233-byte mystring overflow case: rmmod clean, 'Goodbye, world 5' logged, lsmod & /sys clean
=== [C] Runtime negative parameter tests (rejected loads & unknown param) ===
[OK] array exceeds max=2: myintarray=1,2,3: rc=1, stderr='insmod: ERROR: could not insert module ./hello-5.ko: Invalid parameters', not loaded
[OK] wrong type: mylong=hello: rc=1, stderr='insmod: ERROR: could not insert module ./hello-5.ko: Invalid parameters', not loaded
[OK] short overflow: myshort=40000: rc=1, stderr='insmod: ERROR: could not insert module ./hello-5.ko: Numerical result out of range', not loaded
[OK] short overflow: myshort=32768: rc=1, stderr='insmod: ERROR: could not insert module ./hello-5.ko: Numerical result out of range', not loaded
[OK] int overflow: myint=2147483648: rc=1, stderr='insmod: ERROR: could not insert module ./hello-5.ko: Numerical result out of range', not loaded
[OK] unknown parameter foo=1: exact 9-line dmesg block matched
[OK] unknown parameter 'foo=1' IGNORED: insmod rc=0, warning in dmesg, defaults intact
[OK] unknown param case: rmmod clean, 'Goodbye, world 5' logged, lsmod & /sys clean
GUEST VERIFIER: ALL CHECKS PASSED

ALL CHECKS PASSED: Zig hello-5 (hello-5.ko -> hello_5) parameters, __param metadata, sysfs permissions, section reclamation, and negative cases verified.
```

下面各小节给出在客户机 `/home/ubuntu/lkmpg_hello5` 目录下直接敲命令的逐字实录与完整断言结果。

---

## 6. 运行期证据详解（客户机 5.15.0-217-generic）

### 6.1 默认加载、sysfs 文件、`taint` 与 `modinfo`

```text
$ sudo insmod ./hello-5.ko
$ sudo dmesg -t | tail -n 9
Hello, world 5
=============
myshort is a short integer: 1
myint is an integer: 420
mylong is a long integer: 9999
mystring is a string: blah
myintarray[0] = 420
myintarray[1] = 420
got 0 arguments for myintarray.
$ ls -l /sys/module/hello_5/parameters
total 0
-rw-r--r-- 1 root root 4096 Jan  1 13:38 myint
-r-------- 1 root root 4096 Jan  1 13:38 mylong
-rw-rw---- 1 root root 4096 Jan  1 13:38 myshort
$ sudo cat /sys/module/hello_5/taint
OE
$ modinfo -F parm ./hello-5.ko
myshort:A short integer (short)
myint:An integer (int)
mylong:A long integer (long)
mystring:A character string (charp)
myintarray:An array of integers (array of int)
$ modinfo -F parmtype ./hello-5.ko
myintarray:array of int
mystring:charp
mylong:long
myint:int
myshort:short
$ sudo rmmod hello_5
$ sudo dmesg -t | tail -n 1
Goodbye, world 5
```

解读：
- `dmesg -t`（`-t` 去掉内核时间戳前缀）精确 **9 行**；`=============` 行首无空格。`rmmod` 精确打 `Goodbye, world 5`。
  注意 `pr_info` 写的是**内核日志环形缓冲区**，不是串口终端，所以要靠 `dmesg` 看，而不是直接出现在 `insmod` 的 stdout。
- `ls -l` 只有 `myint`、`mylong`、`myshort` 三个文件：`mystring`（`0000`）与 `myintarray`（`0000`）因 `perm == 0` 不建 sysfs 文件。
  文件大小显示 `4096` 是 sysfs 属性文件的固定 stat 长度，不是值长度。
- `taint` 是 `OE`：`O` = out-of-tree（树外模块），`E` = unsigned（未签名/签名未通过内核密钥验证）。因为 `MODULE_LICENSE("GPL")` 在 C 侧，
  **没有 `P`（proprietary license）**，dmesg 里也没有 `module license ... taints kernel` 或 `Disabling lock debugging` 提示。
- `modinfo` 的 `name=hello_5`、`license=GPL`、`parm`（5 行，正序，带括号类型后缀）、`parmtype`（5 行，反序）均精确符合；
  `author`/`description` 字段为空（上游本例未定义这两个宏）。
  模块名方面：`/sys/module/hello_5` 存在，`/sys/module/hello-5`（连字符形式）不存在（`run-qemu.sh` 显式断言了后者不存在）。
  `lsmod` 行实测为 `hello_5                16384  0`。

### 6.2 参数取值矩阵（11 组全通过：上游 2 例 + 7 组扩展 + 2 组缓冲边界）

`run-qemu.sh` 对每一组都断言**新产生的 dmesg 包含精确匹配的 9 行块**（`assert_block_present` 连续 9 行逐字相等），
且每次 `rmmod` 后 `lsmod` 与 `/sys/module/hello_5` 均干净：

| # | 传给 `insmod` 的参数 | `myshort` / `myint` / `mylong` | `mystring` | `myintarray[0], [1]` | `arr_argc` | 验证点 |
| --- | --- | --- | --- | --- | --- | --- |
| 0 | （无参数，默认） | `1` / `420` / `9999` | `blah` | `420, 420` | `0` | C 初值 |
| 1 | `mystring=bebop myintarray=-1` | `1` / `420` / `9999` | `bebop` | `-1, 420` | `1` | 书稿例 1：未填槽保留 420 |
| 2 | `mystring=supercalifragilisticexpialidocious myintarray=-1,-1` | `1` / `420` / `9999` | `supercalifragilisticexpialidocious` | `-1, -1` | `2` | 书稿例 2：长字符串 |
| 3 | `myshort=-123 myint=-420 mylong=123456789012 mystring=hello123 myintarray=7,8` | `-123` / `-420` / `123456789012` | `hello123` | `7, 8` | `2` | 全参数覆盖，`mylong` 64 位精度不丢 |
| 4 | `myshort=12 myint=-5 mylong=0` | `12` / `-5` / `0` | `blah` | `420, 420` | `0` | 部分标量覆盖，其余保留默认 |
| 5 | `myint=7 myint=8 myshort=-32768 myshort=32767 mylong=-9223372036854775807` | `32767` / `8` / `-9223372036854775807` | `blah` | `420, 420` | `0` | 重复参数后者生效；`short` 上下边界 `-32768`/`32767`；`long` 接近 `LLONG_MIN` |
| 6 | `mystring=` | `1` / `420` / `9999` | `""`（空串） | `420, 420` | `0` | 空字符串合法；该行末尾保留一个空格（`"mystring is a string: "`） |
| 7 | `mystring=%x%x%n` | `1` / `420` / `9999` | `%x%x%n` | `420, 420` | `0` | 格式串字符原样打印，不被 `printk` 解释 |
| 8 | `mystring=` + 232 个 `a` | `1` / `420` / `9999` | 232 个 `a`（完整一行 254 字符） | `420, 420` | `0` | 232 + 24 = 256B **恰好**用满栈缓冲 |
| 9 | `mystring=` + 233 个 `b` | `1` / `420` / `9999` | 该行变为回退诊断行 | `420, 420` | `0` | 233 + 24 = 257B 触发 `NoSpaceLeft` → `catch`，`insmod` 仍 rc=0 |

第 1、2 组的直接命令实录（来自客户机采样）：

```text
$ sudo insmod ./hello-5.ko mystring=bebop myintarray=-1
$ sudo dmesg -t | tail -n 9
Hello, world 5
=============
myshort is a short integer: 1
myint is an integer: 420
mylong is a long integer: 9999
mystring is a string: bebop
myintarray[0] = -1
myintarray[1] = 420
got 1 arguments for myintarray.
$ sudo rmmod hello_5

$ sudo insmod ./hello-5.ko mystring=supercalifragilisticexpialidocious myintarray=-1,-1
$ sudo dmesg -t | tail -n 9
Hello, world 5
=============
myshort is a short integer: 1
myint is an integer: 420
mylong is a long integer: 9999
mystring is a string: supercalifragilisticexpialidocious
myintarray[0] = -1
myintarray[1] = -1
got 2 arguments for myintarray.
$ sudo rmmod hello_5
```

### 6.3 节回收与常驻内存实证（kallsyms + `/proc/vmallocinfo` + `/sys/module/.../sections/`）

`run-qemu.sh` 在默认 `insmod` 后读取：
- `/proc/kallsyms`（查符号是否仍在运行内核符号表里）；
- `/sys/module/hello_5/sections/<节名>`（内核暴露的该节加载后起始地址，读取需 root）；
- `/proc/vmallocinfo` 中所有含 ` move_module` 的分配区间（模块 core 内存所在的 vmalloc 区段；已释放的 init 段不在 live 区间里）。

实测结果（地址每次加载因 KASLR/模块分配而变，以下是 `run-qemu.sh` 一次通过运行的真实数值）：

```text
[OK] kallsyms: init symbols ['init_module', 'hello_5_init', 'hello5_start'] reclaimed; resident symbols + 6 param vars alive; resident Io_Writer* symbol count = 9
  .init.text   0xffffffffc07a9000 live_move_module=False
  .exit.text   0xffffffffc07a46fb live_move_module=True
  __param      0xffffffffc07a5298 live_move_module=True
  .rodata      0xffffffffc07a5060 live_move_module=True
  .data        0xffffffffc07a6000 live_move_module=True
  .bss         0xffffffffc07a6500 live_move_module=True
  .text        0xffffffffc07a4000 live_move_module=True
  var arr_argc   0xffffffffc07a6500 in live core memory
  var myint      0xffffffffc07a6018 in live core memory
  var myintarray 0xffffffffc07a6000 in live core memory
  var mylong     0xffffffffc07a6010 in live core memory
  var myshort    0xffffffffc07a601c in live core memory
  var mystring   0xffffffffc07a6008 in live core memory
  OK: .init.text freed; __param/.data/.bss/.rodata/.exit.text and all 6 param vars in live memory
  sysfs coresize = 16384
  sysfs initsize = 0
  sysfs refcnt = 0
  sysfs initstate = live
```

要点：
- `init_module`（== `hello_5_init`）、`hello_5_init` 自身、`hello5_start` 三个符号在 `insmod` 完成后**已从 kallsyms 消失**，
  且 `/sys/module/hello_5/sections/.init.text` 给出的旧地址 `0xffffffffc07a9000` 已**不在任何 live `move_module` 区间内**。
- `cleanup_module`、`hello_5_exit`、`hello5_stop`、`hello5_log_info`（位于常驻 `.text.unlikely`）以及 6 个参数变量全部存活，
  且变量地址（如 `arr_argc` 在 `.bss` 起点 `0xffffffffc07a6500`，`myint` 在 `.data+0x18` 即 `0xffffffffc07a6018`）逐个核对都在 live core 内存内。
- `initsize = 0`（init 内存已回收归零）、`coresize = 16384`（16KB 常驻核心内存，页对齐）、`refcnt = 0`（无引用占用）、
  `initstate = live`。

### 6.4 sysfs 读写权限矩阵与参数持久性（`perm` 的真实运行效果）

以 `myshort=7 myint=8 mylong=9` 加载后测试：

**文件与模式**（`os.stat` 精确检查，不只靠肉眼看 `ls`）：
`parameters` 目录内容恰为 `['myint', 'mylong', 'myshort']`，`st_mode & 0o777` 分别为 `0o644`、`0o400`、`0o660`。

**读权限矩阵**（`root`、`nobody`、`ubuntu` 三个身份分别 `cat`）：

| 文件（权限） | root | `nobody`（other） | `ubuntu`（非文件属主非 root，对 `0660` 是 other；对 `0644` 是 other） |
| --- | --- | --- | --- |
| `myint`（`0644`） | 成功，读到 `8` | 成功，读到 `8` | 成功 |
| `mylong`（`0400`） | 成功，读到 `9` | **失败**：`Permission denied`（EACCES） | **失败**：`Permission denied` |
| `myshort`（`0660`） | 成功，读到 `7` | **失败**：`Permission denied`（EACCES） | **失败**：`Permission denied`（`0660` 只有属主与属组 `root` 可读写，other 无权限） |

实测片段：

```text
$ sudo -u nobody cat /sys/module/hello_5/parameters/myshort
cat: /sys/module/hello_5/parameters/myshort: Permission denied
[exit code: 1]
$ sudo -u nobody cat /sys/module/hello_5/parameters/myint
8
$ sudo -u nobody cat /sys/module/hello_5/parameters/mylong
cat: /sys/module/hello_5/parameters/mylong: Permission denied
[exit code: 1]
```

**写权限与数值校验矩阵**（用 `echo ... | tee` 而非 `>` 重定向，因为 shell 的 `>` 重定向发生在 `sudo` 提权之前的普通用户 shell 里，而 `sudo tee` 才是真正以目标身份打开文件）：

| 操作 | 身份 | 结果 | 参数值变化 |
| --- | --- | --- | --- |
| `echo 77 \| sudo tee .../myint` | root | 成功，之后 `cat` 为 `77` | `8 → 77` |
| `echo ... \| sudo tee .../myshort`（合法值） | root | 成功 | 更新为新值 |
| `sudo -u nobody tee .../myint` | `nobody` | **失败**（EACCES） | 不变 |
| `sudo -u nobody tee .../myshort` | `nobody` | **失败**（EACCES） | 不变 |
| `echo 99 \| sudo tee .../mylong` | **root** | **失败**：`tee: /sys/module/hello_5/parameters/mylong: Permission denied`（exit code 1） | 保持 `9999` 不变 |
| `echo notanum \| sudo tee .../myint` | root | **失败**：stderr 末行 `tee: /sys/module/hello_5/parameters/myint: Invalid argument` | 不变 |
| `echo 40000 \| sudo tee .../myshort` | root | **失败**（超 `short` 范围） | 不变 |

这里有个特别值得写清楚的点：**为什么连 root 写 `0400` 的 `mylong` 也会被拒绝？**
普通磁盘文件 root 拥有 `CAP_DAC_OVERRIDE`，写 `0400` 甚至 `0000` 文件是完全可以的（实测客户机 `/tmp` 下 `0000`、`0400`、`0200`
普通文件 root `python3 os.open(..., os.O_WRONLY)` 全部成功；root 的 `CapEff` 为 `000001ffffffffff` 全 capabilities）。
但 sysfs 参数文件不一样：

- 我们在客户机把 `open` 和 `write` 分开用 syscall 测了 `mylong`（`0400`）：
  ```text
  mylong O_RDONLY: open OK (fd=3)
  mylong O_RDONLY: write errno=9 (Bad file descriptor)
  mylong O_WRONLY: open errno=13 (Permission denied)
  mylong O_RDWR: open errno=13 (Permission denied)
  ```
  拒绝发生在 **`open()` 阶段**，根本还没进入写回调！
- 原因在内核 `fs/kernfs/file.c` 的 `kernfs_fop_open()`：sysfs 创建根目录时设置了 `KERNFS_ROOT_EXTRA_OPEN_PERM_CHECK` 标志，
  使 `open` 在 `generic_permission` 之后**额外再查一遍** `inode->i_mode` 有没有对应读/写位（`S_IRUGO`/`S_IWUGO` 定义于
  客户机 `include/linux/stat.h` 第 11–12 行），不看 `CAP_DAC_OVERRIDE`。5.15 中函数入口 `int error = -EACCES;`，
  核心检查逻辑如下（5.15 中失败跳转标签为 `err_out`；上游较新版本中该检查路径的标签为 `err_put_active`，逻辑相同）：
  ```c
  if (root->flags & KERNFS_ROOT_EXTRA_OPEN_PERM_CHECK) {
      if ((file->f_mode & FMODE_WRITE) &&
          (!(inode->i_mode & S_IWUGO) || !has_write))
          goto err_out;
      if ((file->f_mode & FMODE_READ) &&
          (!(inode->i_mode & S_IRUGO) || !has_read))
          goto err_out;
  }
  ```
  `mylong` 的 `i_mode` 是 `0400`，`i_mode & S_IWUGO`（`S_IWUGO` = 全部写位 `0222`）为 **0**，所以带 `FMODE_WRITE` 的 `open`
  直接返回 `-EACCES`。内核设计这一层的本意是：sysfs 属性的权限位代表驱动作者声明的“语义可写性”，哪怕 root 也不应该绕过
  `0444`/`0400` 去强写一个只读参数（普通磁盘文件则允许 root 用 `CAP_DAC_OVERRIDE` 强写）。
  而写 `0644` 的 `myint` 失败（`notanum`）则不同：它的 `open()` 是成功的，是在随后 `write()` 走到模块参数层 `param_set_int` 时
  字符串转整数失败，由内核返回 `-EINVAL`（所以 `tee` 报 `Invalid argument`，且值不变）。

**卸载重载恢复初值**：在 sysfs 上把 `myint` 等改成新值后 `rmmod`（干净卸载，打 `Goodbye, world 5`），再次不带参数
`sudo insmod ./hello-5.ko`，9 行 `dmesg` 又精确恢复为 `myshort=1`、`myint=420`、`mylong=9999`、`mystring=blah`、
`myintarray=(420,420)`、`got 0`——因为新加载的模块实例 `.data` 是从 `.ko` 文件重新初始化的（参数值不跨 `rmmod` 持久化）。

### 6.5 运行期非法参数与“未知参数”的反差（5 个拒绝用例 + 1 个放行用例）

这部分结果很有教学意义，真实输出逐字如下：

```text
$ sudo insmod ./hello-5.ko myintarray=1,2,3
insmod: ERROR: could not insert module ./hello-5.ko: Invalid parameters
[exit code: 1]
$ sudo dmesg -t | tail -n +891
myintarray: can only take 2 arguments
hello_5: `1' invalid for parameter `myintarray'
$ sudo insmod ./hello-5.ko mylong=hello
insmod: ERROR: could not insert module ./hello-5.ko: Invalid parameters
[exit code: 1]
$ sudo dmesg -t | tail -n +893
hello_5: `hello' invalid for parameter `mylong'
$ sudo insmod ./hello-5.ko myshort=40000
insmod: ERROR: could not insert module ./hello-5.ko: Numerical result out of range
[exit code: 1]
$ sudo dmesg -t | tail -n +894
hello_5: `40000' invalid for parameter `myshort'
$ sudo insmod ./hello-5.ko foo=1
$ sudo dmesg -t | tail -n +895
hello_5: unknown parameter 'foo' ignored
Hello, world 5
=============
myshort is a short integer: 1
myint is an integer: 420
mylong is a long integer: 9999
mystring is a string: blah
myintarray[0] = 420
myintarray[1] = 420
got 0 arguments for myintarray.
$ sudo rmmod hello_5
```

`run-qemu.sh` 还额外测了 `myshort=32768` 和 `myint=2147483648`，行为汇总：

| 参数 | `insmod` 退出码 | stderr | dmesg 新增内容 | 加载结果 |
| --- | --- | --- | --- | --- |
| `myintarray=1,2,3` | 1 | `... Invalid parameters` | `myintarray: can only take 2 arguments` + ``hello_5: `1' invalid for parameter `myintarray'`` | **未加载**（模块列表、sysfs 均无残留） |
| `mylong=hello` | 1 | `... Invalid parameters` | ``hello_5: `hello' invalid for parameter `mylong'`` | **未加载** |
| `myshort=40000` | 1 | `... Numerical result out of range` | ``hello_5: `40000' invalid for parameter `myshort'`` | **未加载** |
| `myshort=32768` | 1 | `... Numerical result out of range` | ``hello_5: `32768' invalid for parameter `myshort'`` | **未加载** |
| `myint=2147483648` | 1 | `... Numerical result out of range` | ``hello_5: `2147483648' invalid for parameter `myint'`` | **未加载** |
| `foo=1`（未知参数名） | **0** | （空） | `hello_5: unknown parameter 'foo' ignored` + 正常 9 行 `Hello...`（全默认值） | **正常加载**，`rmmod` 干净 |

为什么会这样？
- `myintarray=1,2,3` 和 `mylong=hello` 是 `param_set_*` 返回 **`-EINVAL`** → `insmod`（kmod）把 errno 显示成 `Invalid parameters`；
- 三个数值超范围是 `kstrto*` 系列返回 **`-ERANGE`** → `insmod` 显示成 `Numerical result out of range`。
  这些都是**已知参数名**但 `ops->set` 返回错误，`parse_args` 把错误码向上抛，`load_module` 中止加载并回滚，因此
  **`hello_5_init` 根本没被调用**（dmesg 里没有 `Hello, world 5`）。
- 而 `foo=1` 是**未知参数名**，在 `__param` 节里查不到：模块加载器对内建模块命令行参数处理很严格，但对 `.ko` 模块加载
  的未知参数采取宽容策略——打印一条 `unknown parameter 'foo' ignored` 警告并跳过，继续走正常加载流程（所以返回码是 0，
  后续照常进入 `hello_5_init` 打印默认值）。写自动化部署脚本时如果想拦截拼错的参数名，不能只靠 `insmod` 退出码，得同时检查 dmesg。

---

## 7. 反向实验（全部真实执行，隔离副本 + 独立客户机目录，正式目录未受影响）

所有构建期反向实验都在宿主机 `/tmp` 下复制 `hello-5-zig/` 副本、显式设置 `export LKM_DEMO_ROOT=/home/reborn/qemu-lkm-demo`
和独立 `GUEST_DIR=/home/ubuntu/rev_hello5_*` 执行，测完即删除副本与客户机临时目录；正式目录源码未做任何改动，反向实验后
正式目录重跑 `./run-qemu.sh` 仍全绿通过，`.ko` BuildID 稳定为 `5989f5f3597d39f2bb6760e4810cb660204ad72d`，上游
`/home/reborn/lkmpg` 示例文件零改动。

### 7.1 R1：给 `myint` 加 `__initdata` —— MODPOST 0 警告！构建期被 `check_entry.py` 抓住；绕过检查器强跑则 `cat` sysfs 时内核 oops

**改动**：只把 `c/main.c` 的 `int myint = 420;` 改为 `int myint __initdata = 420;`，其余不动，跑 `build.sh --vm`。

**结果 1（走 `build.sh`）**：
- Kbuild 的 MODPOST 阶段**没有任何 section mismatch 警告**（`kbuild.log` 里没有 `Section mismatch`，`make` 也成功产出了 `.ko`）。
- 是 `build.sh` 第 `[5/6]` 步的 **`check_entry.py`** 拦下来的，退出码 `1`：

```text
/tmp/hello5_rev_initdata/build/module/hello-5.ko: entry/parameter/section/modinfo check FAILED:
  - unexpected non-empty .init.data section (4 bytes): module parameters are referenced by __param/sysfs for the module's lifetime
  - myint must NOT be __initdata: __param/sysfs reference it after init frees .init.data
  - myint expected in resident .data, got .init.data
```

为什么 MODPOST 没报？因为 `hello5_start` 在 `.init.text`（init 读 init 合法），而 `__param` 描述符里指向 `myint` 的是
数据节 `__param` 中的地址指针重定位——modpost 的跨节引用白名单规则不审查 `__param` 里的 `.arg` 数据指针指向 `.init.data`。
这直接证明了：**“MODPOST 没报 section mismatch”绝不等于“参数变量放 `__initdata` 是安全的”**。

**结果 2（在隔离客户机目录直接用 `make` 绕过检查器，强行 `insmod` 并访问 sysfs）**：
为了看真实的后果，把同一个 `.ko` 在客户机隔离目录 `/home/ubuntu/rev_hello5_initdata_rt` 编出并加载：

```text
insmod rc: 0
lsmod right after insmod: ['hello_5                16384  0']
coresize/initsize: 16384 0
cat myint rc: -9 stdout: '' stderr: ''
```

内核 oops 完整打到了串口控制台，以下摘自宿主 `logs/serial.log`（去掉每行开头的 `[19879.670338] ` 时间戳前缀，省略处以 `...` 标出）：

```text
BUG: unable to handle page fault for address: ffffffffc07aa000
#PF: supervisor read access in kernel mode
#PF: error_code(0x0000) - not-present page
PGD 12c614067 P4D 12c615067 PUD 12c617067 PMD 1045f3067 PTE 0
Oops: 0000 [#1] SMP NOPTI
CPU: 1 PID: 22964 Comm: cat Tainted: G           OE     5.15.0-217-generic #227-Ubuntu
Hardware name: QEMU Standard PC (i440FX + PIIX, 1996), BIOS 1.15.0-1 04/01/2014
RIP: 0010:param_get_int+0x16/0x30
Code: e8 5f f2 5c 00 5d c3 cc cc cc cc 66 0f 1f 84 00 00 00 00 00 0f 1f 44 00 00 55 48 8b 46 20 48 c7 c2 50 fd 80 ae be 00 10 00 00 <8b> 08 48 89 e5 e8 30 f2 5c 00 5d c3 cc cc cc cc 66 2e 0f 1f 84 00
RSP: 0018:ff5170188085bc70 EFLAGS: 00000246
RAX: ffffffffc07aa000 RBX: ff374580c38d7670 RCX: 0000000000000000
RDX: ffffffffae80fd50 RSI: 0000000000001000 RDI: ff374580c0be8000
...
CR2: ffffffffc07aa000 CR3: 000000010285e000 CR4: 00000000007516e0
...
Call Trace:
 <TASK>
 ? param_attr_show+0x5a/0x90
 module_attr_show+0x20/0x40
 sysfs_kf_seq_show+0xa5/0x100
 kernfs_seq_show+0x27/0x30
 seq_read_iter+0x124/0x4b0
 kernfs_fop_read_iter+0x30/0x40
 new_sync_read+0x10d/0x190
 vfs_read+0x106/0x1a0
 ksys_read+0x67/0xf0
 __x64_sys_read+0x19/0x20
 x64_sys_call+0x1dba/0x1fa0
 do_syscall_64+0x5e/0xb0
 ...
 entry_SYSCALL_64_after_hwframe+0x6c/0xd6
...
Modules linked in: hello_5(OE) tls isofs binfmt_misc nls_iso8859_1 ppdev kvm_amd ccp kvm input_leds serio_raw parport_pc parport dm_multipath scsi_dh_rdac scsi_dh_emc scsi_dh_alua drm efi_pstore sch_fq_codel ip_tables x_tables autofs4 btrfs blake2b_generic zstd_compress raid10 raid456 async_raid6_recov async_memcpy async_pq async_xor async_tx xor raid6_pq libcrc32c raid1 raid0 multipath linear crct10dif_pclmul crc32_pclmul ghash_clmulni_intel sha256_ssse3 sha1_ssse3 aesni_intel crypto_simd virtio_net cryptd net_failover psmouse failover virtio_blk floppy [last unloaded: hello_5]
CR2: ffffffffc07aa000
---[ end trace 654ce40fb541d116 ]---
```

解读这次 oops 的每个细节：
- `insmod` 返回 **0**，`lsmod` 显示 `hello_5 16384 0`（refcnt 0），`initsize` 已经是 **0**（`.init.data` 页已被 `free_initmem` 释放并从页表摘除，
  页表项 `PTE 0` 正是 `not-present page` 的直接证据）。
- `cat /sys/module/hello_5/parameters/myint` 时，内核走 `vfs_read` → `kernfs_fop_read_iter` → `new_sync_read` → `seq_read_iter` →
  `kernfs_seq_show` → `sysfs_kf_seq_show` → `module_attr_show` → `param_attr_show` → `param_get_int`。
- 看 `Code:` 字节序列里尖括号标出的出错位置：`<8b> 08` 是 `mov (%rax),%ecx`（解引用 `*arg` 读 `int`）；它前面第 6 个字节起的
  `48 8b 46 20` 是 `mov 0x20(%rsi),%rax`（`+0x20` 即十进制 32，正是 `struct kernel_param` 的 `.arg` 字段偏移！它已经把
  `kp->arg = &myint = 0xffffffffc07aa000` 装进了 `RAX`）。执行到 `<8b> 08` 时 `RAX` 与 `CR2` 都是 `ffffffffc07aa000`
  （fault 现场 `RSI` 已被编译器复用为 `0x1000`，所以看 `RAX` 即可），访问已解除映射的物理页触发缺页。
- 客户机 `/proc/sys/kernel/panic_on_oops` 实测为 **`0`**（`.config` 中 `# CONFIG_PANIC_ON_OOPS is not set`），所以内核**没有 panic**，
  只把触发 oops 的 `cat` 进程杀掉（日志里 `Comm: cat`，Python `subprocess` 看到 `returncode == -9`，即被 signal 9 SIGKILL 终止），
  `hello_5` 模块依然挂在 `lsmod` 里。
- **后续连锁反应（为什么做完这个实验必须重启 VM）**：这次 oops 发生在 `param_attr_show` 已经持有模块参数锁
  （`kernel_param_lock`）和 kernfs 活跃引用的上下文里，用户进程被强杀时这些内核互斥锁与活跃引用**不会自动释放**。
  随后执行 `sudo rmmod hello_5` 会**永久阻塞在不可中断睡眠（D 状态）里**，连 SSH `sudo reboot -f` 都迟迟无法正常走完，
  最后是用宿主机 QEMU HMP 监控执行 `./monitor.sh "system_reset"`（等价于物理机按 Reset 键，不依赖客户机内核状态）硬复位客户机，
  约 30 秒后 SSH 恢复，`tainted` 归零、无任何模块残留。
  这再次印证了 `AGENTS.md` 里“故意制造 oops/僵尸模块的反向实验要隔离目录、并准备好用 monitor `system_reset` 恢复”的预案价值。

### 7.2 R2：把 `static` 加回 `myshort` —— MODPOST 跨编译单元链接报 `undefined!`

**改动**：`short int myshort = 1;` → `static short int myshort = 1;`（仅改这一行），跑 `build.sh --vm`。

**实测结果**：`build.sh` 退出码 **2**，客户机 `make` 直接失败，**没有生成 `.ko`**：

```text
ERROR: modpost: "myshort" [/home/ubuntu/rev_hello5_static/hello-5.ko] undefined!
make[2]: *** [scripts/Makefile.modpost:133: /home/ubuntu/rev_hello5_static/Module.symvers] Error 1
make[2]: *** Deleting file '/home/ubuntu/rev_hello5_static/Module.symvers'
make[1]: *** [Makefile:1848: modules] Error 2
make: *** [Makefile:8: modules] Error 2
```

原因：`zig.o` 引用了外部符号 `myshort`（因为 `hello5_start` 内联展开后引用了它，而链接进 `hello-5.o` 后 `ld -r` 留下对 `myshort` 的
未解析符号），MODPOST 在 `hello-5.o` 重定位表里找不到定义。C 里一旦加 `static`，`myshort` 就只在 `c/main.o` 内可见，`hello5_start`
与 `c/main.o` 里那份 C 副本彻底失联。6 个变量之所以都要去掉 `static`，就是为了全部供 Zig `extern var` 链接。

### 7.3 R3：删掉一条 `MODULE_PARM_DESC` —— 内核完全放行，靠 `check_entry.py` 抓 `.modinfo` 元数据

**改动**：删掉 `MODULE_PARM_DESC(myintarray, "An array of integers");` 这一行，跑 `build.sh --vm`。

**实测结果**：
- Kbuild 编译、链接、MODPOST **全部成功**，`.ko` 正常产出，MODPOST `section-mismatch check: 0 warnings`（内核完全不要求每个参数写描述）；
- `build.sh` 退出码 **1**，被 `check_entry.py` 拦下：

```text
      MODPOST section-mismatch check: 0 warnings
/tmp/hello5_rev_nodesc/build/module/hello-5.ko: entry/parameter/section/modinfo check FAILED:
  - .modinfo parm= entries mismatch:
      got:      ['parm=myint:An integer', 'parm=mylong:A long integer', 'parm=myshort:A short integer', 'parm=mystring:A character string']
      expected: ['parm=myint:An integer', 'parm=myintarray:An array of integers', 'parm=mylong:A long integer', 'parm=myshort:A short integer', 'parm=mystring:A character string']
```

这验证了 `MODULE_PARM_DESC` 的纯文档属性（少一条描述不影响参数功能，只影响 `modinfo` 和本例的“忠实还原上游”完整性要求），
也说明精确到 `.modinfo` 集合的检查器对“源码被误删文档宏”这类内核不管的问题非常有效。

### 7.4 R4：改 `perm` 权限 —— 两类改法分别在 GCC 编译期与 `check_entry.py` 被拦

**R4a：`myint` 的 `perm` 改成字面量 `0666`**（`module_param(myint, int, 0666);`）：

结果在 `make` 编译 `c/main.c` 时直接失败（`build.sh` 退出码 2，`.ko` 未生成）：

```text
  CC [M]  /home/ubuntu/rev_hello5_perm/c/main.o
In file included from ./include/linux/bits.h:22,
                 from ./include/linux/bitops.h:6,
                 from ./include/linux/kernel.h:13,
                 from /home/ubuntu/rev_hello5_perm/c/main.c:47:
./include/linux/build_bug.h:16:51: error: negative width in bit-field ‘<anonymous>’
   16 | #define BUILD_BUG_ON_ZERO(e) ((int)(sizeof(struct { int:(-!!(e)); })))
      |                                                   ^
./include/linux/kernel.h:526:10: note: in expansion of macro ‘BUILD_BUG_ON_ZERO’
  526 |          BUILD_BUG_ON_ZERO((perms) & 2) +                                       \
      |          ^~~~~~~~~~~~~~~~~
./include/linux/moduleparam.h:293:13: note: in expansion of macro ‘VERIFY_OCTAL_PERMISSIONS’
  293 |             VERIFY_OCTAL_PERMISSIONS(perm), level, flags, { arg } }
      |             ^~~~~~~~~~~~~~~~~~~~~~~~
./include/linux/moduleparam.h:176:9: note: in expansion of macro ‘__module_param_call’
  176 |         __module_param_call(MODULE_PARAM_PREFIX, name, ops, arg, perm, -1, 0)
      |         ^~~~~~~~~~~~~~~~~~~
./include/linux/moduleparam.h:151:9: note: in expansion of macro ‘module_param_cb’
  151 |         module_param_cb(name, &param_ops_##type, &value, perm);            \
      |         ^~~~~~~~~~~~~~~
./include/linux/moduleparam.h:127:9: note: in expansion of macro ‘module_param_named’
  127 |         module_param_named(name, name, type, perm)
      |         ^~~~~~~~~~~~~~~~~~
/home/ubuntu/rev_hello5_perm/c/main.c:65:1: note: in expansion of macro ‘module_param’
   65 | module_param(myint, int, 0666);
      | ^~~~~~~~~~~~
make[2]: *** [scripts/Makefile.build:297: /home/ubuntu/rev_hello5_perm/c/main.o] Error 1
make[1]: *** [Makefile:1929: /home/ubuntu/rev_hello5_perm] Error 2
make: *** [Makefile:8: modules] Error 2
```

（这段 `note` 链也正好把 §3.1 的宏展开链 `module_param`(126→127) → `module_param_named`(149→151) → `module_param_cb`(175→176) →
`__module_param_call`(286→293) → `VERIFY_OCTAL_PERMISSIONS` 串了一遍；note 显示的行号是宏体内下一层调用的所在行。）

报错精确落在 `kernel.h` 第 526 行 `BUILD_BUG_ON_ZERO((perms) & 2)`（禁止 other-write 位），不是 MODPOST 阶段——
这也是把 `module_param` 留在 C 用内核宏编译的价值之一：内核自己的权限合法性检查在编译期就帮你把门关了。

**R4b：`myint` 的 `perm` 从 `0644` 改成合法的 `0444`**（只读、权限单调、无 other-write 位）：

`VERIFY_OCTAL_PERMISSIONS` 认为 `0444` 完全合法（只读、权限单调、无 other-write），Kbuild 与 MODPOST 都通过，
结果 `build.sh` 退出码 **1**，被 `check_entry.py` 精确抓出 `.perm` 原始值不符：

```text
      MODPOST section-mismatch check: 0 warnings
/tmp/hello5_rev_perm0444/build/module/hello-5.ko: entry/parameter/section/modinfo check FAILED:
  - myint: descriptor .perm is 0o444, expected 0o644 (octal)
```

### 7.5 R1b 补充对照：验证 `build.sh` 的 MODPOST `section mismatch` grep 硬闸门确实在工作

R1 的 `myint __initdata` 没有触发 MODPOST 警告（纯数据指针），为了确认 `build.sh` 里 `grep -qi "section mismatch"` 这道
硬闸门对**真正的 MODPOST mismatch** 有效，在隔离副本里做组合改动：`myint` 加 `__initdata`，并让 `__exit` 的退出函数
（经 `module_exit` 别名为 `cleanup_module`）引用 `myint`（`.exit.text` → `.init.data`，这是 MODPOST 必查的方向）：

- 先单独在客户机该目录直接跑 `make`（绕过 `build.sh`）：实测 `make` 退出码为 **0**，日志里出现 `Section mismatch` 警告，
  `hello-5.ko` **照常生成**——铁证如山：`CONFIG_SECTION_MISMATCH_WARN_ONLY=y` 下裸 `make` 退出码是 0。
- 再对同一副本跑 `build.sh --vm`：日志里 grep 到 `section mismatch`（大小写不敏感 `-i`），`build.sh` 打印
  `build.sh: FATAL - MODPOST reported a Section mismatch (init/exit section reference error):` 并 `exit 1`（硬失败拦截成功）。
  以下摘自 `/tmp/rev_exit_initdata.log`（省略处以 `...` 标出，`build.sh` 退出码 1）：

```text
WARNING: modpost: /home/ubuntu/rev_hello5_exit_initdata/hello-5.o(.exit.text+0xb): Section mismatch in reference from the function cleanup_module() to the variable .init.data:myint
The function __exit cleanup_module() references
a variable __initdata myint.
This is often seen when error handling in the exit function
uses functionality in the init path.
The fix is often to remove the __initdata annotation of
myint so it may be used outside an init section.

  CC [M]  /home/ubuntu/rev_hello5_exit_initdata/hello-5.mod.o
  LD [M]  /home/ubuntu/rev_hello5_exit_initdata/hello-5.ko
...
build.sh: FATAL - MODPOST reported a Section mismatch (init/exit section reference error):
WARNING: modpost: /home/ubuntu/rev_hello5_exit_initdata/hello-5.o(.exit.text+0xb): Section mismatch in reference from the function cleanup_module() to the variable .init.data:myint
The function __exit cleanup_module() references
a variable __initdata myint.
This is often seen when error handling in the exit function
uses functionality in the init path.
```

---

## 8. 构建与验收命令速查

所有命令都在宿主机（WSL2）执行，不需要宿主 root（宿主 sudo 反而要密码；客户机内 `ubuntu` 用户免密 `sudo -n`）：

```bash
cd /home/reborn/qemu-lkm-demo

# 1. 完整一键验收（确保 VM 运行 → 客户机 Kbuild → 四道构建期检查 → 客户机运行期全矩阵验证 → 卸载清理）
./lkmpg/hello-5-zig/run-qemu.sh

# 2. 只构建（宿主机跑 zig build-obj 产 host.c → 同步到客户机 /home/ubuntu/lkmpg_hello5 跑 make → 拉回 .ko 到本例 build/）
#    注意：会先清空并重建客户机 GUEST_DIR（默认 /home/ubuntu/lkmpg_hello5）
./lkmpg/hello-5-zig/build.sh --vm

# 3. 检查器离线自测（不需要 QEMU）
cd lkmpg/hello-5-zig
python3 tools/check_externs.py --self-test
python3 tools/check_frames.py --self-test
python3 tools/check_entry.py --self-test        # 输出：check_entry.py self-test: PASS (14 negative cases)

# 4. 手工在客户机玩参数（可选）
ssh -F /home/reborn/qemu-lkm-demo/run/ssh_config lkm
cd /home/ubuntu/lkmpg_hello5
sudo insmod ./hello-5.ko mystring=bebop myintarray=-1
sudo dmesg -t | tail -n 9
ls -l /sys/module/hello_5/parameters/
cat /sys/module/hello_5/parameters/myint
echo 123 | sudo tee /sys/module/hello_5/parameters/myint
cat /sys/module/hello_5/parameters/myint
sudo rmmod hello_5
```

---

## 9. 本例踩坑与通用经验汇总

1. **参数变量与 `__initdata` 的坑最隐蔽**：
   - 加 `__initdata` 后 `insmod` **完全正常**，init 里打印的值也**完全正确**；MODPOST **也不报警告**。
   - 雷埋在 `insmod` 返回之后：内核已释放 `.init.data`，之后任何人读/写 sysfs 参数文件都会在内核 `param_get_*`/`param_set_*`
     里触发 page fault oops，而且 oops 时锁没释放，连 `rmmod` 都会跟着永久卡死。
   - 因此本例把“6 个变量必须在常驻 `.data`/`.bss`、`.init.data` 必须为空”写进了 `tools/check_entry.py` 硬检查，构建期就拦截。
2. **`static` 必须去掉，但 `__initdata` 绝不能加**：跨 `.o` 的 `extern var` 引用要求外部链接符号（加回 `static` → MODPOST `"myshort" undefined!`）；
   去掉 `static` 还能防止 GCC 把变量当内部常量折叠初值（参数解析是在 C init 运行前由内核改写的，不是 C 编译器能看到的赋值）。
3. **`hello5_start` 放 `.init.text` 完全合法**：方向是“init 代码读常驻 `.data`/`.bss`”，MODPOST 0 警告；回收后 `initsize=0`、
   kallsyms 里 `hello5_start`/`hello_5_init`/`init_module` 全部消失，而参数与 `__param` 永久住在 live core 内存。
4. **`linksection(".init.text")` 不会传染被内联函数的地址/vtable 回调**：`printSentinel` 的 `std.Io` vtable 回调因被常驻 `.rodata`
   vtable 引用而落在常驻 `.text`（8 个 `Io_Writer_*` 函数体 1691B，加对齐填充连同 `hello5_stop` 共占 1787B，另有 `.cold` 220B），所以 `.init.text` 回收了 `hello5_start`（1234B）之后，
   模块里仍有常驻 `Io_Writer*` 符号。这是路线本身（Zig `printSentinel` 格式化）带来的可解释常驻成本，不是代码 bug。
5. **Kbuild 的 UBSan 会插桩 Zig 生成的 C**：客户机内核开了 `CONFIG_UBSAN_BOUNDS`/`CONFIG_UBSAN_BOOL` 等，Kbuild 对 `zig.o`
   一视同仁插桩，带来 `__ubsan_handle_out_of_bounds`、`__ubsan_handle_load_invalid_value` 两个额外外部依赖和 310B `.data`
   匿名描述符（以及连带 `__versions` CRC 项增加）。做原版 C vs Zig 体积对比时必须区分“参数元数据本身”（`__param` 200B、
   `.modinfo` 405B、`kparam_array` 32B，两版**一字节不差**）与“工具链/插桩/标准库格式化带来的差异”。
6. **权限宏与权限语义三层分清**：
   - 编译期：`VERIFY_OCTAL_PERMISSIONS` 用负宽度位域禁止越界值、非单调权限和 **other-write**（`0666` 编译报错）；
   - sysfs 可见性：`perm == 0000` 是**不创建**参数文件（不是建一个 mode 000 的文件）；
   - 运行期访问：普通 DAC 之外，sysfs `kernfs_fop_open` 还有 `KERNFS_ROOT_EXTRA_OPEN_PERM_CHECK`，`0400` 文件连 root `tee`
     都会在 `open()` 时被拒（`EACCES`），而 `0644` 写非数字是在 `write()` 里由 `param_set_int` 拒（`EINVAL` → `Invalid argument`）。
7. **未知参数 `foo=1` 不导致 `insmod` 失败**：`insmod` 返回 0，只在 dmesg 打一条 `unknown parameter 'foo' ignored`，
   参数保持默认值继续运行。自动化脚本若把“参数名拼错”视为配置错误，必须检查 dmesg 或预先用 `modinfo -F parm` 核对参数名白名单。
8. **SSH / Python 自动化脚本里的 stdin 与环境变量坑（本例开发中真实踩过并修复）**：
   - 用 `ssh ... 'bash -s'` 传脚本时，脚本里如果直接跑不带 `< /dev/null` 的交互式命令（如裸 `python3`、`tee` 等），它们会吃掉
     后面的 bash 脚本 stdin，导致后续行被当输入吞掉。本例的解决方案：验证逻辑写成一个完整 Python 文件上传到客户机临时路径，
     远端执行 `python3 /path/.hello5_verify.py </dev/null`；Python 内部所有 `subprocess.run` 要么 `stdin=subprocess.DEVNULL`，
     要么显式传 `input=...`（专门给 `tee` 用）。
   - **`subprocess.run` 的 `input=` 与 `stdin=` 参数互斥**：同时传会抛 `ValueError: stdin and input arguments may not both be used`。
     正确写法是传了 `input=` 就不要传 `stdin=`（`input=` 本身就会让子进程 stdin 接管管道），没传 `input=` 时统一用 `stdin=subprocess.DEVNULL`。
   - **`sudo` 的 `env_reset` 会清掉调用者环境变量**：外层 shell `export MOD_KNAME=hello_5` 后跑 `sudo python3 ...`，
     Python 里 `os.environ["MOD_KNAME"]` 会 `KeyError`（除非变量在 sudoers 的 `env_keep` 里）。解决：外层 Python 在生成远端子脚本时
     直接把模块名字面量替换进去，不依赖跨 `sudo` 传递环境变量。
   - **宿主与客户机时钟差导致 `tar`/`make` 大量 skew 警告**：本环境宿主与客户机时钟相差约 1 小时（客户机慢），直接 `tar -xf`
     保留宿主机 mtime 解包会让客户机 `make` 认为源文件“来自未来”。`build.sh` 里统一用管道远端 `tar -C "$GUEST_DIR" -m -xf -`
     （`--touch`，用客户机当前时间作为解包 mtime）消除这类告警和增量误判。
9. **Zig `host.c` 与 `check_externs.py` 的分工**：`check_externs.py` 只检查 `hello5_` 前缀**函数**的原型宽度，不查全局变量；
   因此 6 个 `extern var` 声明放在 `zig/host.zig` 顶部很干净（`host.c` 里会生成对应的 `extern` 声明），不会破坏 `check_externs.py`
   的函数原型契约检查。注意 `myintarray` 在 `host.c` 里生成为 8B 结构体包装类型，ABI 与 C `int[2]` 一致，但必须确保 C 侧真实类型就是 `int[2]`。

---

## 10. 下一步

`hello-5` 用的是内核内置的 `param_ops_*`（标准 `int`/`short`/`long`/`charp`/数组解析）。下一个阶段 0 主题是 **`hello-6`**：
`module_param_cb` 自定义 `struct kernel_param_ops`（自定义 `set`/`get` 回调）——参数值校验与修改通知（如 `lkmpg.tex`
示例里的 `watched` 变量在 sysfs/insmod 改变时回调里再做事）可以放到回调里写，这也是“内核宏/回调结构体留 C 薄胶水、
业务校验与处理逻辑放 Zig `extern fn`/`export fn`”的绝佳练手场景。随后是 `start`/`stop`（多文件模块 `*-objs` 链接）。
