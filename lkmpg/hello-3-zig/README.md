# hello-3（Zig 实现）—— `__initdata` 初始化数据回收与 `%d` 格式化打印

本目录用 **Zig 0.17.1** 复现《The Linux Kernel Module Programming Guide》（`sysprog21/lkmpg`）的 `examples/hello-3.c`。
每个例子一个独立自包含目录：构建脚本、C 薄封装、Zig 源码、静态检查器、测试脚本都在本目录内，不依赖兄弟例子目录里的文件。

- 原例来源：`/home/reborn/lkmpg/examples/hello-3.c`（对应 `lkmpg.tex` 小节 *The `__init` and `__exit` Macros*）
- 产物文件名：`hello-3.ko`（与上游保持连字符）；内核内模块名：`hello_3`（`-` 自动变 `_`）
- 工具链分工：宿主机 `zig 0.17.1 build-obj -ofmt=c` 生成 `host.c` → 客户机 `5.15.0-217-generic` 的 Kbuild + 内核 gcc 编译链接
- 实测状态：`./run-qemu.sh` 退出码 **`0`**（`ALL CHECKS PASSED`），客户机无残留模块

---

## 1. hello-3 教什么（与 hello-1、hello-2 的区别）

### 1.1 原例逐字代码（`examples/hello-3.c`，共 24 行）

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

### 1.2 三个 hello 例子的递进关系

| 对比点 | `hello-1-zig` | `hello-2-zig` | **`hello-3-zig`（本例）** |
| --- | --- | --- | --- |
| 入口注册方式 | 老式固定名：Zig 直接导出 `init_module`/`cleanup_module`，无宏 | `module_init`/`module_exit` 宏，自定义 `hello_2_init`/`hello_2_exit`（C 包装） | 同 hello-2（`module_init`/`module_exit` 宏，自定义 `hello_3_init`/`hello_3_exit`） |
| `__init` / `__exit` 节标记 | **没有**（入口在普通 `.text`，常驻） | C 入口有 `__init`/`__exit`（`.init.text`/`.exit.text`）；Zig 的 `hello2_start` 仍在 `.text` | C 入口有 `__init`/`__exit`；**读 `hello3_data` 的 Zig `hello3_start` 也加 `linksection(".init.text")`** |
| 初始化专用全局变量 | 无 | 无 | **新增 `hello3_data __initdata = 3` → Zig `linksection(".init.data")`** |
| 打印格式 | 固定字符串 `"Hello world 1.\n"`（无逗号、有句点） | 固定字符串 `"Hello, world 2\n"` | **带整数参数格式化 `"Hello, world %d\n"`**（`%d` 在 Zig 里写成 `{d}`），输出字节为 `Hello, world 3\n` |
| 加载后 `init_module` / `hello3_data` | `init_module` **仍在 kallsyms**（未回收） | `init_module`/`hello_2_init` 被回收，但 Zig `hello2_start` **仍常驻 `.text`** | **`init_module`/`hello_3_init`/`hello3_start`/`hello3_data` 全部被回收**（代码+数据一起释放） |

一句话抓住 `hello-3` 的核心思想：**模块加载（初始化）只做一次的准备工作，用 `__init`（代码）和 `__initdata`（数据）标出来；初始化完成后，内核把这块内存收回再利用，不再白白占用常驻内核内存。** 卸载时才用到的退出函数用 `__exit` 标出，一直保留到 `rmmod` 执行完。

注意本例字符串标点细节：`"Hello, world 3\n"`（有逗号、**无句点**、行尾 `\n`）和 `"Goodbye, world 3\n"`。我们的 `run-qemu.sh` 断言的是以 `Hello, world 3` / `Goodbye, world 3` **结尾**的新增 dmesg 行，精确核对这一格式。

---

## 2. 原始 C 版 vs Zig 版：文件分工与数据流

### 2.1 目录结构（全部自包含）

```text
hello-3-zig/
├── Kbuild                  # obj-m := hello-3.o，多文件组合 main.o + kernel_ops.o + zig.o
├── Makefile                # 调内核 Kbuild（用 compiler 脚本找与内核同主版本的 gcc）
├── compiler                # 从内核 auto.conf 解析 CC / gcc 主版本
├── build.sh                # 6 步构建流水线：Zig→C → 签名检查 → Kbuild → 栈帧/SIMD/节检查
├── run-qemu.sh             # 一键端到端：起 VM 兜底 → 构建 → insmod → 回收/dmesg 断言 → rmmod
├── zig-as-c                # zig build-obj -ofmt=c 的参数清单（无 FPU、无 red zone 等）
├── zig.c                   # Kbuild 编 zig.o 时包含的壳（#include "host.c"）
├── zig-kernel/             # 与 Zig 0.17.1 配套的 zig.h 及最小标准头、LICENSE-zig
├── c/
│   ├── main.c              # __init/__exit/static 入口出口胶水 + module_init/exit + MODULE_LICENSE
│   ├── kernel_ops.c        # 薄封装 pr_info("%s", msg)，向 Zig 屏蔽内核宏
│   └── hello3.h            # 跨 C↔Zig 边界的函数原型（hello3_ 前缀）
├── zig/
│   ├── host.zig            # 业务主体：hello3_data(__initdata) + hello3_start(__init) + hello3_stop
│   └── kernel.zig          # 声明 extern fn hello3_log_info，暴露 kernel.log.info
├── tools/
│   ├── check_externs.py    # host.c 与 hello3.h 的参数/返回宽度比对（前缀 hello3_）
│   ├── check_frames.py     # 反汇编逐函数核对栈帧上限与 FPU 指令
│   └── check_entry.py      # 本例专用：别名/static/`.init.data` 归属/初值 3 字节/`.init.text` 归属断言
└── build/                  # 构建时生成（已被仓库 .gitignore 忽略，不提交）
    ├── hello-3.ko
    └── module/host.c       # zig build-obj -ofmt=c 写出的 C（共 2304 行，含 std.Io.Writer 支撑代码）
```

### 2.2 C 入口胶水（`c/main.c` 主体）：与原例只差两个函数体

```c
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
```

**为什么 `module_init` / `module_exit` 和 `__init` / `__exit` 胶水仍留在 C？** 原因与 hello-2 完全相同（详见 [`../hello-2-zig/README.md`](../hello-2-zig/README.md) 第 2.3、3 章）：
`module_init(f)` 在 `#ifdef MODULE` 分支下展开为带 `__attribute__((alias(#f)))` 和 `__attribute__((__copy__(f)))` 的全局 `init_module` 别名。GCC 的 `alias` 要求目标函数 `f` **在同一个 C 编译单元里已定义**，所以 C 必须先定义 `static __init hello_3_init`，再调宏生成别名；`__copy__` 还会把 `hello_3_init` 的 `.init.text` 节属性继承给 `init_module`。

**而原例里的 `static int hello3_data __initdata = 3;` 去哪了？**
我们没有把它留在 C 里，而是**真的搬到了 Zig 里**——因为 `__initdata` 在 `<linux/init.h>` 里就是纯粹的 `__section(".init.data")`，Zig 的 `linksection(".init.data")` 能 1:1 表达，根本不需要内核宏！

### 2.3 Zig 主体（`zig/host.zig` 核心代码）

完整文件共 48 行（含顶部机制说明注释），核心可执行部分如下：

```zig
const std = @import("std");
const kernel = @import("kernel.zig");

/// Mandatory in a kernel module: the default panic handler tries to write to
/// an OS stderr that does not exist.
pub const panic = std.debug.no_panic;

/// `static int hello3_data __initdata = 3;`
var hello3_data: c_int linksection(".init.data") = 3;

/// Called via C's `static int __init hello_3_init` on insmod.
export fn hello3_start() linksection(".init.text") callconv(.c) c_int {
    var buf: [64]u8 = undefined;
    const msg = std.mem.printSentinel(&buf, "Hello, world {d}\n", .{hello3_data}, 0) catch return -1;
    kernel.log.info(msg.ptr);
    return 0;
}

/// Called via C's `static void __exit hello_3_exit` on rmmod.
export fn hello3_stop() callconv(.c) void {
    kernel.log.info("Goodbye, world 3\n");
}
```

### 2.4 跨边界命名与日志薄封装

- `.ko` 文件名是 `hello-3.ko`，但 **C 标识符不能含 `-`**，所以跨语言函数统一用 `hello3_` 前缀：`hello3_start`、`hello3_stop`（Zig 导出、C 调用），`hello3_log_info`（C 实现、Zig 调用）。
- `c/kernel_ops.c` 与 hello-2 几乎一样（只有函数名改为 `hello3_log_info`）：
  ```c
  void hello3_log_info(const char *msg)
  {
  	pr_info("%s", msg);
  }
  ```
  用 `pr_info("%s", msg)` 而不是 `pr_info(msg)`：把 Zig 格式化好的字符串**逐字节原样转发**，即使字符串里以后出现 `%` 也不会被 `printk` 当成格式符解释（这是经典安全习惯）。`%d` 的整数格式化已经由 Zig 在调用前完成。

### 2.5 完整数据流与内存生命周期图

```text
insmod hello-3.ko
  │
  ▼  内核 do_init_module 调 __this_module.init（即 init_module）
┌──────────────────────────────────────────────────────────────────────┐
│ .init.text 区（初始化专用内存，用完即释放）                            │
│   init_module  ──alias──  hello_3_init (LOCAL, __init)                │
│                              │ 调用                                   │
│                              ▼                                         │
│                          hello3_start (Zig export, .init.text)        │
│                              │ 读取                                   │
│   .init.data 区：           ▼                                         │
│   hello3_data (host_hello3_data__217, LOCAL, 4B, 值=3)                 │
│                              │ {d} 格式化进栈上 buf[64]               │
└──────────────────────────────┼───────────────────────────────────────┘
                               │ 传 [*:0]const u8（"Hello, world 3\n"）
                               ▼  （.init 代码调 .text 函数：合法方向）
┌──────────────────────────────────────────────────────────────────────┐
│ 常驻核心内存区（一直保留到 rmmod）                                     │
│   hello3_log_info (c/kernel_ops.c, .text.unlikely)                    │
│       └─ pr_info("%s", msg) ──► dmesg 出现 "Hello, world 3"           │
│   hello3_stop (Zig export, .text) ◄── rmmod 时被退出胶水调用          │
│ .exit.text 区（也在常驻核心内存里）：                                  │
│   cleanup_module ──alias── hello_3_exit (LOCAL, __exit)               │
│       └─ 调用 hello3_stop ──► dmesg 出现 "Goodbye, world 3"           │
└──────────────────────────────────────────────────────────────────────┘

insmod 返回之前：上面框线里的 .init.text 和 .init.data 两页已被内核释放并从 kallsyms 移除。
```

---

## 3. 深入机制一：`__initdata` 宏展开与 Zig `linksection` 的精确对应

### 3.1 `<linux/init.h>` 原文（客户机 `5.15.0-217-generic` 头文件第 50–53、77–83 行实测）

```c
#define __init		__section(".init.text") __cold  __latent_entropy __noinitretpoline __nocfi
#define __initdata	__section(".init.data")
#define __initconst	__section(".init.rodata")
#define __exitdata	__section(".exit.data")
...
#ifdef MODULE
#define __exitused
#else
#define __exitused  __used
#endif

#define __exit          __section(".exit.text") __exitused __cold notrace
```

