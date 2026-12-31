# hello-3（Zig 实现）—— `__init` / `__initdata` / `__exit` 与初始化内存回收

本目录用 **Zig 0.17.1** 复现 `sysprog21/lkmpg` 的 `examples/hello-3.c`，目标运行环境为 QEMU Ubuntu 22.04 客户机（内核 **`5.15.0-217-generic`**）。代码注释为英文，本 README 用中文自包含地讲清机制、分层取舍、ELF 证据、运行期内存回收证据和反向实验。

**当前采用的跨语言分工（已定稿并端到端实测通过）**：

- **C（`c/main.c`）拥有变量和入口框架**：定义 `int hello3_data __initdata = 3;`（**有意去掉 `static`**，原因见 1.3），写 `static int __init hello_3_init` / `static void __exit hello_3_exit` 并调用 `module_init` / `module_exit` 与 `MODULE_LICENSE("GPL")`。
- **Zig（`zig/host.zig`）声明外部变量引用并写初始化逻辑**：`extern var hello3_data: c_int;`，在标了 `linksection(".init.text")` 的 `export fn hello3_start()` 里读取并格式化 `hello3_data`，再调 C 薄封装 `hello3_log_info`；`hello3_stop` 留在常驻 `.text`。
- **结果**：`.init.text`（C 的 `hello_3_init` + Zig 的 `hello3_start`）和 `.init.data`（`hello3_data`）在 `insmod` 返回前被内核一起回收，`hello3_stop` 等常驻代码活到 `rmmod`。`./run-qemu.sh` 退出码 **0**。

---

## 1. hello-3 教什么（与 hello-1、hello-2 的区别）

### 1.1 原例逐字代码（`examples/hello-3.c`，共 24 行）

下面是从 `/home/reborn/lkmpg/examples/hello-3.c` 逐字读取的真实原文（24 行）：

```c
/*
 * hello-3.c - Illustrating the __init, __initdata and __exit macros.
 */
#include <linux/init.h> /* Needed for the macros */
#include <linux/module.h> /* Needed by all modules */
#include <linux/printk.h> /* Needed for pr_info() */

static int hello3_data __initdata = 3;

static int __init hello_3_init(void)
{
    pr_info("Hello, world %d\n", hello3_data);
    return 0;
}

static void __exit hello_3_exit(void)
{
    pr_info("Goodbye, world 3\n");
}

module_init(hello_3_init);
module_exit(hello_3_exit);

MODULE_LICENSE("GPL");
```

对应上游书稿 `lkmpg.tex` 第 666–680 行 `\subsection{The \_\_init and \_\_exit Macros}`（`\label{sec:init_n_exit}`）。

### 1.2 三个 hello 例子的递进关系

| 对比项 | `hello-1-zig` | `hello-2-zig` | `hello-3-zig`（本目录） |
| --- | --- | --- | --- |
| 入口注册 | 不用宏，Zig 直接 `export fn init_module` / `cleanup_module` | C `module_init(hello_2_init)` / `module_exit(hello_2_exit)` | C `module_init(hello_3_init)` / `module_exit(hello_3_exit)` |
| 入口函数名 | 固定 `init_module` / `cleanup_module` | 自定义 `hello_2_init` / `hello_2_exit` | 自定义 `hello_3_init` / `hello_3_exit` |
| `__init` / `__exit` 宏 | 无（全在常驻 `.text`） | 有（只标 C 入口壳，Zig 主体仍在 `.text`） | **有，且 Zig 的 `hello3_start` 也用 `linksection(".init.text")` 进入 `.init.text`** |
| `__initdata` 变量 | 无 | 无 | **有 `hello3_data = 3`**，定义在 C（`.init.data`），Zig 用 `extern var` 引用 |
| `insmod` 后谁被回收 | 无（`init_module` 常驻） | 只有 C 入口 `hello_2_init`/`init_module`；Zig `hello2_start` 常驻 | **`init_module`/`hello_3_init` + `hello3_start` + `hello3_data` 全部回收** |
| 打印文本 | `Hello world 1.\n`（无逗号、有句号） | `Hello, world 2\n`（有逗号、无句号） | `Hello, world 3\n` / `Goodbye, world 3\n`（有逗号、无句号） |
| `.ko` 文件名 / 内核模块名 | `hello1.ko` / `hello1` | `hello-2.ko` / `hello_2` | `hello-3.ko` / `hello_3` |
| 许可证 | `MODULE_LICENSE("GPL")` | `MODULE_LICENSE("GPL")` | `MODULE_LICENSE("GPL")` |

> 模块名连字符规则：`.ko` 文件名和 Kbuild `obj-m := hello-3.o` 可以带 `-`，但内核内部模块名（`lsmod`、`rmmod`、`/sys/module/`、`/proc/kallsyms` 第四列）会把 `-` 归一化为 `_`，即 **`hello_3`**。

### 1.3 与原例唯一有意的差异：为什么 `hello3_data` 去掉 `static`？

原例写的是 `static int hello3_data __initdata = 3;`，本复现写的是 **`int hello3_data __initdata = 3;`**。

- `static` 在 C 里表示**内部链接（internal linkage）**：符号只在本编译单元（`c/main.o`）可见，对其他 `.o` 不可见。
- 本方案让 Zig 通过 `extern var hello3_data: c_int;` 直接引用这个变量。Zig 经 `zig build-obj -ofmt=c` 生成的是独立的 `host.c`（最终编成 `zig.o`），它和 `c/main.o` 是**两个不同的编译单元**，靠外部符号 `hello3_data` 链接在一起。
- 如果保留 `static`，`c/main.o` 里的 `hello3_data` 就是 `LOCAL` 符号，`zig.o` 里的未定义引用 `U hello3_data` 无法解析——我们在反向实验 **NEG-2** 中实测，MODPOST 直接报错 `ERROR: modpost: "hello3_data" [...] undefined!` 并删除 `Module.symvers` 终止构建。
- **代价与收益**：
  - 收益：`__initdata` 宏、`static` 之外的原例声明形式原封不动留在 C；Zig 直接按名字引用变量，最直观；`host.c` 里只是 `extern` 声明，GCC 编译 `zig.o` 时看不到初值 `3`，**绝不会被 `-O2` 常量折叠消除**；而且因为它是 `GLOBAL` 数据符号（客户机 `CONFIG_KALLSYMS_ALL=y`），加载后它若未被回收就一定能在 `/proc/kallsyms` 里看到（NEG-4 实测证实），这让运行期回收证据非常硬。
  - 代价：变量在模块符号表里是全局可见（不再私有于 `c/main.c`）；Zig 语言层面只知道它是 `c_int`，**不知道它住在 `.init.data`**——所以把读它的 `hello3_start` 放进 `.init.text` 就成了必须遵守的纪律（由 MODPOST 和 `check_entry.py` 双重把关，见第 4 章）。`linksection(".init.text")` 到底是不是强制的、不加会发生什么，逐层拆解见 **4.4 节**。

---

## 2. 文件分工与数据流

### 2.1 目录结构（完全自包含）

```text
hello-3-zig/
├── README.md               # 本文（中文、自包含）
├── Kbuild                  # obj-m := hello-3.o; hello-3-y := c/main.o c/kernel_ops.o zig.o
├── Makefile                # 调 ./compiler 选与内核同版本编译器后 make -C $(KERNELDIR) M=... modules
├── compiler                # 读取内核 auto.conf / Makefile 判断该用 gcc 还是 clang（复用 virtax worker/kernel）
├── zig-as-c                # zig build-obj -ofmt=c 的参数文件
├── zig.c                   # C 包装单元：#include <linux/types.h>、#undef noinline、#define __STDC_NO_ATOMICS__ 1 后 include "host.c"
├── c/
│   ├── main.c              # hello3_data 定义 + hello_3_init/hello_3_exit + module_init/module_exit + MODULE_LICENSE
│   ├── hello3.h            # 跨语言函数原型（hello3_start/hello3_stop/hello3_log_info）
│   └── kernel_ops.c        # 薄封装 pr_info("%s", msg)（内核日志宏留在 C）
├── zig/
│   ├── host.zig            # 根文件：extern var hello3_data + export fn hello3_start/stop
│   └── kernel.zig          # extern fn hello3_log_info 及 pub const log 命名空间包装
├── zig-kernel/zig.h        # Zig 0.17.1 -ofmt=c 配套运行时头（与 Zig 版本严格绑定）
├── tools/
│   ├── check_externs.py    # 比对 host.c 与 c/hello3.h 的函数签名/参数宽度（前缀 hello3_）
│   ├── check_frames.py     # 检查反汇编栈帧 <= CONFIG_FRAME_WARN（1024 字节，合并 .cold）
│   └── check_entry.py      # 检查 module_init/exit alias、__init/.init.text、__initdata/.init.data、__exit/.exit.text 及初值 3
├── build.sh                # 一键构建流水线（支持 --vm 在客户机跑 Kbuild）
└── run-qemu.sh             # 一键端到端验收（构建、insmod、dmesg、kallsyms、vmallocinfo、rmmod 全自动断言）
```

### 2.2 C 侧代码（`c/main.c` 全文）

```c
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
```

跨语言头文件 `c/hello3.h` 的原型部分：

```c
/* Implemented in Zig (zig/host.zig), called by C (c/main.c):
 * - hello3_start lives in .init.text (linksection(".init.text")) and reads
 *   C's `int hello3_data __initdata = 3;` via extern; both it and hello3_data
 *   are reclaimed after module init finishes;
 * - hello3_stop lives in normal .text and is called on module exit. */
int hello3_start(void);
void hello3_stop(void);
```

日志薄封装 `c/kernel_ops.c` 的实现部分（`pr_info` 是宏，留在 C）：

```c
void hello3_log_info(const char *msg)
{
	pr_info("%s", msg);
}
```

这里特意用 `pr_info("%s", msg)` 而不是 `pr_info(msg)`：Zig 已经在自己的栈缓冲区里格式化出了完整的 `"Hello, world 3\n"`（含结尾 `\0`），C 只负责按原样转发字符串，既避开了向 C 可变参数函数传 Zig 值的麻烦，也避免了字符串里万一含 `%` 被二次格式化。注意 `pr_info` 写进的是内核环形日志缓冲区（`dmesg` 读取），不是终端。

### 2.3 Zig 侧代码（`zig/host.zig` 全文）

