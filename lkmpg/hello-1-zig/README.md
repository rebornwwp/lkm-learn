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
5. **模块名里的 `-` 会变 `_`**：`hello-1.ko` 加载后 `lsmod`/`rmmod` 用 `hello_1`。本例模块名直接叫 `hello1`（无连字符），`rmmod hello1` 即可。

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

## 4. 实测踩到的两个坑（真实记录）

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

## 5. 如何构建与运行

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

## 6. 实测结果（本环境）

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

## 7. 小结：纯 C 与 Zig 版的对应

| 纯 C（hello-1.c） | Zig 版 |
| --- | --- |
| `init_module` 里 `pr_info(...)` | C 入口 `hello1_init` → Zig `hello1_start` → `kernel.log.info` → C `pr_info` |
| `cleanup_module` 里 `pr_info(...)` | C 入口 `hello1_exit` → Zig `hello1_stop` → 同上 |
| `MODULE_LICENSE("GPL")` | 仍在 `c/main.c`（内核宏，必须在 C） |

hello-1 逻辑极简，Zig 的优势（切片/错误联合/`errdefer`）还体现不出来；它的价值在于**跑通整条
Zig→C→Kbuild 链路并理解模块生命周期**。到 chardev/ioctl/同步等例子，Zig 的内存安全与错误回滚才会真正发挥作用。