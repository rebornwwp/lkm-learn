# hello-2（Zig 实现）—— `module_init()` / `module_exit()` 宏与自定义入口函数名

对应 lkmpg 原例：[`examples/hello-2.c`](../../../lkmpg/examples/hello-2.c)｜书章节：Getting Started → Hello and Goodbye（<https://sysprog21.github.io/lkmpg/>）

本目录（`qemu-lkm-demo/lkmpg/hello-2-zig/`）用 **Zig 0.17.1** 复现 hello-2，沿用同仓库 `zig-lkm` 验证过的 **Zig → C → Kbuild** 链路。
约定：**一个例子一个目录**（均放在 `qemu-lkm-demo/lkmpg/` 下，各自独立自包含）。
lkmpg 上游克隆（参考书 + 纯 C 原例）单独留在 `/home/reborn/lkmpg`，不并入本仓库。

---

## 1. hello-2 教什么（与 hello-1 的区别）

hello-1 用固定函数名 `init_module()` / `cleanup_module()`；hello-2 演示**现代推荐写法**：用 `module_init()` / `module_exit()` 宏把**任意名字的函数**注册为入口和出口。

本仓库的两个 Zig 目录正好一比一对应这两种写法，形成直接对照：
- [`../hello-1-zig`](../hello-1-zig/README.md)：还原原例固定名写法，**由 Zig 直接 `export fn init_module` / `cleanup_module`**（不用 `module_init` 宏、无 `__init`/`__exit`、无 C 入口包装，入口常驻 `.text`）。
- 本目录 `../hello-2-zig`：C 里写 `static __init hello_2_init` / `static __exit hello_2_exit` + `module_init`/`module_exit` 宏（生成 `init_module` 别名、经 `__copy` 进入 `.init.text`/`.exit.text`），函数体再调 Zig 的 `hello2_start`/`hello2_stop`。

先给一张逐项对照表（全部基于代码与本目录实测）：

| 对比项 | hello-1（`examples/hello-1.c`） | hello-2（`examples/hello-2.c`） |
| --- | --- | --- |
| 入口/出口函数名 | 固定 `init_module` / `cleanup_module` | 任意自定义名，本例 `hello_2_init` / `hello_2_exit` |
| 指定入口的方式 | 函数名本身被内核按符号名查找 | `module_init(hello_2_init)` / `module_exit(hello_2_exit)` 宏 |
| 函数链接属性 | 非 `static`（全局外部链接） | `static`（本编译单元内部链接） |
| 代码节标记 | 无 | `__init` / `__exit`（定义在 `<linux/init.h>`） |
| 头文件 | `<linux/module.h>`、`<linux/printk.h>` | 多一个 `<linux/init.h>`（`__init`/`__exit` 宏） |
| 宏与函数定义的先后顺序 | 无此宏 | **`module_init`/`module_exit` 必须写在函数定义之后**（lkmpg 明确强调，本文第 3.3 节有实测报错） |
| 模块文件名 → 内核模块名 | `hello-1.ko` → `hello_1` | `hello-2.ko` → `hello_2`（`-` 变 `_`，本文第 5.1 节实测） |
| 打印文本 | `Hello world 1.\n` / `Goodbye world 1.\n` | `Hello, world 2\n` / `Goodbye, world 2\n`（**有逗号、无句号**，本复现原样保留） |
| 许可证 | `MODULE_LICENSE("GPL")` | `MODULE_LICENSE("GPL")` |

> **和 hello-3 的边界**：`__init`/`__exit` 在 hello-2.c 的代码里已经出现，但 lkmpg 把它们单独放在下一节 “The `__init` and `__exit` Macros”（配 `hello-3.c`，重点加入 `__initdata` 变量标记）。本 README 把 hello-2 代码里用到的 `__init`/`__exit` 讲透（含 ELF 节和运行时内存实测），`__initdata` 留到 hello-3 深入。

关于 6.15+ 内核的一个背景注释：6.15 起在开启 IBT 的 x86 上，老式固定名 `init_module`/`cleanup_module` 写法已被弃用，官方推荐的正是 hello-2 这种 `module_init`/`module_exit` 宏写法（我们的 QEMU 客户机当前是 `5.15.0-217-generic`，两种写法都能用，但学宏写法面向未来）。

---

## 2. 原始 C 版 vs Zig 版：`c/main.c` 与 `hello-2.c` 只差 2 行函数体

### 2.1 原始 C 版（`examples/hello-2.c` 主体）

```c
#include <linux/init.h> /* Needed for the macros */
#include <linux/module.h> /* Needed by all modules */
#include <linux/printk.h> /* Needed for pr_info() */

static int __init hello_2_init(void)
{
    pr_info("Hello, world 2\n");
    return 0;
}

static void __exit hello_2_exit(void)
{
    pr_info("Goodbye, world 2\n");
}

module_init(hello_2_init);
module_exit(hello_2_exit);

MODULE_LICENSE("GPL");
```

### 2.2 Zig 版的 C 入口胶水（`c/main.c` 主体）

```c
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
```

结构上的唯一区别就是两个函数体：

```diff
 static int __init hello_2_init(void)
 {
-    pr_info("Hello, world 2\n");
-    return 0;
+    return hello2_start();   // 调 Zig 导出的业务函数（返回 0）
 }

 static void __exit hello_2_exit(void)
 {
-    pr_info("Goodbye, world 2\n");
+    hello2_stop();           // 调 Zig 导出的清理函数
 }
```

