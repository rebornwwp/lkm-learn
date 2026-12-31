# hello-1（Zig 实现）—— 最简单的内核模块（原例固定名 `init_module`/`cleanup_module` 写法）

对应 lkmpg 原例：[`examples/hello-1.c`](../../../lkmpg/examples/hello-1.c)｜书章节：Getting Started → Hello World（<https://sysprog21.github.io/lkmpg/>）

本目录（`qemu-lkm-demo/lkmpg/hello-1-zig/`）用 **Zig 0.17.1** 复现 hello-1，沿用同仓库 `zig-lkm` 验证过的 **Zig → C → Kbuild** 链路。
约定：**一个例子一个目录**（本目录 `hello-1-zig/`，`hello-2-zig/`、`chardev-zig/` 依此类推，均放在 `qemu-lkm-demo/lkmpg/` 下，各自独立自包含）。
lkmpg 上游克隆（参考书 + 纯 C 原例）单独留在 `/home/reborn/lkmpg`，不并入本仓库。

> **本实现与 `hello-2-zig` 的关键区别（也是刻意保留的对照）**：
> 本目录**忠实还原原例 `hello-1.c` 的老式固定名写法**——不用 `module_init`/`module_exit` 宏，不加 `__init`/`__exit`，
> 直接由 **Zig 导出全局函数 `init_module` 和 `cleanup_module`**，因此**连 C 入口包装函数都不需要**。
> 而 `../hello-2-zig` 用 `module_init`/`module_exit` 宏 + 自定义函数名（`hello_2_init`/`hello_2_exit`），入口包装留在 C。
> 两种写法在同一个 QEMU 客户机上都已实测跑通，差别在第 4、5 节用 ELF 和 `/proc/kallsyms` 做了硬核对照。

---

## 1. hello-1 教什么

最简单的内核模块只有两件事：

- **加载时**（`insmod`）调用“启动”函数 `init_module()`，打印 `Hello world 1.`；
- **卸载时**（`rmmod`）调用“清理”函数 `cleanup_module()`，打印 `Goodbye world 1.`。

关键知识点：

1. **两个入口函数**：老式写法用固定名 `init_module()` / `cleanup_module()`（函数名本身就是约定，内核按符号名找它）；自内核 2.3.13 起可用任意函数名 + `module_init()`/`module_exit()` 宏指定（`hello-2` 学习）。
   - lkmpg 原文提醒：老式 `init_module()`/`cleanup_module()` 写法在 **6.15** 起、开启了 IBT（间接分支跟踪）的 x86 系统上已被弃用（上游 commit `4fab2d76`，会导致构建失败）。本实验客户机是 **5.15.0-217-generic**，完全支持；学它是为了读懂海量存量代码并与 hello-2 的宏写法对照。
2. **`pr_info` 写的是内核日志环形缓冲区，不是终端**：要用 `dmesg` 或 `journalctl -k` 看，`insmod` 本身不回显到终端。
3. **`MODULE_LICENSE("GPL")` 必须有**：否则内核被标记 tainted，且无法使用 GPL-only 导出符号。它是内核宏，必须留在 C 文件里（本例放在 `c/module_info.c`）。
4. **启动函数返回 `0` = 成功**；返回非 `0` = 失败，模块不会被加载。清理函数负责撤销启动做过的事。
5. **模块文件名与内核模块名**：本例按 `hello1.ko` 命名（无连字符），加载后内核模块名就是 `hello1`（`lsmod`、`/sys/module/hello1`、`rmmod hello1` 一致）。若文件名带 `-`（如 hello-2 的 `hello-2.ko`），内核模块名会把 `-` 变成 `_`（详见 `../hello-2-zig/README.md` 第 5.1 节实测）。

---

## 2. 原始 C 版 vs Zig 版：函数名与签名完全对齐

### 2.1 原始 C 版（`examples/hello-1.c` 逐字全文，20 行）

```c
/*
 * hello-1.c - The simplest kernel module.
 */
#include <linux/module.h> /* Needed by all modules */
#include <linux/printk.h> /* Needed for pr_info() */

int init_module(void)
{
    pr_info("Hello world 1.\n");

    /* A nonzero return means init_module failed; module can't be loaded. */
    return 0;
}

void cleanup_module(void)
{
    pr_info("Goodbye world 1.\n");
}

MODULE_LICENSE("GPL");
```

### 2.2 Zig 版直接导出这两个入口（`zig/host.zig` 核心部分）