这些宏的成员对照表（方便以后写驱动举一反三）：

| C 宏 | ELF 节名 | 放什么 | Zig 写法（`linksection`） | 生命周期/用途 |
| --- | --- | --- | --- | --- |
| `__init` | `.init.text` | 初始化函数代码 | `fn f() linksection(".init.text")` | 初始化完释放（本机可加载模块也释放） |
| `__initdata` | `.init.data` | 初始化阶段用的可写全局变量 | `var x linksection(".init.data")` | **本例主角**，初始化完随 init 内存一起释放 |
| `__initconst` | `.init.rodata` | 初始化阶段用的只读常量（如字符串表） | `const x linksection(".init.rodata")`（只读语义看目标） | 初始化完释放 |
| `__exit` | `.exit.text` | 卸载函数代码 | `fn f() linksection(".exit.text")` | `=m` 时保留到 `rmmod`；内建 `=y` 时有丢弃语义 |
| `__exitdata` | `.exit.data` | 卸载阶段才用的数据 | `var x linksection(".exit.data")` | 退出专用数据（本例未用到） |
| `__ref` / `__refdata` | `.ref.text` / `.ref.data` | 确实需要在 init 后长期保留、但要引用 init 内容的特例 | `linksection(".ref.text")` 等 | 显式告诉 modpost“此处跨节引用有意为之，别报警” |

`__init` / `__exit` 里除了 `__section(...)` 还有一些附加属性（如 `__cold` 表示冷代码、`notrace` 禁止 ftrace 插桩、`__latent_entropy` 参与熵种子计算等），它们属于内核宏配套优化细节；**决定内存放哪、何时回收的核心就是 `__section(".init.text")` / `__section(".init.data")` / `__section(".exit.text")`**，而这部分 Zig 的 `linksection` 一字不差地做到了。

头文件顶部注释（`include/linux/init.h` 第 36–45 行原文）也特别提醒了写法位置：

```c
 * For initialized data:
 * You should insert __initdata or __initconst between the variable name
 * and equal sign followed by value, e.g.:
 *
 * static int init_variable __initdata = 0;
 * static const char linux_logo[] __initconst = { 0x32, 0x36, ... };
 *
 * Don't forget to initialize data not at file scope, i.e. within a function,
 * as gcc otherwise puts the data into the bss section and not into the init
 * section.
```

（上面第 43–44 行是上游头文件的英文原句，字面省略较多，结合上下文要传达的要点是：**`__initdata` 只用于已初始化数据，变量名后要写 `__initdata` 再写 `=` 初值，并在文件作用域显式给出初值**，否则 gcc 会把未显式初始化的变量放进 `.bss`（`NOBITS` 节）而不是 init 数据节。头文件第 16 行也写明 `initialized data (doesn't apply to uninitialized data)`。）

本例的 `hello3_data` 就是文件作用域、显式 `= 3`，所以落在 `PROGBITS` 类型的 `.init.data`（有实际文件字节），我们下面直接验证了文件里的字节是 `03 00 00 00`。

### 3.2 `linksection` 在 Zig 0.17.1 与 `-ofmt=c` 里怎么工作

**① Zig 语法位置（0.17.1 实测通过的写法）**：
- 变量：`var hello3_data: c_int linksection(".init.data") = 3;` —— `linksection` 写在**类型之后、`=` 初值之前**。
- 函数：`export fn hello3_start() linksection(".init.text") callconv(.c) c_int { ... }` —— `linksection` 写在**参数列表 `()` 之后、`callconv` 和返回类型之前**。顺序写错会直接语法报错。

**② 为什么是 `var` 而不加 `pub`/`export`？**
这精确对应原例的 `static`：
- Zig 顶层 `var` 不加 `pub`、不加 `export` → **内部链接（internal linkage）** → `stage2_c` 生成 C 时自动加 `static` 关键字 → ELF 符号绑定为 **`LOCAL`**。
- 如果用 `export var hello3_data`，它会变成 C 的全局符号（`GLOBAL`），破坏原例“这个变量私有、不对外暴露”的封装性。我们刻意保持非导出，并用 `tools/check_entry.py` 强制断言它的 `Bind` 必须是 `LOCAL`。

**③ 生成的 C 里变量名为什么叫 `host_hello3_data__217`？**
`stage2_c` 给所有内部（`static`）C 标识符生成“根文件名_原名__内部编号”的唯一名字（这里根文件是 `zig/host.zig`，所以前缀是 `host_`，编号 `217` 由内部声明顺序决定），并在文件前部加一行 `static` 前向声明、后部放真正的带属性定义。我们看本例真实生成的 `build/module/host.c`：

`zig-kernel/zig.h` 第 316–318 行（GCC/clang 都满足的 `#if zig_has_attribute(section) || defined(zig_tinyc)` 分支）把两个宏定义成标准 GCC 属性（GCC 接受 `__attribute__` 放在声明说明符里类型关键字之前，所以 522 行写成 `static zig_linksection(".init.data") signed int ...` 完全合法）：

```c
#if zig_has_attribute(section) || defined(zig_tinyc)
#define zig_linksection(name) __attribute__((section(name)))
#define zig_linksection_fn zig_linksection
```

`stage2_c` 处理 `export fn` 的办法也很直白（`host.c` 第 421–424 行真实原文）：内部生成一个带编号的名字（如 `host_hello3_start__218`），再用 `#define` 把它映射成导出的 C 名 `hello3_start`，并给出 `zig_extern`（在 C 里即 `extern`）原型；函数定义写内部名，经预处理器一展开，编出来的符号名就是干净的 `hello3_start`：

```c
/* host.c 第 421–424 行原文： */
#define host_hello3_stop__219 hello3_stop
zig_extern void hello3_stop(void);
#define host_hello3_start__218 hello3_start
zig_extern signed int hello3_start(void);

/* host.c 第 443 行原文（静态变量前向声明，对应 C 的 static）： */
static signed int host_hello3_data__217;

/* host.c 第 400 行（结构体真实大小）与第 501 行（初值）原文：
 * 名字里的 17s1 表示“17 个字符元素 + 1 个哨兵”，C 结构体内实际是 uint8_t array[18]（共 18 字节，含 NUL）： */
struct arr_17s115_u8_980 { uint8_t array[18]; };
static struct arr_17s115_u8_980 const __anon_981 = {"Goodbye, world 3\n"};
```

第 518–558 行的真实定义原文如下（**完整 41 行，无任何省略**，可直接 `sed -n '518,558p' build/module/host.c` 核对）：

```c
void host_hello3_stop__219(void) {
 hello3_log_info(((uint8_t const *)&__anon_981));
 return;
}
static zig_linksection(".init.data") signed int host_hello3_data__217 = 3;
zig_linksection_fn(".init.text") signed int host_hello3_start__218(void) {
 struct slice_u8_1028 t1;
 struct slice_u8_1028 t7;
 struct slice_u8_1028 t8;
 struct slice_u8_1005 t2;
 struct errunion_slice_u8_1028 t5;
 struct slice_u8_1028 const *t9;
 uint8_t *const *t10;
 uint8_t *t11;
 uint8_t const *t12;
 signed int t3;
 struct tuple_1_c_int_1024 t4;
 bool t6;
 struct arr_64_u8_999 t0;
 t2.ptr = (uint8_t *)&t0;
 t2.len = (uintptr_t)64ul;
 t3 = (*(&host_hello3_data__217));
 t4.f0 = t3;
 t5 = mem_printSentinel__func_0__1189(t2, t4);
 t6 = t5.error == UINT16_C(0);
 if (t6) {
  t7 = t5.payload;
  t1 = t7;
  goto zig_block_0;
 }
 return -1;

zig_block_0:;
 t8 = t1;
 t9 = (struct slice_u8_1028 const *)&t8;
 t10 = &t9->ptr;
 t11 = (*t10);
 t12 = (uint8_t const *)t11;
 hello3_log_info(t12);
 return 0;
}
```

对照阅读这 41 行（`t0` 在 536 行声明，类型 `struct arr_64_u8_999` 就是 64 字节栈数组）：
- **518–521 行**：`hello3_stop` 的函数体，调 `hello3_log_info` 打印 `__anon_981`（`"Goodbye, world 3\n"`）。因为它在 C 里定义时**没有** `zig_linksection`，所以由内核 gcc 放进普通 `.text`。
- **522 行**：`host_hello3_data__217` 带 `zig_linksection(".init.data")` 定义为 `3`，预处理展开即 `static __attribute__((section(".init.data"))) signed int host_hello3_data__217 = 3;`。
- **523–558 行**：`host_hello3_start__218`（经宏展开即 `hello3_start`）带 `zig_linksection_fn(".init.text")`。539–540 行从 `host_hello3_data__217` 读值放进参数元组 `t4`，541 行调 Zig 侧生成的 `mem_printSentinel__func_0__1189` 格式化进栈缓冲区 `t0`；若出错（`t6 == false`）走 548 行 `return -1`，成功则跳到 `zig_block_0`，在 551–555 行从返回切片 `t1` 中逐层取出 `ptr`（551–555 行那一串 `t8..t12` 就是 Zig `msg.ptr` 字段访问展开成的 C 结构体解引用链），556 行传给 `hello3_log_info`。

经内核 gcc 编译后，C 的 `static` 符号 `host_hello3_data__217` 保留在符号表里，类型 `OBJECT`、绑定 `LOCAL`、大小 `4`、所在节正是 `.init.data`（见第 6 章 `readelf` 实测）。

---

## 4. 深入机制二：为什么读 `hello3_data` 的 `hello3_start` 也必须在 `.init.text`（反向实验实锤）

很多初次接触 `__initdata` 的人会问：变量标了 `__initdata` 不就行了，为什么连 `hello3_start` 都要额外写 `linksection(".init.text")`？

答案分两层：

1. **省内存的完整性**：`hello3_start` 只在 `insmod` 阶段执行一次，之后再也不该被调用。如果它留在普通 `.text`，模块存活期间（哪怕几周）这几百字节初始化代码就一直白占内存，失去了 `__initdata` “整套初始化设施用完即释放”的意义。
2. **正确性（硬约束）**：`hello3_start` 的代码里要读取 `hello3_data` 的值，编译出来的机器指令里带有指向它所在 `.init.data` 的重定位引用（重定位项明确指向属于 `.init.data` 的符号 `host_hello3_data__217`）。一旦模块加载结束，`.init.data` 所在的物理页被内核回收，**任何还在 `.text` 里活着的代码如果再按这个旧地址去读内存，读到的就是已被挪作他用的内存（use-after-free）**！

内核的解决方案是构建期的 **`modpost` 节引用检查（section mismatch check）**：链接出模块 `.o` 后、`LD` 生成 `.ko` 之前，`MODPOST` 扫描各目标文件的重定位表（所以警告位置写成 `hello-3.o(.text+0x3a2)` 而不是 `.ko`），检查“长期存在的节（如 `.text`）是否引用了会被提前释放的节（如 `.init.data`、`.init.text`）”。

### 4.1 合法与非法的引用方向