函数名 `hello_2_init`/`hello_2_exit`、`static`、`__init`/`__exit`、`module_init`/`module_exit` 的位置全部与原例保持一致，方便逐项对照学习。

### 2.3 为什么入口胶水仍必须留在 C

1. **`module_init` 的 `alias` + `__copy` 约束**（见 [`../hello-1-zig/README.md`](../hello-1-zig/README.md) 第 6 节坑 1 的实测报错）：`module_init` 展开后含 `__attribute__((alias("hello_2_init")))` 和 `__attribute__((__copy__(hello_2_init)))`，要求目标函数**在同一个 C 编译单元里定义/声明**，不能直接指向 Zig 编译单元里的符号。（对照：`hello-1-zig` 因为不用 `module_init` 宏，而是直接导出 `init_module` 符号本身，靠普通跨 `.o` 链接解析，所以不需要 C 包装。）
2. **`static` 与 `__init`/`__exit` 是内核 C 属性**：写在 C 的薄入口上，入口函数名、`static` 链接属性、`.init.text`/`.exit.text` 节归属都能用 gcc 原生机制表达，并且可以用 `readelf`/`nm` 直接验证。
3. **内核宏留在 C**：`pr_info`、`module_init`、`module_exit`、`MODULE_LICENSE` 都是内核宏（部分含 GCC 语句表达式/属性），Zig 不解析内核头，统一通过 C 薄封装触达。

### 2.4 Zig 侧代码与跨边界命名规则

`zig/kernel.zig`（Zig 看到的内核视图，只声明平坦 C ABI 函数）：

```zig
extern fn hello2_log_info(msg: [*:0]const u8) void;

pub const log = struct {
    pub const info = hello2_log_info;
};
```

`zig/host.zig`（业务逻辑）：

```zig
const std = @import("std");
const kernel = @import("kernel.zig");

pub const panic = std.debug.no_panic;

export fn hello2_start() callconv(.c) c_int {
    kernel.log.info("Hello, world 2\n");
    return 0;
}

export fn hello2_stop() callconv(.c) void {
    kernel.log.info("Goodbye, world 2\n");
}
```

**三套名字不要混淆（hello-2 最容易混的地方）：**

| 名字 | 值 | 用在哪里 |
| --- | --- | --- |
| `.ko` 文件/模块目标名 | `hello-2`（`hello-2.ko`） | `Kbuild` 的 `obj-m := hello-2.o`、文件名、磁盘上的模块名 |
| 内核内部模块名（`KBUILD_MODNAME`） | `hello_2` | `lsmod`、`/sys/module/hello_2`、`modinfo -F name`、内核 `struct module.name` |
| 跨 C↔Zig 函数符号前缀 | `hello2_` | C 标识符**不能含 `-`**，所以 `hello2_start`/`hello2_stop`/`hello2_log_info` 用下划线/去连字符前缀，`check_externs.py` 也用它校验 |

### 2.5 数据流与 `pr_info("%s", msg)` 的讲究

```text
insmod ./hello-2.ko
  → 内核读 __this_module.init（= init_module ≡ hello_2_init，位于 .init.text）
  → C hello_2_init() ──调用──> Zig hello2_start()（位于 .text）
                                 └─> C hello2_log_info(msg)（c/kernel_ops.c）
                                      └─> pr_info("%s", msg) → 内核日志环 → dmesg 显示 "Hello, world 2"

rmmod hello_2（或 rmmod hello-2）
  → 内核读 __this_module.exit（= cleanup_module ≡ hello_2_exit，位于 .exit.text）
  → C hello_2_exit() ──调用──> Zig hello2_stop()
                                 └─> C hello2_log_info(msg) → pr_info("%s", msg) → "Goodbye, world 2"
```

`c/kernel_ops.c` 里用 `pr_info("%s", msg)` 而不是 `pr_info(msg)` 有两个原因：
- **输出与原例逐字节一致**：`pr_info` 默认不自动加模块名前缀，所以 dmesg 里看到的就是干净的 `Hello, world 2`，与纯 C `hello-2.c` 完全一样。
- **安全习惯**：如果哪天字符串里含 `%`（例如 `%s`/`%p`），`pr_info(msg)` 会把它们当格式符解析（格式化字符串风险），而 `pr_info("%s", msg)` 永远把 `msg` 当纯字符串输出。

---

## 3. 深入机制一：`module_init`/`module_exit` 宏到底展开成什么

以下宏内容直接摘自客户机 `/usr/src/linux-headers-5.15.0-217-generic/include/linux/module.h`（第 78–145 行）。

### 3.1 关键分叉：`MODULE` 宏决定走哪条路

Kbuild 编译 `obj-m`（可加载模块）时会在 gcc 命令行传入 **`-DMODULE`**；编译 `obj-y`（直接编进 vmlinux 的内建驱动）时**不传** `-DMODULE`。因此同一句 `module_init(x)` 有两种完全不同的命运：

**A. 作为可加载模块编译（定义了 `MODULE`，我们的情况）：**

```c
#define module_init(initfn)                                     \
    static inline initcall_t __maybe_unused __inittest(void)     \
    { return initfn; }                                          \
    int init_module(void) __copy(initfn)                         \
        __attribute__((alias(#initfn)));                        \
    __CFI_ADDRESSABLE(init_module, __initdata);

#define module_exit(exitfn)                                     \
    static inline exitcall_t __maybe_unused __exittest(void)    \
    { return exitfn; }                                          \
    void cleanup_module(void) __copy(exitfn)                     \
        __attribute__((alias(#exitfn)));                        \
    __CFI_ADDRESSABLE(cleanup_module, __exitdata);
```

