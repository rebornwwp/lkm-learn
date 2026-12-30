# hello-1（Zig 实现）—— 最简单的内核模块

对应 lkmpg 原例：[`examples/hello-1.c`](../../../lkmpg/examples/hello-1.c)｜书章节：Getting Started → Hello World（<https://sysprog21.github.io/lkmpg/>）

本目录（`qemu-lkm-demo/lkmpg/hello-1-zig/`）用 **Zig 0.17.1** 复现 hello-1，沿用同仓库 `zig-lkm` 验证过的 **Zig → C → Kbuild** 链路。
约定：**一个例子一个目录**（本目录 `hello-1-zig/`，后续 `hello-2-zig/`、`chardev-zig/` 依此类推，均放在 `qemu-lkm-demo/lkmpg/` 下，各自独立自包含）。
lkmpg 上游克隆（参考书 + 纯 C 原例）单独留在 `/home/reborn/lkmpg`，不并入本仓库。

## 1. hello-1 教什么

最简单的内核模块只有两件事：

- **加载时**（`insmod`）调用“启动”函数，打印 `Hello world 1.`；
- **卸载时**（`rmmod`）调用“清理”函数，打印 `Goodbye world 1.`。

关键知识点：

1. **两个入口函数**：老式写法用固定名 `init_module()` / `cleanup_module()`；自 2.3.13 起可用任意函数名 +
   `module_init()` / `module_exit()` 宏指定（**推荐**，hello-2 会讲）。本例采用宏写法。
   （注：6.15 起在开启 IBT 的 x86 上，老式 `init_module`/`cleanup_module` 名已被弃用。）
2. **`pr_info` 写的是内核日志环形缓冲区，不是终端**：要用 `dmesg` 或 `journalctl -k` 看，`insmod` 本身不回显。
3. **`MODULE_LICENSE("GPL")` 必须有**：否则内核被标记 tainted，且无法使用 GPL-only 导出符号。
4. **启动函数返回 0 = 成功**；返回非 0 = 失败，模块不会被加载。清理函数负责撤销启动做过的事。
5. **模块名里的 `-` 在内核里会变 `_`**：`hello-1.ko` 加载后内核模块名是 `hello_1`，`lsmod` 和 `/sys/module/` 都显示 `hello_1`（用户态 `rmmod` 传 `hello_1` 或 `hello-1` 均可，kmod 会把 `-` 归一化为 `_`，已在 `../hello-2-zig` 实测）。本例模块名直接叫 `hello1`（无连字符），`rmmod hello1` 即可。

## 2. 原始 C 版（examples/hello-1.c）

```c
#include <linux/module.h>
#include <linux/printk.h>

int init_module(void)
{
    pr_info("Hello world 1.\n");
    return 0;   /* 非 0 表示失败，模块无法加载 */
}

void cleanup_module(void)
{
    pr_info("Goodbye world 1.\n");
}

MODULE_LICENSE("GPL");
```

## 3. Zig 实现的文件分工

| 文件 | 角色 |
| --- | --- |
| `zig/host.zig` | 业务逻辑：`export fn hello1_start/hello1_stop`，调用日志封装打印 Hello/Goodbye |
| `zig/kernel.zig` | Zig 侧内核视图：`extern fn hello1_log_info` + `log.info` 别名 |
| `c/kernel_ops.c` | 薄 C 封装：`hello1_log_info` 里用 `pr_info("hello1: %s", msg)`（宏留在 C） |
| `c/main.c` | 模块入口胶水：C 里定义 `hello1_init/hello1_exit` 调用 Zig 导出，`module_init/exit` + `MODULE_LICENSE` |
| `c/hello1.h` | 跨边界函数原型（统一 `hello1_` 前缀，供 `check_externs.py` 校验宽度） |
| `zig.c` | 包装 `host.c`：`#undef noinline`、`#define __STDC_NO_ATOMICS__ 1` |
| `Makefile` / `Kbuild` / `compiler` / `zig-as-c` | 与 zig-lkm 相同的 Kbuild 构建机制 |
| `zig-kernel/` | Zig 0.17.1 官方 `zig.h` + 6 个内核版标准头替身（仅供 `zig.o`） |
| `tools/check_externs.py` / `check_frames.py` | 签名宽度校验 / 栈帧+FPU 校验 |
| `build.sh` / `run-qemu.sh` | 构建编排 / 一键端到端验证 |