```zig
//! Root Zig source for the hello-3 module, compiled to C (host.c) by
//! `zig build-obj -ofmt=c ... zig/host.zig` (the flags in ../zig-as-c).
//!
//! Division of labor for lkmpg's examples/hello-3.c:
//!   C (c/main.c):
//!     int hello3_data __initdata = 3;        // no `static`: external linkage
//!     static int __init hello_3_init(void) { return hello3_start(); }
//!     static void __exit hello_3_exit(void) { hello3_stop(); }
//!   Zig (this file):
//!     extern var hello3_data: c_int;         // references C's variable
//!     export fn hello3_start() in .init.text reads & formats hello3_data;
//!     export fn hello3_stop() in resident .text logs "Goodbye, world 3\n".
//!
//! Why hello3_start MUST stay in linksection(".init.text"):
//!   hello3_start reads hello3_data, which lives in .init.data and is freed by
//!   the kernel as soon as module init finishes. If hello3_start stayed in
//!   ordinary .text, it would (a) trigger a modpost "Section mismatch" warning
//!   (.text referencing .init.data), and (b) leave dead init code resident for
//!   the module's whole lifetime. Putting it in .init.text means BOTH the code
//!   and the data are reclaimed before insmod(8) returns.
//!
//! Why `extern var` (not `export var`, not private `var linksection`):
//!   - `extern var` emits `zig_extern ... hello3_data;` in host.c and references
//!     C's symbol by name; GCC compiling host.c cannot see the initializer `3`,
//!     so it cannot constant-fold the variable away.
//!   - `export var` in Zig would DEFINE a new global variable owned by Zig
//!     instead of referencing C's one -- never use it for an extern reference.

const std = @import("std");
const kernel = @import("kernel.zig");

/// Mandatory in a kernel module: the default panic handler tries to write to
/// an OS stderr that does not exist.
pub const panic = std.debug.no_panic;

/// References C's `int hello3_data __initdata = 3;` (c/main.c, external linkage).
/// Placed in .init.data on the C side; Zig only declares the external symbol.
extern var hello3_data: c_int;

/// Called via C's `static int __init hello_3_init` on insmod.
/// Lives in `.init.text` (C `__init`) because it reads `.init.data`.
export fn hello3_start() linksection(".init.text") callconv(.c) c_int {
    var buf: [64]u8 = undefined;
    // Zig 0.17.1: std.fmt.bufPrintSentinel is deprecated in favor of
    // std.mem.printSentinel; trailing `0` appends the NUL byte pr_info needs.
    const msg = std.mem.printSentinel(&buf, "Hello, world {d}\n", .{hello3_data}, 0) catch return -1;
    kernel.log.info(msg.ptr);
    return 0;
}

/// Called via C's `static void __exit hello_3_exit` on rmmod.
/// Kept in ordinary `.text`: it runs at module exit, long after init is gone.
export fn hello3_stop() callconv(.c) void {
    kernel.log.info("Goodbye, world 3\n");
}
```

`zig/kernel.zig` 只声明自家 C 封装的 `extern fn` 并用命名空间包一层，不 `translate-c` 任何内核头：

```zig
extern fn hello3_log_info(msg: [*:0]const u8) void;

pub const log = struct {
    pub const info = hello3_log_info;
};
```

### 2.4 四种 `hello3_data` 归属方案对比（为什么选当前这个）

| 方案 | 变量定义位置 | C 能否保留 `static` | Zig 写法 | 主要优缺点（均已实测或验证） |
| --- | --- | --- | --- | --- |
| A. Zig 私有 `var` + `linksection(".init.data")` | Zig | 不涉及 | `var hello3_data: c_int linksection(".init.data") = 3;` | **本目录之前的旧写法**。Zig 生成 `static` 变量，GCC `-O2` 会把只读一次的初值 `3` 直接常量折叠掉，导致 `.init.data` 变量符号消失；且 ELF 内部名带 `__<id>`（如 `host_hello3_data__217`），C 侧看不到原生 `__initdata` 声明，被评价为偏 ugly。 |
| B. Zig `export var` | Zig | 不涉及 | `export var hello3_data: c_int linksection(".init.data") = 3;` | 用外部链接避免常量折叠，但变量的“所有权”完全在 Zig，C 原例的 `int ... __initdata = 3;` 声明消失了。 |
| **C. C `__initdata` + Zig `extern var`（当前采用）** | **C（去 `static`）** | **不能**（去 `static` 才能跨单元链接） | `extern var hello3_data: c_int;`，在 `.init.text` 函数里读 | **最贴近原例宏与节语义、最直观**；`extern` 声明不会被常量折叠；Zig 不翻译内核头。代价是变量全局可见，且 Zig 不知道它是 `__initdata`，靠 `linksection(".init.text")` + MODPOST 兜底。 |
| D. C 保 `static __initdata` + 参数传给 Zig | C | **能** | `export fn hello3_start(data: c_int) ...` 收参数 | 最贴近 virtax“`static`/`pr_*` 全留 C”的风格，C 侧 100% 原例原文；但 `hello3_data` 符号名不出现在 `zig.o` 中，Zig 只处理传进来的整数值。实测同样可端到端跑通，只是本例最终选 C 方案。 |

### 2.5 完整数据流与生命周期

```text
加载前（.ko 文件在磁盘上）:
  c/main.c 的 int hello3_data __initdata = 3;  -->  ELF .init.data 节，4 字节 = 03 00 00 00，符号 GLOBAL OBJECT hello3_data
  hello_3_init / init_module(alias)            -->  ELF .init.text 节
  hello3_start (Zig, linksection .init.text)   -->  ELF .init.text 节（内含读 hello3_data 的 PC 相对重定位）
  hello3_stop (Zig)                            -->  ELF 常驻 .text 节
  hello_3_exit / cleanup_module(alias)         -->  ELF .exit.text 节

insmod ./hello-3.ko 期间（内核模块加载器）:
  1. 分配两块 vmalloc 区域：init 布局（放 .init.text + .init.data 等）和 core 布局（放 .text + .exit.text + .rodata + .data + struct module 等）
  2. 完成重定位（把 hello3_start 里对 hello3_data 的引用指向 init 布局中的实际地址）并调用 init_module（即 hello_3_init）
  3. hello_3_init（.init.text） ──call──> hello3_start（.init.text）
                                            │ 读取 hello3_data（此刻 .init.data 页仍然有效！）
                                            │ std.mem.printSentinel 格式化为 "Hello, world 3\n\0"
                                            └──call──> hello3_log_info（C，常驻 .text.unlikely）
                                                         └──> pr_info("%s", msg) ──> _printk ──> dmesg
  4. 内核释放模块 init 内存（free init layout）：
     - .init.text 与 .init.data 所在的 init vmalloc 分配被整体释放、页表解除映射
     - /sys/module/hello_3/initsize 变为 0；kallsyms 中 init_module / hello_3_init / hello3_start 全部消失
     （以上全部发生在 insmod 命令返回给用户态之前！）

模块常驻期间:
  core 布局（4 个物理页，coresize = 16384）存活：hello3_stop、hello_3_exit/cleanup_module、hello3_log_info 等

rmmod hello_3 期间:
  cleanup_module（即 hello_3_exit，.exit.text） ──call──> hello3_stop（.text）
                                                             └──> hello3_log_info("Goodbye, world 3\n")
  卸载完成后整个 core 布局释放，lsmod / /sys/module/hello_3 / kallsyms 中均无残留
```

---

## 3. 深入机制一：宏展开、`extern var` 与 `linksection` 如何落到同一个 ELF

### 3.1 `<linux/init.h>` 原文（客户机 `5.15.0-217-generic` 头文件第 50–54、77–83 行实测）

```c
#define __init		__section(".init.text") __cold  __latent_entropy __noinitretpoline __nocfi
#define __initdata	__section(".init.data")
#define __initconst	__section(".init.rodata")
#define __exitdata	__section(".exit.data")
#define __exit_call	__used __section(".exitcall.exit")
...
#ifdef MODULE
#define __exitused
#else
#define __exitused  __used
#endif

#define __exit          __section(".exit.text") __exitused __cold notrace
```

| 宏 | 展开后的核心节属性 | 放什么 | 在本复现中的位置 | 生命周期（`=m` 可加载模块，本机实测） |
| --- | --- | --- | --- | --- |
| `__init` | `__section(".init.text")`（外加 `__cold` 等编译属性） | 初始化函数 | C 的 `hello_3_init` | `insmod` 完成后释放 |
| `__initdata` | `__section(".init.data")` | 初始化阶段用的已初始化可写变量 | C 的 `hello3_data`（变量名与 `=` 之间） | `insmod` 完成后随 `.init.data` 一起释放 |
| `__initconst` | `__section(".init.rodata")` | 初始化阶段只读常量 | 本例未用 | `insmod` 完成后释放 |
| `__exit` | `__section(".exit.text")`（`MODULE` 时 `__exitused` 为空） | 卸载函数 | C 的 `hello_3_exit` | 保留到 `rmmod` 执行 |
| `__exitdata` | `__section(".exit.data")` | 卸载阶段专用数据 | 本例未用 | 保留到 `rmmod` |

注意头文件第 38–44 行的官方写法提醒：`__initdata` 要写在**变量名之后、`=` 初值之前**，并且要在文件作用域显式给初值（未初始化或 `= 0` 的变量可能被编译器放进 `.bss` 而不是 init 数据节）。本例 `int hello3_data __initdata = 3;` 严格满足这一点，所以 `.init.data` 是带实际文件内容的 `PROGBITS` 节。

为什么 C 的 `__init` 不只是 `linksection(".init.text")`？它还带了 `__cold`（告诉 GCC 这是冷路径代码，影响优化和分支预测布局）、`__latent_entropy` 等内核专用属性。把 `__init`/`__initdata`/`__exit` 留在 C，就能 100% 继承内核头文件里的完整属性，不用在 Zig 里手工复刻一串会随内核版本变化的宏。

### 3.2 `extern var` 在 `-ofmt=c` 下生成了什么？（看 `host.c` 和 `nm` 实测）

`zig/host.zig` 里的 `extern var hello3_data: c_int;`，经 `zig build-obj -ofmt=c` 后在 `build/module/host.c` 第 443 行生成：

```c
zig_extern zig_visibility(default) signed int hello3_data;
```

而 `hello3_start` 里读取它的那一句（`hello3_data`），在 `host.c` 第 538 行生成：

```c
zig_linksection_fn(".init.text") signed int host_hello3_start__218(void) {
 /* ... 局部变量声明略 ... */
 t3 = (*(&hello3_data));              /* <--- 第 538 行：通过指针解引用读 C 的全局变量 */
 t4.f0 = t3;
 t5 = mem_printSentinel__func_0__1190(t2, t4);
 /* ... 调用 hello3_log_info(t12) 并 return 0 ... */
}
```

同时在文件靠前位置有 `#define host_hello3_start__218 hello3_start` 和 `#define host_hello3_stop__219 hello3_stop`，所以最终导出的 C/ELF 函数名就是干净的 `hello3_start` 和 `hello3_stop`（C 源文件里的内部标识符 `host_hello3_start__218` 不会进入 ELF 符号表）。