逐部分拆解 `module_init(hello_2_init)`：
- `int init_module(void) ... __attribute__((alias("hello_2_init")))`
  定义一个**全局入口符号 `init_module`**，它是 `hello_2_init` 的**别名（alias）**——不占两份代码，两个名字指向同一个地址。内核加载器只认 `init_module` 这个固定名字。
- `__inittest`（`{ return initfn; }`）
  一个 `static inline` 类型检查桩：`initcall_t` 是 `int (*)(void)`，如果给 `module_init` 传一个参数列表不对或返回类型不对的函数，gcc 在这里报类型不匹配。**副作用就是 `initfn` 必须先声明/定义**，否则编译报“未声明”（见 3.3）。
- `__copy(initfn)` → `__attribute__((__copy__(hello_2_init)))`（定义于 `<linux/compiler_attributes.h>`）
  把目标函数的 GCC 属性**复制**到 `init_module` 上。最妙的效果：因为 `hello_2_init` 标了 `__init`（`.init.text`），`init_module` 自动**继承 `.init.text` 节归属**，不需要你再写一遍 `__init`！
- `module_exit(hello_2_exit)` 同理：造出 `cleanup_module` 别名，并通过 `__copy` 继承 `__exit` 的 `.exit.text` 节。

**B. 作为内建驱动编译进内核（未定义 `MODULE`，对应 `obj-y`）：**

```c
#define module_init(x)  __initcall(x);
#define module_exit(x)  __exitcall(x);
```
结合 `<linux/init.h>` 中的定义继续展开：
- `__initcall(fn)` → `device_initcall(fn)` → `__define_initcall(fn, 6)` → 把函数指针 `fn` 放进链接器特殊节 **`.initcall6.init`**！内核启动时 `do_initcalls()` 遍历这个节里的函数指针数组依次调用，**根本不产生 `init_module` 符号**。
- `__exitcall(fn)` → `static exitcall_t __exitcall_##fn __exit_call = fn`，而 `__exit_call` 是 `__used __section(".exitcall.exit")`——内建驱动正常永不卸载，退出函数指针被收进 `.exitcall.exit` 节（不会作为模块卸载入口被调用；内建驱动的 `.exit.text` 在链接/启动后也会被丢弃，见第 4 节）。

**一句话理解**：`module_init` 是一个“写一次代码，既能编成 `.ko` 用 `insmod` 加载，也能编进内核随开机启动”的抽象宏；它的行为由编译方式（`obj-m` 还是 `obj-y`）决定。

### 3.2 实证：Kbuild 真的传了 `-DMODULE` 和 `-DKBUILD_MODNAME`

客户机 Kbuild 留下的编译记录文件 `c/.main.o.cmd`（点开头的隐藏文件）第一行 gcc 参数里实测有：

```text
-D__KERNEL__
-DMODULE
-DKBUILD_BASENAME='"main"'
-DKBUILD_MODNAME='"hello_2"'
-D__KBUILD_MODNAME=kmod_hello_2
```

这 3 行把前面好几个知识点一次性坐实了：
- `-DMODULE`：证明 `module_init` 走的是 3.1-A 的 `alias` 分支。
- `-DKBUILD_MODNAME='"hello_2"'`：证明 `hello-2` 里的 `-` 是 **Kbuild 在生成预处理宏时**就换成了 `_`，后面会一路传给 `__this_module.name` 和 `modinfo`（见 5.1）。
- `-DKBUILD_BASENAME='"main"'`：再次印证“源文件名不特殊”——Kbuild 只是把源文件名变成字符串宏 `KBUILD_BASENAME`，跟程序入口毫无关系（本例放 C 入口的文件恰好叫 `main.c` 也只是清单里的一个普通名字；`hello-1-zig` 甚至根本不设 `main.c`，元数据文件直接叫 `module_info.c`）。

### 3.3 为什么 lkmpg 强调“必须先定义函数，再调宏”（实测报错）

lkmpg 原文：“The only requirement is that your init and cleanup functions must be defined before calling those macros, otherwise you will get compilation errors.”

我们在客户机 `/tmp` 临时文件里把顺序故意颠倒实测（测完即删）：

```c
#include <linux/init.h>
#include <linux/module.h>
module_init(hello_2_init);
static int __init hello_2_init(void) { return 0; }
MODULE_LICENSE("GPL");
```

gcc 真实报错（节选核心行）：

```text
bad_order.c: In function ‘__inittest’:
bad_order.c:3:13: error: ‘hello_2_init’ undeclared (first use in this function)
    3 | module_init(hello_2_init);
      |             ^~~~~~~~~~~~
module.h:132:18: note: in definition of macro ‘module_init’  ({ return initfn; })
...
bad_order.c: At top level:
bad_order.c:3:13: error: ‘hello_2_init’ undeclared here (not in a function)
compiler_attributes.h:104:65: note: in definition of macro ‘__copy’
```

报错位置正好命中 3.1 拆出的两处：**`__inittest` 里的 `return initfn`** 和 **`__copy(initfn)`**。写“先声明原型再写宏”虽然有时也能过编译，但最规范的做法就是 lkmpg 演示的：**函数定义在前，`module_init`/`module_exit` 在后**。

---

## 4. 深入机制二：`static`、`__init`、`__exit` 与 ELF 节（编译期 + 运行期实测）