```zig
const std = @import("std");
const kernel = @import("kernel.zig");

pub const panic = std.debug.no_panic;

export fn init_module() callconv(.c) c_int {
    kernel.log.info("Hello world 1.\n");
    return 0;
}

export fn cleanup_module() callconv(.c) void {
    kernel.log.info("Goodbye world 1.\n");
}
```

**这里为什么写 `callconv(.c)`？**
`callconv` 用来指定函数的**调用约定**（参数放哪些寄存器/栈、谁清理栈、返回值怎么传）。内核用 gcc 按 C 调用约定编译和调用模块入口，所以 Zig 导出的入口也必须用同一套约定：`.c` 表示“当前目标平台的标准 C ABI”（在 x86_64 Linux 上即 `x86_64_sysv`，我们 `-ofmt=c` 链路里会生成 `__attribute__((sysv_abi))`，与内核 gcc 默认一致）。其实 `export fn` 不写 `callconv` 默认也是 `.c`，显式写出来只是让跨边界约定一目了然。注意 `.kernel` 这个名字是 **GPU 计算核函数**约定，跟 Linux 内核模块无关，这里不能用。

逐项对应原例：

| 特征 | 原例 `hello-1.c` | 本目录 Zig 版 |
| --- | --- | --- |
| 入口函数名 | `init_module` / `cleanup_module` | `init_module` / `cleanup_module`（`export fn` 直接导出同名 C ABI 符号） |
| 链接属性 | 非 `static`（全局可见） | 非 `static`（Zig `export` 默认生成全局符号，`nm` 为大写 `T`，`readelf` 为 `GLOBAL`） |
| `__init` / `__exit` 节标记 | 无 | 无（两个函数都在普通 `.text` 节） |
| `module_init` / `module_exit` 宏 | 无 | 无 |
| 打印文本 | `"Hello world 1.\n"` / `"Goodbye world 1.\n"` | 完全相同（经 C 薄封装 `hello1_log_info` 输出，前面带 `hello1: ` 前缀） |
| `MODULE_LICENSE("GPL")` | 有 | 有（放在 `c/module_info.c`） |

**为什么这里 Zig 能直接导出 `init_module`，而 hello-2 却需要 C 包装？**
- hello-2 用 `module_init(hello_2_init)`，宏展开含 `__attribute__((alias("hello_2_init")))`，**`alias` 要求目标符号在同一个 C 编译单元里定义**，所以不能直接别名到 `zig.o` 里的 Zig 函数（详见第 6 节坑 1）。
- 本例**根本不用 `module_init` 宏**！内核头 `<linux/module.h>`（第 76–77 行）只是声明了外部符号原型：
  ```c
  extern int init_module(void);
  extern void cleanup_module(void);
  ```
  modpost 自动生成的 `hello1.mod.c` 引用这两个 `extern` 符号来填 `__this_module`：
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
  ```
  到最终链接 `hello1.ko` 时，链接器把 `hello1.mod.o` 里的未定义引用 `init_module`/`cleanup_module` 直接解析到 **`zig.o` 导出的同名函数**！普通跨目标文件符号链接没有任何“同编译单元”限制，于是 C 入口胶水层被彻底省掉了。

> 注：`zig.c`（编译 `host.c` 的 C 翻译单元）只 `#include <linux/types.h>`，不包含 `<linux/module.h>`，所以 Zig 生成的 `int init_module(void)` 定义不会与头文件声明冲突；两边签名本来就完全一致。

---

## 3. 文件分工与数据流