数据流：

```text
insmod → C hello1_init → Zig hello1_start → kernel.log.info → C hello1_log_info → pr_info → 内核日志环
rmmod  → C hello1_exit → Zig hello1_stop  → kernel.log.info → C hello1_log_info → pr_info → 内核日志环
```

## 4. 构建清单与入口机制：Kbuild 怎么知道编哪些文件、从哪执行

这里要分清**两件不同的事**：① 编译哪些文件；② 加载后从哪个函数开始执行。它们的机制完全不同。

### 4.1 编译哪些文件：靠 Kbuild 的“清单”，没有“从某个文件开始”

内核模块**没有“main 函数所在文件就是编译起点”这回事**。Kbuild 是**清单驱动**的，`Kbuild` 里明确列出：

```makefile
obj-m := hello1.o                          # 要造一个叫 hello1 的模块（hello1.ko）
hello1-y := c/main.o c/kernel_ops.o zig.o   # 这个模块由这 3 个 .o 组成
```

- Kbuild 读到清单，就把每个 `.o` 对应的 `.c` **各编一遍**：`c/main.c`、`c/kernel_ops.c`、`zig.c`。
- 它们之间**没有先后“起点”**，是平等的独立编译单元，编完再链接到一起。`main.c` 只是清单一员，
  **文件名 `main` 并不特殊**——改名 `foo.c`、清单写 `c/foo.o` 照样工作。
- 顶层 `Makefile` 的 `make -C $(KERNELDIR) M=$(CURDIR) modules` 把内核构建系统引到本目录来读这份 `Kbuild`。

完整流水线：

```text
各 .c ──gcc -c──> 各 .o ──ld──> hello1.o（合成模块体）
                                   │
modpost 生成 hello1.mod.c ──> hello1.mod.o（元数据）
                                   │
                    hello1.o + hello1.mod.o ──ld──> hello1.ko
```

### 4.2 从哪个函数开始执行：入口符号 + `__this_module.init`

普通程序入口是 `main()`；**内核模块没有 `main()`**，入口是符号 **`init_module`**（卸载入口 `cleanup_module`）。
`insmod` 时内核加载器在 `.ko` 里找 `init_module` 并调用。它来自 `c/main.c` 的 `module_init(hello1_init)`，
宏的真实定义（客户机内核 `include/linux/module.h`）：

```c
#define module_init(initfn)                                    \
    static inline initcall_t __inittest(void) { return initfn; } \
    int init_module(void) __attribute__((alias(#initfn)));      /* 关键：做成别名 */
```

即把 `init_module` 做成 `hello1_init` 的别名。本例 `nm build/hello1.ko` 实测（两者同在地址 0，正是别名）：

```text
0000000000000000 T init_module      ← 内核加载器调用的入口
0000000000000000 t hello1_init      ← C 里的入口胶水（static）
0000000000000020 T hello1_start     ← Zig 导出的真正逻辑
```

更关键的一环：modpost 自动生成的 `hello1.mod.c` 里（真实内容）：

```c
struct module __this_module = {
    .name = KBUILD_MODNAME,
    .init = init_module,        /* 内核读这个指针知道“加载时调谁” */
    .exit = cleanup_module,     /* 卸载时调谁 */
};
```

**内核加载模块时读 `__this_module.init` 函数指针来确定执行起点。** 所以“从哪开始”由你 `module_init()`
里传的函数决定（我们传 `hello1_init`，它再调 Zig 的 `hello1_start`），**与 `main.c` 这个文件名无关**；
`main.c` 只是我们选择放 `module_init`/`MODULE_LICENSE` 的地方。