### 4.1 `static`：函数是私有的，但入口别名是公开的

`c/main.c` 里 `hello_2_init`/`hello_2_exit` 声明为 `static`，意思是不把这两个名字暴露给模块外或其他编译单元链接。

构建产物 `build/hello-2.ko` 的 `nm` 实测（注意字母大小写！`nm` 中大写 `T` = 全局符号，小写 `t` = 局部 `static` 符号）：

```text
0000000000000000 D __this_module
0000000000000000 T cleanup_module      ← 大写 T：全局入口符号（内核要找它）
0000000000000000 t hello_2_exit        ← 小写 t：static 局部函数（同一地址 = 别名！）
0000000000000000 T init_module         ← 大写 T：全局入口符号
0000000000000000 t hello_2_init        ← 小写 t：static 局部函数（同一地址 = 别名！）
0000000000000000 T hello2_start        ← Zig 导出的函数（跨编译单元被 main.c 调用，必须全局）
0000000000000000 T hello2_stop
0000000000000000 T hello2_log_info     ← C 日志封装（被 zig.o 调用，跨 .o 文件，必须全局）
```

结论：**`static` 完全不妨碍 `module_init` 工作**。因为 `init_module` 和 `hello_2_init` 在同一个 C 编译单元 `c/main.c` 里，编译器看得到这个 `static` 函数，把全局别名 `init_module` 指向它即可。内核只调 `init_module`，根本不知道也不关心 `hello_2_init` 是不是 `static`。

### 4.2 `__init` / `__exit` 宏定义（`include/linux/init.h` 原文）

```c
/* These are for everybody (although not all archs will actually
   discard it in modules) */
#define __init          __section(".init.text") __cold  __latent_entropy __noinitretpoline __nocfi
#define __initdata      __section(".init.data")
#define __initconst     __section(".init.rodata")
#define __exitdata      __section(".exit.data")
...
#ifdef MODULE
#define __exitused
#else
#define __exitused  __used
#endif

#define __exit          __section(".exit.text") __exitused __cold notrace
```

关键点：
- `__init` 的核心是 **`__section(".init.text")`**：把这段代码放进名为 `.init.text` 的 ELF 节，而不是默认的 `.text`（`.text` 也是代码段，别被名字误导成“普通文本文件”）。
- `__exit` 的核心是 **`__section(".exit.text")`**：放进 `.exit.text`。
- `__exitused` 的细节很能体现内核设计：内建（非 `MODULE`）时它是 `__used`（防止编译器把内建驱动看似“没人调用”的退出函数提前优化删掉）；可加载模块（`MODULE` 定义了）时它为空（因为 `.exit.text` 本来就要装进模块里供 `rmmod` 用）。
- 其他属性如 `__cold` 告诉 gcc 这是“冷路径”代码（不常执行，优化时以缩小体积/不占热缓存为主），`__section` 管存放位置。

### 4.3 编译产物 `.ko` 里的 ELF 节与符号（`tools/check_entry.py` 自动断言）

我们新写了 `tools/check_entry.py`，用 `readelf -sW` 和 `readelf -SW` 自动检查 `.ko`（构建脚本每次都会跑）。实测输出：

```text
init_module == hello_2_init at value 0x0 in .init.text (ndx 5), hello_2_init bind=LOCAL
cleanup_module == hello_2_exit at value 0x0 in .exit.text (ndx 7), hello_2_exit bind=LOCAL
hello2_start in .text (ndx 3), hello2_stop in .text (ndx 3)
entry/section check: PASS
```

整理成表（`.ko` 是**可重定位 ELF**，表里的 `Value` 是**在各自节内部的偏移量**，不是最终内存地址）：

| 符号 | 绑定 (`Bind`) | 所在节 | 节内偏移 | 说明 |
| --- | --- | --- | --- | --- |
| `init_module` | `GLOBAL` | `.init.text` (节号 5) | `0x0` | 全局入口，经 `__copy` 继承了 `__init` 的节 |
| `hello_2_init` | `LOCAL` | `.init.text` (节号 5) | `0x0` | `static` 局部符号，与 `init_module` 同节同偏移（别名） |
| `cleanup_module` | `GLOBAL` | `.exit.text` (节号 7) | `0x0` | 全局卸载入口，经 `__copy` 继承了 `__exit` 的节 |
| `hello_2_exit` | `LOCAL` | `.exit.text` (节号 7) | `0x0` | `static` 局部符号，与 `cleanup_module` 同节同偏移 |
| `hello2_stop` | `GLOBAL` | `.text` (节号 3) | `0x0` | Zig 导出函数在普通 `.text`（排在 `.text` 开头） |
| `hello2_start` | `GLOBAL` | `.text` (节号 3) | `0x20` | Zig 导出函数在普通 `.text`（偏移 `0x20` 处） |

> **为什么两个 `0x0` 不等于它们重叠在内存里？** 因为 `.init.text` 和 `.exit.text` 是两个独立的节，链接/加载时内核会给每个节分配各自的运行地址。偏移 `0x0` 只表示“我是本节第 0 个字节”。下面运行期地址就是证据。

### 4.4 加载进内核后的运行期实测（最有意思的一部分）

在客户机 `insmod ./hello-2.ko` 之后（模块存活期间），我们读取了 `/sys/module/hello_2/sections/` 和 `/proc/kallsyms` 的真实值：

**① 各节运行地址**（某一次加载实测；模块每次加载地址会因 KASLR/布局而变化，但相对关系不变）：