在客户机对刚编出的两个目标文件跑 `nm`，跨语言符号解析关系一目了然：

```text
$ nm zig.o | grep -E "hello3|hello_3"
                 U hello3_data          <-- Undefined：zig.o 引用外部 hello3_data，自己并不定义它！
                 U hello3_log_info      <-- Undefined：调用 C 日志封装
0000000000000000 T hello3_start          <-- Defined (Text)：Zig 导出的初始化函数
0000000000000360 T hello3_stop           <-- Defined (Text)：Zig 导出的退出函数

$ nm c/main.o | grep -E "hello3|hello_3|init_module"
0000000000000000 D hello3_data           <-- Defined (Data，大写 D = 全局符号)：C 定义了 hello3_data
                 U hello3_start         <-- Undefined：C 调用 Zig 的 hello3_start
                 U hello3_stop
0000000000000000 t hello_3_exit          <-- 小写 t = static 局部函数符号
0000000000000000 t hello_3_init          <-- 小写 t = static 局部函数符号
0000000000000000 T init_module           <-- 大写 T：module_init 宏生成的全局入口
```

随后 Kbuild 用 `ld -r` 把 `c/main.o`、`c/kernel_ops.o`、`zig.o` 链成 `hello-3.o`：`zig.o` 的 `U hello3_data` 被 `c/main.o` 的 `D hello3_data` 满足，合并后保留一个 `GLOBAL` 的 `hello3_data` 符号。

**两个关键细节**：

1. **为什么不会被 GCC `-O2` 常量折叠？** `host.c` 里只有 `extern signed int hello3_data;` 声明，没有初值；GCC 编译 `zig.o` 时必须假设 `hello3_data` 的真实值要等链接后（甚至运行时）才能从内存里读，所以一定生成真实的内存读取指令（见 7.4 的 `movslq ... hello3_data` 反汇编）。旧方案（方案 A）之所以被折叠，是因为变量是 `static` 且初值 `3` 在同一个 C 文件里可见，GCC 能证明“这个内部变量的值永远是 3”。
2. **千万别把 `extern var` 写成 `export var`**：在 Zig 里 `export var` 是“**定义**一个导出全局变量并让 C 能看见它”，会生成一个带初值的变量定义；如果你两边都写或以为它在引用 C 的变量，轻则定义了两个不同变量各读各的，重则链接时 `multiple definition of 'hello3_data'`。引用 C 已有变量只能用 `extern var`。

### 3.3 `linksection(".init.text")` 在 Zig 0.17.1 中的展开

`export fn hello3_start() linksection(".init.text") callconv(.c) c_int` 经 `-ofmt=c` 后，函数定义前的修饰是 `zig_linksection_fn(".init.text")`。在 `zig-kernel/zig.h` 中（第 265–267 行附近实测）：

```c
#if zig_has_attribute(section) || defined(zig_tinyc)
#define zig_linksection(name) __attribute__((section(name)))
#define zig_linksection_fn zig_linksection
```

也就是普通 GCC 的 `__attribute__((section(".init.text")))`，和 C 宏 `__section(".init.text")` 底层完全一致。把它加在 `hello3_start` 上，Zig 生成的初始化函数就被放进了和 C `__init` 相同的 `.init.text` 节。

**注意 `linksection` 只贴附在它标注的那一个符号上，不会传染给它调用的函数和字符串常量**：`hello3_start` 内部的 `printSentinel` 实例化出来的 `std.Io.Writer` 辅助函数没有被标 `linksection`，它们仍落在常驻 `.text`（具体体积与原因见 6.3、8.2 节）。

---

## 4. 深入机制二：MODPOST 节引用规则与“为什么 `hello3_start` 必须在 `.init.text`”

### 4.1 合法与非法的引用方向

模块加载完成后，`.init.text` / `.init.data` 会被释放，而 `.text` / `.data` / `.exit.text` 还会继续存活（`.exit.text` 活到 `rmmod`）。因此内核构建工具 **MODPOST** 会静态扫描所有 `.o` 的重定位表，检查“从哪个节里的代码/数据，引用了哪个节里的符号”：

| 引用发起方（代码/数据所在节） | 引用目标 | 是否合法 | 原因 |
| --- | --- | --- | --- |
| `.init.text`（`hello3_start`） | `.init.data`（`hello3_data`） | **合法** | init 代码读 init 数据，两者都在 `insmod` 结束前一起存活、一起释放（正向方案） |
| `.text`（常驻代码） | `.init.data`（`hello3_data`） | **非法（section mismatch）** | 常驻代码比 init 数据活得久，留下悬垂引用隐患（NEG-1、NEG-3b 实测） |
| `.exit.text`（`hello_3_exit`） | `.init.data`（`hello3_data`） | **非法（section mismatch）** | `rmmod` 时 `.init.data` 早已释放，读它就是 100% use-after-free（见 5.5 实测 oops） |
| `.init.text` | 普通 `.data`（`int hello3_data`） | **合法，但达不到省内存目的** | init 代码读常驻数据不会导致崩溃，MODPOST 不管“数据忘了回收”（NEG-4 实测） |
| `.exit.text`（`.exit.text` 代码） | 普通 `.text`（`hello3_stop`） | **合法** | 退出代码调用常驻代码，目标在整个卸载期间都在（正向方案的 `hello_3_exit` → `hello3_stop`） |

### 4.2 证据藏在 `.rela.init.text` 重定位表里

在正向方案的 `hello-3.ko` 中反汇编 `hello3_start`（位于 `.init.text`）：

```text
0000000000000020 <hello3_start>:
  20:	call   25 <hello3_start+0x5>
			21: R_X86_64_PLT32	__fentry__-0x4
  25:	push   %rbp
  26:	mov    $0x0,%rsi
			29: R_X86_64_32S	.rodata+0x8
  2d:	mov    $0xd,%edx
  32:	mov    %rsp,%rbp
  35:	push   %r12
  37:	push   %rbx
  38:	sub    $0xb8,%rsp
  3f:	movslq 0x0(%rip),%r12        # 46 <hello3_start+0x26>
			42: R_X86_64_PC32	hello3_data-0x4     <-- 关键：读取 hello3_data 的 32 位有符号加载
  46:	mov    %gs:0x28,%rax           <-- %gs:0x28 是内核 Kbuild 自动加的 stack protector canary
  4f:	mov    %rax,0xb0(%rsp)
```

- `hello3_start` 本身在节索引 `5`（`.init.text`），这条 `R_X86_64_PC32 hello3_data` 重定位记录在 **`.rela.init.text`** 里。MODPOST 看到“`.init.text` 引用 `.init.data`”，判定合法，**0 警告**。
- `movslq`（move sign-extend long）把 32 位 `int` 读出来符号扩展为 64 位，供后续 Zig 的整数格式化使用——证明读的是真实的运行时内存值，不是编译期塞死的立即数 `mov $0x3`。
- 顺带可见 `mov %gs:0x28,%rax`（栈保护金丝雀）：Zig 写的是 `-ofmt=c` 的纯 C，最终由内核 Kbuild 的 gcc 编译，因此自动继承了内核的 `-fstack-protector`、`-fentry`（`__fentry__`）和返回 thunk（`__x86_return_thunk`）等内核加固措施。

### 4.3 一个容易想错的点：为什么 NEG-1 去掉 `linksection` 后运行时居然没崩，MODPOST 却报警？

很多人以为 `.text` 引用 `.init.data` 报 mismatch 是因为“它一定会访问已释放内存”。实测 NEG-1（只去掉 `hello3_start` 的 `linksection(".init.text")`，其他不动）揭示了更准确的图景：

1. **从单次执行的时序看**：`hello3_start` 只在 `insmod` 调用 `init_module` 时执行一次，那时 `.init.data` 还没被释放。所以它强行 `insmod` 确实能打印出正确的 `Hello, world 3`，不会立刻 page fault。
2. **那为什么 MODPOST 还是要拦？**
   - MODPOST 是**静态检查器**，它只看“常驻节 `.text` 里的机器码引用了可释放节 `.init.data` 的地址”这一事实，无法替你证明“这段常驻机器码以后绝对不会再被执行”（比如以后有人给 `hello3_start` 加了别的调用者，或者它其实不是 init 专用函数）。
   - 更直接的问题是**这段 Zig 初始化代码本身没有被回收**：NEG-1 强跑后实测，`/proc/kallsyms` 里 `hello3_start` **仍然存在**（住在常驻 `.text` 里），而它要读的数据 `hello3_data` 已经没了。一块死代码永远占着常驻内核内存，还可能引用着已释放的地址——这正是 `__init` 机制要避免的状态。
   - 把 `hello3_start` 放进 `.init.text`，就是同时告诉 GCC（放到对应节）和 MODPOST（它属于 init 生命周期，允许它引用 `.init.data`，并且加载完连它一起回收）。

### 4.4 常见追问：`hello3_start` 上的 `linksection(".init.text")` 到底是不是必须的？

针对这句代码：

```zig
export fn hello3_start() linksection(".init.text") callconv(.c) c_int {
```

结论要分两个层面看，不能笼统说“是”或“不是”：

- **在当前的写法里（Zig 用 `extern var` 直接读 `__initdata`）：是必须的。** 这里说的是“语义正确性 + 内存回收目标 + 本项目构建验收”层面的必须。
- **但不是内核模块加载器硬性规定的“没它就不让加载”。** 内核加载器并不检查 Zig 的 `hello3_start` 住在哪个节——它只调用入口符号 `init_module`（这里是 C 的 `hello_3_init` 的 alias，本身有 C `__init`），并在 `init` 返回后把 `.init.text` 和 `.init.data` 所在的整块 init 布局释放掉。所以强跑不带 `linksection` 的 `.ko` 也确实不会当场崩溃（见 4.3 和 NEG-1 实测）。

**为什么本方案必须加？** 因为 `hello3_start` 的函数体里直接读取了 `hello3_data`，而 `hello3_data` 住在 `.init.data`、`insmod` 一返回就释放；Zig 的 `extern var hello3_data: c_int;` 只是一个普通类型声明，Zig 编译器**完全不知道**这个外部变量是 init 专用的、马上会被释放。因此必须靠 `linksection(".init.text")` 手动把读它的函数标进同一个生命周期——一句话：**读 `__initdata` 的函数自己就必须是 `__init`（`.init.text`），让代码的生命周期配得上它引用的数据的生命周期。**

**加了 vs 不加的真实表现对照**（全部来自 NEG-1 实测，非推测）：

