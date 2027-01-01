# AGENTS.md

本仓库（`qemu-lkm-demo`，远端 `git@github.com:rebornwwp/lkm-learn.git`）用 QEMU Ubuntu 22.04 客户机做 Linux 内核模块实验，并用 **Zig 0.17.1** 逐例复现 `sysprog21/lkmpg`。

## 仓库边界

- `/home/reborn/lkmpg`：上游 `sysprog21/lkmpg` 只读参考书，**绝不往里写示例或改动上游文件**。其中的 `docs/学习计划.md` 是个人笔记（靠上游仓库 `.git/info/exclude` 里的 `docs/` 本地忽略），只本地更新、不提交；它的进度勾选和“已完成”清单在复现新例后要同步更新。
- `/home/reborn/qemu-lkm-demo/lkmpg/<例子名>-zig/`：本项目复现的 Zig 例子，**一例一个独立自包含目录**（各自带 `build.sh`、`run-qemu.sh`、`compiler`、`zig-as-c`、`zig-kernel/`、`c/`、`zig/`、`tools/`、`README.md`）。不从兄弟目录 include 或链接共享文件。
- `zig-lkm/`：最早跑通的综合 Zig 示例（含模块参数 `who=`、ABI 版本号对账、错误联合/`errdefer`），构建基建的源头；`lkmpg/` 下的例子由它派生。
- `module/` + `run-lkm.sh`：最初的纯 C `hello_lkm` 示例；根 `README.md` 第一、二部分是 QEMU 通用手册，第三部分是 Zig 方案导引，细节以 `zig-lkm/README.md` 和各例自己的 `README.md` 为准。

## 本项目的解决方式（既定技术路线，变更前先征得用户同意）

### 1. 主链路：Zig → C → 内核 Kbuild（对齐 `virtax/worker/kernel`）

```text
zig/host.zig --(zig build-obj -ofmt=c, 参数见 zig-as-c)--> host.c（构建生成，不入 git）
  --> zig.c 包装（先 include <linux/types.h>、#undef noinline、#define __STDC_NO_ATOMICS__ 1，再 include "host.c"）
  --> 与 c/*.c 一起交给客户机 Kbuild（Makefile 调 ./compiler 选与内核同主版本的 gcc）
  --> modpost（含 CONFIG_MODVERSIONS CRC）+ 签名/检查 --> .ko --> insmod / dmesg / rmmod 实测
```

选这条路线的原因（回答“为什么不用 Rust / 直接绑内核头”时别答偏）：
- 目标是在**原装 `5.15.0-217-generic` 客户机**上零内核改动跑树外模块；5.15 早于 Rust for Linux（6.1 才进主线，无 `CONFIG_RUST`），而 Rust 方案还需特定 nightly rustc + bindgen/libclang + Cargo。**本项目不引入 Rust/Cargo/`build.rs`**（virtax 用 `build.rs` 做构建期编排，我们用 bash + Python 等价实现）。
- 最终产物是普通 C，交给内核自己的 Kbuild/gcc 编，天然继承内核的宏展开、`autoconf.h`、结构体布局、编译器版本和 `MODVERSIONS` CRC。
- 方向术语别混：**C→Zig 叫 `zig translate-c`**（0.17.1 里 `@cImport` 内置函数已被彻底移除，写它会报 `invalid builtin function`）；本项目链路用的是 **Zig→C 的 `zig build-obj -ofmt=c`**。

### 2. C 与 Zig 的职责边界（“C 翻译内核方言，Zig 写业务”）