> 老式写法（原例 `hello-1.c`）直接把函数命名为 `init_module`/`cleanup_module`，连宏都不用，加载器按名字即可找到。两种等价。

### 4.3 为什么入口胶水必须留在 C

`module_init` 用 `alias` 属性，**要求被别名的函数在同一 C 编译单元里定义**。所以 `hello1_init` 必须在
`c/main.c` 定义，再调 Zig 导出的 `hello1_start`，不能直接 `module_init(Zig 函数)`（详见第 6 节坑 1）。
`MODULE_LICENSE` 同理是宏，必须在 C。

### 4.4 一句话总结

| 问题 | 答案 |
| --- | --- |
| 怎么知道编哪些文件？ | `Kbuild` 清单（`obj-m` + `hello1-y`）显式列出，`main.c` 只是被列进去的一员，无“起点”概念 |
| 怎么知道从哪个函数执行？ | `module_init` 宏造出 `init_module` 别名，modpost 写进 `__this_module.init`，内核加载时据此调用 |

## 5. Zig 源码 vs 生成的 C：核心逻辑基本一样，外面包了脚手架

**结论先说：生成的 C 与 Zig 源码的核心逻辑基本是 1:1 直译**——同样的调用、同样的控制流、同样的返回值；
差别只在“表示方式”（类型拼写、字符串变成 struct、名字 mangling）和“额外脚手架”（编译期断言、连带生成的标准库元数据）。

### 5.1 规模对比

| 文件 | 行数 | 说明 |
| --- | --- | --- |
| `zig/host.zig` + `zig/kernel.zig`（Zig 源码） | 34 + 10 = **44** | 你写的全部逻辑 |
| `build/module/host.c`（Zig 生成的 C） | **348** | C 后端输出，约 8 倍膨胀 |
| `examples/hello-1.c`（原始纯 C） | **20** | 人手写，只写逻辑 |

348 行里真正的业务逻辑只有约 8 行，其余 ~340 行全是脚手架。

### 5.2 核心逻辑逐行对照

Zig 源码：

```zig
export fn hello1_start() callconv(.c) c_int {
    kernel.log.info("Hello world 1.\n");
    return 0;
}
```

生成的 C（`host.c` 真实内容）：

```c
/* ① 字符串字面量 → 静态 struct 包裹的字节数组（"Hello world 1.\n" 含 \0 共 16 字节） */
struct arr_15s115_u8_987 { uint8_t array[16]; };
static struct arr_15s115_u8_987 const __anon_988 = {"Hello world 1.\n"};

/* ② 跨边界声明 + 把内部名映射成干净的导出名 */
zig_extern signed int hello1_start(void);
#define host_hello1_start__217 hello1_start

/* ③ 函数体：逻辑和 Zig 一模一样，只是类型/写法变成 C */
signed int host_hello1_start__217(void) {
    hello1_log_info(((uint8_t const *)&__anon_988));
    return 0;
}
```

`kernel.zig` 的 `extern fn hello1_log_info(msg: [*:0]const u8)` + `log.info` 别名，生成后就是
`zig_extern void hello1_log_info(uint8_t const *a0);`（`log.info` 别名在编译期被解析掉，调用处直接变成 `hello1_log_info`）。

### 5.3 类型与构造的 lowering

| Zig | 生成的 C |
| --- | --- |
| `c_int` | `signed int` |
| `[*:0]const u8`（NUL 结尾指针） | `uint8_t const *` |
| `callconv(.c)` | 普通 C 函数（无额外修饰） |
| `export fn` | 全局符号 + `#define` 干净名 |
| `"Hello world 1.\n"`（哨兵字符串） | `static struct arr_15s115_u8_987 { uint8_t array[16]; }` |