```text
.text       0xffffffffc09a5000    ← 普通代码从这里开始
.exit.text  0xffffffffc09a503d    ← 紧挨着 .text 尾部（0x3d = 61 字节之后）
.init.text  0xffffffffc09ae000    ← 在另一个独立的页对齐区域（0x...ae000）！
```

**② `/proc/kallsyms` 中属于 `[hello_2]` 的全部符号**：

```text
ffffffffc09a503d t hello_2_exit    [hello_2]   ← 与 cleanup_module 地址完全相同！
ffffffffc09a503d t cleanup_module [hello_2]
ffffffffc09a5000 t hello2_stop     [hello_2]
ffffffffc09a5020 t hello2_start    [hello_2]
ffffffffc09a504c t hello2_log_info [hello_2]
（还有 __this_module、__anon_988、__anon_981 等数据符号）
```

**重大发现**：在这个列表里**找不到 `hello_2_init` 和 `init_module`**！用不带 `$` 锚点的精确过滤再次确认：

```text
$ sudo grep '\[hello_2\]' /proc/kallsyms | grep -E '[[:space:]](init_module|hello_2_init)[[:space:]]'
（无输出 —— 两个 init 符号都不在 kallsyms 里了！）
```

**怎么解释这个现象？**
- `.init.text` 被加载在独立的页区域 `0xffffffffc09ae000`，而普通代码 `.text` 在 `0xffffffffc09a5000`。
- 模块初始化函数执行成功（返回 0）后，内核在模块加载流程收尾时**回收了 init-only 代码区域**（从内存中释放、并从 kallsyms 符号视图移除）——这一切发生在 `insmod` 系统调用返回给用户态**之前**，所以我们 `insmod` 一返回去查，init 符号就已经不见了！
- 而 `.exit.text`（`cleanup_module`/`hello_2_exit`）和普通 `.text`（Zig 的 `hello2_start`/`hello2_stop`）属于模块常驻部分，仍在内存中、仍在 kallsyms 里（`cleanup_module` 与 `hello_2_exit` 运行地址同为 `0xffffffffc09a503d`，再次实锤别名）。

**严谨对照 lkmpg 原话与内核头注释**（避免把话说死）：
- lkmpg 书上写得很谨慎："`__init` causes the init function to be discarded and its memory freed once the init function finishes **for built-in drivers**. For loadable modules, `__init` still places the function into an init-only section..."，`init.h` 注释也写了 `although not all archs will actually discard it in modules`（不同体系结构/配置对模块 init 节回收策略有差异）。
- 在**本机 QEMU 客户机（x86-64，`5.15.0-217-generic`）**上的实测结论就是：**`__init` 标在 C 入口上后，入口代码确实进了 `.init.text` 并在 `insmod` 完成前被回收**。而 Zig 的 `hello2_start` 因为没有 `__init`、被 C 入口调用，留在普通 `.text` 中，模块存活期间一直在。

**安全推论（写驱动必须记住的纪律）**：
1. 常驻代码（普通 `.text`、工作队列回调、文件操作回调等）**绝不能保存指向 `__init` 函数的指针在运行期调用**——初始化完成后那块内存已经被释放，再调就是调用已释放内存！
2. 反过来，如果 `__exit` 函数（或只被 `__exit` 调用的函数）被常驻代码引用，`modpost` 会做 **section mismatch** 检查并报警。本模块 `hello-2.mod.c` 里的标准 `__this_module` 引用是 Kbuild 特许的标准入口形式，构建全程 **0 条 modpost section mismatch 警告**。
3. `hello_3` 将登场的 **`__initdata`** 是同一思想的数据版（`.init.data`）：只用在初始化阶段、之后不再访问的全局配置/中间表，标上 `__initdata` 就能随初始化结束一起释放，节省常驻内核内存。注意 `init.h` 注释提醒：要放在文件作用域并显式初始化（函数内局部变量通常在栈上，标 `__initdata` 是另一套规则/易出错）。

### 4.5 完整闭环：从 `Kbuild` 到 `__this_module` 与 `modinfo`

客户机里 modpost 自动生成的 `hello-2.mod.c`（关键真实片段）：

```c
__visible struct module __this_module
__section(".gnu.linkonce.this_module") = {
	.name = KBUILD_MODNAME,
	.init = init_module,
#ifdef CONFIG_MODULE_UNLOAD
	.exit = cleanup_module,
#endif
	.arch = MODULE_ARCH_INIT,
};
...
MODULE_INFO(vermagic, VERMAGIC_STRING);
MODULE_INFO(name, KBUILD_MODNAME);
MODULE_INFO(retpoline, "Y");
MODULE_INFO(depends, "");
MODULE_INFO(srcversion, "88DDB00AC2F0A73894CA533");
```

注意 `license` **不在** `.mod.c` 里，而是由 `c/main.c` 的 `MODULE_LICENSE("GPL")` 等宏**直接写进 `c/main.o` 的 `.modinfo` 节**。用 `readelf -p .modinfo` 实测：`c/main.o` 里有 `license=GPL`、`description=...`、`author=lkm-learn` 三条；最终 `.ko` 的 `.modinfo` 则是两边合并后的结果（`author`、`description`、`license=GPL`、`srcversion`、`depends`、`retpoline`、`name=hello_2`、`vermagic=...`），`modinfo` 命令读的就是这一节。

串起来的完整链条：