- `.init.text` → `.init.data`：**合法**（初始化函数读初始化数据，本例 `hello3_start` 读 `hello3_data` 就是）。
- `.init.text` → `.text`：**合法**（初始化函数调用长期存在的代码：本例 `hello_3_init` 在 `.init.text` 调同在 `.init.text` 的 `hello3_start`，`hello3_start` 再调常驻 `.text` 的 `Io_Writer_*` 格式化辅助函数和 `.text.unlikely` 的 `hello3_log_info`，都没问题——只要求**被调用方比调用方活得更久**）。
- `.exit.text` → `.text`：**合法**（本例 `hello_3_exit` 在 `.exit.text`，调 `.text` 里的 `hello3_stop`）。
- **`.text` → `.init.data` / `.init.text`：非法**（常驻代码引用用完即释放的 init 内存）→ `modpost` 报 `Section mismatch`。

### 4.2 反向实验 ①：只去掉 `hello3_start` 的 `linksection(".init.text")`（真实运行）

我们在 `/tmp` 复制一份本目录，只把 `zig/host.zig` 第 35 行改成：

```zig
export fn hello3_start() callconv(.c) c_int {   // 故意删掉 linksection(".init.text")
```

然后在 `/tmp` 副本里执行（设独立 `GUEST_DIR` 避免覆盖正常构建目录，`LKM_DEMO_ROOT` 指向仓库根供脚本找 `ssh_config`）：

```bash
LKM_DEMO_ROOT=/home/reborn/qemu-lkm-demo GUEST_DIR=/home/ubuntu/lkmpg_hello3_neg ./build.sh --vm
```

真实结果（以下日志块在本次最终代码重跑中逐字复现，完整日志留在宿主机 `/tmp/opencode/hello3-neg1-verify.log`）：

1. Kbuild 编译 `.o` 全过，`MODPOST` 阶段打印警告（原文逐字摘录）：

```text
WARNING: modpost: /home/ubuntu/lkmpg_hello3_neg/hello-3.o(.text+0x3a2): Section mismatch in reference from the function hello3_start() to the variable .init.data:host_hello3_data__217
The function hello3_start() references
the variable __initdata host_hello3_data__217.
This is often because hello3_start lacks a __initdata 
annotation or the annotation of host_hello3_data__217 is wrong.
```

2. **关键坑：默认情况下 `make` 仍然成功退出，并照常生成 `hello-3.ko`！** 这不是猜测，而是从客户机构建配置里查到的明确机制（同时被上面的构建日志实证——脚本用 `set -euo pipefail` 跑 `make | tee`，若 `make` 非 0 退出脚本早就中止了，不可能走到后面的 FATAL 检查，也不可能拿到 `.ko` 文件）：
   - 客户机 `include/config/auto.conf` 第 6206 行写着 **`CONFIG_SECTION_MISMATCH_WARN_ONLY=y`**；
   - `scripts/Makefile.modpost` 第 50 行写的是 `$(if $(CONFIG_SECTION_MISMATCH_WARN_ONLY),,-E)`——该配置为 `y` 时**不给 modpost 传 `-E`**；
   - 我们反汇编了客户机的 `scripts/mod/modpost` 并做了对照实验：不加 `-E` 时全局开关 `sec_mismatch_warn_only` 保持默认值（`main` 的 `-E` 选项分支 `0x3791` 才把它写成 `0`），节不匹配只打 `WARNING`；一旦传 `-E`（`sec_mismatch_warn_only=0`），modpost 会额外打印 `ERROR: modpost: Section mismatches detected.`（并提示 `Set CONFIG_SECTION_MISMATCH_WARN_ONLY=y to allow them.`）。
   - **手工运行客户机 modpost 实测退出码**（在客户机临时目录编一个含 `.init.data` 变量和普通 `.text` 读取函数的 `t.o`，并在 `.modinfo` 放入带 `__attribute__((used))` 的 `"license=GPL"`——注意不加 `used` 会被 GCC `-O2` 当未引用静态变量删掉，额外报 `missing MODULE_LICENSE()` 干扰退出码）：不带 `-E` 时输出 `WARNING: modpost: t.o(.text+0x6): Section mismatch ...`，实测 **`default_exit=0`**；加 `-E` 时多出上面两行 `ERROR: modpost: Section mismatches detected.`，实测 **`E_exit=1`**。
   - 顺便澄清一个常见误解：`CONFIG_WERROR=y` 或 `KCFLAGS=-Werror` 加的是 **gcc** 编译选项（顶层 `Makefile:810` 写的是 `KBUILD_CFLAGS-$(CONFIG_WERROR) += -Werror`），而 `modpost` 是一个运行在用户态的主机工具（命令行是 `$(MODPOST) -T -`），gcc 的 `-Werror` **管不到它**。
   
   所以在默认开启 `CONFIG_SECTION_MISMATCH_WARN_ONLY=y` 的内核上，**带“加载后迟早 use-after-free”隐患的 `.ko` 会被 Kbuild 当作正常产物放行进 `insmod`！**
3. 我们的 `build.sh` 专门堵了这个口子：把 `make` 输出 `tee` 到 `build/module/kbuild.log`，随后检查是否出现 `section mismatch`（不区分大小写），一旦出现立即报错并以 **退出码 `1`** 终止（真实日志与退出码）：

`build.sh` 在 Kbuild 跑完后打印的完整 FATAL 块原文如下（随后脚本立即 `exit 1`，外层 shell 回显实测 `NEG1_EXIT=1`）：

```text
build.sh: FATAL - MODPOST reported a Section mismatch (init/exit section reference error):
WARNING: modpost: /home/ubuntu/lkmpg_hello3_neg/hello-3.o(.text+0x3a2): Section mismatch in reference from the function hello3_start() to the variable .init.data:host_hello3_data__217
The function hello3_start() references
the variable __initdata host_hello3_data__217.
This is often because hello3_start lacks a __initdata 
annotation or the annotation of host_hello3_data__217 is wrong.
```

（即使绕过这道关，`tools/check_entry.py` 也会因为 `hello3_start` 落在 `.text` 而非 `.init.text` 而失败——它有独立断言。）

### 4.3 反向实验 ②：只去掉 `hello3_data` 的 `linksection(".init.data")`（modpost 不报警，我们的检查器抓住！）

反过来，保留 `hello3_start` 的 `linksection(".init.text")`，只把变量改成普通 `var hello3_data: c_int = 3;`，再跑一次 `./build.sh --vm`：

- **MODPOST 结果：`section-mismatch check: 0 warnings`** —— 因为 `.init.text` 引用普通 `.data`（甚至常量）在 modpost 规则里是**完全合法**的，modpost 不会替你检查“变量是不是忘了放进 `.init.data`”！
- 但构建**依然失败，退出码 `1`**，是我们的 `tools/check_entry.py` 抓出来的：

从 MODPOST 检查到脚本失败的这段日志完整原文如下（无任何省略）：

```text
      MODPOST section-mismatch check: 0 warnings
[4/6] Checking .ko stack frames (max allowed: 1024 bytes, CONFIG_FRAME_WARN)
module.ko: 11 functions read, 11 with a frame, 11 of them moving the stack pointer, largest hello3_start 184
      FPU/SIMD instruction check: 0 vector instructions
[5/6] Checking module_init/module_exit aliases, __initdata and ELF sections
/tmp/opencode/hello-3-neg2/build/module/hello-3.ko: entry/section check FAILED:
  - missing ELF section .init.data
  - expected exactly 1 Zig hello3_data symbol, found [] (without linksection, GCC -O2 can constant-fold a never-written static int away entirely)
```

（本次重跑日志在 `/tmp/opencode/hello3-neg2-verify.log`，末尾紧接着这行打印的外层 shell 回显为 `NEG2_EXIT=1`；`check_entry.py` 找不到 `*hello3_data__*` 符号时专门附上了这句常量折叠提示。顺带注意上面栈帧从正常版的 `208` 变成了 `184` 字节：正因为 `hello3_data` 不再从 `.init.data` 内存加载而是被折成常数 `3`，`hello3_start` 少了一部分内存读取与栈槽占用——这本身也是常量折叠发生的旁证。）

**为什么连 `hello3_data` 符号本身都从符号表里消失了（`found []`）？**
因为没了 `linksection` 的 `__attribute__((section(...)))` 钉住它之后，它只是一个“内部链接（`static`）、初值固定为 3、从来不写入”的普通静态变量，被 **GCC `-O2` 做了常量传播并彻底死变量消除**（把 `3` 直接作为立即数塞进代码，不再保留变量本体）。

我们用最小 C 例子在宿主机 `gcc -O2` 上独立验证了这一行为：

```c
static int plain_data = 3;
__attribute__((section(".init.data"))) static int sec_data = 3;
int read_plain(void) { return plain_data; }
int read_sec(void) { return sec_data; }
```

`gcc -O2 -c` 后 `nm -S` 的真实输出：

```text
0000000000000000 000000000000000a T read_plain
0000000000000010 000000000000000b T read_sec
0000000000000000 0000000000000004 d sec_data
```

`plain_data` **完全不存在了**，而带 `section(".init.data")` 的 `sec_data` 保留为 4 字节的 `d`（小写局部数据符号）！

这带来两个非常实用的认识：
- `__initdata` 不只是“初始化后被释放”的标记，它的 `section` 属性本身还阻止了编译器把这类静态常量折叠掉，保证它在 ELF 里以一个真实变量存在（便于检查、便于 `__initdata` 语义自洽）。
- **两层防御缺一不可**：`build.sh` 抓“非法引用方向”（modpost Section mismatch 硬失败），`check_entry.py` 抓“该进 `.init.data` 的变量到底在不在、初值对不对、入口别名对不对”。

---

## 5. Zig 侧的 `{d}` 格式化与 `pr_info` 边界设计（Zig 0.17.1 版本细节）

### 5.1 为什么 `%d` 在 Zig 里变成 `{d}`，且为什么要 `printSentinel`

原例用 `pr_info("Hello, world %d\n", hello3_data)`，它包含两层内核宏机制：
1. `pr_info` 是 C 宏（展开成 `printk` 调用），不能直接在 Zig 里用普通 `extern` 声明链接到；
2. `%d` 是 C `printk` 的格式化占位符，可变参数（`...`）由 C 编译器负责类型提升和压参/寄存器约定。

我们把这两件事拆开：
- **格式化整数**放在 Zig 侧：用 Zig 格式化语法 `{d}`（十进制整数），把 `hello3_data` 格式化成完整字符串 `"Hello, world 3\n"`。
- **调 `pr_info` 宏**放在 C 薄封装：只接收一个以 NUL 结尾的字符串 `const char *msg`，执行 `pr_info("%s", msg)`。

这样 C 封装只有一个固定签名（和 hello-1、hello-2 一样简单），而打印什么内容完全由 Zig 决定。

### 5.2 Zig 0.17.1 的格式化 API 变动（实测踩坑记录）

在 Zig 0.17.1 里，网上常见的旧 API 名字已经不能用了（以下报错均为本机实测）：
- 写 `std.fmt.bufPrintZ(&buf, ...)` → 编译报错：
  `error: root source file struct 'fmt' has no member named 'bufPrintZ'`
- 写 `std.fmt.bufPrintSentinel(...)` → 虽然还存在，但 `lib/std/fmt.zig:604` 明确标了弃用（函数定义在 605 行）：
  ``/// Deprecated in favor of `mem.printSentinel`.``