| 文件 | 角色 |
| --- | --- |
| `zig/host.zig` | **模块入口与业务逻辑**：直接 `export fn init_module` / `cleanup_module`，调用 `kernel.log.info` 打印 |
| `zig/kernel.zig` | Zig 侧内核视图：`extern fn hello1_log_info` + `log.info` 别名（不导入内核头） |
| `c/kernel_ops.c` | 薄 C 封装：`hello1_log_info` 里调 `pr_info("hello1: %s", msg)`（把 `pr_info` 宏留在 C） |
| `c/module_info.c` | **只放模块元数据宏**：`MODULE_LICENSE` / `MODULE_DESCRIPTION` / `MODULE_AUTHOR`，没有任何入口函数 |
| `c/hello1.h` | C↔Zig 模块内部跨边界原型（统一 `hello1_` 前缀，供 `check_externs.py` 校验宽度；入口符号不在此声明，它们属于内核 ABI） |
| `Kbuild` | `obj-m := hello1.o`，`hello1-y := c/module_info.o c/kernel_ops.o zig.o` |
| `zig.c` | 包装 `host.c`：`#include <linux/types.h>`、`#undef noinline`、`#define __STDC_NO_ATOMICS__ 1` |
| `Makefile` / `compiler` / `zig-as-c` | 与 `zig-lkm` 相同的 Kbuild 构建机制 |
| `zig-kernel/` | Zig 0.17.1 官方 `zig.h` + 6 个内核版标准头替身（仅供 `zig.o`） |
| `tools/check_externs.py` / `check_frames.py` | 跨边界签名宽度校验 / 栈帧 + FPU 校验（均带 `--self-test`） |
| `build.sh` / `run-qemu.sh` | 构建编排（5 步）/ 一键端到端验证（含 `nm`、kallsyms 驻留断言） |

数据流（注意：**入口直接在 Zig，中间没有 C 入口跳转**）：

```text
insmod ./hello1.ko
  → 内核读 __this_module.init（即符号 init_module，定义在 zig.o！）
  → Zig init_module()（.text）
      └─> kernel.log.info("Hello world 1.\n")
           └─> C hello1_log_info(msg)（c/kernel_ops.c）
                └─> pr_info("hello1: %s", msg) → 内核日志环 → dmesg

rmmod hello1
  → 内核读 __this_module.exit（即符号 cleanup_module，定义在 zig.o！）
  → Zig cleanup_module()（.text）
      └─> C hello1_log_info(msg) → pr_info("hello1: %s", msg) → dmesg
```

---

## 4. 构建清单与入口机制：Kbuild 怎么知道编哪些文件、从哪执行

这里要分清**两件不同的事**：① 编译哪些文件；② 加载后从哪个函数开始执行。

### 4.1 编译哪些文件：靠 Kbuild 的“清单”，没有“main.c 起点”

内核模块**没有“某个固定源文件是编译起点”这回事**。Kbuild 是**清单驱动**的，`Kbuild` 里明确列出：

```makefile
obj-m := hello1.o                                # 要造一个叫 hello1 的模块（hello1.ko）
hello1-y := c/module_info.o c/kernel_ops.o zig.o # 这个模块由这 3 个 .o 组成
```

- Kbuild 读到清单，就把 `c/module_info.c`、`c/kernel_ops.c`、`zig.c` **各编一遍**（`zig.c` 内部 `#include "host.c"`，即 Zig 生成的 C）。
- 它们是平等的独立编译单元，编完再链接到一起。**本例故意不放 `main.c`、把元数据文件命名为 `module_info.c`**，就是为了实证“文件名对内核构建系统毫无意义，清单列谁就用谁”。
- `module_info.c` 会被 gcc 传入 `-DKBUILD_BASENAME='"module_info"' -DKBUILD_MODNAME='"hello1"' -DMODULE` 等宏（在客户机 `c/.module_info.o.cmd` 实测可见）。

完整流水线：

```text
c/module_info.c ──gcc──> c/module_info.o ─┐
c/kernel_ops.c  ──gcc──> c/kernel_ops.o  ─┼─ld──> hello1.o（合成模块体）
zig.c(含 host.c)──gcc──> zig.o           ─┘         （Zig 的 init_module/cleanup_module 就在这里）
                                                         │
modpost 生成 hello1.mod.c ──> hello1.mod.o（含 __this_module 元数据）
                                                         │
                                     hello1.o + hello1.mod.o ──ld──> hello1.ko
```

### 4.2 从哪个函数开始执行：入口符号解析 → `__this_module.init` → 内核调用

普通程序入口是 `main()`；**内核模块没有 `main()`**。加载链条是：

1. modpost 生成的 `hello1.mod.c` 里 `.init = init_module`（`init_module` 来自 `<linux/module.h>` 的 `extern` 声明）；
2. Kbuild 最后 `LD [M] hello1.ko` 把 `hello1.o` 和 `hello1.mod.o` 链成可重定位 ELF，`hello1.mod.o` 中对 `init_module` 的重定位指向本模块 `.text` 中的 `init_module`；
3. `insmod` 时内核把 `.ko` 装载进内存、完成重定位，取出 `__this_module.init` 函数指针并调用它（`module_init` 宏路线殊途同归，也是把 `init_module` 符号填进 `.init`，见 `../hello-2-zig/README.md` 第 3、4 节）。

