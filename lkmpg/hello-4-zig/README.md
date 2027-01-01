# hello-4（Zig 实现）—— 模块许可证与文档元数据（`MODULE_*` / `.modinfo`）

本目录用 **Zig 0.17.1** 复现 `sysprog21/lkmpg` 的 `examples/hello-4.c`，目标运行环境为 QEMU Ubuntu 22.04 客户机（内核 **`5.15.0-217-generic`**）。代码注释为英文，本 README 用中文自包含地讲清机制、分层取舍、ELF 证据、运行期证据和反向实验。

这一节的主题不是新的入口技巧，而是**模块元数据**：`MODULE_LICENSE` / `MODULE_AUTHOR` / `MODULE_DESCRIPTION` 这几个宏把字符串写进 `.ko` 的 `.modinfo` 节，`modinfo(8)` 和内核模块加载器再把它们读出来。许可证字符串还直接决定内核是否被标记为“被专有模块污染（taint）”、以及该模块能否使用 `EXPORT_SYMBOL_GPL` 导出的符号。

---

## 1. 原例在教什么

### 1.1 上游原例（`examples/hello-4.c`，逐字）

```c
/*
 * hello-4.c - Demonstrates module documentation.
 */
#include <linux/init.h> /* Needed for the macros */
#include <linux/module.h> /* Needed by all modules */
#include <linux/printk.h> /* Needed for pr_info() */

MODULE_LICENSE("GPL");
MODULE_AUTHOR("LKMPG");
MODULE_DESCRIPTION("A sample driver");

static int __init init_hello_4(void)
{
    pr_info("Hello, world 4\n");
    return 0;
}

static void __exit cleanup_hello_4(void)
{
    pr_info("Goodbye, world 4\n");
}

module_init(init_hello_4);
module_exit(cleanup_hello_4);
```

对应上游书稿 `lkmpg.tex` 第 682–700 行（`5.4 Licensing and Module Documentation`，`sec:modlicense`）。书中先展示了无许可证/树外模块加载时的 `taints kernel` 提示，然后给出常见许可证字符串示例：`"GPL"`、`"GPL v2"`、`"GPL and additional rights"`、`"Dual BSD/GPL"`、`"Dual MIT/GPL"`、`"Dual MPL/GPL"`、`"Proprietary"`（定义在 `<linux/module.h>`）。

### 1.2 与前几例的递进关系

| 对比项 | `hello-2-zig` | `hello-3-zig` | `hello-4-zig`（本目录） |
| --- | --- | --- | --- |
| 入口函数名 | `hello_2_init` / `hello_2_exit` | `hello_3_init` / `hello_3_exit` | **`init_hello_4` / `cleanup_hello_4`**（上游原名） |
| `__init` / `__exit` | 有（C 入口壳） | 有（C 入口壳 + Zig `hello3_start` 也在 `.init.text`） | 有（C 入口壳 + Zig `hello4_start` 也在 `.init.text`） |
| `__initdata` | 无 | 有（C 定义 `hello3_data`，Zig `extern var` 读取） | **无** |
| Zig 侧是否需要格式化 | 不需要 | 需要（`std.mem.printSentinel` 格式化 `{d}`） | **不需要**（固定字符串直传） |
| 本例新增教学点 | `module_init/module_exit` 宏 | init 数据/代码一起回收 | **`MODULE_*` 元数据 → `.modinfo`，许可证与 taint / GPL-only 符号** |
| `.ko` 文件名 / 内核模块名 | `hello-2.ko` / `hello_2` | `hello-3.ko` / `hello_3` | `hello-4.ko` / `hello_4` |
| dmesg 文案 | `Hello, world 2` / `Goodbye, world 2` | `Hello, world 3` / `Goodbye, world 3` | **`Hello, world 4` / `Goodbye, world 4`** |

> 字符串逐字照抄原例：`hello-4` 的两条消息是有逗号、无句号的 `"Hello, world 4\n"` / `"Goodbye, world 4\n"`。

---

## 2. 本复现的分层与完整源码

### 2.1 目录结构（完全自包含）