0.17.1 推荐的正规入口在 **`std.mem`** 里（`lib/std/mem.zig:5272`，完整函数连签名带函数体只有 7 行）：

```zig
pub fn printSentinel(
    buffer: []u8,
    comptime format: []const u8,
    args: anytype,
    comptime sentinel: u8,
) PrintError![:sentinel]u8 {
    const result = try print(buffer, format ++ [1]u8{sentinel}, args);
    return result[0 .. result.len - 1 :sentinel];
}
```

它的内部实现一目了然：调用同文件的 `print`（底层用 `std.Io.Writer.fixed(buffer)` 往固定切片写，不分配堆内存），把编译期已知的 `sentinel` 拼到格式串末尾一起写进缓冲区，然后把切片的**长度减 1** 返回，并用 `[:sentinel]` 类型向编译器声明“切片末尾（`ptr[len]` 处）就是这个哨兵字节”。

- 第 4 个参数我们传 **`0`**（ASCII NUL）：这样 `buf` 里格式化文本后面紧跟着写了一个 `'\0'`，返回类型是 **`[:0]u8`**。注意返回切片的 **`msg.len` 不包含这个 NUL 字节**（`"Hello, world 3\n"` 共 **15** 个文本字符，所以 `msg.len` 是 **15**），但 `msg.ptr[msg.len]`（即 `buf[15]`）**必定是 `0`**——`mem.zig` 自己的单元测试 `test printSentinel` 里就有 `try testing.expectEqual(0, s[s.len]);` 专门断言这一点！
- 因此取 `msg.ptr` 得到的指针类型是 **`[*:0]u8`**（编译器已知它以 `0` 结尾的多项指针），可以无缝隐式转换为 `kernel.log.info`（即 `extern fn hello3_log_info(msg: [*:0]const u8) void`）要求的 **`[*:0]const u8`**——类型系统在编译期就保证了传给 `pr_info` 的字符串一定带 NUL 终止符！
- 如果不用 `printSentinel` 而用普通 `bufPrint`/`print`，返回的是 `[]u8`，没有 `:0` 哨兵保证，`msg.ptr` 是 `[*]u8`，传给需要 `[*:0]const u8` 的 C 接口还得手动补零或 `ptrCast`，反而啰嗦且易错。

### 5.3 为什么用固定栈缓冲区 `var buf: [64]u8`，出错时 `catch return -1`？

- 内核模块没有 libc 堆，Zig 标准的 `std.heap.page_allocator` / `GeneralPurposeAllocator` 也不能直接在内核里当 `kmalloc` 用（它们默认走用户态系统调用）。因此**内核态格式化首选固定栈缓冲区**，零动态内存分配。
- `"Hello, world {d}\n"` 模板里固定字符只有 14 个 ASCII 字符（`Hello, world ` 13 个 + `\n` 1 个），加上一个 `c_int`（十进制最多 `-2147483648` 共 11 个字符）和 1 个 NUL，最多 `14 + 11 + 1 = 26` 字节，64 字节栈缓冲绰绰有余。
- `printSentinel` 返回错误联合类型 `PrintError![:0]u8`（`PrintError` 即 `error{NoSpaceLeft}`）。我们写 `catch return -1`：万一缓冲不够，**不 panic**（内核里我们已经设置 `pub const panic = std.debug.no_panic`，panic 无法像用户态那样打印崩溃栈），而是让 `hello3_start` 返回非 0（`-1` 在内核 errno 里是 `-EPERM`），`c/main.c` 的 `hello_3_init` 原样把这个非 0 返回给内核 → **内核拒绝加载该模块并自动回滚，不会留下半初始化的模块**。

### 5.4 诚实的代价说明：Zig 格式化带来了多少额外代码？

我们把真实生成的 C 交给内核 gcc 编出来后，用 `size` 对比了**未改动的原版 C `hello-3.ko`** 和 **Zig 版 `hello-3.ko`**：

```text
   text	   data	    bss	    dec	    hex	filename
    589	    900	      0	   1489	    5d1	orig/hello-3.ko
   2675	   1008	      0	   3683	    e63	hello-3.ko
```

（注意 `size` 与磁盘文件大小的区别：上面 `size` 打印的 `text 2675 + data 1008 = dec 3683` 字节，恰好等于 `.ko` 里全部带 `SHF_ALLOC`（`A` 标志）节的字节总和，但含 `.init.text`/`.init.data`/`.exit.text`，不是回收后的常驻增量；而 `.ko` 磁盘文件实测为 **199,640 字节**（约 195 KiB），按节拆开看：`.debug_*` DWARF 调试节合计 **99,827 字节**（9 个节）、`.rela*` 重定位节合计 **89,688 字节**（16 个节；`.ko` 是可重定位目标文件 `ET_REL`，内核加载时读取这些重定位项来修正各节里的地址引用，它们本身不带 `A` 标志、不计入上面 `size` 的 3,683 字节运行节总和）、符号/字符串表 `.symtab`/`.strtab`/`.shstrtab` 合计 **2,944 字节**、带 `A` 标志的分配节 **3,683 字节**、`.comment` **184 字节**，其余约 3.3 KB 是 ELF 头、49 个节头（`49 × 64 = 3,136` 字节）及对齐填充；另外本机因缺 `vmlinux` 跳过了 BTF 生成，所以文件里并没有 `.BTF` 节。真正加载进内存的只有那 **3,683 字节**分配节的内容。）

- Zig 版 `size` 的 `text` 列多了约 2 KB：一部分是初始化格式化代码本身，另一部分是 `std.mem.printSentinel` 实例化的 `std.Io.Writer` 辅助函数（生成的 `host.c` 共 **2304 行**，但大量未被引用的 `static` 辅助函数会被 GCC `-O2` 自动剔除，甚至不会进入最终符号表——例如 `host.c` 里还生成了 `Io_Writer_alignBuffer__1428`（内部 4 处调用 `splatByteAll`）、`Io_Writer_printIntAny__func_5__1847` 等，这些函数名在最终 `.ko` 的符号表里完全不存在，只剩下面这 6 个 `Io_Writer_*` 加 `hello3_stop` 进入 `.text`）。
- 最终编进 `.ko` 的可执行代码节按节精确拆开（来自第 6 章 `readelf` 节头大小与符号大小）：
  - **常驻 `.text`**：共 `0x37b` = **891 字节**。其中 6 个存活的 `Io_Writer_*` 函数大小分别为 `332`（`fixedDrain`）、`209`（`splatByteAll`）、`204`（`writeAll`）、`30`（`unimplementedSendFile`）、`20`（`failingRebase`）、`17`（`noopFlush`）字节，合计 **812 字节**，加上 `hello3_stop` 的 **27 字节**共 **839 字节**函数体（其余 52 字节是函数间对齐填充）。
  - **常驻 `.text.unlikely`**：共 `0x1e` = **30 字节**（就是 `hello3_log_info`）。
  - **常驻 `.exit.text`**：共 `0xf` = **15 字节**（`hello_3_exit`/`cleanup_module`）。
  - 因此本模块真正常驻到 `rmmod` 的**机器码（可执行节内容）**总共只有 `891 + 30 + 15 =` **936 字节**（不到 1 KiB）；而被回收的 `.init.text` 是 `0x254` = **596 字节**、`.init.data` 是 **4 字节**（不计页对齐时 init 区合计 **600 字节**，占这几类代码节加 `.init.data` 总字节数 `1536` 的 **39%**）。这些常驻函数在运行期 kallsyms 列表里能逐个看到（见 7.2 节）。
- **两个容易混淆的口径，必须说清**：
  1. **`linksection` 不传递，也不回收 `.rodata`/`.data` 常量**：我们只给 `hello3_start` 加了 `linksection(".init.text")`，它调用的 `std.Io.Writer` 辅助函数没有被标 `linksection`，所以全部分布在普通 `.text`（这就是 `.text` 里有 864 字节 `Io_Writer_*` 代码的原因——它们没有随 `hello3_start` 一起被回收，原因与运行期证据详见 7.2 节末的深入分析）。同理，`hello3_start` 用到的 `"Hello, world "` 字符串字面量（`.rodata` 中 13 字节）、`Io_Writer` vtable（`.rodata` 中 32 字节）和 UBSan 数组越界检查元数据（`.data` 中共 108 字节里的两个 32 字节记录及类型名）也都在常驻 `.rodata`/`.data` 里，不随 `.init.data` 回收。
  2. **`size` 的 `text=2675, data=1008` 与回收量的关系**：GNU `size` 的 Berkeley 口径把全部只读/可执行 `SHF_ALLOC` 节计入 `text`（891+596+15+30 四类代码节 + `.rodata` 82 + `.note.gnu.build-id` 36 + `.note.Linux` 48 + `__mcount_loc` 80 + `.modinfo` 231 + `.return_sites` 44 + `.rodata.str1.1` 5 + `.rodata.str1.8` 33 + `.retpoline_sites` 8 + `__versions` 576 = **2675**），把可写 `SHF_ALLOC` 节计入 `data`（`.data` 108 + `.init.data` 4 + `.gnu.linkonce.this_module` 896 = **1008**）。两者相加正是全部 `A` 分配节总和 **3683 字节**。其中真正属于 `.init.*`、加载后被回收的只有 `596 + 4 =` **600 字节**（占全部 `SHF_ALLOC` 字节的 **16.3%**）；其余 `3683 - 600 =` **3083 字节**分配节内容都留在常驻 core 布局中（含内核自身的 `struct module` 896 字节、符号版本表 `__versions` 576 字节、ftrace `__mcount_loc` 80 字节、返回点补丁表 `.return_sites` 44 字节等），再经过各节按对齐要求排布和页对齐后，core 布局自身占据 `lsmod` 看到的 4 个物理页（16,384 字节）。换句话说，释放掉的 init 内存**确实归还了 init 自己那部分 vmalloc 分配的物理页**（见 7.3 节：core 的 vmalloc 分配独占 `[0xffffffffc09a7000, 0xffffffffc09ac000)`，init 的 vmalloc 分配从 `0xffffffffc09ac000` 另起炉灶，加载结束后整块 init vmalloc 分配消失），只是剩下的 core 部分由于本身有 `struct module`、版本表等内核元数据且按 4 KiB 页粒度分配，仍然要占 4 个物理页。本例的核心价值是看清**机制与边界**，而不是拿一个几百字节 init 的小模块去刷“省了多少百分比常驻内存”的数字。
- 如果某个极小驱动对常驻代码体积极度敏感、且不需要复杂格式化，完全可以改用另一种边界设计：让 C 加一个 `void hello3_log_int(int v) { pr_info("Hello, world %d\n", v); }`，Zig 只传整数 `hello3_data`（传值调用，不跨节引用指针）。我们本例选择“Zig 格式化字符串 + C `pr_info("%s")`”是为了展示**纯 Zig 业务逻辑 + 最薄 C 日志宏封装**，并且全程验证了它的栈帧安全（208 字节，远低于 1024 上限）与零 FPU 指令。

---

## 6. 编译产物 ELF 节与符号实证（`tools/check_entry.py` 自动断言）

`./build.sh` 每次都会运行 `tools/check_entry.py build/module/hello-3.ko`。本机真实输出：