本例 `nm build/hello1.ko` 实测（按地址排序）：

```text
0000000000000000 T cleanup_module      ← 全局符号（大写 T），Zig 直接导出
0000000000000000 T hello1_log_info     ← C 日志封装（在 .text.unlikely，链接后并入 text 段）
0000000000000020 T init_module         ← 全局符号（大写 T），Zig 直接导出
```

`readelf -sW build/hello1.ko` 与 `readelf -SW` 实测节归属：

| 符号 | Bind | 类型 | 所在节 | 节内偏移 | 大小 |
| --- | --- | --- | --- | --- | --- |
| `cleanup_module` | `GLOBAL` | `FUNC` | `.text`（节号 3） | `0x0` | 27 字节 |
| `init_module` | `GLOBAL` | `FUNC` | `.text`（节号 3） | `0x20` | 29 字节 |
| `hello1_log_info` | `GLOBAL` | `FUNC` | `.text.unlikely`（节号 5） | `0x0` | 30 字节 |

注意：**整个 `.ko` 里根本没有 `.init.text` 和 `.exit.text` 节**（因为没写 `__init`/`__exit`）！

在客户机对 `zig.o` 做 `objdump -dr` 反汇编，能直接看到 Zig 生成的 `init_module` **亲手调用** `hello1_log_info`，没有任何中间跳板函数（节选关键指令与重定位项）：

```text
0000000000000000 <cleanup_module>:
   0: e8 00 00 00 00        call   5 <cleanup_module+0x5>     # R_X86_64_PLT32 __fentry__-0x4（内核 ftrace 插桩）
   5: 55                    push   %rbp
   ...
  10: e8 00 00 00 00        call   15 <cleanup_module+0x15>   # R_X86_64_PLT32 hello1_log_info-0x4 ← 直接调 C 日志封装
  15: 5d                    pop    %rbp
  16: e9 00 00 00 00        jmp    1b <cleanup_module+0x1b>   # R_X86_64_PLT32 __x86_return_thunk-0x4

0000000000000020 <init_module>:
  20: e8 00 00 00 00        call   25 <init_module+0x5>       # R_X86_64_PLT32 __fentry__-0x4
  25: 55                    push   %rbp
  ...
  30: e8 00 00 00 00        call   35 <init_module+0x15>      # R_X86_64_PLT32 hello1_log_info-0x4 ← 直接调 C 日志封装
  35: 31 c0                 xor    %eax,%eax                  # return 0（32 位异或清零 %eax）
```

---

## 5. 与 hello-2 的硬核运行期对照 + 生成 C 对照

### 5.1 `hello-1-zig`（原例写法）vs `hello-2-zig`（宏写法）实测对照

两者在同一台 QEMU 客户机（`5.15.0-217-generic`）上加载实测：

| 维度 | `hello-1-zig`（本目录，原例方式） | `hello-2-zig`（宏方式） |
| --- | --- | --- |
| 入口定义位置 | **Zig `export fn init_module`**（`zig.o`） | **C `static __init hello_2_init`**（`c/main.o`），经宏造 `init_module` 别名 |
| C 入口包装函数 | **无**（只需 `module_info.c` 放 license 等宏 + `kernel_ops.c` 包日志） | 有（`c/main.c` 的 `hello_2_init`/`hello_2_exit`） |
| 加载调用链 | 内核 → Zig `init_module` → C `hello1_log_info`（2 跳） | 内核 → C `hello_2_init` → Zig `hello2_start` → C `hello2_log_info`（3 跳） |
| `__init`/`__exit` 节 | 无，全在普通 `.text` | 入口在 `.init.text` / `.exit.text`，Zig 业务在 `.text` |
| **`insmod` 返回后查 `/proc/kallsyms`** | **`init_module` 和 `cleanup_module` 都还在！**（见下方实测） | **`init_module`/`hello_2_init` 已消失**（`.init.text` 随初始化完成被回收），只剩 `cleanup_module` |

`hello-1-zig` 在 `insmod` 成功后立即查 `/proc/kallsyms`（`run-qemu.sh` 每次都会自动断言）真实输出：

```text
ffffffffc09a7000 t cleanup_module	[hello1]
ffffffffc09a7020 t init_module	[hello1]
OK: init_module still resident in .text after insmod (no __init reclamation)
```