```text
Kbuild: obj-m := hello-2.o
  ├─ 生成文件名 hello-2.ko
  └─ gcc 编译参数带 -DKBUILD_MODNAME='"hello_2"' 和 -DMODULE
       ├─ module.h 走 #ifdef MODULE 分支 → 造 init_module / cleanup_module 别名
       ├─ __this_module.name = "hello_2"，.init = init_module，.exit = cleanup_module
       └─ MODULE_INFO(name, "hello_2") 写进 .modinfo → modinfo 显示 name: hello_2
```

内核 `insmod` 时读 `struct module` 的 `.init` / `.exit` 函数指针，分别调用它们；于是即使 `hello_2_init` 是 `static`、名字自定义、放在 `.init.text`，也照样被准确调用。

---

## 5. 深入机制三：模块名 `-` → `_`、`obj-m`/`obj-y`/`CONFIG_FOO` 与符号导出

### 5.1 模块名 `hello-2` vs `hello_2` 的实测（含 `rmmod hello-2` 到底行不行）

lkmpg 正文提到模块名里的连字符会变下划线。我们在 `run-qemu.sh` 里做了严格断言，实测结果：

| 检查位置/命令 | 实测结果 |
| --- | --- |
| 磁盘文件名 | `hello-2.ko`（保留连字符） |
| `lsmod` 第一列 | `hello_2                16384  0`（显示 `hello_2`，**不是** `hello-2`） |
| `/sys/module/` 目录名 | `/sys/module/hello_2` **存在**；`/sys/module/hello-2` **不存在** |
| `/proc/modules` 第一列 | `hello_2 16384 0 - Live 0x0000000000000000 (OE)`（`OE` = 树外模块 + 未签名 taint，属正常） |
| `modinfo -F name ./hello-2.ko` | 输出 `hello_2` |
| `modinfo ./hello-2.ko` 的 `filename` | 显示路径 `.../hello-2.ko`（文件名还是带 `-`） |
| **`sudo rmmod hello-2`（故意带连字符）** | **成功卸载！**（实测返回码 0） |
| `sudo rmmod hello_2` | 成功卸载 |

为什么 `rmmod hello-2` 也能成功？因为内核里的规范模块名是 `hello_2`（`KBUILD_MODNAME`），而用户态 kmod 工具（`insmod`/`rmmod`/`modprobe`）在把模块名传给 `delete_module()` 系统调用前，**会自动把命令行里的 `-` 归一化成 `_`**。

所以准确说法是：
- **内核与虚拟文件系统里显示/存放的名字永远是 `hello_2`**（写脚本判断 `lsmod`、查 `/sys/module/` 时要用下划线）；
- **给 `rmmod` 传 `hello_2` 或 `hello-2` 都能卸载**，但记 `hello_2` 最不容易出错（比如直接拼 `/sys/module/$NAME` 路径时）。
（`hello-1-zig/README.md` 中“`lsmod`/`rmmod` 用 `hello_1`”一句也已顺手改得更精确。）

### 5.2 `obj-m` / `obj-y` / `obj-$(CONFIG_FOO)` 与多模块 Makefile

lkmpg 在 hello-2 这一节展示了多示例共用一个 Makefile 的写法：

```makefile
obj-m += hello-1.o
obj-m += hello-2.o
```

三种 `obj-*` 的含义：

| 写法 | 含义 | `MODULE` 宏 | `module_init` 展开结果 |
| --- | --- | --- | --- |
| `obj-m += foo.o` | 编译成**可加载模块** `foo.ko` | 定义了 `-DMODULE` | `init_module` 别名（`.init.text`），`insmod` 时调 |
| `obj-y += foo.o` | **编进内核本体**（vmlinux，内建） | 未定义 `MODULE` | `__initcall` → `.initcall6.init` 函数指针，开机 `do_initcalls()` 调 |
| `obj-$(CONFIG_FOO) += foo.o` | 看内核 `.config` 里 `CONFIG_FOO` 的值：`y` 展开成 `obj-y`、`m` 展开成 `obj-m`（`n` 则 `obj-n` 不编） | 取决于展开成 y 还是 m | 同上两种之一 |

内核源码目录里 `drivers/char/Makefile` 到处都是 `obj-$(CONFIG_...)`，就是为了让同一个驱动既能配置成内建、也能配置成模块，而驱动 C 代码里的 `module_init`/`module_exit` 一行都不用改——这就是第 3.1 节那个 `#ifndef MODULE` 分支存在的根本意义！

**为什么我们目录里写的是 `obj-m :=` 和 `hello-2-y :=` 而不是 `+=` 和 `-objs`？**
- 按我们的约定**一个例子一个自包含目录**，本目录只构建 `hello-2` 这一个模块，所以用 `obj-m := hello-2.o`（`:=` 直接赋值即可，与 `+=` 效果相同）。
- `hello-2` 由 3 个目标文件合成（`c/main.o`、`c/kernel_ops.o`、`zig.o`），Kbuild 对**复合模块**的写法是 `<模块名>-y := ...`（lkmpg 后面的 `startstop-objs := start.o stop.o` 里的 `-objs` 也是复合模块成员列表，作用相同；virtax/zig-lkm 统一用 `-y`，我们也保持一致）。
- 带连字符的变量名 `hello-2-y` 在 GNU Make 和 Kbuild 里完全合法：本次构建日志真实出现了 `LD [M] .../hello-2.o`（先把 3 个 `.o` 链成合成体 `hello-2.o`）再 `LD [M] .../hello-2.ko`。

### 5.3 顺带看懂：`nm` 里有全局符号，为什么 `Module.symvers` 却是空的？