```text
init_module == hello_3_init at value 0x0 in .init.text (ndx 5), hello_3_init bind=LOCAL
cleanup_module == hello_3_exit at value 0x0 in .exit.text (ndx 7), hello_3_exit bind=LOCAL
host_hello3_data__217: LOCAL OBJECT size=4 in .init.data (ndx 25), initial bytes=03000000 (int 3)
hello3_start in .init.text (ndx 5), hello3_stop in .text (ndx 3)
entry/section check: PASS
```

### 6.1 `readelf -sW build/hello-3.ko` 真实符号行

```text
    40: 0000000000000000    20 FUNC    LOCAL  DEFAULT    5 hello_3_init
    41: 0000000000000000    15 FUNC    LOCAL  DEFAULT    7 hello_3_exit
    55: 0000000000000000     4 OBJECT  LOCAL  DEFAULT   25 host_hello3_data__217
    58: 0000000000000360    27 FUNC    GLOBAL DEFAULT    3 hello3_stop
    60: 0000000000000000    15 FUNC    GLOBAL DEFAULT    7 cleanup_module
    63: 0000000000000000    20 FUNC    GLOBAL DEFAULT    5 init_module
    64: 0000000000000020   564 FUNC    GLOBAL DEFAULT    5 hello3_start
    71: 0000000000000000    30 FUNC    GLOBAL DEFAULT    9 hello3_log_info
```

### 6.2 `readelf -SW build/hello-3.ko` 真实节头（节选）

```text
  [ 3] .text             PROGBITS        0000000000000000 0000a0 00037b 00  AX  0   0 16
  [ 5] .init.text        PROGBITS        0000000000000000 000420 000254 00  AX  0   0 16
  [ 7] .exit.text        PROGBITS        0000000000000000 000674 00000f 00  AX  0   0  1
  [ 9] .text.unlikely    PROGBITS        0000000000000000 000683 00001e 00  AX  0   0  1
  [11] .rodata           PROGBITS        0000000000000000 0006c0 000052 00   A  0   0 32
  [23] .data             PROGBITS        0000000000000000 000b00 00006c 00  WA  0   0 32
  [25] .init.data        PROGBITS        0000000000000000 000b6c 000004 00  WA  0   0  4
```

（列依次为：节号、节名、类型、虚拟地址 `Address`、文件内偏移 `Off`、字节大小 `Size`、项大小 `ES`、标志 `Flg`……`.ko` 是可重定位 ELF（`ET_REL`），`Address` 全为 0，`Off` 才是节在 `.ko` 文件里的字节偏移，`Value` 是符号在各自节内的偏移。）

### 6.3 逐符号对号入座

| 符号名 | `Type` | `Bind` | 节（节号） | 节内偏移 `Value` | `Size`（十进制） | 解读 |
| --- | --- | --- | --- | --- | --- | --- |
| `init_module` | `FUNC` | `GLOBAL` | `.init.text` (5) | `0x0` | 20 | 全局加载入口，`module_init` 的别名 |
| `hello_3_init` | `FUNC` | `LOCAL` | `.init.text` (5) | `0x0` | 20 | `static` C 函数，与 `init_module` **同节同偏移同大小**（别名实锤） |
| `hello3_start` | `FUNC` | `GLOBAL` | `.init.text` (5) | `0x20` (32) | 564 | **Zig 导出的初始化主体也在 `.init.text`**！`0x20 + 564(0x234) = 0x254`，恰好填满 `.init.text` 总大小 `0x254`（前面 20 字节 `hello_3_init` 按 32 字节对齐后空到 `0x20`） |
| `host_hello3_data__217` | `OBJECT` | `LOCAL` | `.init.data` (25) | `0x0` | 4 | **Zig 私有 `var` 生成的 `static` 变量**，类型 `OBJECT` 不是 `FUNC`；`.init.data` 总大小 `0x4`（4 字节）正好就是它一个 `c_int`！标志 `WA`（可写+分配） |
| `hello3_stop` | `FUNC` | `GLOBAL` | `.text` (3) | `0x360` (864) | 27 | Zig 导出卸载函数，留在常驻 `.text`（`0x360 + 27 = 891 = 0x37b`，正好是 `.text` 末尾） |
| `hello_3_exit` | `FUNC` | `LOCAL` | `.exit.text` (7) | `0x0` | 15 | `static` C 退出函数，`__exit` → `.exit.text`（大小 `0xf` = 15 字节，全节只有它） |
| `cleanup_module` | `FUNC` | `GLOBAL` | `.exit.text` (7) | `0x0` | 15 | `hello_3_exit` 的全局别名 |
| `hello3_log_info` | `FUNC` | `GLOBAL` | `.text.unlikely` (9) | `0x0` | 30 | C 日志薄封装，被内核 gcc 放入 `.text.unlikely`（大小 `0x1e` = 30 字节），属于常驻核心内存 |

### 6.4 初值 `3` 直接落在 `.init.data` 的文件字节里（不靠猜）

`readelf -x .init.data build/hello-3.ko` 的真实输出：

```text
Hex dump of section '.init.data':
  0x00000000 03000000                            ....
```

`host_hello3_data__217` 在 `.init.data` 节内偏移 `0x0`，节在文件偏移 `0xb6c` 处，读取 4 个字节就是 `03 00 00 00` —— x86-64 小端（little-endian）32 位整数 **`3`**。
`tools/check_entry.py` 每次构建都会读 `.ko` 文件的这一段原始字节并断言 `struct.unpack("<i", ...) == 3`，保证变量不仅“进了对的节”，而且“初值真的是 3”。

---

## 7. 运行期内存回收实证（客户机 `5.15.0-217-generic` 真实抓取）

以下数据全部来自 `./run-qemu.sh` 在本机 QEMU 客户机的一次真实运行（这次运行退出码为 0；每次启动/加载地址和 dmesg 时间戳可能不同，脚本断言的是结构关系与精确字符串，不硬编码具体地址）。

### 7.1 加载与卸载日志、`lsmod`、`modinfo`

`insmod` 阶段的真实输出原文：

```text
--- module name checks (hyphen vs underscore) ---
hello_3                16384  0
--- modinfo ---
name=hello_3 license=GPL vermagic=5.15.0-217-generic SMP mod_unload modversions 
--- dmesg after insmod (only new lines) ---
[12763.826277] Hello, world 3
```

（中间执行了 7.2、7.3 节的 kallsyms 与 vmallocinfo 断言，全部通过。）随后 `rmmod` 阶段的真实输出原文：

```text
--- lsmod & /sys after rmmod ---
unloaded cleanly (not in lsmod, /sys/module/hello_3 removed)
--- dmesg after rmmod (only new lines) ---
[12766.396145] Goodbye, world 3
```

- `lsmod` 显示的名字是 **`hello_3`**（下划线），`/sys/module/hello_3` 存在而 `/sys/module/hello-3` 不存在；`modinfo -F name` 也是 `hello_3`，license 为 `GPL`。
- `lsmod` 第二列 `16384` 是**模块常驻核心内存（core layout）的大小**，并不包含已经被释放的 `.init` 部分——这也解释了为什么 `insmod` 后查 `lsmod`，模块大小已经是扣掉 init 内存之后的值（下面 vmallocinfo 里 `pages=4` 个物理页 × 4096 字节 = **16384 字节**，与这里精确吻合！）。

### 7.2 运行期证据一：`/proc/kallsyms` 中 init 符号集体消失、exit/常驻符号保留

模块加载成功后（尚未 `rmmod`），脚本读取 `/proc/kallsyms` 中第 4 字段精确等于 `[hello_3]` 的所有行，打印全部符号如下：

```text
t Io_Writer_failingRebase__1461
t Io_Writer_fixedDrain__1466
t Io_Writer_noopFlush__1394
t Io_Writer_splatByteAll__1414
t Io_Writer_unimplementedSendFile__1465
t Io_Writer_writeAll__1410
r __anon_1142
r __anon_1277
r __anon_1566
r __anon_981
d __this_module
r _note_8
r _note_9
t cleanup_module
t hello3_log_info
t hello3_stop
t hello_3_exit
```

逐项对照检查（脚本里全部做成了硬断言 `grep -qxF`，错一个就退出 1）：

| 符号 | 期望状态 | 实测 | 原因 |
| --- | --- | --- | --- |
| `init_module` | **不在** | 不在 ✓ | 在 `.init.text`（init 内存区），已随 init 内存释放 |
| `hello_3_init` | **不在** | 不在 ✓ | 同上（`__init` → `.init.text`） |
| `hello3_start` | **不在** | 不在 ✓ | **Zig `linksection(".init.text")` 生效**，连 Zig 函数体也被释放了 |
| `hello3_data`（实际符号名是 `host_hello3_data__217`） | **不在** | 不在 ✓ | **Zig `linksection(".init.data")` 生效**，变量内存随 `.init.data` 释放（脚本用 `grep -q "hello3_data"` 做子串匹配，所以无论前缀怎么变都能抓到） |
| `cleanup_module` / `hello_3_exit` | **在** | 都在 ✓ | 在 `.exit.text`（常驻核心内存区），留到 `rmmod` 调用 |
| `hello3_stop` | **在** | 在 ✓ | 在普通 `.text`（常驻核心内存区） |
| `hello3_log_info` | **在** | 在 ✓ | 在 `.text.unlikely`（常驻核心内存区） |

> 小知识：为什么 `readelf` 里 `GLOBAL` 的 `hello3_stop`、`hello3_log_info` 在 `/proc/kallsyms` 里也显示小写 `t`？因为内核的 `/proc/kallsyms` 对模块符号会把**未通过 `EXPORT_SYMBOL` 导出的函数**统一按局部文本符号小写 `t` 展示（数据符号显示 `r`/`d`），这与它们在 ELF 里的 `Bind` 是两回事。脚本对关键符号名按“精确相等”匹配（`awk '$4 == "[hello_3]" {print $3}'` 后 `grep -qxF`），对 `hello3_data` 额外用子串匹配，既不受地址 KASLR 变化影响，也不受 `t`/`T` 大小写影响，还避开了早期 `grep 符号名$` 匹配不到行尾带 `\t[模块名]` 行的经典坑。

#### 深入一问：上面列表里 6 个 `Io_Writer_*` 和 4 个 `__anon_*` 为什么加载完还活着？

列表里除了 `cleanup_module`/`hello_3_exit`/`hello3_stop`/`hello3_log_info`/`__this_module`，还明晃晃地列着 6 个 `t Io_Writer_*`、4 个 `r __anon_*` 和 `r _note_8`/`_note_9`。这不是断言漏了，而是**正好揭示了 `linksection` 的作用边界**（以下全部由 `.ko` 反汇编、重定位表与符号表实证）：