- **Zig 从不 include 也不 `translate-c` 内核头文件**。理由：`pr_info`/`printk` 等很多接口是宏（`printk` 展开成 `_printk`，`Module.symvers` 里没有 `printk` 符号），加上内核头依赖 Kbuild 的宏上下文，离线翻译极易 ABI 错位。
- **留在 C 的**：`module_init`/`module_exit`、`MODULE_LICENSE("GPL")`（必须在 C，否则污染内核并失去 GPL-only 符号）、`module_param`、`__init`/`__exit` 宏（在采用 C 入口胶水的例子里）、宏/内联/`__user`/`GFP_KERNEL` 封装。内核 API 宏与类型转换由 `c/kernel_ops.c` 薄封装（一般 3–8 行，不含业务循环）。
- **放在 Zig 的**：业务逻辑、数据结构、切片、`errdefer`、错误联合。`zig/kernel.zig` 只声明自家 C 封装的 `extern fn`，再用 `pub const log = struct { pub const info = ...; };` 这类命名空间别名包装。
- **加新内核接口的三问**：① 在客户机 `grep -w 符号 /lib/modules/$(uname -r)/build/Module.symvers` 查是否真实导出且参数只是普通整数/指针 → 可直接 `extern fn` 或包薄 C（包薄 C 可纳入 `check_externs.py` 前缀检查）；② 是宏/内联/`__user`/`GFP_KERNEL`/`DEFINE_*` → 必须 C 包装；③ 包装里写了超过十几行业务判断 → 挪回 Zig。不要预先批量生成几百个没人调用的非 `static` 包装（modpost 会检查其引用导致未定义符号报错）。
- **跨语言命名**：`.ko` 文件名可保留 lkmpg 连字符（如 `hello-3.ko`），但 C 标识符不能有 `-`，跨边界函数统一用无连字符前缀（`hello3_`、`hello_zig_`）。Zig 的 `export fn` 项目约定显式写 `callconv(.c)`（默认本来就是 C ABI，写清是为了可读性）；`extern fn` 默认即 C ABI，virtax/本项目 `zig/kernel.zig` 常省略。
- **多文件 Zig 模块**：在根文件（`host.zig`）里对带 `export` 的子模块写 `comptime { _ = greeter; _ = abi; }`，否则 Zig 惰性分析不会生成未被直接引用的子模块导出符号。

### 3. 入口与节回收的三级演进（hello-1 → hello-2 → hello-3 不是随意差异，是有意对照）

- `hello-1-zig`：忠实还原旧式固定入口，Zig 直接 `export fn init_module` / `cleanup_module`（留在常驻 `.text`，无 `__init`/`__exit`），C 只有 `module_info.c` 放 `MODULE_LICENSE` 等元数据；`Kbuild` 产物叫 `hello1.ko`（无连字符）。
- `hello-2-zig`：还原 `module_init`/`module_exit` 自定义函数名。因为内核宏展开成 `__attribute__((alias(#fn)))` + `__copy__(fn)`，**要求 `fn` 定义在同一个 C 编译单元**，所以 C `c/main.c` 写 `static int __init hello_2_init`/`static void __exit hello_2_exit` 再调 Zig 的 `export fn hello2_start/stop`。产物 `hello-2.ko`（内核内模块名 `hello_2`）。
- `hello-3-zig`：演示 `__init`/`__initdata`/`__exit` 回收。经用户拍板，**定稿采用“C `__initdata` + Zig `extern var`”方案**：C `c/main.c` 定义 `int hello3_data __initdata = 3;`（**有意去掉 `static`**，否则跨编译单元链接报 `undefined`），`hello_3_init` 调 `hello3_start()`；Zig `extern var hello3_data: c_int;` 并在 `linksection(".init.text")` 的 `hello3_start` 内读它、`std.mem.printSentinel` 格式化后调 C `hello3_log_info("%s")`。不要再改回旧的“Zig 私有 `var linksection(".init.data")`”写法（用户认为 ugly 且会被常量折叠）。参考背景：virtax 本身刻意在 Zig 里 **0 处 `linksection`、0 处 `extern var`、0 处直接调 printk**，入口与 `pr_*` 全留 C。