看运行地址也一目了然：`init_module`（`0xffffffffc09a7020`）与 `cleanup_module`（`0xffffffffc09a7000`）相差正好 **`0x20`（32 字节）**，和它们在 `.ko` `.text` 里的偏移差（`0x20 - 0x0`）完全一致——它们紧挨着住在常驻 `.text` 里，不会像 hello-2 的 `.init.text` 那样被单独放到 `0xffffffffc09ae000` 之类的临时页再释放。

> **小问答**：为什么 `nm` 显示大写 `T`，`/proc/kallsyms` 里却是小写 `t`？
> 因为 ELF 里它们确实是 `GLOBAL` 符号（`nm` 如实显示大写 `T`）；而内核 `/proc/kallsyms` 对模块内**未经 `EXPORT_SYMBOL` 导出给其他模块使用**的代码符号统一按小写 `t` 展示。它们能被 `hello1.mod.o` 正常链接，且仍留在 kallsyms 列表中，两点互不矛盾。

### 5.2 为什么 Zig 必须写 `pub const panic = std.debug.no_panic;`

内核里没有用户态的 `stderr` 和退出机制，Zig 默认的 panic 处理函数会尝试往不存在的 OS 终端输出并挂死/崩溃。声明 `std.debug.no_panic`（Zig 0.17 写法）告诉编译器：本模块不使用标准 panic 处理器（我们代码里也不用 `@panic`/越界检查触发的默认 panic）。

### 5.3 Zig 源码 vs 生成的 C：核心逻辑 1:1 直译，外面包脚手架

`zig/host.zig`（45 行，含注释）+ `zig/kernel.zig`（10 行）生成的 `build/module/host.c` 共 **348 行**，核心部分真实内容：

```c
/* 字符串字面量包成静态数组 struct（"Hello world 1.\n" 含 \0 共 16 字节，另一句含 \0 共 17 字节） */
static struct arr_17s115_u8_980 const __anon_981 = {"Goodbye world 1.\n"};
static struct arr_15s115_u8_987 const __anon_988 = {"Hello world 1.\n"};

/* 导出符号声明 + 用宏把内部带编号的名字映射回干净的导出名 */
#define host_cleanup_module__218 cleanup_module
zig_extern void cleanup_module(void);
#define host_init_module__217 init_module
zig_extern signed int init_module(void);
zig_extern void hello1_log_info(uint8_t const *a0);

void host_cleanup_module__218(void) {
 hello1_log_info(((uint8_t const *)&__anon_981));
 return;
}
signed int host_init_module__217(void) {
 hello1_log_info(((uint8_t const *)&__anon_988));
 return 0;
}
```

对照要点：
1. **`export fn init_module` 在生成的 C 里也叫 `init_module`**：通过 `#define host_init_module__217 init_module` 把内部函数名映射成精确的 C 符号名，gcc 编出的全局符号就是 `init_module`，所以链接器能直接拿它满足 `hello1.mod.o` 的 `extern int init_module(void)`。
2. 类型与调用直译：`c_int` → `signed int`，`void` → `void`，`[ *:0 ] const u8` → `uint8_t const *`，`kernel.log.info` 编译期解析为 `hello1_log_info`；`cleanup_module` 末尾多一句无害的 `return;`。
3. **348 行里约 340 行是脚手架**：`zig_static_assert(sizeof(...)==N && zig_alignOf(...)==M, "abi mismatch")` 共 **63 行**（编译期 ABI 断言，不产生机器指令），`Target_Cpu_Model`/`Target_Os`/`Target_Abi` 等 `std.Target` 元数据共 **34 行**（本模块没用到，被 gcc `-O2` 死代码消除），其余为类型声明与 `zig_extern` 前置声明（3 个）。
4. 最终机器码紧凑：`check_frames.py` 实测只有 **3 个函数**，最大栈帧 **`cleanup_module` 8 字节**（上限 `CONFIG_FRAME_WARN=1024`），`objdump` 中 FPU/SIMD 指令 **0 条**。

> **边界提醒**：“核心逻辑基本一样”只对 hello-1 这类简单直线路径成立。以后遇到 Zig 的 `error union`、`try`/`errdefer`、切片、可选类型等构造，C 后端会展开成更啰嗦的显式 struct/标签跳转 C 代码——语义等价，但不再逐行一一对应。

---

## 6. 实测踩到的坑与重要经验（真实记录）

### 坑 1（历史教训，正好解释了两版架构差异）：`module_init()` 不能直接别名到 Zig 导出函数