```text
hello-4-zig/
├── README.md
├── Kbuild                  # obj-m := hello-4.o; hello-4-y := c/main.o c/kernel_ops.o zig.o
├── Makefile
├── compiler
├── zig-as-c
├── zig.c
├── c/
│   ├── main.c              # MODULE_LICENSE/AUTHOR/DESCRIPTION + init_hello_4/cleanup_hello_4 + module_init/exit
│   ├── hello4.h            # 跨语言函数原型
│   └── kernel_ops.c        # 薄封装 pr_info("%s", msg)
├── zig/
│   ├── host.zig            # hello4_start(.init.text) / hello4_stop(.text)
│   └── kernel.zig          # extern fn hello4_log_info + pub const log
├── zig-kernel/zig.h
├── tools/
│   ├── check_externs.py
│   ├── check_frames.py
│   └── check_entry.py      # 本例专属：检查 init/exit 节 + .modinfo 的 license/author/description
├── build.sh
└── run-qemu.sh
```

### 2.2 C 侧：元数据宏与入口胶水（`c/main.c`）

```c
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
```

头文件与日志薄封装（与前几例同一套路，只换前缀为 `hello4_`）：

```c
/* c/hello4.h */
int hello4_start(void);
void hello4_stop(void);
void hello4_log_info(const char *msg);
```

```c
/* c/kernel_ops.c */
void hello4_log_info(const char *msg)
{
	pr_info("%s", msg);
}
```

### 2.3 Zig 侧：逻辑体（`zig/host.zig`）

```zig
//! Root Zig source for the hello-4 module, compiled to C (host.c) by
//! `zig build-obj -ofmt=c ... zig/host.zig` (the flags in ../zig-as-c).
//!
//! Division of labor for lkmpg's examples/hello-4.c ("module documentation"):
//!   C (c/main.c):
//!     MODULE_LICENSE("GPL"); MODULE_AUTHOR("LKMPG");
//!     MODULE_DESCRIPTION("A sample driver");   // -> ELF .modinfo strings
//!     static int __init init_hello_4(void) { return hello4_start(); }
//!     static void __exit cleanup_hello_4(void) { hello4_stop(); }
//!   Zig (this file):
//!     export fn hello4_start() in .init.text logs "Hello, world 4\n";
//!     export fn hello4_stop() in resident .text logs "Goodbye, world 4\n".
//!
//! No __initdata and no formatting in this example: both bodies forward a
//! fixed string literal to the thin C pr_info wrapper, so std.mem.printSentinel
//! (and its std.Io.Writer helpers) are never instantiated -- compare hello-3's
//! resident Io_Writer_* bloat.
//!
//! Why hello4_start still carries linksection(".init.text"):
//!   it runs exactly once, from C's __init entry. Marking it init-only lets the
//!   kernel reclaim its code together with init_hello_4 before insmod returns
//!   (the hello-3 lesson). Unlike hello-3 this is good practice rather than a
//!   MODPOST hard requirement: nothing here references .init.data.

const std = @import("std");
const kernel = @import("kernel.zig");

/// Mandatory in a kernel module: the default panic handler tries to write to
/// an OS stderr that does not exist.
pub const panic = std.debug.no_panic;

/// Called via C's `static int __init init_hello_4` on insmod.
/// Init-only code: reclaimed with .init.text after module init finishes.
export fn hello4_start() linksection(".init.text") callconv(.c) c_int {
    kernel.log.info("Hello, world 4\n");
    return 0;
}

/// Called via C's `static void __exit cleanup_hello_4` on rmmod.
/// Kept in ordinary `.text`: it runs at module exit, long after init is gone.
export fn hello4_stop() callconv(.c) void {
    kernel.log.info("Goodbye, world 4\n");
}
```

`zig/kernel.zig` 仍然只是声明薄封装：`extern fn hello4_log_info(msg: [*:0]const u8) void;` + `pub const log = struct { pub const info = hello4_log_info; };`。

---

## 3. `MODULE_*` 宏到底做了什么（真实展开链）

客户机 `5.15.0-217-generic` 的 `<linux/module.h>` 里（第 232/238/241 行附近）：

```c
#define MODULE_LICENSE(_license) MODULE_FILE MODULE_INFO(license, _license)
#define MODULE_AUTHOR(_author)   MODULE_INFO(author, _author)
#define MODULE_DESCRIPTION(_description) MODULE_INFO(description, _description)
```