| 对比维度 | 加 `linksection(".init.text")`（本方案） | 不加 `linksection(".init.text")`（NEG-1 实测） |
| --- | --- | --- |
| `hello3_start` 所在 ELF 节 | `.init.text`（`readelf` ndx 5） | 普通 `.text`（`readelf` ndx 3，MODPOST 报告偏移 `.text+0x3a2`） |
| MODPOST 检查 | **0 警告**（合法 init→init 引用） | 报 `Section mismatch in reference from the function hello3_start() to the variable .init.data:hello3_data` |
| 客户机裸跑 Kbuild `make` | 退出码 `0` | **退出码仍为 `0`**（本机 `CONFIG_SECTION_MISMATCH_WARN_ONLY=y`），照样产出 `hello-3.ko` |
| 本目录 `./build.sh --vm` / `./run-qemu.sh` | 通过（退出码 `0`） | **构建失败（退出码 `1`）**：被 `build.sh` 的 `grep -qi "section mismatch"` 硬闸门拦下；即便绕过这道 grep，`check_entry.py` 也会报 `hello3_start must be in .init.text` 再拦一次 |
| 绕过脚本强跑 `insmod`（读行为本身） | 打印 `Hello, world 3`，返回 0 | 同样能打印 `Hello, world 3`，返回 0（因为读取发生在 `.init.data` 释放**之前**） |
| 强跑后模块常驻期间的内存与符号 | `hello3_start` 随 `.init.text` 被回收（kallsyms 无此符号），`.init.data` 一并释放 | **`hello3_start` 在 `/proc/kallsyms` 中依然存在**（整个函数的机器码永久留在常驻 `.text` 成为死代码；正向构建中该函数为 564 字节），而它所引用的 `hello3_data` 已被释放，指令里留着指向已释放地址的重定位 |
| 强跑后执行 `rmmod` | 打印 `Goodbye, world 3`，干净卸载 | 也能干净卸载（退出路径只调 `.text` 里的 `hello3_stop`，不碰 `hello3_data`） |

**那什么时候才可以不加它？** 只有当函数体**不再引用 `.init.data` 里的符号地址**时，去掉 `linksection(".init.text")` 才不会触发 MODPOST mismatch。例如前面 2.4 节的**方案 D（C 保留 `static __initdata`，把值当参数传给 Zig）**：

- C 写 `return hello3_start(hello3_data);`（C 的 `hello_3_init` 在 `.init.text` 里读 `hello3_data` 并传值）；
- Zig 签名变成 `export fn hello3_start(data: c_int) callconv(.c) c_int`，函数体只用参数 `data`，不出现 `hello3_data` 全局符号引用；
- 这时即使去掉 `linksection(".init.text")`，MODPOST 也确实不报 mismatch——但 **`hello3_start` 仍会留在常驻 `.text` 里不被回收**（想回收 Zig 初始化代码照样得加 `linksection(".init.text")`），并且在本目录依然过不了 `check_entry.py`（它硬性断言本例的 `hello3_start` 必须在 `.init.text`）。

一句话总结：**只要 Zig 函数里还直接碰 `extern var hello3_data`（`.init.data`），`linksection(".init.text")` 就是本方案不可省略的一半；少了它，`hello3_data` 被回收而 `hello3_start` 留了下来，项目门禁也会直接判失败。**

---

## 5. 反向实验矩阵（全部在 `/tmp` 隔离副本真实运行）

以下实验均在宿主机 `/tmp/opencode/` 下复制本目录（排除 `build/`）后修改、通过 `LKM_DEMO_ROOT=/home/reborn/qemu-lkm-demo GUEST_DIR=/home/ubuntu/lkmpg_hello3_negN ./build.sh --vm` 执行；客户机临时目录（`/home/ubuntu/lkmpg_hello3_neg*`）与本地临时目录在实验后全部删除，`lsmod` 确认无残留模块，正式目录代码未受影响。

| 编号 | 改动内容 | 第一道拦截者及结果 | `build.sh` 最终退出码 | 绕过 `build.sh` 强跑 `.ko` 的运行期后果（实测） |
| --- | --- | --- | --- | --- |
| **NEG-1** | 去掉 `hello3_start` 的 `linksection(".init.text")` | MODPOST：`Section mismatch in reference from the function hello3_start() to the variable .init.data:hello3_data`；**裸 `make` 退出码仍为 0 且产 `.ko`** | **1**（被 `build.sh` 的 `grep -qi "section mismatch"` 硬闸门拦下） | `insmod` 成功并打印 `Hello, world 3`（读取发生在释放前）；但 kallsyms 中 **`hello3_start` 常驻不消失**，而 `hello3_data` 已释放；`rmmod` 正常 |
| **NEG-2** | 给 C 的 `hello3_data` 加回 `static`（Zig 仍为 `extern var`） | `c/main.c` 编译警告 `‘hello3_data’ defined but not used`；MODPOST 报 **`ERROR: modpost: "hello3_data" [...] undefined!`** | **2**（make 报错退出） | 未产出 `Module.symvers`，构建终止，无 `.ko` 可加载 |
| **NEG-3b** | 新增 `export fn hello3_peek_data`（落在 `.text` 读 `hello3_data`，已在 `hello3.h` 声明原型，但 C **从不调用**） | `check_externs.py` 通过（4 函数匹配）；MODPOST 报 `hello3_peek_data()` 到 `.init.data:hello3_data` 的 `Section mismatch` | **1**（`build.sh` 硬闸门拦下） | 证明 MODPOST **只扫重定位表、不管函数有没有被调用**；即便运行期永远不会执行到它，也照样判 mismatch |
| **NEG-4** | 去掉 C 的 `__initdata`（改为 `int hello3_data = 3;`） | **MODPOST 0 警告**（方向合法），`.ko` 正常生成；随后被 **`check_entry.py`** 拦下：`missing ELF section .init.data`、`hello3_data is at ndx 20, but ELF section .init.data does not exist (is __initdata missing on C's hello3_data?)` | **1**（第 5 步 `check_entry.py` 拦截） | 变量未被常量折叠（外部链接），落在常驻 `.data`；`insmod` 后 `/proc/kallsyms` 里清楚看到 **`ffffffffc08b2000 d hello3_data`**（常驻！），`initsize` 仍为 `0`（因为 `.init.text` 代码仍回收了），`rmmod` 正常 |
| **附记（此前已实测）** | 让 `.exit.text` 的退出路径读取 `volatile` 的 `hello3_data` | MODPOST 同样报 `hello3_stop` 到 `.init.data:hello3_data` 的 `Section mismatch`，被 `build.sh` 拦下（退出码 1）；但 `CONFIG_SECTION_MISMATCH_WARN_ONLY=y` 下裸 make 仍产 `.ko` | **1** | **真实内核 oops**：`insmod` 后 `rmmod` 访问已释放页（`PTE 0`、not-present page fault），`rmmod` 进程被杀死，模块卡在 `hello_3 16384 -1` 僵尸态无法卸载，只能 `sudo reboot` 客户机恢复 |

补充一个 `check_externs.py` 的前置拦截实证：在 NEG-3 最初只加 `export fn hello3_peek_data` 而忘了在 `c/hello3.h` 写原型时，脚本在第 `[2/6]` 步就被拦下（还没进 Kbuild），报错为 `1 function signature mismatch(es) against .../c/hello3.h: - the Zig declares hello3_peek_data, and the header has no prototype for it`（退出码 1）。

### 5.1 为什么必须保留 `build.sh` 里的 `grep -qi "section mismatch"` 硬闸门？

因为客户机内核配置是 **`CONFIG_SECTION_MISMATCH_WARN_ONLY=y`**。NEG-1 中我们在客户机手动执行原生 Kbuild `make`（完全绕开 `build.sh`），真实输出是：

```text
WARNING: modpost: /home/ubuntu/lkmpg_hello3_neg1/hello-3.o(.text+0x3a2): Section mismatch in reference from the function hello3_start() to the variable .init.data:hello3_data
The function hello3_start() references
the variable __initdata hello3_data.
...
  LD [M]  /home/ubuntu/lkmpg_hello3_neg1/hello-3.ko
RAW_MAKE_EXIT=0
-rw-rw-r-- 1 ubuntu ubuntu 190256 ... hello-3.ko
```

`make` 退出码是 **0**，`.ko` 照常生成！而同样这份代码跑 `build.sh --vm`，会被第 5 步末尾的日志 grep 抓住并以退出码 1 终止（`build.sh: FATAL - MODPOST reported a Section mismatch...`）。同时 `check_entry.py` 也会在 `.ko` 符号层面检查 `hello3_start` 必须落在 `.init.text`（ndx 5），构成双保险。

`hello-1-zig`、`hello-2-zig` 和 `zig-lkm` 的 `build.sh` 目前没有这条 grep（它们不演示 `__initdata` 回收）；以后写涉及 init/exit 跨节引用的新例子时，务必把这道硬闸门一起带上。

### 5.2 关于 `CONFIG_KALLSYMS_ALL` 与 `hello3_data` 在 kallsyms 中可见性的诚实说明

本客户机 `/boot/config-5.15.0-217-generic` 实测为 `CONFIG_KALLSYMS=y`、**`CONFIG_KALLSYMS_ALL=y`**（包含数据符号）。

- 在正向方案中，`hello3_data` 是 `GLOBAL` 的 `OBJECT` 符号，如果它留在常驻 `.data`，就**一定**能在 `/proc/kallsyms` 中被看到——NEG-4 强跑实测确实在 kallsyms 里看到了 `ffffffffc08b2000 d hello3_data`。
- 而在正向方案 `insmod` 完成后，kallsyms 的 `[hello_3]` 列表里**没有** `hello3_data`（只剩 `r __anon_*`、`d __this_module` 等常驻数据符号），这就是 `hello3_data` 随 `.init.data` 被真实回收的直接证据，而不是“数据符号本来不显示”造成的假象。
- 注意一个细节：内核在模块加载结束后重建 kallsyms 符号表（`layout_symtab` 只保留非 init 的符号，并且模块加载器在释放 init 内存时会把 init 符号从 kallsyms 里剔除），所以 `hello_3_init`/`init_module`/`hello3_start`/`hello3_data` 这些 init 符号在 `insmod` 返回后是**真的从符号表中移除**，而不只是所在内存页没了。

---

## 6. Zig 侧的 `{d}` 格式化与 `pr_info` 边界设计（Zig 0.17.1 细节）

### 6.1 为什么 `%d` 在 Zig 里变成 `{d}`，且用 `std.mem.printSentinel`