实测 `wc -l Module.symvers` 输出 **`0`**（0 行），但 `nm build/hello-2.ko` 明明有 `T hello2_start`、`T hello2_log_info`。两者区别是：

- **ELF 全局符号（`nm` 里的 `T`）**：让**同一个模块内部**的不同 `.o`（比如 `zig.o` 调 `kernel_ops.o` 里的 `hello2_log_info`）在链接时互相找到对方。`hello2_start`/`hello2_stop` 是 Zig `export fn` 导出的 C ABI 符号，也是全局符号。
- **内核符号导出（`Module.symvers`）**：只有通过内核宏 **`EXPORT_SYMBOL(符号)`** 或 **`EXPORT_SYMBOL_GPL(符号)`** 显式声明导出的函数，Kbuild 的 modpost 才会写进 `Module.symvers`、放进 `.ko` 的 `__ksymtab` 节，供**其他独立模块** `insmod` 时重定位链接。
- 我们没用 `EXPORT_SYMBOL`，所以别的模块不能用 `hello2_start`（本模块也不需要别人调它）；而 `Module.symvers` 在构建时还会提供**内核本身导出的符号 CRC** 给本模块使用（`hello-2` 引用了 `_printk` 等内核导出函数，其 CRC 记录在 `.ko` 的 `__versions` 节里，用于 modversions 版本检查）。

---

## 6. Zig 生成的 C（`host.c`）与源码对照

延续 hello-1 的结论：**核心逻辑依然基本 1:1 直译，外面包一层脚手架**。

`zig/host.zig` + `zig/kernel.zig` 共 42 行有效源码，生成的 `build/module/host.c` 是 348 行。核心部分（`host.c` 真实内容）：

```c
/* 字符串字面量（含结尾 \0 各 17 / 16 字节）包成 struct 静态数组 */
static struct arr_17s115_u8_980 const __anon_981 = {"Goodbye, world 2\n"};
static struct arr_15s115_u8_987 const __anon_988 = {"Hello, world 2\n"};

zig_extern void hello2_stop(void);
#define host_hello2_stop__218 hello2_stop
zig_extern signed int hello2_start(void);
#define host_hello2_start__217 hello2_start
zig_extern void hello2_log_info(uint8_t const *a0);

void host_hello2_stop__218(void) {
 hello2_log_info(((uint8_t const *)&__anon_981));
}
signed int host_hello2_start__217(void) {
 hello2_log_info(((uint8_t const *)&__anon_988));
 return 0;
}
```

对照可见：
1. `kernel.log.info(...)` 别名被编译期解析成直接调 C 的 `hello2_log_info(...)`。
2. `return 0;` 原样保留；`c_int` 写成 `signed int`。
3. 生成的 C 函数名带 `host_` 前缀和 `__217`/`__218` 编译器内部编号，再用 `#define` 映射回干净的导出名 `hello2_start`/`hello2_stop`（所以 `nm` 看到的是干净的 `hello2_start`）。
4. **节标记分工清晰**：`host.c` 里没有 `.init.text`/`.exit.text` 概念，`hello2_start`/`hello2_stop` 落在普通 `.text`；`.init.text`/`.exit.text` 由 C 侧的 `__init`/`__exit` 薄入口负责。业务代码放哪节这种内核特有策略留在 C 胶水层声明，逻辑本身全在 Zig 写。

---

## 7. 本次实测记录与踩到的小坑（真实记录）

1. **坑/细节 1：跨边界前缀不能直接拼 `${MODULE}_`**。
   模块文件名是 `hello-2`，如果照抄 hello-1 的 `"${MODULE}_"` 拼出来是 `hello-2_`，而 C 标识符不能含 `-`（`check_externs.py` 解析器也只认 `[A-Za-z0-9_]` 符号名，会直接跳过导致误判）。所以在 `build.sh` 里显式分开定义 `MODULE="hello-2"` 和 `MOD_PREFIX="hello2_"`。
2. **坑/细节 2：`/sys/module/<mod>/sections/` 下的节名几乎全是点开头的隐藏文件**。
   第一次直接 `ls /sys/module/hello_2/sections/`，只打印了一个 `__mcount_loc`，差点以为 `.text` 不见了；用 `ls -A` 才看到完整列表：`.exit.text .init.text ... .text ... __mcount_loc`。读地址要用 `sudo cat /sys/module/hello_2/sections/.init.text`（点开头名字写全）。
3. **坑/细节 3：解析 `/proc/kallsyms` 的正则与清理纪律（真发生过）**。
   kallsyms 每行格式是 `地址 类型 符号名\t[模块名]`，**行尾是 `[hello_2]` 不是符号名**！第一次用 `grep -E ' (init_module|hello_2_init)$'` 带了 `$` 锚点，导致没匹配到（即使符号存在也匹配不到），加上远端脚本 `set -euo pipefail` 和最后一个命令没 `|| true`，脚本中途退出**漏掉了最后的 `rmmod`**，模块被留在内核里。
   修正方法：① 过滤模块符号先用 `grep '\[hello_2\]'` 再匹配符号名两侧空白；② 涉及加载内核模块的实验脚本一律用 `trap cleanup EXIT` 兜底卸载。修好后实测确认（非正则误判）：`init_module`/`hello_2_init` 确实不在加载后的 kallsyms 里，而 `cleanup_module`/`hello_2_exit` 确实在。