`MODULE_INFO(tag, info)` 最终生成一个带唯一名字的 `static const char __UNIQUE_ID_<tag><__COUNTER__>[]` 对象，内容是字符串 `"tag=info"`（NUL 结尾），并被放进 **`.modinfo`** 节。`__UNIQUE_ID` 在 GCC 下展开为 `__PASTE(__PASTE(__UNIQUE_ID_, prefix), __COUNTER__)`（`include/linux/compiler-gcc.h`）。这就是为什么一个 `MODULE_LICENSE("GPL")` 看起来只是“一行声明”，却会实实在在地在 `.ko` 里占一个可读字符串对象。

在本例最终 `hello-4.ko` 的符号表里，能直接看到这 3 个对象（都在节 14 = `.modinfo`，`LOCAL OBJECT`）：

```text
39: 0000000000000000    28 OBJECT  LOCAL  DEFAULT   14 __UNIQUE_ID_description185
40: 000000000000001c    13 OBJECT  LOCAL  DEFAULT   14 __UNIQUE_ID_author184
41: 0000000000000029    12 OBJECT  LOCAL  DEFAULT   14 __UNIQUE_ID_license183
```

（节里还有 Kbuild/modpost 自动补上的 `srcversion`、`depends`、`retpoline`、`name`、`vermagic` 等对象；`name` 与 `vermagic` 来自 modpost 生成的 `hello-4.mod.c`，见下文。）

用 `readelf -p .modinfo build/hello-4.ko` 直接看字符串表，和 `modinfo` 工具看到的完全一致：

```text
String dump of section '.modinfo':
  [     0]  description=A sample driver
  [    1c]  author=LKMPG
  [    29]  license=GPL
  [    35]  srcversion=2490051FE2F9B92C4F24FC6
  [    58]  depends=
  [    61]  retpoline=Y
  [    6d]  name=hello_4
  [    7a]  vermagic=5.15.0-217-generic SMP mod_unload modversions 
```

再看 modpost 自动生成的 `hello-4.mod.c`（真实内容），它补上了 `name`/`vermagic`/`retpoline`，并把 `init_module`/`cleanup_module` 接进 `struct module __this_module`：

```c
MODULE_INFO(vermagic, VERMAGIC_STRING);
MODULE_INFO(name, KBUILD_MODNAME);
__visible struct module __this_module
__section(".gnu.linkonce.this_module") = {
	.name = KBUILD_MODNAME,
	.init = init_module,
#ifdef CONFIG_MODULE_UNLOAD
	.exit = cleanup_module,
#endif
	.arch = MODULE_ARCH_INIT,
};
#ifdef CONFIG_RETPOLINE
MODULE_INFO(retpoline, "Y");
#endif
```

这也解释了为什么 `__this_module`、`__versions`、`vermagic` 等元数据总会出现在每个 `.ko` 里——一部分来自你写的 `MODULE_*`，一部分来自 Kbuild/modpost 自动生成。

---

## 4. 许可证为什么必须在 C，且不能乱写

1. **`MODULE_LICENSE("GPL")` 必须留在 C**：它依赖内核宏展开并写入 `.modinfo`；同时它也是“我接受 GPL 兼容许可”的声明。没有它，内核会把模块视为非 GPL 兼容，`insmod` 时 taint 内核，且**GPL-only 导出符号无法使用**。
2. **本客户机（5.15.0-217-generic）上“缺失许可证”不是温和警告**：modpost 直接报 `ERROR: modpost: missing MODULE_LICENSE() in .../hello-4.o`，`make` 以错误退出（本次反向实测退出码 2），`Module.symvers` 被删除，**根本不会产出 `.ko`**。`build.sh` 里仍保留了 `missing MODULE_LICENSE` 的 grep 作为 defense-in-depth（防别的内核版本只给 warning 但仍产出 `.ko` 的情况）。
3. **`Proprietary` 会真实污染内核**：同一份模块只把 `GPL` 改成 `Proprietary`（其余不变），`insmod` 时 dmesg 出现：
   - `hello_4: module license 'Proprietary' taints kernel.`
   - `Disabling lock debugging due to kernel taint`
   模块 `taint` 变成 `POE`（`P`=Proprietary，`O`=Out-of-tree，`E`=Unsigned），`/proc/sys/kernel/tainted` 变为 `12289`（含 bit 0，即 proprietary）。这会影响内核 Oops 报告的可信度/可支持性（社区看到 tainted 往往不会按干净内核 bug 处理）。