- `pr_info("Hello, world %d\n", hello3_data)` 用的是 C printf 格式串；在 Zig 里我们自己格式化字符串，用的是 Zig 格式说明符 **`{d}`**（十进制整数），把 C 的 `%d` 换成 Zig 的 `{d}`，最终输出的字节完全相同：`Hello, world 3\n`。
- `kernel.log.info` 接收的是 `[*:0]const u8`（以 NUL 结尾的 C 字符串指针），而 Zig 普通的切片/格式化结果默认不带结尾 `\0`。因此必须用**自带 sentinel（结尾哨兵字节）**的格式化 API，并把最后一个参数（sentinel 值）传 `0`，让它在末尾自动写入 `0` 字节（`NUL`）。
- **Zig 0.17.1 API 现状（查 `/home/reborn/.zvm/0.17.1/lib/std` 源码实测）**：
  - `std.fmt.bufPrintSentinel` **仍在但已标记弃用**：源码第 604 行注释写着 `/// Deprecated in favor of std.mem.printSentinel.`，位于 `std/fmt.zig:605`。
  - 正确替代是 **`std.mem.printSentinel`**（定义在 `std/mem.zig:5272`），签名接收目标缓冲区、格式串、参数 tuple 和哨兵值。
  - 旧版常用的 `std.fmt.bufPrintZ` 在 0.17.1 中已不存在。
- **整数字面量/可变参数类型注意**：如果直接把 Zig 整数传给 C 的 variadic 函数（如 `pr_info("%d", 3)`），Zig 要求参数是定宽类型（例如 `@as(c_int, 3)`），不能是 comptime_int 字面量。本例不存在这个问题，因为我们只把 `hello3_data`（类型本来就是 `c_int`）放进 Zig 的 tuple `.{hello3_data}` 传给 Zig 函数 `printSentinel`，再由 C 的 `pr_info("%s", ...)` 打印字符串。

### 6.2 栈缓冲区、错误处理与 `no_panic`

- 使用 `var buf: [64]u8 = undefined;` 作为栈上缓冲区：64 字节装 `"Hello, world 3\n\0"`（16 字节）绰绰有余。`build.sh` 用 `check_frames.py` 检查反汇编，实测 `hello3_start` 最大栈帧为 **208 字节**，远低于内核 `CONFIG_FRAME_WARN=1024` 上限。
- `catch return -1`：格式化若因缓冲区不足等失败，向 C 返回非零值 `-1`（注意原例 `pr_info` 无返回值，这里是为了把 Zig 格式化可能的错误显式处理掉而不是静默忽略；一旦返回非零，内核 `do_init_module` 会判定模块初始化失败并自动回滚卸载，`run-qemu.sh` 也会失败退出）。
- `pub const panic = std.debug.no_panic;` 必写：内核模块没有用户态 OS 的 stderr/标准库运行时，默认 panic handler 无法工作。

### 6.3 诚实的代价说明：Zig 格式化带来了多少额外代码？

我们把当前 Zig 版 `.ko` 与客户机直接编译**未改动的原版 C `hello-3.c`** 编出的 `.ko` 放在一起跑 GNU `size`（在客户机用同一套内核头/gcc 编译）：

```text
   text	   data	    bss	    dec	    hex	filename
    589	    900	      0	   1489	    5d1	orig/hello-3.ko（客户机直接编译上游 C）
   2675	   1008	      0	   3683	    e63	build/hello-3.ko（本 Zig 版）
```

`size -A build/hello-3.ko` 的完整输出（节大小，单位字节）：

```text
.note.gnu.build-id              36
.note.Linux                     48
.text                          891
.init.text                     596
.exit.text                      15
.text.unlikely                  30
.rodata                         82
__mcount_loc                    80
.modinfo                       231
.return_sites                   44
.rodata.str1.1                   5
.rodata.str1.8                  33
.retpoline_sites                 8
__versions                     576
.data                          108
.init.data                       4
.gnu.linkonce.this_module      896
.bss                             0
```

逐项拆解（所有数字都来自上面的真实测量）：

- **真正被回收的部分（init 专属）**：`.init.text` = **596 字节** + `.init.data` = **4 字节** = **600 字节**（不计页对齐时），占全部 `SHF_ALLOC` 字节（`3683`）的约 **16.3%**。
- **常驻可执行机器码**：`.text`（891）+ `.text.unlikely`（30）+ `.exit.text`（15）= **936 字节**。
  - 常驻 `.text` 的 891 字节里，6 个 `Io_Writer_*` 函数占 **812 字节**（`fixedDrain` 332、`splatByteAll` 209、`writeAll` 204、`unimplementedSendFile` 30、`failingRebase` 20、`noopFlush` 17），`hello3_stop` 占 **27 字节**，合计 839 字节，其余 52 字节是函数间对齐填充。
  - 它们之所以留在 `.text`，是因为 **`linksection` 不传递**：`printSentinel` 调用的这些 `std.Io.Writer` 函数没有标 `.init.text`，GCC 也没法把被多个地方引用的函数塞进一次性 init 节。同理，字符串字面量、`Io_Writer` vtable（`.rodata` 共 82 字节等）也在常驻节里。
- **`size` 的 `text`/`data` 与回收量的关系**：GNU `size` 的 Berkeley 口径把**所有**只读/可执行 `SHF_ALLOC` 节（含 `.init.text`、`.rodata`、`__versions` 版本表 576 字节、`.modinfo` 231 字节等）都算进 `text`，把所有可写 `SHF_ALLOC` 节（含 `.init.data` 4 字节和内核 `struct module` 所在的 `.gnu.linkonce.this_module` 896 字节）都算进 `data`。因此 `2675 + 1008 = 3683` 是回收**前**全部可加载分配节的总字节数，**不是常驻内存大小**。回收后剩下的内容经页对齐排布在 core 布局里，占据 `lsmod` 看到的 4 个物理页（`coresize = 16384` 字节）。
- **`.ko` 磁盘文件为什么有 ~195 KiB？** 实测当前 `build/hello-3.ko` 为 **199,688 字节**（`BuildID = 25a0ed4a705306004a44dcf184cdb8db730a1b5a`）：其中 `.debug_*` DWARF 调试节 9 个共 **99,861** 字节、`.rela*` 重定位节 16 个共 **89,712** 字节（`ET_REL` 可重定位文件加载时要靠它们修正地址，不占运行时 `SHF_ALLOC` 空间）、`.symtab`/`.strtab`/`.shstrtab` 共 **2,934** 字节、`SHF_ALLOC` 节共 **3,683** 字节、`.comment` **184** 字节，其余 3,314 字节为 ELF 头、49 个节头（`49×64 = 3,136` 字节）及对齐填充。本机因无 `vmlinux` 跳过 BTF 生成，故无 `.BTF` 节。`host.c` 共 **2303 行**，其中大量未被调用的 `static` 辅助函数已被 GCC `-O2` 死代码消除（未进入最终符号表）。
- **如果想追求极简常驻体积**：可以把格式化也留在 C，例如 C 加 `void hello3_log_int(int v) { pr_info("Hello, world %d\n", v); }`，Zig 只调它（类似方案 D 的思路），就能省掉那 812 字节的 `Io_Writer_*` 常驻代码。本例保留 Zig 格式化，是为了演示纯 Zig 侧业务逻辑与字符串处理，并验证其内核安全性（无 FPU、栈帧小、`no_panic`）。

---

## 7. 编译产物 ELF 实证（`tools/check_entry.py` 自动断言）

以下均来自最终 `./run-qemu.sh` 构建出的 `build/hello-3.ko` 的真实命令输出。

### 7.1 `readelf -sW build/hello-3.ko`（关键符号行，逐字摘录）

```text
    40: 0000000000000000    20 FUNC    LOCAL  DEFAULT    5 hello_3_init
    41: 0000000000000000    15 FUNC    LOCAL  DEFAULT    7 hello_3_exit
    57: 0000000000000360    27 FUNC    GLOBAL DEFAULT    3 hello3_stop
    59: 0000000000000000    15 FUNC    GLOBAL DEFAULT    7 cleanup_module
    62: 0000000000000000    20 FUNC    GLOBAL DEFAULT    5 init_module
    63: 0000000000000020   564 FUNC    GLOBAL DEFAULT    5 hello3_start
    70: 0000000000000000     4 OBJECT  GLOBAL DEFAULT   25 hello3_data
    71: 0000000000000000    30 FUNC    GLOBAL DEFAULT    9 hello3_log_info
```

对照原版 C `hello-3.ko` 的符号（在客户机直接编译上游 `hello-3.c` 实测）：

```text
    35: 0000000000000000    35 FUNC    LOCAL  DEFAULT    4 hello_3_init
    36: 0000000000000000     4 OBJECT  LOCAL  DEFAULT   16 hello3_data
    37: 0000000000000000    22 FUNC    LOCAL  DEFAULT    6 hello_3_exit
```

两者在 `hello3_data` 上的唯一差异就是 **`LOCAL` vs `GLOBAL`**（因为去掉了 `static` 供跨编译单元 `extern` 引用），而所在节都是 `.init.data`（节号不同只是因为链接对象数量不同）。

### 7.2 `readelf -SW build/hello-3.ko`（关键节头行，逐字摘录）

```text
  [ 3] .text             PROGBITS        0000000000000000 0000a0 00037b 00  AX  0   0 16
  [ 5] .init.text        PROGBITS        0000000000000000 000420 000254 00  AX  0   0 16
  [ 7] .exit.text        PROGBITS        0000000000000000 000674 00000f 00  AX  0   0  1
  [25] .init.data        PROGBITS        0000000000000000 000b6c 000004 00  WA  0   0  4
```

### 7.3 初值 `3` 直接躺在 `.init.data` 的文件字节里

```text
$ objdump -s -j .init.data build/hello-3.ko

build/hello-3.ko:     file format elf64-x86-64

Contents of section .init.data:
 0000 03000000                             ....
```

`03 00 00 00` 正是小端序 32 位整数 `3`。它位于文件偏移 `0xb6c`（节头表中 `.init.data` 的 `Off` 列），大小 `0x4` 字节。

### 7.4 逐符号对号入座与 C 入口反汇编