1. **先认清剩下的 12 个非卸载符号都是谁**（地址均取自 `readelf -sW`）：
   - `r __anon_1566`：`.rodata+0x0`，2 字节，内容是 `0a 00` = 字符串 `"\n"`（格式化串末尾换行部分）。
   - `r __anon_1277`：`.rodata+0x8`，13 字节，内容是 `"Hello, world "`（Zig 字符串字面量是 `[]const u8` 切片，**不带 NUL**，故大小恰好 13；后面 `0x15..0x20` 是填充零）。
   - `r __anon_1142`：`.rodata+0x20`，32 字节 = **4 个 8 字节函数指针**，正是 `std.Io.Writer.VTable`！对照 0.17.1 `lib/std/Io/Writer.zig` 的 `VTable` 字段顺序（`drain`、`sendFile`、`flush`、`rebase`）和 `.rela.rodata` 的 4 条 `R_X86_64_64` 重定位，4 个槽位严丝合缝：
     - `+0x20`（`drain`）→ `.text+0x210` = `Io_Writer_fixedDrain__1466`
     - `+0x28`（`sendFile`）→ `.text+0x0` = `Io_Writer_unimplementedSendFile__1465`（重定位符号写的是节符号 `.text` + 偏移 0）
     - `+0x30`（`flush`）→ `.text+0x40` = `Io_Writer_noopFlush__1394`
     - `+0x38`（`rebase`）→ `.text+0x20` = `Io_Writer_failingRebase__1461`
   - `r __anon_981`：`.rodata+0x40`，18 字节，内容是 `"Goodbye, world 3\n\0"`（17 字符 + NUL，这是 Zig 为 `hello3_log_info` 的哨兵指针参数生成的带 NUL 结尾字符串字面量；被 `.text` 里 `hello3_stop` 的 `mov` 指令引用）。
   - `_note_8`、`_note_9`：`.note.gnu.build-id`（36B）与 `.note.Linux`（48B）的 ELF note 段起始标记符号。
   - 另外 6 个 `t Io_Writer_*` 全在常驻 `.text`：`0x00` `unimplementedSendFile`、`0x20` `failingRebase`、`0x40` `noopFlush`、`0x60` `writeAll`、`0x130` `splatByteAll`、`0x210` `fixedDrain`。
2. **为什么 `hello3_start` 被回收了，它调用的 `Io_Writer_*` 却留在 `.text`？**
   - **直接原因**：`linksection(".init.text")` **只贴在 `hello3_start` 这一个函数定义上，不会传染给它调用的函数**。`std.mem.printSentinel` 及其内部实例化的 `std.Io.Writer` 方法在 Zig 源码里都没写 `linksection`，所以 Zig C 后端生成的 C 定义里没有 `zig_linksection_fn`，内核 gcc 自然把它们放进默认的 `.text`。
   - **为什么链接器也没顺手删掉它们？** 因为它们在编译 `host.c` 这个翻译单元时还被 `hello3_start` 引用着（GCC 编译单个 `.o` 时不会删掉“同文件里有 `static` 函数调用它”的函数），而 Kbuild 把各 `.o` 用 `ld -r` 合并成 `hello-3.o` 时**没有把 `.text` 拆成单函数小节再做 `--gc-sections` 级别的逐函数垃圾回收**（所有存活函数都在同一个 `.text` 节里）。于是 `hello3_start` 所在的 `.init.text` 被内核释放后，这 6 个 `.text` 里的 `Io_Writer_*` 依然留在模块常驻内存里、留在 kallsyms 里。
3. **铁证：释放 init 后，已经没有任何常驻代码调用它们了**。解析 `.ko` 全部非调试重定位节，指向这 6 个函数代码地址的重定位只有两类：
   - **`.rela.init.text` 里的 3 次直接 `call`**（重定位偏移 `+0x84`、`+0x1a1`、`+0x1c0`）：全部指向 `Io_Writer_writeAll__1410`（目标 `.text+0x60`；`readelf` 打的 `R_X86_64_PC32` 加数是 `0x5c`，加上指令末尾相对位移差的 `+4` 正好落在 `0x60`）。反汇编 `.init.text` 也能看到这 3 处 `call` 分别对应写 `"Hello, world "`（`edx=0xd`=13 字节）、写栈上格式化出的十进制数字字符（`3`）、写 `.rodata+0x0` 处的 `0a 00`（**`edx=2` = 2 字节**——多出来的那个 `00` 正是 5.2 节 `mem.zig:5278` `format ++ [1]u8{sentinel}` 追加到格式串末尾的 `NUL` 哨兵，它把换行符 `"\n"` 和这个哨兵字节一起写进了 `buf`！随后 `hello3_start` 把 `buf` 首地址传给 `hello3_log_info`，由 C 侧 `_printk("\x016%s", buf)` 遇到 `buf[15]` 的 NUL 停止，所以终端看到的就是干净的 `"Hello, world 3\n"`——`.rodata` 的 2 字节内容、寄存器立即数 `2`、`printSentinel` 源码三者完全闭环）。`hello3_start` 的地址加载 vtable 指令（`+0x68` 重定位 → `.rodata+0x20` 的 `__anon_1142`）也在 `.init.text` 里！
   - **`.rela.rodata` 里 `__anon_1142` vtable 的 4 个槽位指针**：如上所述指向 `fixedDrain`、`unimplementedSendFile`、`noopFlush`、`failingRebase`——但这个 vtable 自己在常驻代码里没有任何引用者（唯一引用它的 `mov` 在已释放的 `hello3_start` 里）！
   - 至于 `splatByteAll`（`.text+0x130`），它甚至不在这 4 槽 vtable 里：在 `.ko` 非调试重定位中，没有任何代码 `call` 它、也没有普通数据表指向它的入口（它的地址只被 `__mcount_loc`、`return_sites`、`retpoline_sites` 这些内核 ftrace/返回补丁/retpoline 元数据表记录覆盖，那些表在加载时用于代码补丁，不是运行期调用者）。它在 `host.c` 里的调用者是 `alignBuffer__1428`（本例固定格式没有对齐填充需求，GCC `-O2` 把 `alignBuffer`/`alignBufferOptions`/`printIntAny` 整条调用链优化掉了），而 `splatByteAll` 函数体本身留在了 `.text` 中。

   **一句话总结这 17 个 kallsyms 常驻符号**：`hello3_start` 和 `hello3_data` 确实进了 init 专属节并被内核**连页释放**；而 `.init.text` 主动调用的普通 `.text` 辅助函数、`.rodata` 字符串与 vtable、`.data` UBSan 元数据属于“核心常驻区”，内核的 init 回收机制只按 `.init.*` 节边界释放，不会替你去 `.text`/`.rodata`/`.data` 里做函数级清扫。如果驱动对这点常驻体积很在意，用 5.4 节末尾提到的 `pr_info` 整数封装方案即可完全绕开 `Io_Writer` 家族。

### 7.3 运行期证据二：用 `/proc/vmallocinfo` 证明 `.init.text` / `.init.data` 的物理页真的被释放了

有人会问：kallsyms 里找不到符号，会不会只是“符号被隐藏了”，而内存其实还没释放？
为了把这个问题查到底，我们同时检查了 `/sys/module/hello_3/sections/` 和 `/proc/vmallocinfo`：

1. **`/sys/module/hello_3/sections/` 记录的是加载时的节地址，属于静态记录（即使那块内存后来被释放，这个 sysfs 文件里仍存着旧数字）**。`run-qemu.sh` 本次实测读到：
   - `.init.text` = `0xffffffffc09ac000`
   - `.init.data` = `0xffffffffc09ad000`
   - `.exit.text` = `0xffffffffc09a737b`
   （**警告：sysfs 里还能看到 `.init.text` 的文件不代表那块内存还能读！它记录的是历史地址，对应页面已被解除映射/释放，千万不要拿这个地址去读内核内存。**）

2. **`/proc/vmallocinfo` 实时列出内核当前所有有效的 vmalloc 分配区间**（内核加载模块的代码拷贝函数是 `move_module`，所以模块的内存分配行都带 `move_module+...` 字样）。我们用 `sudo python3` 解析每一行 `0x起点-0x终点` 的半开区间 `[lo, hi)`，判断上面三个地址是否落在**当前仍然存活**的 `move_module` 区间里，真实输出：

```text
.init.text  (sysfs recorded): 0xffffffffc09ac000 -> live move_module range: None
.init.data  (sysfs recorded): 0xffffffffc09ad000 -> live move_module range: None
.exit.text  (sysfs recorded): 0xffffffffc09a737b -> live move_module range: 0xffffffffc09a7000-0xffffffffc09ac000   20480 move_module+0x23/0x170 pages=4 vmalloc N0=4
OK: .init.text and .init.data pages have been freed; .exit.text is still in live core memory.
```

看这三个数字的几何关系，非常有说服力：

- 当前**唯一活着的模块 `move_module` 内存区间**是 `[0xffffffffc09a7000, 0xffffffffc09ac000)`，行里第二个数字 `20480` 是虚拟跨度 `0x5000`（20 KiB），`pages=4` 表示其中只有 **4 个物理页**（16 KiB = `lsmod` 里的 16384 字节）被实际映射，剩下 `0x1000`（末尾 4 KiB `[0xffffffffc09ab000, 0xffffffffc09ac000)`）是 vmalloc 分配器在 core 数据末尾预留的**保护页（guard page，不占物理页）**。
- `.exit.text`（`0xffffffffc09a737b`）**正好落在这个存活区间的内部偏前端**（偏移 `0x37b` 处，紧跟 `.text` 之后，远在真实物理页范围内）。
- 而 `.init.text`（`0xffffffffc09ac000`）**恰好等于这个存活区间的右边界（半开区间 `[lo, hi)` 的 `hi`，不在区间内）**，`.init.data`（`0xffffffffc09ad000`）还在它后面一页。这揭示了内核加载器的真实分配方式：内核为 **core 布局和 init 布局分别调用 `module_alloc`（vmalloc）**——core 的 vmalloc 块占虚拟地址 `[0xc09a7000, 0xc09ac000)`（`0x4000` 数据页 + `0x1000` 保护页），init 的 vmalloc 块紧接其后从 `0xc09ac000` 开始（`.init.text` 在 `0xc09ac000`，`.init.data` 在 `0xc09ad000`）。初始化完成后内核把**整个 init vmalloc 块 `vfree` 释放**，于是 `/proc/vmallocinfo` 里 init 的那条分配记录彻底消失，只剩 core 自己的这一条 `[0xffffffffc09a7000, 0xffffffffc09ac000)`——core 的右端点 `0xc09ac000` 本来就是它自己的分配边界（不是被压缩过去的），而 init 旧地址因为整块释放而全部落在任何存活区间之外。这也从侧面解释了为什么加载时明明 init 代码+数据只有 600 字节，释放的却是独立按页分配的一整块 init 内存。

### 7.4 把常驻代码的运行时地址串成一条线（字节级精确）

这次加载（或同版本布局）在 `/proc/kallsyms` 和 sysfs 里的真实地址还能拼出常驻核心内存的精确排布：

```text
ffffffffc09a7000  ┬─ .text 起点（0xffffffffc09a7000）
                  │   ... 前面是 Io_Writer_* 等常驻辅助代码 ...
ffffffffc09a7360  ├─ hello3_stop（.text 内偏移 0x360，大小 0x1b = 27 字节）
ffffffffc09a737b  ├─ hello_3_exit == cleanup_module == .exit.text 起点
                  │   （.text 终点 0xc09a7000 + 0x37b = 0xc09a737b，严丝合缝！大小 0xf = 15 字节）
ffffffffc09a738a  ├─ hello3_log_info（.text.unlikely 起点，30 字节 = 0x1e）
                  │   （.exit.text 终点 0xc09a737b + 0xf = 0xc09a738a，再次严丝合缝！）
0xffffffffc09ac000╌┼╌╌ 以下是已释放的 init 区（曾经住着 .init.text 与 .init.data）╌╌
```