4. **GPL-only 符号门禁是硬性的**：把许可证设为 `Proprietary` 且调用一个 `EXPORT_SYMBOL_GPL` 符号（本次实测用 `synchronize_rcu`，`Module.symvers` 里为 `0x6091797f  synchronize_rcu  vmlinux  EXPORT_SYMBOL_GPL`），modpost 直接报 `ERROR: modpost: GPL-incompatible module hello-4.ko uses GPL-only symbol 'synchronize_rcu'`，构建失败；把许可证改回 `GPL` 后同一份代码构建并加载/卸载通过。

> 顺带：正常 GPL + 树外未签名模块首次加载时，dmesg 会看到 `loading out-of-tree module taints kernel.` / `module verification failed ... tainting kernel`，模块 taint 为 `OE`（`O`+`E`），`/proc/sys/kernel/tainted` 为 `12288`（bit 12 + bit 13），**没有 `P`**。这和许可证无关，是“树外 + 未签名”导致的，不是本例要消除的东西。

---

## 5. 构建产物与 ELF 实证（真实测量）

`./run-qemu.sh` 最终干净重跑（先 `sudo reboot` 清 taint，再从 `tainted: 0` 启动后首次加载）退出码 **0**。

关键构建输出：

```text
[4/6] Checking .ko stack frames (max allowed: 1024 bytes, CONFIG_FRAME_WARN)
module.ko: 5 functions read, 5 with a frame, 5 of them moving the stack pointer, largest cleanup_module 8
      FPU/SIMD instruction check: 0 vector instructions
[5/6] Checking module_init/module_exit aliases, ELF sections and .modinfo metadata
init_module == init_hello_4 at value 0x0 in .init.text (ndx 5), init_hello_4 bind=LOCAL
cleanup_module == cleanup_hello_4 at value 0x0 in .exit.text (ndx 7), cleanup_hello_4 bind=LOCAL
hello4_start in .init.text (ndx 5), hello4_stop in .text (ndx 3)
.modinfo (178 bytes, 8 entries): description=A sample driver; author=LKMPG; license=GPL
entry/section/modinfo check: PASS
```

节与符号（`readelf`）：

```text
[ 3] .text          PROGBITS  ... 00001b 00  AX  0   0 16
[ 5] .init.text     PROGBITS  ... 00003d 00  AX  0   0 16
[ 7] .exit.text     PROGBITS  ... 00000f 00  AX  0   0  1
[14] .modinfo       PROGBITS  ... 0000b2 00   A  0   0  1
[20] .gnu.linkonce.this_module  PROGBITS ... 000380 00 WA 0 0 64
```

```text
37: 0000000000000000    20 FUNC    LOCAL  DEFAULT    5 init_hello_4
38: 0000000000000000    15 FUNC    LOCAL  DEFAULT    7 cleanup_hello_4
47: 0000000000000000    15 FUNC    GLOBAL DEFAULT    7 cleanup_module
48: 0000000000000020    29 FUNC    GLOBAL DEFAULT    5 hello4_start
50: 0000000000000000    20 FUNC    GLOBAL DEFAULT    5 init_module
52: 0000000000000000    30 FUNC    GLOBAL DEFAULT    9 hello4_log_info
54: 0000000000000000    27 FUNC    GLOBAL DEFAULT    3 hello4_stop
```

注意本例**没有 `.init.data`**（`check_entry.py` 也会把它当成错误拦下）——这正符合 hello-4 原例：它只演示文档元数据，不带 `__initdata` 变量。

`size -A`（只读/可加载节）与体积对比：

```text
   text    data     bss     dec     hex filename
    623     896       0    1519     5ef /home/ubuntu/orig-hello4/hello-4.ko   (客户机直接编译上游 C)
    742     896       0    1638     666 build/hello-4.ko                       (本 Zig 版)
```

Zig 版 text 略大（`.init.text` 61B vs 29B，`.text.unlikely` 里多了 30B 的 `hello4_log_info` 薄封装）；但因为**没有 `__initdata`，也没有 `std.mem.printSentinel`**，所以没有 hello-3 那种 `Io_Writer_*` 常驻大块代码——`hello4_start`/`hello4_stop` 各自就是一条装字符串指针 + `call hello4_log_info` 的小函数（`hello-4.ko` 里 `hello4_start` 29 字节、`hello4_stop` 27 字节）。`.rodata` 里能直接看到两条字面量：