| 符号 | 绑定 / 类型 / 大小 | 所在节（`readelf` 的 Ndx） | 为什么 |
| --- | --- | --- | --- |
| `init_module` | `GLOBAL FUNC` 20 B | `5`（`.init.text`） | `module_init(hello_3_init)` 展开生成 `__attribute__((alias("hello_3_init")))`，与 `hello_3_init` 地址和节完全相同 |
| `hello_3_init` | `LOCAL FUNC` 20 B | `5`（`.init.text`） | C 里声明了 `static int __init hello_3_init`（`static` → `LOCAL`，`__init` → `.init.text`） |
| `hello3_start` | `GLOBAL FUNC` 564 B | `5`（`.init.text`） | Zig `export fn` → `GLOBAL`；`linksection(".init.text")` → 节 5（因为读 `.init.data` 必须放这里） |
| `hello3_data` | `GLOBAL OBJECT` 4 B | `25`（`.init.data`） | C 里 `int hello3_data __initdata = 3;`（无 `static` → `GLOBAL`，`__initdata` → `.init.data`），初值字节 `03 00 00 00` |
| `hello_3_exit` | `LOCAL FUNC` 15 B | `7`（`.exit.text`） | C 里 `static void __exit hello_3_exit` |
| `cleanup_module` | `GLOBAL FUNC` 15 B | `7`（`.exit.text`） | `module_exit(hello_3_exit)` 的 alias，与 `hello_3_exit` 同地址同节 |
| `hello3_stop` | `GLOBAL FUNC` 27 B | `3`（`.text`） | Zig `export fn` 未加 `linksection` → 常驻 `.text`（value `0x360`） |
| `hello3_log_info` | `GLOBAL FUNC` 30 B | `9`（`.text.unlikely`） | C 的 `pr_info("%s", msg)` 内联封装；GCC 把冷路径打印放进 `.text.unlikely`（也是常驻内存） |

在客户机反汇编 `c/main.o`（未与其他 `.o` 合并前，最能看清 C 入口本身干了什么）：

```text
Disassembly of section .init.text:

0000000000000000 <init_module>:
   0:	call   5 <init_module+0x5>
			1: R_X86_64_PLT32	__fentry__-0x4
   5:	push   %rbp
   6:	mov    %rsp,%rbp
   9:	call   e <init_module+0xe>
			a: R_X86_64_PLT32	hello3_start-0x4
   e:	pop    %rbp
   f:	jmp    14 <__UNIQUE_ID_description184+0x3>
			10: R_X86_64_PLT32	__x86_return_thunk-0x4

Disassembly of section .exit.text:

0000000000000000 <cleanup_module>:
   0:	push   %rbp
   1:	mov    %rsp,%rbp
   4:	call   9 <cleanup_module+0x9>
			5: R_X86_64_PLT32	hello3_stop-0x4
   9:	pop    %rbp
   a:	jmp    f <cleanup_module+0xf>
			b: R_X86_64_PLT32	__x86_return_thunk-0x4
```

非常干净：`init_module`（`hello_3_init`）自己不直接读 `hello3_data`，只做 `call hello3_start`；`cleanup_module`（`hello_3_exit`）只做 `call hello3_stop`。**跨语言的变量引用只发生在 `.init.text` 的 `hello3_start` → `.init.data` 的 `hello3_data` 这一条路径上**，退出路径干干净净，没有任何指向 init 节的引用。

### 7.5 `tools/check_entry.py` 检查什么？

`build.sh` 第 `[5/6]` 步自动调用它，断言以上全部事实：

1. `init_module`/`hello_3_init` 和 `cleanup_module`/`hello_3_exit` 的 alias 关系（`value` 和节索引 `ndx` 相等）、`GLOBAL`/`LOCAL` 绑定、分别落在非空的 `.init.text` / `.exit.text`。
2. 符号表中存在精确名字为 `hello3_data` 的符号（因为由 C 定义，绝不会有 Zig 的 `__<id>` 后缀），必须是 `OBJECT`、`size == 4`、**`bind == GLOBAL`**（确保去掉了 `static`、外部链接可用）、`ndx` 等于 `.init.data` 的节索引，且 `.ko` 文件里对应偏移处的 4 个字节解出来是小端整数 `3`。
3. `hello3_start` 为 `GLOBAL` 且 `ndx` 等于 `.init.text` 节索引（确保 `linksection(".init.text")` 没丢）。
4. `hello3_stop` 为 `GLOBAL` 且 `ndx` 等于普通 `.text` 节索引（确保留在常驻代码，不被误放进 `.exit.text` 或 `.init.text`）。

通过时的真实输出：

```text
init_module == hello_3_init at value 0x0 in .init.text (ndx 5), hello_3_init bind=LOCAL
cleanup_module == hello_3_exit at value 0x0 in .exit.text (ndx 7), hello_3_exit bind=LOCAL
hello3_data: GLOBAL OBJECT size=4 in .init.data (ndx 25), initial bytes=03000000 (int 3)
hello3_start in .init.text (ndx 5), hello3_stop in .text (ndx 3)
entry/section check: PASS
```

`python3 tools/check_entry.py --self-test` 不依赖 QEMU，内置 5 个构造 ELF 文本的测试（1 个正向通过 + 4 个分别把 `hello3_data` 挪去 `.data`、改成 `LOCAL`、初值改成 `4`、把 `hello3_start` 挪去 `.text` 或把 `hello3_stop` 挪去 `.exit.text` 的反例），实测输出 `check_entry.py self-test: PASS`。注意：`check_entry.py` 里的符号名 `hello_3_init`/`hello3_data`（初值 3）和 `hello3_start`/`hello3_stop` 是本例专属硬编码，复制本目录做新例子时必须同步修改它。

---

## 8. 运行期内存回收实证（客户机 `5.15.0-217-generic` 真实抓取）

### 8.1 加载与卸载、模块名与 `dmesg`（`./run-qemu.sh` 实测输出摘录）

```text
--- module name checks (hyphen vs underscore) ---
hello_3                16384  0
--- modinfo ---
name=hello_3 license=GPL vermagic=5.15.0-217-generic SMP mod_unload modversions 
--- dmesg after insmod (only new lines) ---
[ 1464.715748] Hello, world 3
...
--- lsmod & /sys after rmmod ---
unloaded cleanly (not in lsmod, /sys/module/hello_3 removed)
--- dmesg after rmmod (only new lines) ---
[ 1467.403407] Goodbye, world 3
```

`modinfo` 显示 `name=hello_3`（下划线），`/sys/module/hello_3` 存在而 `/sys/module/hello-3` 不存在；`lsmod` 大小 16384（4 个物理页）、引用计数 0；`dmesg` 新增行以 `Hello, world 3` 和 `Goodbye, world 3` 精确结尾。

### 8.2 运行期证据一：`/proc/kallsyms` 中 init 符号集体消失、常驻符号保留

`sudo insmod ./hello-3.ko` 返回后，抓取 `/proc/kallsyms` 中第 4 列为 `[hello_3]` 的全部行（按地址排序，真实输出）：

```text
ffffffffc08b0000 t Io_Writer_unimplementedSendFile__1466
ffffffffc08b0020 t Io_Writer_failingRebase__1462
ffffffffc08b0040 t Io_Writer_noopFlush__1395
ffffffffc08b0060 t Io_Writer_writeAll__1411
ffffffffc08b0130 t Io_Writer_splatByteAll__1415
ffffffffc08b0210 t Io_Writer_fixedDrain__1467
ffffffffc08b0360 t hello3_stop
ffffffffc08b037b t cleanup_module
ffffffffc08b037b t hello_3_exit
ffffffffc08b038a t hello3_log_info
ffffffffc08b1024 r _note_9
ffffffffc08b103c r _note_8
ffffffffc08b1060 r __anon_1560
ffffffffc08b1068 r __anon_1271
ffffffffc08b1080 r __anon_1136
ffffffffc08b10a0 r __anon_981
ffffffffc08b2080 d __this_module
```

- **消失的 init 符号（4 个）**：`init_module`、`hello_3_init`、`hello3_start`、`hello3_data` 一个都不在列表里。
- **幸存的常驻/退出符号**：`cleanup_module` 与 `hello_3_exit` 地址**完全相同**（`ffffffffc08b037b`），直接印证 `module_exit` 的 alias 机制；`hello3_stop`（`...0360`）和 `hello3_log_info`（`...038a`）也都在。
- **为什么 6 个 `Io_Writer_*` 和 4 个 `__anon_*` 还活着？**
  - 6 个 `Io_Writer_*` 是 `std.mem.printSentinel` 展开后在普通 `.text` 里的 `std.Io.Writer` vtable 函数（对应 `.text` 中偏移 `0x0` 到 `0x360` 之间的区域）。`linksection(".init.text")` 只标了 `hello3_start` 一个函数，没有传染这些辅助函数，而它们在运行期已经不再被调用了，只是静态上属于常驻节 `.text`。
  - `__anon_*`（`r` 只读符号）是 `printSentinel` 用到的格式串片段（如 `"Hello, world "`，共 13 字节）、sentinel 字符串和 vtable 等 `.rodata` 常量；`.rodata` 属于常驻只读数据节，不随 `.init.data` 回收。`__this_module` 是内核给每个模块分配的 `struct module` 本身，当然活到 `rmmod`。
  - 这说明**“回收干净了 init 符号”和“模块里没有任何初始化期用过的机器码残留”是两个不同粒度的事**：入口和 Zig 主函数都回收了；残留的只是未被 `linksection` 覆盖的通用库辅助函数与常量。若要连它们也一并回收，就得上文 6.3 说的 `hello3_log_int` 方案或手动给相关函数加 `linksection`（不推荐为省几百字节这么做）。

### 8.3 运行期证据二：sysfs 节地址、`/proc/vmallocinfo` 与 `initsize` 三重证明物理页被释放

仅看 kallsyms 符号消失还不够，万一有人质疑“只是符号被藏起来了呢”？下面这组证据直接检查**内存页是否还在内核的存活分配表里**。

在同一次加载会话中抓取：

1. **`/sys/module/hello_3/sections/<节名>` 记录的各节虚拟地址**（加载时内核记录的原始位置，节被释放后该文件保留旧值）：

   ```text
   .text          0xffffffffc08b0000
   .init.text     0xffffffffc08b5000
   .exit.text     0xffffffffc08b037b
   .init.data     0xffffffffc08b6000
   .rodata        0xffffffffc08b1060
   .text.unlikely 0xffffffffc08b038a
   .data          0xffffffffc08b2000
   ```