在 hello-1 的早期版本中，我们曾尝试在 C 里写 `module_init(hello1_init)` 并让它直接指向 Zig 导出的 `hello1_init`，Kbuild 报错：

```text
error: ‘init_module’ aliased to undefined symbol ‘hello1_init’
```

原因：`module_init(x)` 展开成 `int init_module(void) __attribute__((alias("x")))`，**`alias` 属性要求目标函数在同一个 C 编译单元里定义**，而 Zig 函数编译出来在另一个目标文件 `zig.o` 里。

由此得出两条路（本仓库各选一条做示范，非常有教学意义）：
- **走 `module_init` 宏路线（如 `../hello-2-zig`）**：必须在 C 编译单元里定义入口函数，再让它调用 Zig 导出函数（多一层 C→Zig 包装）。
- **走原例固定名路线（如本目录 `hello-1-zig`）**：不用 `module_init` 宏，让 Zig 直接 `export fn init_module`/`cleanup_module`，链接器按普通全局符号解析——**零 C 入口包装**，这是绕开 `alias` 限制最干净的办法！

### 坑 2：栈帧检查器对“纯 push 帧指针”的极简模块误报

hello-1 的函数太小，gcc 只用 `push %rbp`/`pop %rbp` 帧指针，没有 `sub $N,%rsp`。
移植版 `check_frames.py` 的格式 sanity 判断原本只看“有没有 `sub %rsp`”，于是误报“不是 AT&T 语法 / 没有移动栈指针”。已修正（本目录的 `tools/check_frames.py`）：

- “移动栈指针”的判定把 `push` 帧也算上（`push %rbp` 是真实的 8 字节帧）；
- push 识别收紧为 AT&T 操作数（含 `%`/`$`/`(`），Intel 语法的 `push rbp` 仍不被计入；
- 新增“纯 push 帧”自测用例。`--self-test` 通过（纯 push 修复也已同步到 `hello-2-zig`；`zig-lkm/tools/check_frames.py` 暂未回移）。

> 现在本例函数多了 `__fentry__` 调用和 return thunk，即使只看 `sub %rsp` 也不会漏判，但该自测用例保留能持续防止回归。

### 细节经验：删改源文件后 Kbuild 对旧 `.o` 的处理

把入口从 `c/main.c` 挪到 Zig 后，我们删除了 `c/main.c` 并把 `Kbuild` 中的 `hello1-y` 改为 `c/module_info.o c/kernel_ops.o zig.o`。由于每次 `./build.sh --vm` 都会把干净的 `build/module/` 同步到客户机独立目录（`rsync --delete` 清理旧文件），客户机里不会残留旧的 `c/main.o` 被误链进模块。实测 `nm build/hello1.ko` 中没有任何 `hello1_init`/`hello1_start` 残留符号，`run-qemu.sh` 对此有专门的负向断言。

---

## 7. 如何构建与运行

复用现有 QEMU 客户机（属 `qemu-lkm-demo` 项目，`LKM_DEMO_ROOT` 默认从本目录向上查找 `start-vm.sh` 自动定位）。宿主机无需 sudo。

```bash
cd /home/reborn/qemu-lkm-demo/lkmpg/hello-1-zig

# 检查器自测
python3 tools/check_externs.py --self-test
python3 tools/check_frames.py --self-test

# 一键端到端：
#   0. 检查 VM 可连、客户机有内核头/gcc/make
#   1. 构建（Zig 0.17.1 生成 host.c → check_externs → 客户机 Kbuild → check_frames）
#      并断言 nm 里有全局 init_module/cleanup_module 且无包装函数残留
#   2. insmod → lsmod/modinfo → 断言无 .init.text 节且 init_module 仍在 kallsyms
#      → 断言本次新增 dmesg 含 "Hello world 1."
#      → rmmod（带 trap 兜底清理）→ 断言卸载干净且新增 dmesg 含 "Goodbye world 1."
./run-qemu.sh

./build.sh --vm      # 只构建，产出 build/hello1.ko
```

手动在客户机交互：

```bash
cd /home/reborn/qemu-lkm-demo
ssh -F run/ssh_config lkm
cd /home/ubuntu/lkmpg_hello1
sudo insmod ./hello1.ko
sudo dmesg | tail -n 3
grep hello1 /proc/kallsyms        # 观察 init_module / cleanup_module 仍在 .text
sudo rmmod hello1
sudo dmesg | tail -n 3
```