```text
0000 48656c6c 6f2c2077 6f726c64 20340a00  Hello, world 4..
0010 476f6f64 6279652c 20776f72 6c642034  Goodbye, world 4
```

`hello-4.ko` 文件大小 **126,192** 字节（43 个非 NULL 节）：`.debug_*` 9 节共 65,085 字节，`.rela*` 13 节共 54,264 字节，`.symtab/.strtab/.shstrtab` 共 2,174 字节，`SHF_ALLOC` 共 1,638 字节，`.comment` 184 字节（其余为 ELF 头/节头表与对齐）。`host.c` 共 **348 行**（远小于 hello-3 的 2,303 行，因为没拉进格式化基础设施）。

---

## 6. 运行期证据（客户机 5.15.0-217-generic 实测）

一次从 `tainted: 0`（刚重启）开始的加载/卸载，真实输出摘录：

```text
hello_4                16384  0
name=hello_4 license=GPL author=LKMPG description=A sample driver
vermagic=5.15.0-217-generic SMP mod_unload modversions 
module taint: OE
[   86.067777] hello_4: loading out-of-tree module taints kernel.
[   86.069160] hello_4: module verification failed: signature and/or required key missing - tainting kernel
[   86.073579] Hello, world 4
...
OK: init_module/init_hello_4/hello4_start gone; exit & resident symbols alive.
.init.text  (sysfs recorded): 0xffffffffc07be000 -> live move_module range: None
.exit.text  (sysfs recorded): 0xffffffffc07b901b -> live move_module range: 0xffffffffc07b9000-0xffffffffc07be000   20480 move_module+0x23/0x170 pages=4 vmalloc N0=4
OK: .init.text pages have been freed; .exit.text is still in live core memory.
coresize: 16384
initsize: 0
refcnt: 0
initstate: live
...
[   89.213387] Goodbye, world 4
```

要点：

- `modinfo -F license/author/description` 读回的就是 C 里三个宏的原串（`GPL` / `LKMPG` / `A sample driver`）。
- taint 是 `OE`（树外 + 未签名），**没有 `P`**；dmesg 里也没有 `module license '...' taints kernel.` 这一行。出现的两行 taint 提示是“out-of-tree / verification failed”，属于 O/E，与许可证无关。
- `init_module` / `init_hello_4` / `hello4_start` 三个 init 符号从 kallsyms 消失；`cleanup_module` / `cleanup_hello_4` / `hello4_stop` / `hello4_log_info` 仍在。
- `.init.text` 记录地址 `0xffffffffc07be000` 不在任何存活 `move_module` vmalloc 区间内，`.exit.text` `0xffffffffc07b901b` 在存活 core 区间 `0xffffffffc07b9000-0xffffffffc07be000` 内；`initsize: 0`、`coresize: 16384`。
- `rmmod` 后 `lsmod` 无残留、`/sys/module/hello_4` 消失，dmesg 打印 `Goodbye, world 4`。

同一次加载下的 kallsyms 地址（实测）：

```text
ffffffffc077b000 t hello4_stop
ffffffffc077b01b t cleanup_hello_4
ffffffffc077b01b t cleanup_module
ffffffffc077b02a t hello4_log_info
ffffffffc077c024 r _note_9
ffffffffc077c03c r _note_8
ffffffffc077c060 r __anon_999
ffffffffc077c070 r __anon_981
ffffffffc077d000 d __this_module
```

`cleanup_module` 与 `cleanup_hello_4` 同址（`0xffffffffc077b01b`），再次印证 `module_exit` 的 alias；地址也严丝合缝地落在 core 区间 `0xffffffffc077b000-0xffffffffc0780000` 内（`.text` 起点 `...b000`，`hello4_stop` 27B 后就是 `.exit.text` 的 `...b01b`，再 15B 后是 `.text.unlikely` 的 `...b02a`）。

---

## 7. 反向实验（真实运行）

### NEG-1：删掉 `MODULE_LICENSE("GPL")`

把 `c/main.c` 里的 `MODULE_LICENSE("GPL");` 去掉后构建：

```text
ERROR: modpost: missing MODULE_LICENSE() in /home/ubuntu/lkmpg_hello4_neg1/hello-4.o
make[2]: *** [... scripts/Makefile.modpost:133: .../Module.symvers] Error 1
...
NEG1_BUILD_SH_EXIT=2
```