- **函数命名**：内部用 mangled 名 `host_hello1_start__217`（`模块_函数__编译器内部ID`），再 `#define` 成干净导出名 `hello1_start`（即“`__NNN` 后缀”规律）。
- **字符串字面量**：Zig 哨兵字符串被表示成“struct 包字节数组”（`array[16]` = 15 字符 + 1 个 `\0`），调用时 `&__anon_988` 取地址再 cast 成 `uint8_t const *`。

### 5.4 多出来的 ~340 行脚手架是什么

| 脚手架 | 数量 | 作用 |
| --- | --- | --- |
| `zig_static_assert(sizeof(...)==N && zig_alignOf(...)==M, "abi mismatch")` | **63 行** | 编译期断言每种类型宽度/对齐，保证 C ABI 与 Zig 预期一致（不一致直接编译失败） |
| `#include "zig.h"` + `ZIG_TARGET_MAX_INT_ALIGNMENT` | 开头 | Zig 运行时底座 |
| 各种 `struct arr_*` / 类型定义 + 配套断言 | 若干 | 显式表示 Zig 的数组/切片等类型 |
| `Target_Cpu_Model` / `Target_x86_cpu` / `Target_Os` / `Target_Abi` | **34 行** | `std.Target` 元数据被连带生成但本模块没用到（Kbuild 给 `zig.o` 屏蔽 `unused-function` 等警告的原因） |
| 真正的函数体 | ~8 行 | `hello1_start` / `hello1_stop` |

### 5.5 与原始纯 C `hello-1.c` 比

- **功能完全等价**：都是“调日志封装打印字符串、返回 0”。生成 C 的 `hello1_log_info(&"Hello world 1.\n")` 经 `c/kernel_ops.c` 的 `pr_info` 落到内核日志，与 `hello-1.c` 直接 `pr_info(...)` 效果一致。
- **为何手写 20 行、生成 348 行**：人写 C 只写逻辑；C 后端要把每个 Zig 构造显式翻译成 C，再叠加编译期 ABI 断言和连带生成的标准库脚手架。
- **最终机器码并不臃肿**：`static_assert` 是编译期检查（不产生指令），未用到的 `std.Target` 脚手架被 gcc `-O2` 死代码消除，加上 `ReleaseSmall` + 内核优化，编出的 `.ko` 与手写 C 一样紧凑（实测最大栈帧 8 字节、零 FPU 指令）。

### 5.6 “基本一样”的边界（重要）

- **简单逻辑（如 hello-1）**：几乎逐行对应，核心就是直译。
- **复杂 Zig 构造**（error union、`errdefer`、切片、`comptime`）：C 后端会**展平成更啰嗦的 C**（error union → `struct{payload, error}`、`errdefer` → 显式清理分支等），**语义仍等价，但不再字面逐行**。到 chardev/同步等例子会看到这种展开。

一句话：**生成的 C 不是另一套逻辑，而是同一份逻辑的“展开 + 加固”表示**——逻辑几行不变，外面包了类型 ABI 断言、显式类型/字符串表示和标准库脚手架；它啰嗦，但换来编译期就能抓住 ABI 不匹配，并最终交给内核 gcc 编出与手写 C 等价的安全机器码。

## 6. 实测踩到的两个坑（真实记录）

### 坑 1：`module_init()` 不能直接别名到 Zig 导出函数

最初把 `module_init(hello1_init)` 直接指向 Zig 导出的 `hello1_init`，Kbuild 报错：

```text
error: ‘init_module’ aliased to undefined symbol ‘hello1_init’
```

原因：`module_init(x)` 展开成 `int init_module(void) __attribute__((alias("x")))`，
**alias 要求目标函数在同一个 C 编译单元里定义**，而 Zig 导出函数在另一个 `.o`（`zig.o`）里。
修正：照 zig-lkm 的做法，在 `c/main.c` 里定义 C 入口 `hello1_init/hello1_exit`，由它们调用 Zig 的
`hello1_start/hello1_stop`，`module_init` 别名到本文件内的 C 函数。