2. **`/proc/vmallocinfo` 中所有 `move_module`（模块加载分配）的存活区间**：用 Python 遍历每一行 `move_module` 的起止地址，检查上面三个地址分别落在哪个区间里（`run-qemu.sh` 自动执行此断言），实测结果：

   ```text
   .init.text  (sysfs recorded): 0xffffffffc08b5000 -> live move_module range: None
   .init.data  (sysfs recorded): 0xffffffffc08b6000 -> live move_module range: None
   .exit.text  (sysfs recorded): 0xffffffffc08b037b -> live move_module range: 0xffffffffc08b0000-0xffffffffc08b5000   20480 move_module+0x23/0x170 pages=4 vmalloc N0=4
   OK: .init.text and .init.data pages have been freed; .exit.text is still in live core memory.
   ```

   怎么读这个结果？
   - 模块加载时内核调用 `move_module` 分配了两块 vmalloc 区域：一块放 **core 布局**（`.text`、`.exit.text`、`.text.unlikely`、`.rodata`、`.data` 等），一块紧跟其后放 **init 布局**（`.init.text`、`.init.data` 等）。
   - 加载完成后，**init 布局的那块 vmalloc 分配已经从 `/proc/vmallocinfo` 的存活列表中彻底消失了**！活着的只剩 `0xffffffffc08b0000-0xffffffffc08b5000` 这一块 core 区域。
   - `.exit.text` 的地址 `0xffffffffc08b037b` 落在这个存活区间内（而且小于右端点 `0xffffffffc08b5000`），所以它安全存活；`.init.text`（`0xffffffffc08b5000`）和 `.init.data`（`0xffffffffc08b6000`）都在它的**右端点之外**，即位于已释放的那块 init 区域里——那片虚拟地址范围现在没有任何存活的模块分配，物理页已被内核回收！

   > **细节解疑：为什么区间跨度是 `20480` 字节，`pages` 却只有 `4`？**
   > `0xffffffffc08b5000 - 0xffffffffc08b0000 = 0x5000 = 20480` 字节，看起来像是 5 个 4 KiB 页，但 `pages=4` 且 `lsmod`/`coresize` 显示 `16384`（4 × 4096 = 16384）。差出来的那 4096 字节是 **vmalloc 区域末尾的 guard page（保护页，无物理页映射，用来防止越界读写踩到隔壁分配）**。vmallocinfo 区间端点跨度包含 guard page，而 `pages=4` 只数真实映射的物理页。这个数字关系完全自洽，反而进一步证明我们没有把 guard page 误算成可用内存。

3. **`/sys/module/hello_3/` 顶层计数属性**（同次加载实测）：

   ```text
   coresize: 16384
   initsize: 0
   initstate: live
   refcnt: 0
   ```

   **`initsize: 0`** 是内核模块结构里记录的 init 布局大小：加载完成后内核释放了 init 布局并把该大小清零。而 `coresize: 16384` 是常驻 core 布局的物理字节数，一直保留到卸载。

### 8.4 把常驻代码的运行时地址串成一条线（字节级精确）

利用 8.2 的 kallsyms 和 8.3 的 sysfs 地址，可以把常驻代码段严丝合缝地拼起来：

```text
0xffffffffc08b0000  ┬─ .text 起点（core vmalloc 存活区间起点）
                    │   ... 前面是 6 个常驻 Io_Writer_* 函数 ...
0xffffffffc08b0360  ├─ hello3_stop（.text 内偏移 0x360，大小 27 = 0x1b 字节）
0xffffffffc08b037b  ├─ hello_3_exit == cleanup_module == .exit.text 起点
                    │   （0xc08b0000 + 0x37b = 0xc08b037b，正好是 .text 大小 0x37b 的终点！严丝合缝）
0xffffffffc08b038a  ├─ hello3_log_info（.text.unlikely 起点，大小 30 = 0x1e 字节）
                    │   （0xc08b037b + 0xf = 0xc08b038a，正好是 .exit.text 终点，再次严丝合缝！）
                    │   ... .rodata（0xc08b1060）、.data（0xc08b2000，__this_module 在 0xc08b2080）...
0xffffffffc08b5000  ┴─ core 存活 vmalloc 区间右端点（含 guard page；core 物理页到此为止）
0xffffffffc08b5000  ┄╌ 以下是【已被释放】的 init 区域（曾经住着 .init.text 和 .init.data）╌╌╌╌
0xffffffffc08b5000  ┄  .init.text 曾经的位置（sysfs 记录值）
0xffffffffc08b6000  ┄  .init.data 曾经的位置（sysfs 记录值，4 字节初值 3 就在这里）
```

这段纯地址算术直接证明了：**`.exit.text` 没有在内核里消失，它和 `.text`、`.text.unlikely` 紧挨着住在同一块常驻 core 内存里，一直活到 `rmmod` 被调用；而 `.init.text` 和 `.init.data` 住过的整块内存区域已经被归还。**

### 8.5 三连对照实测：`hello-1-zig` vs `hello-2-zig` vs `hello-3-zig`

在同一次会话里依次 `insmod` 三个已编好的 `.ko`（`hello1.ko`、`hello-2.ko`、`hello-3.ko`），在 `insmod` 刚返回、`rmmod` 之前抓 sysfs 节属性与 kallsyms（实测，非推测）：

| 模块（sysfs 目录） | sysfs 里存在的节（实测） | 仍在 kallsyms 里的关键符号（实测） | 已从 kallsyms 消失的 init 符号（实测） |
| --- | --- | --- | --- |
| `hello1`（`hello-1-zig`） | 只有 `.text`；无 `.init.text`、`.exit.text`、`.init.data` | **`init_module`**、`cleanup_module` | 无（`init_module` 在普通 `.text`，**不回收**） |
| `hello_2`（`hello-2-zig`） | `.text`、`.init.text`、`.exit.text`；无 `.init.data` | `cleanup_module`、**`hello2_start`**（Zig 函数体还在常驻 `.text`） | `init_module`/`hello_2_init`（只有 C 的 `__init` 入口被回收） |
| **`hello_3`（`hello-3-zig`）** | `.text`、`.init.text`、`.exit.text`、**`.init.data`**（前三个地址见上表） | `cleanup_module`、`hello_3_exit`、`hello3_stop`、`hello3_log_info` | **`init_module`、`hello_3_init`、`hello3_start`、`hello3_data` 全部消失** |

三连演进一目了然：
- `hello-1`：老式写法不用 `__init`，init 函数永久常驻到卸载。
- `hello-2`：C 壳加了 `__init` 被回收了，但真正干活的 Zig 函数 `hello2_start` 还在 `.text` 里常驻。
- `hello-3`：引入 `__initdata` 变量，并且让读它的 Zig 函数 `hello3_start` 也进 `.init.text`——C 入口、Zig 初始化代码、初始化数据三者作为一个整体被回收干净。

### 8.6 对照 lkmpg 原文表述：哪里要补充说明

`lkmpg.tex` 第 666–680 行（`\label{sec:init_n_exit}`）的英文原文（逐字摘录 LaTeX 源码，`\cpp|...|` 是书中排版 C 标识符的宏）：

```latex
\subsection{The \_\_init and \_\_exit Macros}
\label{sec:init_n_exit}
The \cpp|__init| macro causes the init function to be discarded and its memory freed once the init function finishes for built-in drivers.
For loadable modules, \cpp|__init| still places the function into an init-only section, \cpp|do_free_init| may still be observable during module loading even without \cpp|__init|.
If you think about when the init function is invoked, this makes perfect sense.

There is also an \cpp|__initdata| which works similarly to \cpp|__init| but for init variables rather than functions.

The \cpp|__exit| macro causes the omission of the function when the module is built into the kernel, and like \cpp|__init|, has no effect for loadable modules.
Again, if you consider when the cleanup function runs, this makes complete sense; built-in drivers do not need a cleanup function, while loadable modules do.

These macros are defined in \src{include/linux/init.h} and serve to free up kernel memory.
When you boot your kernel and see something like Freeing unused kernel memory: 236k freed, this is precisely what the kernel is freeing.
```

结合头文件注释（`include/linux/init.h:48-49` 的 `although not all archs will actually discard it in modules`）与本机（x86-64、`5.15.0-217-generic`、`=m` 模块）实测，准确理解如下：

1. **内建（built-in，`=y`）与可加载（loadable，`=m`）都要分开看，但本机上可加载模块确实被回收了**：原文说 `__init` 会把函数放进 init-only 节，对可加载模块 `do_free_init` “may still be observable”（之所以用 `may`，是因为不同架构/版本行为有差异）。而在本机这个具体内核上，可加载模块的 `.init.text` 和 `.init.data` **确实在 `insmod` 返回前就被释放**（kallsyms 消失、`vmallocinfo` 存活区间消失、`initsize` 归 `0` 三重实证）。开机日志里的 `Freeing unused kernel memory: ...k freed` 释放的也是同类的内核 init 内存，只是那是内建部分在启动末尾一次性释放的。
2. **`__exit` 原文说的 “has no effect for loadable modules” 要结合后半句理解**：它紧接着解释 `built-in drivers do not need a cleanup function, while loadable modules do`——内建驱动不可卸载，所以退出代码可以直接 `omission`（省略丢弃）；可加载模块需要卸载函数，所以不能把它丢掉。这里的 “no effect” 指“不会因为标了 `__exit` 就把可加载模块的退出函数删掉”，**不是**说连放进 `.exit.text` 节的效果都没有：宏明明展开了 `__section(".exit.text")`，我们也在 ELF 节头、`readelf` 符号和运行时 `0xffffffffc08b037b` 地址上亲眼看到它独立成节并一直保留到 `rmmod`。
3. **`__exitused` 的差异也印证了这一点**：非 `MODULE`（内建）时 `__exitused` 是 `__used`，防止编译器把看似无人直接调用的内建退出函数当死代码删掉（留着由链接脚本处理）；`MODULE` 时 `__exitused` 为空，因为可加载模块的退出函数由模块框架通过符号解析找到并保留。

---

## 9. 构建链路、门禁与踩坑汇总

### 9.1 构建链路六步（`./build.sh [--vm]`）

`build.sh` 按顺序执行（`--vm` 模式在宿主机跑 Zig，通过 SSH 把源码同步到客户机 `$GUEST_DIR` 跑 Kbuild，再把 `.ko` 拉回 `build/`）：

1. **Staging**：清空并重建 `build/module/`，拷入 `Makefile`、`compiler`、`Kbuild`、`c/`、`zig-kernel/`、`zig.c`。
2. **Zig 版本检查**：拒绝任何非 `0.17.1` 的 Zig（`zig-kernel/zig.h` 必须与生成 `host.c` 的 Zig 严格同版本；PATH 上的 `zig` 不是 0.17.1 时自动回退 `$HOME/.zvm/0.17.1/zig`，也可显式 `ZIG=...` 指定）。
3. **`zig build-obj -ofmt=c`**：按 `zig-as-c` 里的参数生成 `build/module/host.c`。`zig-as-c` 关键参数为：
   - `-target x86_64-linux-none`（freestanding，不依赖 libc/OS）
   - `-mcpu=x86_64-sse-sse2-mmx-x87`（**注意 `-` 在 `-mcpu` 特性串里是“禁用”**：禁用 SSE/SSE2/MMX/x87，内核普通代码禁止用 FPU/SIMD 寄存器）
   - `-mno-red-zone`（内核中断不会替你保护 128 字节 red zone，必须关掉）
   - `-fno-stack-check`、`-O ReleaseSmall`