- `hello-4-zig`：演示模块文档元数据（`lkmpg.tex` `sec:modlicense`）。`MODULE_LICENSE/AUTHOR/DESCRIPTION` 三个宏及其原串（`"GPL"`、`"LKMPG"`、`"A sample driver"`）必须留在 C（它们展开成 `.modinfo` 里的 `tag=value` 字符串对象；`MODULE_LICENSE` 还是 modpost/内核的 GPL 许可契约）。Zig 侧只做 `hello4_start/stop` 的固定字符串日志（无 `__initdata`、无格式化）。`check_entry.py` 在本例额外断言 `.modinfo` 含且仅含一条 `license=GPL`、含 `author/description`，且不存在 `.init.data`；`run-qemu.sh` 额外断言 `modinfo -F` 字段、`taint == OE`、dmesg 无 `module license '...' taints kernel.`（注意 `OE` 的 O/E 来自树外/未签名，`P` 才是许可证污染）。实测：缺 `MODULE_LICENSE` 在 5.15 上是 modpost 硬错（无 `.ko`）；`Proprietary` 会 taint `POE` 并触发 `Disabling lock debugging...`；`Proprietary` + `EXPORT_SYMBOL_GPL` 符号被 modpost 拒绝。
  - virtax 仓库另有 `guest/kernel` 路线（`zig build-obj -femit-llvm-bc` 产 LLVM bitcode 交 clang/ld.lld LTO 直链），**不是本项目当前路线**：它强绑与 Zig 内嵌 LLVM（0.17.1 内嵌 clang 22）同版本的系统 clang/lld，而客户机只装了 gcc，且 5.15 不支持 `LLVM=-22` 后缀、LTO 链接规则也与 virtax 面向的新内核不同。未获用户明确要求不要切换或实验进主线目录。

## 常用命令（都在宿主机 WSL2 执行，不需要宿主 sudo）

宿主是 WSL2（内核 `6.6.87.2-microsoft-standard-WSL2`，`/lib/modules` 下没有内核构建头，`sudo` 要密码）。`build.sh` 不带参数默认走 **local Kbuild 会在宿主失败**，必须用 `--vm` 或直接跑 `run-qemu.sh`。

```bash
cd /home/reborn/qemu-lkm-demo

# VM 生命周期（start-vm.sh 幂等：已运行则跳过启动；自动生成缺失的 keys/、seed、overlay，无需宿主 root）
./start-vm.sh
./ssh-vm.sh 'uname -r'                       # 等价于 ssh -F run/ssh_config -o BatchMode=yes lkm
./stop-vm.sh                                 # 优雅关机
./monitor.sh "info status"                   # 通过 run/monitor.sock 发 QEMU HMP 命令

# 单个 Zig 例子的端到端验收（自动检查/启动 VM、客户机装精确内核头、构建、insmod/dmesg/节回收断言、rmmod，失败有 trap 清理）
./lkmpg/hello-3-zig/run-qemu.sh
./zig-lkm/run-qemu.sh                        # 客户机头文件缺失时有完整 fallback：装最新 linux-generic 并重启进匹配内核

# 只构建（宿主机跑 zig 产 host.c → 同步到客户机跑 Kbuild → 拉回 .ko 到本例 build/）
./lkmpg/hello-3-zig/build.sh --vm            # 注意：会先 rm -rf 客户机对应 GUEST_DIR（默认 /home/ubuntu/lkmpg_hello3）再重建

# 无需 QEMU 的快速检查器单测（刚验证过全 PASS）
cd lkmpg/hello-3-zig
python3 tools/check_externs.py --self-test
python3 tools/check_frames.py --self-test
python3 tools/check_entry.py --self-test     # 仅 hello-2-zig / hello-3-zig 有 check_entry.py，hello-1-zig 没有
```

环境补充：
- Zig 锁死 **0.17.1**。PATH 上的 `zig` 当前指向 `/home/reborn/.zvm/bin/zig`（已是 0.17.1）；脚本在 PATH 版本不符时会回退 `$HOME/.zvm/0.17.1/zig`，也可显式 `ZIG=/home/reborn/.zvm/0.17.1/zig`。
- 客户机 `dmesg` 受限（`kernel.dmesg_restrict=1`），读取必须加 `sudo`（`ubuntu` 用户免密 sudo）。内核头/编译器按 `uname -r` 自适应（根 README 和旧 README 里出现的 `5.15.0-208` 是历史值，当前实测 `5.15.0-217-generic`）。
- 若故意做反向实验引发客户机内核 oops、模块卡在 `refcnt=-1` 僵尸态：在客户机执行 `sudo reboot` 即可（QEMU 没传 `-no-reboot`，虚拟机进程不会退出，约 30s 后 SSH 恢复，重启后无残留模块）。反向实验请放在客户机独立临时目录，别污染正式例子的 `build/`。