### 坑 2：栈帧检查器对“纯 push 帧指针”的极简模块误报

hello-1 的函数太小，gcc 只用 `push %rbp`/`pop %rbp` 帧指针，没有 `sub $N,%rsp`。
移植版 `check_frames.py` 的格式 sanity 判断原本只看“有没有 `sub %rsp`”，于是误报
“none moves the stack pointer / 不是 AT&T 语法”。已修正（本目录的 `tools/check_frames.py`）：

- “移动栈指针”的判定把 `push` 帧也算上（`push %rbp` 是真实的 8 字节帧）；
- push 识别收紧为 AT&T 操作数（含 `%`/`$`/`(`），Intel 语法的 `push rbp` 仍不被计入，保留语法纠错能力；
- 新增一个 hello-1 式“纯 push 帧”自测用例。`--self-test` 全部通过。

> 注：此修复目前在本目录的 tools 副本里；`qemu-lkm-demo/zig-lkm` 的同名工具如需一致可同样回移。

## 7. 如何构建与运行

复用现有 QEMU 客户机（属 `qemu-lkm-demo` 项目，`LKM_DEMO_ROOT` 默认指向它）。宿主机无需 sudo。

```bash
cd /home/reborn/qemu-lkm-demo/lkmpg/hello-1-zig

./run-qemu.sh        # 一键：检查/启动 VM + 装齐编译依赖 → 构建 → insmod → dmesg 断言 → rmmod
./build.sh --vm      # 只构建（宿主机 Zig 生成 host.c，客户机 Kbuild 编出 build/hello1.ko）
```

手动在客户机交互：

```bash
ssh -F /home/reborn/qemu-lkm-demo/run/ssh_config lkm
cd /home/ubuntu/lkmpg_hello1
sudo insmod ./hello1.ko
sudo dmesg | tail -n 3      # hello1: Hello world 1.
sudo rmmod hello1
sudo dmesg | tail -n 3      # hello1: Goodbye world 1.
```

## 8. 实测结果（本环境）

- 客户机内核：`5.15.0-217-generic`（构建按 `uname -r` 自适应；早前为 5.15.0-208）。
- `check_externs.py`：3 个跨边界函数（`hello1_start`/`hello1_stop`/`hello1_log_info`）宽度全部匹配。
- 栈帧检查：5 个函数，最大帧 `cleanup_module` **8 字节**（远小于 `CONFIG_FRAME_WARN=1024`）；FPU/SIMD 指令 **0**。
- `lsmod`：`hello1  16384  0`；`modinfo`：`license: GPL`，`vermagic: 5.15.0-217-generic SMP mod_unload modversions`。
- `dmesg`：
  ```text
  hello1: loading out-of-tree module taints kernel.
  hello1: module verification failed: signature and/or required key missing - tainting kernel
  hello1: Hello world 1.
  hello1: Goodbye world 1.
  ```
  （out-of-tree + 未签名导致的 `OE` taint 属正常现象，不影响加载。）
- `./run-qemu.sh` 退出码 **0**，`ALL CHECKS PASSED`。

## 9. 小结：纯 C 与 Zig 版的对应

| 纯 C（hello-1.c） | Zig 版 |
| --- | --- |
| `init_module` 里 `pr_info(...)` | C 入口 `hello1_init` → Zig `hello1_start` → `kernel.log.info` → C `pr_info` |
| `cleanup_module` 里 `pr_info(...)` | C 入口 `hello1_exit` → Zig `hello1_stop` → 同上 |
| `MODULE_LICENSE("GPL")` | 仍在 `c/main.c`（内核宏，必须在 C） |

hello-1 逻辑极简，Zig 的优势（切片/错误联合/`errdefer`）还体现不出来；它的价值在于**跑通整条
Zig→C→Kbuild 链路并理解模块生命周期**。到 chardev/ioctl/同步等例子，Zig 的内存安全与错误回滚才会真正发挥作用。