---

## 8. 实测结果汇总（本环境，修改后真实重跑）

- **环境**：宿主机 Zig `0.17.1`（`zig build-obj -ofmt=c`）+ 客户机 `5.15.0-217-generic` Kbuild / gcc 11.4。
- **跨边界签名校验**（`check_externs.py`）：`1` 个内部跨边界函数 `hello1_log_info` 宽度匹配（`init_module`/`cleanup_module` 是内核入口 ABI，不经此前缀规则，但它们与 `<linux/module.h>` 的 `int init_module(void)` / `void cleanup_module(void)` 签名一致，且链接通过）。
- **栈帧检查**（`check_frames.py`）：读到 `3` 个函数，最大栈帧 **`cleanup_module` 8 字节**（远小于 `CONFIG_FRAME_WARN=1024`）。
- **FPU/SIMD 检查**：`objdump -d build/hello1.ko` 中 xmm/ymm/zmm 向量寄存器指令 **0** 条。
- **符号与节**（`nm` / `readelf` / `objdump`）：
  - `init_module`（`.text` 偏移 `0x20`）、`cleanup_module`（`.text` 偏移 `0x0`）均为 `GLOBAL`（`nm` 大写 `T`），无任何 C 包装入口符号。
  - 无 `.init.text` / `.exit.text` 节。
- **客户机运行断言**（`./run-qemu.sh` 输出实录）：
  ```text
  --- lsmod ---
  hello1                 16384  0
  --- modinfo ---
  author:         lkm-learn
  description:    Zig implementation of lkmpg hello-1 (legacy init_module/cleanup_module)
  license:        GPL
  vermagic:       5.15.0-217-generic SMP mod_unload modversions
  --- .text residency check (contrast with hello-2 __init) ---
  ffffffffc09a7000 t cleanup_module	[hello1]
  ffffffffc09a7020 t init_module	[hello1]
  OK: init_module still resident in .text after insmod (no __init reclamation)
  --- dmesg after insmod (new lines) ---
  [10914.497082] hello1: Hello world 1.
  --- dmesg after rmmod (new lines) ---
  [10916.015108] hello1: Goodbye world 1.

  ALL CHECKS PASSED: Zig hello-1 loaded, greeted, and unloaded cleanly.
  ```
  （注：dmesg 里 `hello1: ` 前缀来自本例 `c/kernel_ops.c` 的 `pr_info("hello1: %s", msg)`；若像 hello-2 那样写 `pr_info("%s", msg)` 就没有这个前缀。内核另有的 out-of-tree/unsigned taint 提示属树外未签名模块正常现象。）
- **一键脚本退出码**：`./run-qemu.sh` 返回 **`0`**，客户机无残留模块。

---

## 9. 小结：现在 hello-1 和 hello-2 有真正鲜明的对照了

| 对比点 | `hello-1-zig`（本目录） | `hello-2-zig` |
| --- | --- | --- |
| 对应原例写法 | 100% 还原 `hello-1.c` 老式固定名入口 | 100% 还原 `hello-2.c` `module_init` 宏入口 |
| 谁定义 `init_module`/`cleanup_module` | **Zig 自己**（`export fn`） | **C 胶水层**（宏生成的 `alias` 别名） |
| 需要 C 入口函数吗 | 不需要（只有元数据和日志两个薄 C 文件） | 需要（`hello_2_init`/`hello_2_exit`） |
| `__init`/`__exit` 节与回收 | 不用，入口常驻 `.text`，卸载前一直在 kallsyms | 使用，`.init.text` 在 `insmod` 完成前被回收 |
| `MODULE_LICENSE` 等宏 | 在 `c/module_info.c` | 在 `c/main.c` |

hello-1 逻辑极简，Zig 的高级安全特性（切片、错误联合、`errdefer`）还体现不出来；它现在的价值在于：
① **最忠实地还原了原例“固定函数名入口”的本质**——入口就是符号表里的 `init_module`/`cleanup_module`，内核通过 `__this_module` 找到并调用；
② **证明了只要绕开 `module_init` 宏的 `alias` 同编译单元限制，Zig 可以直接承担内核模块入口**，把 C 胶水压缩到只剩内核宏（`pr_info`、`MODULE_LICENSE`）非用不可的地方。

下一例 `hello-3` 将学习 `__initdata`（初始化数据节的标记与回收）以及带 `%d` 参数的格式化打印。