## 容易踩的技术坑（均已实测验证）

- **Zig 编译参数 `-mcpu=x86_64-sse-sse2-mmx-x87` 里前面的 `-` 是“禁用”**：禁用 SSE/SSE2/MMX/x87（内核普通代码禁止 FPU/SIMD，内核中断上下文不会替你保存 FPU 状态），不是开启！配套 `-mno-red-zone`（防中断踩 128B red zone）、`-fno-stack-check`、`-target x86_64-linux-none`（freestanding 无 libc）。`build.sh` 还会反汇编 `.ko` 检查无 `xmm/ymm/zmm` 指令。
- **`pub const panic = std.debug.no_panic;` 必写**：内核模块没有 OS stderr，默认 panic handler 会引用不存在的环境。
- **Zig 0.17.1 API 差异**：格式化到带 NUL 结尾缓冲区用 `std.mem.printSentinel(&buf, "...", .{...}, 0)`（`std.fmt.bufPrintZ` 不存在，`bufPrintSentinel` 已弃用）。向 C 可变参数函数传整数字面量必须强转成定宽类型（如 `@as(c_int, 3)`，直接传 `3` 编译报错；传 `c_int` 变量则不用）。
- **`linksection` 只作用于标了它的那一个符号**：不传染被调函数和字符串字面量。因此读了 `__initdata` 的 Zig 函数自己也必须标 `linksection(".init.text")`，否则常驻 `.text` 引用 `.init.data` 触发 section mismatch。
- **常量折叠只发生在 `static`（内部链接）变量上**：Zig 私有 `var` 经 `-ofmt=c` 生成 `static`（带 `__<id>` 后缀），只读一次会被 GCC `-O2` 内联初值删掉；非 `static` 外部链接变量（C 里无 `static` 的 `hello3_data`，或 Zig `export var`）不会被删，Zig `extern var` 生成的 `extern` 声明因看不到初值也不会被折叠。引用 C 变量必须用 `extern var`（**不是 `export var`**，`export var` 会另定义一个新变量）；同时 C 必须去掉 `static`，否则 MODPOST 报 `"hello3_data" ... undefined!`。注意 MODPOST 只管非法跨节引用、不管“漏标 `__initdata`”（漏标后符号落常驻 `.data`，MODPOST 0 警告，靠 `check_entry.py` 抓）。
- **`std.mem.printSentinel` 的副作用**：会把 `std.Io` writer vtable 辅助函数等拉进 `.text`/`.data`，即便模块卸载后还有部分常驻符号（如 `Io_Writer_*` 类型函数落在普通 `.text`）。`Kbuild` 里只对 `zig.o` 用 `CFLAGS_zig.o += $(foreach quiet,...,$(call cc-disable-warning,$(quiet)))` 关掉 unused/builtin/undef 等告警，**不要**全局关到手写 C 的告警。
- **MODPOST section mismatch 在本客户机只是 WARNING**：客户机配置 `CONFIG_SECTION_MISMATCH_WARN_ONLY=y`，警告后 `make` 退出码仍是 0 且照常产出 `.ko`。**目前只有 `hello-3-zig/build.sh` 做了 `grep -qi "section mismatch"` 升级为硬失败**；`hello-1-zig`/`hello-2-zig`/`zig-lkm` 的 `build.sh` 都没有这个 grep，新写带节标注的例子务必把这道硬检查一并带上（MODPOST 扫重定位表，跨 `.o` 的 `extern var` 引用也能抓出来）。
- **`__initdata` 真的不能给 exit/常驻代码读**：`.init.data` 页在 `insmod` 完成后立即被释放并清页表（`PTE 0`）。实测让 `.exit.text` 的函数读 `hello3_data` 后，忽略 MODPOST 警告强行 `rmmod` 会立刻 page fault oops（`not-present page`），`rmmod` 进程被杀、模块变 `-1` 僵尸。这也是上游 `hello-3.c` 的 exit 只打印字面量 `"Goodbye, world 3\n"` 而不再读变量的原因。
- **模块名 `-` 与 `_`**：`hello-2.ko`/`hello-3.ko` 加载后内核模块名、`lsmod`、`rmmod`、`/sys/module/` 下都是下划线（`hello_2`/`hello_3`）。但 `hello-1-zig` 特殊：Kbuild 写的是 `obj-m := hello1.o`，产物是 `hello1.ko`、模块名 `hello1`。写脚本前先查该例 `Kbuild`/`build.sh` 里的 `MODULE` 与 `MOD_KNAME`，别套用统一假设。
- **原例字符串逐字对照**：lkmpg 不同例的标点不一样——`hello-1.c` 是 `"Hello world 1.\n"`（无逗号、有句号），`hello-2.c`/`hello-3.c` 是 `"Hello, world 2\n"`/`"Hello, world 3\n"`（有逗号、无句号）。动手前先读 `/home/reborn/lkmpg/examples/<例子>.c` 原文。
- **复制旧例子建新例时必改的地方**：
  - `build.sh` 里硬编码了 `MODULE`、`MOD_PREFIX`、`MOD_HEADER`（以及默认 `GUEST_DIR`）；`run-qemu.sh` 里也硬编码了 `GUEST_DIR`、`MODULE`、`MOD_KNAME`、期望的 dmesg 文本和存活/消失符号列表。`build.sh`/`run-qemu.sh` 会沿目录向上找 `start-vm.sh` 定位 `LKM_DEMO_ROOT`，放在 `lkmpg/<ex>-zig/` 下可直接找到。
  - `tools/check_externs.py`（按传入 `PREFIX` 比对 `host.c` 与 C 头原型的返回/参数宽度，忽略参数名和 `const`）和 `tools/check_frames.py`（栈帧 ≤ `MOST_FRAME` 1024，合并 `.cold`）是通用的；但 **`tools/check_entry.py` 是针对单个例子硬编码的**（如 hello-3 里写死了 `hello_3_init`、`hello_3_exit`、C 定义的 `hello3_data` 必须是 `GLOBAL OBJECT`、初值 `3`、`hello3_start`/`hello3_stop` 所在节），新例子必须改它的 `verify()` 和 `--self-test` 断言，不能原样拷过去直接用。另外 `build.sh` 向上找 `start-vm.sh` 定位 `LKM_DEMO_ROOT`，若把例子复制到仓库外的 `/tmp` 跑 `build.sh --vm`，必须显式 `export LKM_DEMO_ROOT=/home/reborn/qemu-lkm-demo`。
  - `zig.c` 故意不 `#include` 自己的 `c/<ex>.h` 头文件，让 `host.c` 作为独立编译单元接受 `check_externs.py` 交叉检查，改动这层结构前先想清楚检查链是否会被绕开。