4. **`tools/check_externs.py`**：比对 `host.c` 的函数声明和 `c/hello3.h`（按前缀 `hello3_`），确认返回类型、参数个数与宽度完全一致。
5. **Kbuild 与 MODPOST 硬闸门**：`Makefile` 调 `./compiler` 检测内核构建所用的编译器（本客户机为 gcc `11.4.0`，主版本一致；内核日志里的 `compiler differs ... 11.4.0-1ubuntu1~22.04.3 vs 22.04.5` 只是同主版本小修订号差异提示，不影响 ABI）。编译后检查 `kbuild.log` 中若有 `section mismatch`（不区分大小写）立即报错退出 1。
6. **栈帧 / SIMD / 入口节检查**：
   - `objdump -d` 后用 `tools/check_frames.py` 检查所有函数栈帧 ≤ `CONFIG_FRAME_WARN`（1024 字节）。
   - 扫描反汇编不得出现 `xmm*`/`ymm*`/`zmm*` 向量寄存器指令（实测 `0 vector instructions`）。
   - 调用 `tools/check_entry.py` 做 7.5 节的全部 ELF 断言。

`Kbuild` 里有一条只对 `zig.o` 生效的编译选项，改动时别误删：

```makefile
CFLAGS_zig.o := -I$(src)/zig-kernel
CFLAGS_zig.o += $(foreach quiet,unused-variable unused-but-set-variable unused-const-variable unused-function \
		declaration-after-statement \
		builtin-declaration-mismatch incompatible-library-redeclaration undef,\
	$(call cc-disable-warning,$(quiet)))
```

因为 `host.c` 是 Zig 自动生成的 C（用了 `zig.h` 自带的 `memcpy`/`memset` 声明、C99 混合声明、以及 `printSentinel` 拉进来的未用 `Io_Writer_*` 辅助函数），不对这些警告静音会刷出大量噪音；但**它只加给 `zig.o`**，手写 C（`c/main.o`、`c/kernel_ops.o`）仍然全量接受内核的严格警告检查。`Kbuild` 第一行 `obj-m := hello-3.o` 和 `hello-3-y := c/main.o c/kernel_ops.o zig.o` 决定了产物名是 `hello-3.ko`（带连字符）。

### 9.2 本例踩坑清单（全部实测踩过或验证过）

1. **跨单元 `extern var` 引用 C 变量，C 那边绝不能留 `static`**：否则 MODPOST 报 `"hello3_data" ... undefined!`（NEG-2 实测，`build.sh` 退出码 2）。
2. **`extern var` 不要写成 `export var`**：`export var` 是在 Zig 里定义新变量，不是引用外部变量。
3. **`linksection(".init.text")` 在 `extern var` 方案下不能省**：因为 `hello3_start` 真的读了 `.init.data`；去掉它立刻触发 MODPOST section mismatch（NEG-1），且函数自身不被回收。同时记住 `linksection` **不会自动加到被调函数和字符串常量上**（`Io_Writer_*` 因此留在 `.text`）。
4. **别信裸 `make` 的退出码判断 section mismatch**：本机 `CONFIG_SECTION_MISMATCH_WARN_ONLY=y`，mismatch 时 `make` 仍返回 0 并产出 `.ko`，必须靠 `build.sh` 的 `grep` 硬闸门 + `check_entry.py`。
5. **MODPOST 只管“非法跨节引用”，不管“漏标 `__initdata`”**：把 `hello3_data` 的 `__initdata` 去掉后 MODPOST 一声不吭（NEG-4），是 `check_entry.py` 的节归属断言和运行期 kallsyms 检查抓住了它。
6. **`__initdata` 绝对不能在 exit/常驻路径读**：`.exit.text` 读 `hello3_data` 同样过不了 MODPOST 和 `build.sh`；若强行绕过门禁加载再 `rmmod`，会真实触发 `PTE 0` 页错误 oops、模块卡成 `refcnt=-1` 僵尸（见 5 节附记）。这就是原例 `hello_3_exit` 只打印固定字符串 `"Goodbye, world 3\n"` 的原因。
7. **Zig 0.17.1 标准库 API 变动**：NUL 结尾格式化用 `std.mem.printSentinel`（末尾传 `0` 补 `\0`），不要用已弃用的 `std.fmt.bufPrintSentinel` 或已移除的 `bufPrintZ`；`@cImport` 在 0.17.1 已移除，内核头一律走 C 薄封装，不在 Zig 里翻译（C→Zig 翻译工具统一叫 `zig translate-c`）。
8. **检查器硬编码与目录定位**：`build.sh` 里的 `MODULE="hello-3"`、`MOD_PREFIX="hello3_"`、`MOD_HEADER="c/hello3.h"`，以及 `run-qemu.sh` 里的 `MOD_KNAME="hello_3"`、期望字符串、`GUEST_DIR` 都是本例专属；`build.sh`/`run-qemu.sh` 默认从当前目录向上找 `start-vm.sh` 定位仓库根 `LKM_DEMO_ROOT`（放在仓库 `lkmpg/` 下可自动找到；若复制到仓库外的 `/tmp` 单独跑 `build.sh --vm`，需显式 `export LKM_DEMO_ROOT=/home/reborn/qemu-lkm-demo` 或用 `GUEST_DIR` 配合它，否则它会提示 `missing .../run/ssh_config`）。

---

## 10. 如何构建与运行 + 本环境实测结果汇总

### 10.1 一键运行（宿主机 WSL2 执行，无需宿主 sudo）

前置条件：宿主机有 Zig `0.17.1`（PATH 或 `~/.zvm/0.17.1/zig`）；仓库根 `/home/reborn/qemu-lkm-demo` 下有 QEMU 基础设施（`start-vm.sh`、`run/ssh_config` 等，脚本会自动调用 `start-vm.sh` 拉起 VM）。**宿主机本身是 WSL2（`6.6.87.2-microsoft-standard-WSL2`），没有 `/lib/modules/$(uname -r)/build` 内核构建目录且 `sudo` 需要密码，所以不要直接跑不带 `--vm` 的裸 `./build.sh`（默认 local 模式会在宿主失败）。**

```bash
cd /home/reborn/qemu-lkm-demo/lkmpg/hello-3-zig

# 三个检查器的自测（纯宿主机 Python，不依赖 QEMU，秒过）
python3 tools/check_externs.py --self-test   # 输出: check_externs.py self-test: PASS
python3 tools/check_frames.py --self-test    # 输出: check_frames.py self-test: PASS
python3 tools/check_entry.py --self-test     # 输出: check_entry.py self-test: PASS

# 一键端到端验收（自动起 VM/查环境 → 构建 → insmod/dmesg/kallsyms/vmallocinfo 断言 → rmmod，失败自动 trap 清理）
./run-qemu.sh

# 只想构建不加载（宿主机生成 host.c，客户机 Kbuild 编译并拉回 build/hello-3.ko）
./build.sh --vm
```

### 10.2 本环境最终实测汇总（最终代码完整重跑 `./run-qemu.sh`）

- `./run-qemu.sh` **退出码 `0`**，末尾打印 `ALL CHECKS PASSED: Zig hello-3 (hello-3.ko -> hello_3) loaded, printed formatted __initdata, reclaimed init code+data, and unloaded cleanly.`
- 构建产物：`build/hello-3.ko`（`ELF 64-bit LSB relocatable, x86-64`，`BuildID[sha1]=25a0ed4a705306004a44dcf184cdb8db730a1b5a`），内核版本匹配 `5.15.0-217-generic`。
- 编译期门禁全绿：`check_externs` 3 函数匹配；MODPOST section-mismatch **0 warnings**（硬闸门通过）；最大栈帧 **`hello3_start` 208 字节**（上限 1024）；FPU/SIMD 向量指令 **0**；`check_entry.py` **PASS**（`hello3_data` 为 `GLOBAL OBJECT size=4` 在 `.init.data` ndx 25，初值字节 `03000000`；`hello3_start` 在 `.init.text` ndx 5；`hello3_stop` 在 `.text` ndx 3）。
- 运行期全绿：
  - `lsmod` 显示 `hello_3`（下划线），`modinfo` 的 `license=GPL`，`dmesg` 打印 `Hello, world 3`；
  - kallsyms 中 `init_module`、`hello_3_init`、`hello3_start`、`hello3_data` **全部消失**，`cleanup_module`/`hello_3_exit`（同地址）/`hello3_stop`/`hello3_log_info` 全部保留；
  - `.init.text`（`0xffffffffc08b5000`）和 `.init.data`（`0xffffffffc08b6000`）的 sysfs 记录地址均落在所有存活 `move_module` vmalloc 区间之外，`.exit.text`（`0xffffffffc08b037b`）在存活区间 `0xffffffffc08b0000-0xffffffffc08b5000` 之内；`coresize=16384`、`initsize=0`；
  - `rmmod hello_3` 后 `lsmod` 与 `/sys/module/hello_3` 均无残留，`dmesg` 新增行打印 `Goodbye, world 3`，客户机处于干净状态。

---

## 11. 下一步：hello-4（模块许可证与文档元数据）

`hello-4` 进入书的下一小节 *Licensing and Module Documentation*（`lkmpg.tex:682` 起，`\label{sec:modlicense}`）。原例 `examples/hello-4.c`（已核对原文）内容很聚焦：

- 三个模块元数据宏放在文件靠前位置：
  - `MODULE_LICENSE("GPL");`
  - `MODULE_AUTHOR("LKMPG");`
  - `MODULE_DESCRIPTION("A sample driver");`
- 入口/出口函数使用另一组自定义名字并带 `__init`/`__exit`：`static int __init init_hello_4(void)` 与 `static void __exit cleanup_hello_4(void)`，分别打印 `"Hello, world 4\n"` 和 `"Goodbye, world 4\n"`（有逗号、无句号）。
- `module_init(init_hello_4); module_exit(cleanup_hello_4);` 注册。

核心知识点是这些宏如何把字符串写进 ELF 的 **`.modinfo`** 节、`modinfo` 工具如何解析出 `license:` / `author:` / `description:`，以及不同许可证字符串（`"GPL"`、`"GPL v2"`、`"Proprietary"` 等）如何影响内核污染标志（taint，`insmod` 时 dmesg 里的提示，本例加载时也能看到 `/sys/module/hello_3/taint` 为 `OE`——`O` 表示树外模块 out-of-tree，`E` 表示 unsigned module，而非专有许可证的 `P`）和 GPL-only 符号的访问权限。复现时可以用 `readelf -p .modinfo` 直接查看 `.ko` 里的字符串表，并在 `run-qemu.sh` 里断言 `modinfo -F author` / `description` 的输出。