4. **gcc 补丁版本提示（无害）**：
   Kbuild 打印 `warning: the compiler differs from the one used to build the kernel`：内核是 `gcc 11.4.0-1ubuntu1~22.04.3` 编的，客户机当前装的是 `11.4.0-1ubuntu1~22.04.5`——同属 **GCC 11.4** 主版本，只是 Ubuntu 安全更新补丁号不同。我们的 `compiler` 脚本按内核要求的主版本匹配 gcc 11，模块正常加载运行。

---

## 8. 如何构建与运行

前置：QEMU 客户机已由 `qemu-lkm-demo` 启动（`run/ssh_config` 存在）。脚本会从本目录向上自动查找 `start-vm.sh` 定位 `qemu-lkm-demo` 根目录，无需配置绝对路径，也不需要宿主机 `sudo`。

```bash
cd /home/reborn/qemu-lkm-demo/lkmpg/hello-2-zig

# 三个静态/二进制检查器的自测（不依赖客户机）
python3 tools/check_externs.py --self-test
python3 tools/check_frames.py --self-test
python3 tools/check_entry.py --self-test   # hello-2 新增：别名/static/节归属检查

# 一键端到端：确保 VM 与头文件就绪 → 构建 → insmod → 模块名/dmesg 断言 → rmmod → 卸载断言
./run-qemu.sh

# 只构建不加载（宿主机 Zig 0.17.1 生成 C，客户机内核 gcc 跑 Kbuild）
./build.sh --vm
# 产出：build/hello-2.ko
```

如果手动进客户机玩：

```bash
cd /home/reborn/qemu-lkm-demo
ssh -F run/ssh_config lkm
cd /home/ubuntu/lkmpg_hello2
sudo insmod ./hello-2.ko
lsmod | grep hello_2                 # hello_2   16384   0
modinfo ./hello-2.ko                 # name: hello_2, license: GPL ...
sudo dmesg | tail -n 5               # 看到 Hello, world 2
ls -A /sys/module/hello_2/sections/  # 查看模块各节（注意 -A）
sudo rmmod hello-2                   # 或 sudo rmmod hello_2，两者均可
sudo dmesg | tail -n 3               # 看到 Goodbye, world 2
```

---

## 9. 实测结果汇总（本环境）

- **环境**：Zig `0.17.1`（宿主机 `zig build-obj -ofmt=c`）+ 客户机 `5.15.0-217-generic` Kbuild/gcc 11.4。
- **跨边界签名校验**（`check_externs.py`）：`3` 个函数（`hello2_start`、`hello2_stop`、`hello2_log_info`）参数/返回宽度全部匹配，`hello2_` 前缀。
- **栈帧检查**（`check_frames.py`）：读到 `5` 个函数，最大栈帧 **`cleanup_module` 8 字节**（上限 `CONFIG_FRAME_WARN=1024`）。
- **FPU/SIMD 检查**：`objdump -d` 中 SSE/AVX 向量寄存器指令 **0** 条。
- **入口与节检查**（`check_entry.py`）：`init_module` ≡ `hello_2_init`（`.init.text`，`LOCAL`/`GLOBAL` 配对）、`cleanup_module` ≡ `hello_2_exit`（`.exit.text`）、Zig 函数在 `.text`，全部 PASS。
- **客户机运行断言**（`run-qemu.sh`）：
  - `hello-2.ko` 加载后内核名为 `hello_2`（`lsmod`、`modinfo -F name`、`/sys/module/hello_2` 一致），`hello-2` 不出现在 `lsmod`。
  - dmesg 新增行精确包含 `Hello, world 2` 与 `Goodbye, world 2`（断言只检查本次 insmod/rmmod 之后新增的日志行，不依赖清空环形缓冲区）。
  - `rmmod` 后 `lsmod` 与 `/sys/module/hello_2` 均消失。
  - 额外实测：`rmmod hello-2`（带连字符）同样可成功卸载；`.init.text` 入口在加载完成后被回收。
- **一键脚本退出码**：`./run-qemu.sh` 返回 **`0`**（`ALL CHECKS PASSED`）。

---

## 10. 下一步：hello-3（已完成，见 `../hello-3-zig/`）

> **已完成**：Zig 版 hello-3 位于 [`../hello-3-zig/`](../hello-3-zig/README.md)（端到端 `./run-qemu.sh` 退出码 0）。与本文 4.4 节“Zig `hello2_start` 留在 `.text` 未被回收”形成对照：hello-3-zig 在 C 用原生宏定义 `int hello3_data __initdata = 3;`（去掉 `static` 以便跨编译单元链接）放进 `.init.data`，Zig 用 `extern var hello3_data: c_int;` 引用它，并把读它的 Zig 函数 `hello3_start` 用 `linksection(".init.text")` 放进 `.init.text`，实现了 init 代码+数据一起回收。

原例 `hello-3` 引入 `static int hello3_data __initdata = 3;`，并用 `pr_info("Hello, world %d\n", hello3_data)` 做**带参数的格式化打印**。核心看点：
1. 验证 `__initdata` 变量对应的 `.init.data` 节、初值 `3` 及运行期回收（含 `/proc/vmallocinfo` 内存区间验证）；
2. 用 Zig 0.17.1 的 `std.mem.printSentinel`（`std.fmt.bufPrintSentinel` 的替代）在栈上格式化字符串、经 C 的 `pr_info("%s", msg)` 输出，保持“Zig 不碰内核宏”的原则；
3. 理解为什么引用 `.init.data` 的函数自己也必须在 `.init.text`（`modpost` Section mismatch 实测与硬失败门禁）。