## Git、提交与文档纪律

- **绝不 `git add .` / `git add -A` / `git commit -a`**：`logs/serial.log` 是**已被 git 跟踪**的文件，而 QEMU 的 `-serial file:...` 持续往里追加，只要 VM 跑过工作区就一直有 `M logs/serial.log`。只 `git add` 本次明确要提交的具体文件/目录（如 `git add lkmpg/hello-4-zig`）。
- `.gitignore` 里 `/keys/`、`/run/`、`/seed/`、`/playground/`、`/tools/` 都带根锚定 `/`：根目录 `tools/` 是 `start-vm.sh` 自动下载解包的 genisoimage deb 缓存（不入 git），而 `lkmpg/*/tools/*.py` 和 `zig-lkm/tools/*.py` 是要提交的源码。`keys/` 私钥、镜像、`build/`、`*.o`/`*.ko` 一律不提交。
- 代码注释写**英文**；每个例子的 `README.md` 写**中文、自包含**，把机制（宏展开、节归属、为什么留 C 胶水等）、真实跑通的命令与输出、踩坑和反向验证写清楚。
- 结论和文档数据必须来自真实运行验证，不臆造输出；改动既有例子后至少重跑该例 `./run-qemu.sh` 和相关检查器 `--self-test`。
- 提交信息风格参考 `git log`：英文祈使句短标题（如 `Add hello-3-zig: __init/__initdata/__exit section reclamation in Zig`），远端分支 `origin/main`（SSH 推送可用）。