这用纯地址算术直接证明了：**`.exit.text` 并没有被丢掉，它和 `.text`、`.text.unlikely` 肩并肩住在同一块常驻内存里，一直活到 `rmmod` 被调用。**

### 7.5 三连对照实测：`hello-1-zig` vs `hello-2-zig` vs `hello-3-zig`

为了让你直观看到“标注决定回收”的威力，我们在同一次会话里依次 `insmod` 这三个已经编好的 `.ko`，在 `insmod` 刚返回、`rmmod` 之前抓 kallsyms 与 sysfs（筛选入口/初始化函数与相关符号）：

| 模块（目录） | `insmod` 后存在的节（sysfs 节属性） | 仍在 kallsyms 里的关键符号（实测） | 消失的 init 符号（实测） |
| --- | --- | --- | --- |
| `hello1`（`hello-1-zig`） | 无 `.init.text`、无 `.exit.text` | **`init_module`**、`cleanup_module` | 无（`init_module` 在普通 `.text`，**不回收**） |
| `hello_2`（`hello-2-zig`） | `.init.text`、`.exit.text` | `cleanup_module`、**`hello2_start`**（Zig 体在 `.text` 留下了） | `init_module`、`hello_2_init`（只有 C 的 `__init` 入口被回收） |
| **`hello_3`（`hello-3-zig`）** | `.init.text`、**`.init.data`**、`.exit.text` | `cleanup_module`（以及 `hello3_stop` 等常驻符号） | **`init_module`、`hello_3_init`、`hello3_start`、`hello3_data` 全部消失** |

这张表把三课的演进讲透了：
- `hello-1`：老式写法不用 `__init`，所有代码都常驻到 `rmmod`。
- `hello-2`：只给 C 壳加了 `__init`，虽然 C 入口本身回收了，但干活的 Zig 函数还留在 `.text` 里常驻。
- `hello-3`：引入 `__initdata` 数据，并让**引用它的 Zig 初始化函数也进入 `.init.text`**——初始化入口（C 的 `hello_3_init`/`init_module`）、Zig 初始化主体（`hello3_start`）和初始化数据（`hello3_data`）作为一个整体被彻底回收，不再有任何 init 符号留在 kallsyms 里（常驻区里剩下的只有卸载链路与留在普通 `.text`/`.rodata` 里的辅助函数和常量，后者为什么留下见 7.2 节末分析）。这就是 lkmpg 这一节“用 `__init` / `__initdata` 节省内核内存”最实在的落地。

### 7.6 对照 lkmpg 原文表述：哪里要补充说明

`lkmpg.tex` 这一小节（第 666–680 行，`\label{sec:init_n_exit}`）的英文原文如下（逐字摘录 LaTeX 源码，`\cpp|...|` 是书中用来排版 C 标识符的宏，对应我们的 `` `...` ``）：

```latex
The \cpp|__init| macro causes the init function to be discarded and its memory freed once the init function finishes for built-in drivers.
For loadable modules, \cpp|__init| still places the function into an init-only section, \cpp|do_free_init| may still be observable during module loading even without \cpp|__init|.
If you think about when the init function is invoked, this makes perfect sense.

There is also an \cpp|__initdata| which works similarly to \cpp|__init| but for init variables rather than functions.

The \cpp|__exit| macro causes the omission of the function when the module is built into the kernel, and like \cpp|__init|, has no effect for loadable modules.
Again, if you consider when the cleanup function runs, this makes complete sense; built-in drivers do not need a cleanup function, while loadable modules do.
```

读这段时别被绕晕，结合头文件注释与我们在 **x86-64 / `5.15.0-217-generic` 可加载模块（`=m`）上的实测**，把“书上的一般性表述”和“本机的具体行为”分开理解最准确：

1. **书上强调的内建（built-in）与可加载（loadable）差异是对的**：`__init` 把函数放进 init-only 节（原文明说 `places the function into an init-only section`），内建驱动用完即丢弃释放；对可加载模块，原文也说 `do_free_init` “may still be observable during module loading”（内核确实在加载流程里调用 `free_init_module`/`do_free_init` 一类的释放逻辑——之所以用 `may`，是因为不同架构/内核版本对模块 init 内存的处理细节不完全相同，头文件 `init.h:48–49` 注释也写着 `although not all archs will actually discard it in modules`）。而在**本机这个具体内核上，可加载模块的 `.init.text` 和 `.init.data` 确实都被真实回收了**（证据：kallsyms 中 init 符号集体消失 + `vmallocinfo` 存活 `move_module` 区间右端点收缩到 `.init.text` 旧起点之前），并且这一切发生在 **`insmod` 系统调用返回给用户态之前**。
2. **关于 `__exit` 原文说的 “has no effect for loadable modules”，要结合上下文理解**：紧接着的下一行原文就解释了它的理由——`built-in drivers do not need a cleanup function, while loadable modules do`（内建驱动不可卸载、不需要清理函数，所以退出代码可在链接/启动时省略 `omission`；可加载模块需要卸载清理函数）。这里的 “no effect” 指的是**“不会因为标了 `__exit` 就把可加载模块的退出函数提前丢弃掉”**，而不是“连放进 `.exit.text` 节的节归属效果都没有”。从宏定义看它明确做了 `__section(".exit.text")`，我们也在 `.ko` 和运行时地址里亲眼看到 `hello_3_exit`/`cleanup_module` 落在独立的 `.exit.text` 节并保留到 `rmmod` 执行。
3. **宏里的 `__exitused` 差异也印证了这一点**：非 `MODULE`（内建）时 `__exitused` 展开为 `__used`，防止编译器把看似没人直接调用的内建退出函数当死代码删掉（之后由链接脚本决定是否丢弃 `.exit` 节）；`MODULE` 时可加载模块的退出函数通过 `init_module`/`cleanup_module` 等机制被内核找到并保留到卸载，所以 `__exitused` 为空。结论：**对 `=m` 模块，`__init`/`__initdata` 的 init 节会被回收，`__exit` 的 `.exit.text` 会一直常驻到 `rmmod` 执行完毕**——这三点我们全部用本机数据验证过了。

---

## 8. Zig 源码与生成的 C 对照、构建链路与踩坑记录

### 8.1 构建链路六步（`./build.sh [--vm]`）

```text
[1/6] zig 0.17.1 build-obj -ofmt=c ... zig/host.zig -femit-bin=build/module/host.c
[2/6] python3 tools/check_externs.py build/module/host.c c/hello3.h ... hello3_
      → 比对 host.c 中全部 zig_extern（hello3_start、hello3_stop、hello3_log_info）
        与 c/hello3.h 的参数/返回宽度：3 个全部一致
[3/6] 打包 build/module（Makefile, compiler, Kbuild, c/, zig-kernel/, zig.c）到客户机
      /home/ubuntu/lkmpg_hello3，执行客户机 Kbuild（内核 gcc 编译 main.o、kernel_ops.o、zig.o）
      → 随后扫描 kbuild.log，若出现 Section mismatch 立即 FATAL（exit 1）
[4/6] objdump -d 反汇编 .ko → python3 tools/check_frames.py 查栈帧上限；
      另用 grep 查 xmm/ymm/zmm 寄存器确保 0 条 SSE/AVX/FPU 指令（内核普通代码禁用 FPU）
[5/6] python3 tools/check_entry.py：别名、LOCAL/GLOBAL、.init.text/.init.data/.exit.text/.text
      归属、.init.data 原始初值字节 = 03 00 00 00
[6/6] 产出 build/hello-3.ko
```

`Kbuild` 内容：

```makefile
obj-m := hello-3.o
hello-3-y := c/main.o c/kernel_ops.o zig.o

CFLAGS_zig.o := -I$(src)/zig-kernel
CFLAGS_zig.o += $(foreach quiet,unused-variable unused-but-set-variable unused-const-variable unused-function \
		declaration-after-statement \
		builtin-declaration-mismatch incompatible-library-redeclaration undef,\
	$(call cc-disable-warning,$(quiet)))
```

相比 hello-2 的 `Kbuild` 逻辑完全一样，只在注释里特别点明：本例 `CFLAGS_zig.o` 里的 `unused-function` 尤其有用——因为 `std.mem.printSentinel` 会让 `stage2_c` 在 `host.c` 里生成十几个 `static` 的 `Io_Writer_*` 辅助函数定义（`host.c` 里能看到 `Io_Writer_splatByte__1416`、`Io_Writer_writeSplat__1386`、`Io_Writer_alignBuffer__1428`、`Io_Writer_noopFlush__1394` 等）。对本次固定格式化路径来说，其中一些 `static` 函数定义在 C 调用图上没有被走到（例如 `splatByte`/`writeSplat` 在最终 `.ko` 里连符号都没留下），GCC 的 `-Wunused-function` 检查正是针对这类“本翻译单元内未被使用的 `static` 函数定义”报警的。只针对自动生成的 `zig.o` 关掉它，可以避免客户机构建把这类生成代码的告警刷满屏；手写的 `c/main.c` 和 `c/kernel_ops.c` 依然享受完整的内核告警检查。

`zig-as-c` 参数（与 hello-2 完全一致，保证内核环境安全）：

```text
build-obj
-ofmt=c
-target
x86_64-linux-none
-mcpu=x86_64-sse-sse2-mmx-x87
-mno-red-zone
-fno-stack-check
-O
ReleaseSmall
```

要点回顾（详见 hello-1/2 README，这里简述）：
- `-mcpu=x86_64-sse-sse2-mmx-x87`：前导 `-` 表示**关闭** SSE/SSE2/MMX/x87 浮点/SIMD 特性，防止编译器生成 `xmm` 寄存器或 `memcpy` 内联向量指令（Linux 内核普通代码严禁随意动 FPU 寄存器，否则会破坏用户进程浮点上下文）。
- `-mno-red-zone`：关掉 x86-64 用户态 ABI 的 128 字节栈底红区（内核中断随时可能覆盖 `rsp` 下方的红区）。
- `export fn` 写 `callconv(.c)`：使用平台标准 C ABI（x86_64 Linux 即 `sysv_abi`），和内核 gcc 调用方一致；虽然 `export` 默认就是 `.c`，显式写出更清晰。不要用 `.kernel`（那是 GPU 核函数约定）。

### 8.2 本次真实踩到/验证的坑汇总