`.ko` **没有产出**（`Module.symvers` 也被 modpost 删除），因此根本没有可 `insmod` 的文件。这是本机 5.15 上的硬失败，不只是 warning。

### NEG-2：把许可证改成 `Proprietary`

`MODULE_LICENSE("Proprietary")` 能编出 `.ko`（modpost 不因字符串值本身报错），但 `check_entry.py` 按本例教学目标直接失败（`license must be GPL ... got 'license=Proprietary'`，`build.sh` 退出码 1）。绕过门禁手动 `insmod` 后实测：

```text
[ 3159.974333] hello_4: module license 'Proprietary' taints kernel.
[ 3159.975590] Disabling lock debugging due to kernel taint
[ 3159.981991] Hello, world 4
module taint: POE
/proc/sys/kernel/tainted: 12289
```

可见 `P`（proprietary）标志被置上，且锁调试被关闭。

### NEG-3：`Proprietary` + 使用 GPL-only 符号

在 NEG-2 基础上再调用 `synchronize_rcu()`（`vmlinux` 中 `EXPORT_SYMBOL_GPL`）：

```text
ERROR: modpost: GPL-incompatible module hello-4.ko uses GPL-only symbol 'synchronize_rcu'
NEG3A_BUILD_SH_EXIT=2
```

同一份代码仅把许可证改回 `GPL`，构建与运行通过（`insmod`/`rmmod` 正常，dmesg 打印 Hello/Goodbye）。这就是许可证字符串的实际约束力：不是注释，是链接/加载契约。

> 实验后我已 `sudo reboot` 客户机，确认重启后 `tainted: 0`、无残留模块；最终 `run-qemu.sh` 也是在重启后的干净状态下重新通过的。

---

## 8. 构建与验收

```bash
cd /home/reborn/qemu-lkm-demo/lkmpg/hello-4-zig

python3 tools/check_externs.py --self-test
python3 tools/check_frames.py --self-test
python3 tools/check_entry.py --self-test

./run-qemu.sh          # 端到端：构建 + insmod + modinfo/taint/kallsyms/vmallocinfo 断言 + rmmod
# 或只构建：
./build.sh --vm
```

`run-qemu.sh` 除了 hello-2/3 已有的加载/回收检查外，还额外断言：`modinfo -F author/description` 为 `LKMPG` / `A sample driver`；`/sys/module/hello_4/taint` 恰好为 `OE`；dmesg 中没有 `module license '...' taints kernel.` 行（但允许 out-of-tree 首次加载的 O/E 提示）。

---

## 9. 本例踩坑/注意点

- **`check_entry.py` 是按例子硬编码的**：它认 `init_hello_4`/`cleanup_hello_4`/`hello4_start`/`hello4_stop` 这组名字，并断言 `.modinfo` 里恰好 1 条 `license=GPL` 且含 `author=LKMPG`、`description=A sample driver`，还断言**不存在** `.init.data`。复制去做 hello-5/6 时必须同步改。
- **缺 `MODULE_LICENSE` 在本机是 modpost 硬错**（不是 warning），所以“没许可证也能产出 .ko 再靠运行时看 taint”这条路在 5.15 上走不通；真正能观察到“加载但 taint P”的，是 `Proprietary` 这类*被识别但非 GPL 兼容*的许可证值。
- **`OE` taint 不等于 `P` taint**：树外未签名模块正常就是 `OE`；只有许可证不兼容才会出现 `P`。`run-qemu.sh` 的断言按这个语义写，别误判成“只要 dmesg 出现 taints kernel 就失败”。
- **`hello4_start` 为什么还标 `.init.text`？** 本例没有 `.init.data`，所以不像 hello-3 那样有 MODPOST 硬性约束；但它只在初始化时跑一次，标成 init-only 可以让内核在 insmod 后回收它（和 `init_hello_4` 一起），这是 hello-3 养成的好习惯。

---

## 10. 下一步

`hello-5` 进入 `5.5 Passing Command Line Arguments to a Module`（`lkmpg.tex` 701 行起，`sec:modparam`）：用 `module_param` / `module_param_array` / `MODULE_PARM_DESC` 把模块参数暴露给 `insmod` 与 sysfs（示例里有 `short/int/long/charp/int array`，还有权限位）。这会第一次要求在 C 侧认真组织 `module_param` 宏与全局变量定义（Zig 侧仍然只做逻辑），也是后面 `hello-5` 的分层重点。