1. **Zig 0.17.1 格式化函数改名**：`std.fmt.bufPrintZ` 不存在（报 `struct 'fmt' has no member named 'bufPrintZ'`），`std.fmt.bufPrintSentinel` 已标 `Deprecated`；正确新写法是 **`std.mem.printSentinel(&buf, fmt, args, 0)`**。Zig 0.x 版本间 `std` API 变动快，遇到编译报错先 grep 本机 `/home/reborn/.zvm/0.17.1/lib/std/` 源码，比查旧博客靠谱得多。
2. **`linksection` 的位置与写法**：变量在类型后（`var x: c_int linksection(".init.data") = 3;`），函数在参数列表后、`callconv` 前（`export fn f() linksection(".init.text") callconv(.c) c_int`）。写错位置直接编译失败；写对位置后，`-ofmt=c` 会生成 `zig_linksection` / `zig_linksection_fn` 宏，经 `zig.h` 展开为 `__attribute__((section(...)))`。
3. **`modpost` 的 Section mismatch 在本机内核默认配置下只是 WARNING**（客户机 `auto.conf` 里 `CONFIG_SECTION_MISMATCH_WARN_ONLY=y`，故 `Makefile.modpost` 不给 modpost 传 `-E`）：反向实验里去掉 `hello3_start` 的 `linksection(".init.text")` 后，`make modules` 依然退出码 0 并产出了 `hello-3.ko`！必须像本例 `build.sh` 一样额外扫描日志把它升级为失败，否则 `insmod` 就把隐患带进内核了。
4. **不写 `linksection` 还可能被 `-O2` 直接优化没**：反向实验 ② 去掉变量的 `linksection` 后，GCC 把从不修改的 `static int = 3` 常量折叠消除，`.init.data` 节直接消失，而 modpost 对此 **0 警告**（因为 `.init.text` 不依赖 `.init.data` 了，引用合法）。靠 `check_entry.py` 断言 `OBJECT` 符号在 `.init.data` 且初值为 `3` 才能抓全。
5. **把例子目录复制到仓库外（如 `/tmp`）跑实验时要传 `LKM_DEMO_ROOT`**：脚本默认从所在目录向上找 `start-vm.sh` 定位 `qemu-lkm-demo` 根目录；复制到 `/tmp` 后找不到，`LKM_DEMO_ROOT` 会退化到 `/`，报真实错误 `build.sh --vm: missing //run/ssh_config`。显式传 `LKM_DEMO_ROOT=/home/reborn/qemu-lkm-demo` 即可（本例第 4 章反向实验就是这么跑的）。
6. **用 heredoc 写远端断言时注意 `$` 转义与 kallsyms 行尾模块名**：外层 `ssh ... "bash -s" <<REMOTE` 是不加引号的 heredoc，正则行尾锚点 `$` 在脚本文件里要写成 `\$`（外层 bash 展开后远端收到单个 `$`）；查 `/proc/kallsyms` 时行尾带 `\t[hello_3]`，不能直接用 `符号名$` 匹配符号名，要用 `awk` 按第 4 字段等于 `[hello_3]` 过滤、再按第 3 字段精确匹配符号名。
7. **`run-qemu.sh` 带 `trap cleanup EXIT` 兜底卸载**：只要客户机测试块进入 insmod 阶段，后续任何一条断言失败退出都会触发 `trap`，自动 `rmmod hello_3`，保证失败重跑不会留一个脏模块卡住下一次加载。

---

## 9. 如何构建与运行 + 本环境实测结果汇总

### 9.1 一键运行与检查器自测

前置：QEMU 客户机已由 `qemu-lkm-demo` 启动（`run/ssh_config` 存在）。脚本会自动向上查找 `start-vm.sh` 定位 `qemu-lkm-demo` 根目录，无需宿主机 `sudo`。

```bash
cd /home/reborn/qemu-lkm-demo/lkmpg/hello-3-zig

# 三个静态/二进制检查器的自测（不依赖客户机）
python3 tools/check_externs.py --self-test
python3 tools/check_frames.py --self-test
python3 tools/check_entry.py --self-test

# 一键端到端（推荐）：
#   0. 检查 VM 可连、客户机有内核头/gcc/make
#   1. 构建（Zig 0.17.1 生成 host.c → check_externs → 客户机 Kbuild → MODPOST mismatch 硬门禁 → 栈帧/SIMD/check_entry）
#   2. insmod → 模块名/modinfo/dmesg("Hello, world 3") → kallsyms 消失与留存断言 → vmallocinfo 活区间断言
#   3. rmmod（带 trap 兜底）→ 断言卸载干净且 dmesg 新增行以 "Goodbye, world 3" 结尾
./run-qemu.sh

# 只构建不加载（宿主机 Zig 生成 C，客户机 Kbuild 编译检查）
./build.sh --vm
# 产出：build/hello-3.ko
```

手动进客户机观察：

```bash
ssh -F /home/reborn/qemu-lkm-demo/run/ssh_config lkm
cd /home/ubuntu/lkmpg_hello3
sudo insmod ./hello-3.ko
lsmod | grep hello_3                        # hello_3   16384   0
modinfo ./hello-3.ko                        # name: hello_3, license: GPL, description: ...
sudo dmesg | tail -n 3                      # 看到 Hello, world 3

# init 内存已被回收的证据：
sudo grep '\[hello_3\]' /proc/kallsyms       # 只有 cleanup_module / hello_3_exit / hello3_stop 等，没有 init_module / hello3_start
sudo cat /sys/module/hello_3/sections/.exit.text
sudo grep move_module /proc/vmallocinfo      # 查看当前存活的模块 vmalloc 区间（注意 .init.* 旧地址不在其中）

sudo rmmod hello_3                          # 或 sudo rmmod hello-3（连字符会被归一化）
sudo dmesg | tail -n 3                      # 看到 Goodbye, world 3
```

### 9.2 本环境实测结果汇总

- **环境**：宿主机 Zig `0.17.1`（`zig build-obj -ofmt=c`）+ QEMU 客户机 `5.15.0-217-generic` Kbuild + gcc `11.4.0`。
  Kbuild 构建日志里有一条温和提示（原文）：
  ```text
  warning: the compiler differs from the one used to build the kernel
    The kernel was built by: gcc (Ubuntu 11.4.0-1ubuntu1~22.04.3) 11.4.0
    You are using:           gcc (Ubuntu 11.4.0-1ubuntu1~22.04.5) 11.4.0
  ```
  内核自身是用 `11.4.0-1ubuntu1~22.04.3` 编的，而客户机 apt 后来把系统 gcc 更新到了同主版本的 `11.4.0-1ubuntu1~22.04.5`；`compiler` 脚本读取 `auto.conf` 的 `CONFIG_GCC_VERSION=110400`（主版本 `11`）与 `CONFIG_CC_VERSION_TEXT="gcc ..."`（取首词 `gcc`），确认 `gcc -dumpversion` 主版本同为 `11` 后输出 **`CC=gcc`**。Linux 内核模块 ABI 要求 gcc 主版本一致即可（`vermagic` 字符串为 `5.15.0-217-generic SMP mod_unload modversions`，不含 gcc 微补丁号），实测 `insmod` 无任何版本拒绝问题。另外日志末尾的 `Skipping BTF generation ... due to unavailability of vmlinux` 也是客户机只装了头文件没装 `vmlinux` 调试镜像时的正常提示，不影响 `.ko` 加载运行。
- **跨语言签名检查**（`check_externs.py`）：`3` 个跨边界函数（`hello3_start`、`hello3_stop`、`hello3_log_info`）全部匹配，前缀 `hello3_`。
- **MODPOST 节引用检查**：正常代码 **0 条 `Section mismatch` 警告**；去掉 `hello3_start` 的 `linksection(".init.text")` 后真实触发 modpost 警告并被 `build.sh` 拦截（退出码 `1`）。
- **栈帧检查**（`check_frames.py`）：读到 `11` 个函数，最大栈帧 **`hello3_start` 208 字节**（上限 `CONFIG_FRAME_WARN=1024` 字节），远低于 x86-64 内核 16 KiB 栈容量。
- **FPU/SIMD 检查**：`objdump -d` 中 SSE/AVX 向量寄存器（`xmm`/`ymm`/`zmm`）指令 **0** 条。
- **ELF 节与符号检查**（`check_entry.py`）：
  - `init_module` ≡ `hello_3_init`（`.init.text` 节 5，偏移 `0x0`，`LOCAL`/`GLOBAL` 配对）；
  - `cleanup_module` ≡ `hello_3_exit`（`.exit.text` 节 7，偏移 `0x0`，`LOCAL`/`GLOBAL` 配对）；
  - `host_hello3_data__217` 为 `LOCAL OBJECT`、大小 4 字节、在 `.init.data`（节 25）、文件内初值字节 `03000000`（整数 `3`）；
  - `hello3_start` 在 `.init.text`（节 5），`hello3_stop` 在 `.text`（节 3），全部 PASS。
- **客户机运行断言**（`run-qemu.sh`，真实退出码 `0`）：
  - 模块名统一为 `hello_3`（`lsmod`、`modinfo -F name`、`/sys/module/hello_3`），license `GPL`。
  - `insmod` 后新增 dmesg 精确包含以 `Hello, world 3` 结尾的行；`rmmod` 后新增 dmesg 精确包含以 `Goodbye, world 3` 结尾的行。
  - 加载后 `init_module`、`hello_3_init`、`hello3_start`、`hello3_data` 均从 `/proc/kallsyms` 消失，而 `cleanup_module`、`hello_3_exit`、`hello3_stop`、`hello3_log_info` 全部留存。
  - `/proc/vmallocinfo` 验证 `.init.text` 和 `.init.data` 的 sysfs 记录地址均不在任何存活的 `move_module` 区间内（页面已释放），而 `.exit.text` 地址在存活区间内。
  - `rmmod` 后 `lsmod` 与 `/sys/module/hello_3` 均消失，客户机无残留模块。
- **两个反向实验均已真实复跑验证**：① 去掉 `hello3_start` 的 `linksection(".init.text")` → modpost 报 `Section mismatch` 但 `make` 成功，`build.sh` 门禁 FATAL 拦截（`NEG1_EXIT=1`）；② 去掉 `hello3_data` 的 `linksection(".init.data")` → modpost 报 0 warnings，但变量被 GCC `-O2` 常量折叠消除，`check_entry.py` 报错退出（`NEG2_EXIT=1`）。

---

## 10. 下一步：hello-4（模块许可证与文档元数据）

`hello-4` 进入书的下一小节 *Licensing and Module Documentation*（`lkmpg.tex:682` 起）。原例 `examples/hello-4.c`（共 24 行）已经核对过，内容很聚焦：

- 在文件靠前位置写三个模块元数据宏（不再只放在末尾）：
  - `MODULE_LICENSE("GPL");`
  - `MODULE_AUTHOR("LKMPG");`
  - `MODULE_DESCRIPTION("A sample driver");`
- 入口/出口函数改回另一组自定义名字并带 `__init`/`__exit`：`static int __init init_hello_4(void)` 与 `static void __exit cleanup_hello_4(void)`，打印 `"Hello, world 4\n"` 和 `"Goodbye, world 4\n"`。
- 用 `module_init(init_hello_4); module_exit(cleanup_hello_4);` 注册。

对应知识点主要是：这些宏如何把字符串写进 ELF 的 **`.modinfo`** 节，`modinfo` 工具怎样把它们解析成 `license:` / `author:` / `description:` 字段，以及许可证字符串（书上列出 `"GPL"`、`"GPL v2"`、`"GPL and additional rights"`、`"Dual BSD/GPL"`、`"Dual MIT/GPL"`、`"Dual MPL/GPL"`、`"Proprietary"` 等）如何影响内核污染标志（`taints kernel`）和 GPL-only 符号的访问。届时可以用 `readelf -p .modinfo` 直接看 `.ko` 里的字符串表，并对照测试非 GPL 许可证时 `insmod` 后 dmesg 里的 taint 提示。
