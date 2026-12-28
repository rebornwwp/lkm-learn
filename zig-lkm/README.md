# zig-lkm：用 Zig 0.17.1 编写 Linux 内核模块（Zig → C → Kbuild）

本项目是一个**已在 QEMU 客户机真实跑通**的 Linux 内核模块：主要业务逻辑用 **Zig 0.17.1** 编写，目录布局、编译参数和构建链路严格对齐 [`boxd-sh/virtax` 的 `worker/kernel`](https://github.com/boxd-sh/virtax/tree/main/worker/kernel)。它不使用 `zig build` 直接产出 `.ko`，而是先用 Zig 的 C 后端（`zig build-obj -ofmt=c`）把 Zig 转成 C（`host.c`），再交给目标内核官方的 Kbuild 用内核同款编译器编成 `hello_zig.ko`。

> 本文档是 `zig-lkm` 子项目的**完整自包含文档**：从 QEMU 虚拟机环境准备、编译依赖安装、Zig 源码与架构原理，到三道安全防线正负向实测、逆向验证证据和踩坑排错，所需信息全部直接写在这里，无需跳转查阅其他 README。

## 快速开始（TL;DR）

### 环境要求（全部在宿主机免 root 完成）

- **宿主机系统**：Linux 或 WSL2 x86_64（本实验环境为 WSL2 Ubuntu 22.04）。
- **宿主机依赖工具**：`qemu-system-x86_64`、`python3`、`ssh` / `scp` / `ssh-keygen`、下载工具（`curl` 或 `wget`）、ISO 生成工具（脚本会自动用 `apt-get download genisoimage` 在本地用户目录解压一份，无需宿主机 `sudo`）。全程**不需要宿主机 `sudo`**。
- **Zig 版本**：必须是 **`0.17.1`**（`zig-kernel/zig.h` 与该版本严格绑定，`build.sh` 会强制校验 `zig version` 输出）。如果当前 `PATH` 里的 `zig` 不是 `0.17.1`，脚本会自动尝试 `$HOME/.zvm/0.17.1/zig`；你也可以显式指定路径：
  ```bash
  export ZIG=/path/to/zig-0.17.1/zig
  ```
  例如用官方 tar 包解压到 `$HOME/.zvm/0.17.1/zig` 后，设置上面这个变量即可（本机 Zig 0.17.1 实际路径为 `/home/reborn/.zvm/0.17.1/zig`）。

### QEMU 客户机环境与自动准备流程（信息直接写全）

本模块针对的客户机是仓库自带的 QEMU Ubuntu 22.04 虚拟机，具体参数如下（全部已知信息直接列出，不需要去查别的文档）：

| 项目 | 值 / 说明 |
| --- | --- |
| 客户机操作系统 | `Ubuntu 22.04.5 LTS`（cloud-init 云镜像安装，首次启动自动创建 `ubuntu` 用户） |
| 当前实测内核 | `5.15.0-208-generic`（`uname -r`） |
| SSH 登录地址与端口 | `127.0.0.1:10022`（QEMU 用户态 NAT `hostfwd` 把宿主机 `10022` 转发到客户机 `22` 端口） |
| 登录用户名 / 密码 / sudo | 用户名 `ubuntu`；密码 `ubuntu`；该用户**免密 `sudo`**；脚本自动配置的 SSH 密钥认证更是免密码直接登录 |
| SSH 密钥与配置文件位置 | 密钥：仓库根目录 `keys/id_ed25519`（首次启动时自动生成，已被 `.gitignore` 忽略，绝不入库）；SSH 配置：仓库根目录 `run/ssh_config`（别名 `lkm`） |
| 虚拟机磁盘与镜像 | 基础镜像在 `images/` 目录，运行写入落在 overlay 增量盘（`images/ubuntu-lkm.qcow2`），不破坏只读基础镜像 |

从**一台全新克隆的机器**（还没启动过虚拟机）开始，脚本自动完成的步骤如下：

1. 执行 `./zig-lkm/run-qemu.sh` 后，脚本先通过 `run/ssh_config` 尝试 SSH 连接客户机。
2. 如果客户机不可达（例如第一次运行，`keys/`、`run/ssh_config` 还没生成），`run-qemu.sh` 会自动调用上级目录的 `start-vm.sh`：
   - 自动下载 Ubuntu 22.04 cloudimg 镜像并做校验（首次下载需要联网）；
   - 自动生成专用 SSH 密钥对 `keys/id_ed25519`，写入 cloud-init `seed` 配置和 `run/ssh_config`；
   - 基于基础镜像创建 qcow2 overlay 增量盘，以守护进程方式在后台启动 QEMU，并自动等待客户机 SSH 就绪和 `cloud-init` 初始化完成。
3. 客户机连上后，`run-qemu.sh` 会自动检查客户机是否具备模块编译环境（检查 `/lib/modules/$(uname -r)/build/Makefile`、`make`、`gcc` 三者是否都存在）：
   - 已具备（当前实验机状态）：直接打印 `[guest] Build environment ready for kernel 5.15.0-208-generic` 并继续；
   - 缺失：自动在客户机内执行 `sudo apt-get update -y` 和 `sudo apt-get install -y --no-install-recommends linux-headers-$(uname -r) build-essential`（客户机需要能联网访问 Ubuntu 软件源）；
   - 极端情况（apt 源已下架当前精确版本 `5.15.0-208-generic` 的头文件）：脚本会自动改装软件源里最新的 `linux-generic` + 对应头文件和 `build-essential`，自动找出“既有内核镜像 `/boot/vmlinuz-*` 又有匹配头文件”的最高版本号，配置 GRUB 默认启动该项并让客户机重启进入新内核，等待 SSH 恢复后继续（最多自动重试 2 轮）。

### 一键运行命令

在**宿主机仓库根目录**（`qemu-lkm-demo/`，即本目录的上级目录）执行：

```bash
# 一键完成：自动启动/检查 QEMU + 自动装齐内核头文件 → 宿主机 Zig 0.17.1 生成 host.c → 签名校验
#          → 客户机 Kbuild 编成 .ko → 栈帧/FPU 指令检查
#          → 客户机两轮 insmod/rmmod（默认参数 + 自定义 who=lkm-learn）→ 断言 dmesg
./zig-lkm/run-qemu.sh

# 也可以先 cd 进本目录，直接用相对脚本名操作：
cd zig-lkm
./run-qemu.sh          # 等价于上面的完整端到端验证
./build.sh --vm        # 只构建（不自动 insmod），产出 ./build/hello_zig.ko
                       # 注意：build.sh 只负责编译，假定客户机已启动且装好了 headers/gcc/make
                       # 若不确定环境是否就绪，优先用上面的 run-qemu.sh 或先手动跑一次 run-qemu.sh

# 只跑构建期校验工具的单元测试（无需 QEMU，宿主机直接运行）：
python3 tools/check_externs.py --self-test
python3 tools/check_frames.py --self-test
```

在客户机里手动加载（`who` 参数由 C 传进 Zig，Zig 格式化后打印到内核日志）：

```bash
# 以下两种登录方式任选其一（都在宿主机仓库根目录执行）：
./ssh-vm.sh
# 或者直接用原生 ssh 命令（效果完全一样）：
ssh -F run/ssh_config lkm
# 再或者直接指定 IP/端口/密钥：
ssh -p 10022 -i keys/id_ed25519 -o StrictHostKeyChecking=no ubuntu@127.0.0.1

# 进入客户机后：
cd /home/ubuntu/hello_zig_build
sudo insmod ./hello_zig.ko who="lkm-learn"
sudo dmesg | tail -n 5 # 必须加 sudo（Ubuntu 默认 kernel.dmesg_restrict=1）
sudo rmmod hello_zig
```

## 本文目录

- 1. 实测结论与运行环境
- 2. 先澄清概念：C→Zig（`zig translate-c`）与 Zig→C（`zig build-obj -ofmt=c`）方向不同
- 3. 目录结构：与 `virtax/worker/kernel` 逐项对照
- 4. 哪些代码是 Zig 翻译生成的？有没有标注？（重点说明）
- 5. `zig-as-c` 编译参数逐条解释（内核态红线）
- 6. 核心源码讲解
- 7. 三道安全防线（移植自 `virtax` `build.rs` 并实测拦截）
- 8. 构建脚本与 Kbuild 细节说明
- 9. 完整实测记录（正向 + 逆向验证）
- 10. 日常使用与手动交互命令速查
- 11. 踩坑与排错清单

---

## 1. 实测结论与运行环境

- **Zig 版本**：`0.17.1`（本机路径 `/home/reborn/.zvm/0.17.1/zig`；`zig-kernel/zig.h` 已用 `diff` 验证与该版本 `lib/zig.h` **逐字节相同**）。
- **参照模板**：`virtax` 仓库 `worker/kernel/`（构建期把 `zig/*.zig` 编译为 `host.c`，与 `c/*.c` 一起用内核 Kbuild 编译链接）。
- **目标内核**：QEMU 客户机 `Ubuntu 22.04.5 LTS`，内核 `5.15.0-208-generic`（headers 位于 `/lib/modules/5.15.0-208-generic/build`，`CONFIG_CC_IS_GCC=y`、`CONFIG_GCC_VERSION=110400`、`CONFIG_MODVERSIONS=y`、`CONFIG_FRAME_WARN=1024`）。
- **分工原因**：宿主机是 WSL2（内核 `6.6.87.2-microsoft-standard-WSL2`），既没有目标内核头文件也没有免密 `sudo`，因此：
  - **宿主机**运行 Zig 0.17.1 把 `zig/host.zig` 生成纯 C 文件 `host.c`，并做跨语言函数签名宽度校验；
  - **客户机**通过 SSH 接收源码，用客户机自己的内核头文件和内核同款 `gcc 11.4.0` 跑 Kbuild 生成 `hello_zig.ko`；
  - 编出的 `.ko` 拉回宿主机做栈帧深度检查与 FPU/SIMD 指令检查，最后在客户机内 `insmod` / `rmmod` 验证。
- **实测结果**：
  - `insmod` 成功加载，`modinfo` 显示 `vermagic: 5.15.0-208-generic SMP mod_unload modversions`、`license: GPL`；
  - 支持模块参数 `who=`（如 `insmod hello_zig.ko who="lkm-learn"`），该字符串通过 C ABI 传进 Zig，由 Zig 结构体拷贝、切片和字符串格式化后打印到内核日志；
  - `rmmod` 时调用 Zig 的析构逻辑，释放 `kmalloc` 的内存并打印总计问候次数；
  - 三道安全防线（函数签名宽度比对、ABI 版本号校验、栈帧大小检查）全部生效，负向测试均被准确拦截。

一键复现（在宿主机仓库根目录执行）：

```bash
./zig-lkm/run-qemu.sh
```

它会自动完成：检查/启动 QEMU → `./build.sh --vm`（Zig→C→客户机 Kbuild→静态检查）→ 默认参数 `insmod`/`rmmod` → 自定义 `who="lkm-learn"` 参数 `insmod`/`modinfo`/`rmmod` → 再次加载留待交互观察 → 校验 `sudo dmesg` 中的关键日志行，全部匹配才返回退出码 `0`。

---

## 2. 先澄清概念：C→Zig（`zig translate-c`）与 Zig→C（`zig build-obj -ofmt=c`）方向不同

在 Zig 里，“C 和 Zig 互转”有两个**方向完全相反**的操作，使用的命令也完全不同，必须先分清楚：

| 转换方向 | 命令/工具 | 作用与版本差异 | 在本项目中的角色 |
| --- | --- | --- | --- |
| **C → Zig**（把 C 头文件/源码翻译成 Zig 代码） | **`zig translate-c`** | **Zig 0.17.1 官方的 C→Zig 翻译方式**。在 **0.16.0 及更早版本**，常见做法是在 Zig 代码里使用编译器内置的 C 头文件导入函数做编译期内联翻译；到了 **0.17.1**，该内置函数已被编译器**彻底移除**，C 头文件翻译统一改用独立的 `zig translate-c` 子命令完成 | 这是把 C 变成 Zig 的方向，**不是**本模块把 Zig 逻辑变成 C 的链路；本项目构建链路不调用它 |
| **Zig → C**（把 Zig 源码翻译成 C 代码） | **`zig build-obj -ofmt=c`** | Zig 编译器的 **C 后端（C backend）**，把 `.zig` 源码输出成等价的 `.c` 文件（本项目输出为 `host.c`） | **本项目的核心链路**：在 `zig-as-c` 参数配合下生成 `host.c`，再交给内核 Kbuild 编译 |

### Zig 0.16.0 与 0.17.1 在 C→Zig 翻译上的变化（已在本机 0.17.1 实测验证）

这个版本差异我们在本机 `/home/reborn/.zvm/0.17.1/zig`（`zig version` 输出 `0.17.1`）上做了两组对照实测，不是凭印象写的：

1. **`zig translate-c` 子命令实测可用（退出码 `0`）**：`zig help` 输出中明确列出 `translate-c      Convert C code to Zig code`。新建一个只含一行 `int add_one(int x);` 的 `demo.h`，执行：
   ```bash
   zig translate-c demo.h
   ```
   实际生成的 Zig 代码开头如下（真实输出原样摘录）：
   ```zig
   const __root = @This();
   pub const __builtin = @import("std").zig.c_translation.builtins;
   pub const __helpers = @import("std").zig.c_translation.helpers;
   pub extern fn add_one(x: c_int) c_int;
   ```
   生成的文件尾部还能看到 `pub const __VERSION__ = "Aro aro-zig";`——这说明 **Zig 0.17.1 的 `translate-c` 底层已经换成了纯 Zig 编写的 Aro C 前端**，不再是旧版本内置方案依赖的 libclang。如果要离线翻译一批头文件给 Zig 用，标准做法就是执行 `zig translate-c xxx.h > xxx.zig`，然后在 Zig 里 `@import("xxx.zig")`。
2. **0.16.0 时代的内置 C 导入方式在 0.17.1 已被移除**：写了一个使用旧内置 C 导入函数（搭配内置 include 函数引入 `<stdio.h>`）的测试 `.zig` 文件，用本机 0.17.1 执行 `zig build-obj` 编译，**直接报错退出（退出码 `1`）**，报错原文开头为：
   ```text
   error: invalid builtin function: ...
   ```
   （即编译器提示这是一个无效的内置函数——旧的 C 导入内置函数在 0.17.1 中已不存在。）所以在 Zig 0.17.1 里谈论 C 头文件翻译成 Zig 时，应当说 **`zig translate-c`**，而不能再按 0.16.0 的做法去写旧的编译器内置导入函数。

### 那为什么本项目（以及 `virtax`）连 `zig translate-c` 也不用，不去翻译内核头文件？

本项目遵循 `virtax` 的分层架构：**Zig 完全不翻译、也不包含 Linux 内核头文件**，而是在 `zig/kernel.zig` 里手写极少量 `extern fn` 声明，去调用 `c/kernel_ops.c` 里手写的薄 C 封装。原因有三点：

1. **内核里的很多“函数”其实是宏或内联包装，即使把声明翻译成 Zig 也链接不上**：例如客户机 5.15 内核里 `printk` 是宏：
   ```c
   #define printk(fmt, ...) printk_index_wrap(_printk, fmt, ##__VA_ARGS__)
   ```
   `Module.symvers` 里实际导出的符号是 `_printk`（`0x92997ed8 _printk vmlinux EXPORT_SYMBOL`），根本没有叫 `printk` 的可链接函数符号。所以无论是手写 `extern fn printk(...)`，还是用 `zig translate-c` 把声明翻成 `pub extern fn printk(...)`，链接进模块时都会因为找不到名为 `printk` 的符号而失败，必须经过 C 层调用 `pr_info` 宏展开（宏展开后调用的正是 `_printk`）。
2. **内核头文件严重依赖内核 Kbuild 的宏上下文**：内核头里有海量条件编译（依赖内核构建时生成的 `include/generated/autoconf.h`）、GNU C 扩展、`__attribute__` 和特定编译参数。用 `zig translate-c` 单独离线翻译内核头，很难完整复刻内核 Kbuild 传给预处理器的全部 `-D` 宏和包含路径，翻译出的结构体布局或内联函数极易与运行中的内核 ABI 不一致。手写我们只需要的那几个简单参数/返回值原型（`const char *`、`u64`、`void *`），反而最简单、最可控。
3. **清晰的安全边界**：所有碰内核 API（`pr_info`、`kmalloc`、`kfree`、`module_init`、`MODULE_LICENSE`）的地方都是几行短小的 C，一眼能审完；复杂的业务逻辑（状态机、数据结构、字符串处理、错误处理）全在内存安全、有 `slice`/`errdefer`/错误联合体的 Zig 里写。两边只靠宽度明确的 `hello_zig_*` C 函数签名通信（并由 `tools/check_externs.py` 自动校验）。

整体分层架构：

```text
┌──────────────────────────── 纯 Zig 世界（不 include 任何内核头） ───────────────────────────┐
│ zig/host.zig    入口：export fn hello_zig_start/stop/greet_count(...) callconv(.c)          │
│ zig/greeter.zig 主逻辑：Greeter 结构体、方法、slice、错误联合、errdefer、printSentinel      │
│ zig/kernel.zig  extern fn 声明 C 薄封装（hello_zig_log_info / kmalloc / kfree）+ 易用封装  │
│ zig/abi.zig     export const hello_zig_abi_version: u32 = 1;                               │
└───────────────────────────────────────┬────────────────────────────────────────────────────┘
                                        │ zig build-obj -ofmt=c （参数见 zig-as-c）
                                        │ 目标 x86_64-linux-none（无 libc、无 OS 假设）
                                        ▼
                              build/module/host.c（生成的纯 C）
                                        │ 被 zig.c 包装：#undef noinline、#define __STDC_NO_ATOMICS__ 1
                                        ▼
┌──────────────────────────── C 胶水层（唯一碰内核头的地方） ─────────────────────────────────┐
│ c/main.c       module_init/module_exit/module_param/MODULE_LICENSE("GPL") + ABI 版本比对     │
│ c/kernel_ops.c pr_info / kmalloc(GFP_KERNEL) / kfree 的薄封装，函数名统一 hello_zig_ 前缀    │
│ c/hello_zig.h  双向函数原型声明（供 c/*.c include，并供 check_externs.py 与 host.c 比对）    │
│ c/abi.h        #define HELLO_ZIG_ABI 1                                                     │
└───────────────────────────────────────┬────────────────────────────────────────────────────┘
                                        │ make -C /lib/modules/$(uname -r)/build M=$PWD modules
                                        │ Makefile → ./compiler（选内核同款 gcc）→ Kbuild
                                        ▼
            c/main.o + c/kernel_ops.o + zig.o ──LD + MODPOST(含 CONFIG_MODVERSIONS CRC)──> hello_zig.ko
```

### 常见疑问：为什么用 Zig 而不是 Rust？Rust 不是更好吗？

先给一个诚实的判断：**单论“内核模块语言的成熟度与官方支持”，Rust 确实是目前更强的选择**——Rust for Linux 自 **6.1** 起进入内核主线，有编译期借用检查带来的内存安全与并发安全（`Send`/`Sync`）、官方维护的 in-tree `kernel` crate，以及真实落地的驱动（如 Android binder 的 Rust 重写、Apple AGX GPU 驱动）。如果目标是“在现代内核上写一个能并入主线、长期维护的生产级驱动”，选 Rust 通常更稳妥。

但本项目选 Zig 有几个非常具体、且已在本机环境核实过的原因：

1. **本项目的目标就是复现 `virtax` 的 Zig 内核模块技术**：需求明确指定用 Zig 0.17.1、严格对齐 `virtax/worker/kernel` 的结构与编译链路，而 `virtax` 本身就是一个 Zig 项目。这是一次针对特定技术路线的学习与复现，不是“所有语言里挑最优”的通用选型。
2. **决定性现实原因：本客户机内核是 `5.15.0-208-generic`，早于 Rust for Linux，根本没有 Rust 支持**。实测确认：该内核配置里没有 `CONFIG_RUST`、内核头目录里没有 `rust/`、`scripts/Makefile.build` 里 0 处 rust 引用。Rust 支持是 6.1（2022 年）才进主线的，5.15（2021 年 LTS）没有。要写 Rust 模块，就得把客户机换成 ≥6.1 且开启 `CONFIG_RUST=y` 的内核，还要装**与内核严格版本匹配的特定 nightly `rustc`** + `bindgen`（依赖 libclang）+ `rustfmt` 等；而且 Rust for Linux 主要面向 **in-tree（内核源码树内）** 模块，**out-of-tree（树外）Rust 模块目前支持仍很有限**。这是一次相当大的环境改造。
3. **Zig→C 这条路能在“任何原装内核”上跑，只需 headers + gcc，不用改内核**：因为它最终产出的是普通 C，交给内核现成的 Kbuild/gcc 编译即可。实测客户机已有 gcc 11.4.0，整个流程零内核改动。这正是它对树外模块、旧内核、发行版原装内核的最大实用优势。
4. **工具链极轻**：Zig 是单个自包含二进制（本机约 177MB，内置 clang/LLVM、开箱即交叉编译），不需要 rustup/cargo/nightly 版本锁定/bindgen/libclang。实测本机 `rustc`/`cargo`/`rustup`/`bindgen` 均未安装。本项目甚至连构建脚本都用 bash 替代了 `virtax` 的 `build.rs`，做到全程零 Rust 依赖。

#### Zig 与 Rust 写内核模块的客观取舍

| 维度 | Rust（Rust for Linux） | Zig（本项目 Zig→C→Kbuild） |
| --- | --- | --- |
| 编译期内存/并发安全 | **更强**：借用检查、所有权、`Send`/`Sync` 在编译期杜绝数据竞争与 use-after-free（safe 代码内） | 较弱：无借用检查；内核态用 `ReleaseSmall` + `no_panic` 关掉了运行时安全检查，靠切片边界、`errdefer` 和人工生命周期/锁纪律 |
| 内核官方支持 | **主线支持**（≥6.1，`CONFIG_RUST`，in-tree `kernel` crate，真实驱动） | 无官方支持，`virtax` 属于先行实验；但 C 后端技巧可绕开内核支持限制 |
| 能否在旧/原装内核上跑 | 需要内核本身带 Rust 支持（≥6.1 + `CONFIG_RUST`） | **可以**：产出普通 C，任何有 headers+gcc 的内核都能编（本例 5.15 实测通过） |
| 工具链重量 | rustc + cargo + bindgen(libclang) + rustfmt，且版本被内核严格锁定 | 单个自包含 `zig` 二进制，内置 C 编译器与交叉编译 |
| C 互操作 | `bindgen` 生成绑定 + `rust/helpers.c` 处理宏 | 平坦 `extern fn` + `callconv(.c)` 直接对接，薄 C 封装处理宏 |
| 语言上手与迭代 | 学习曲线陡（生命周期/traits），大项目收益高，编译偏慢 | 语言小而显式、`comptime`、无隐藏控制流，上手快、迭代快 |
| 生态成熟度（内核方向） | **明显领先**，有内核维护者背书与持续演进 | 实验阶段，社区案例少 |

#### 什么时候该选 Rust，什么时候这套 Zig 方案更合适？

- **选 Rust**：目标是 ≥6.1（最好 6.6/6.12 等 LTS）且开启 `CONFIG_RUST` 的内核、要写能并入主线的驱动、追求最强编译期安全、团队已熟悉 Rust、做长期维护的内核子系统。
- **选本项目这套 Zig 方案**：要在**不重编内核**的前提下给原装/较旧内核（如本例 5.15）写树外模块、想要极轻工具链、复现 `virtax` 技术、模块小且 C 边界薄、追求快速迭代与学习。

一句话：**不是“Zig 全面优于 Rust”，而是“在本项目的目标（Zig 0.17.1 + 对齐 virtax + 在原装 5.15 客户机上零内核改动跑通）下，Zig→C 是务实路线；换 Rust 则需要另一套带 Rust 支持的内核和更重的锁定工具链，也不是本演示要复现的东西。”** 如果后续想对比，完全可以另起一个 ≥6.1 + `CONFIG_RUST` 的客户机再做一版 Rust 模块。

---

## 3. 目录结构：与 `virtax/worker/kernel` 逐项对照

我们的代码位于仓库的 `zig-lkm/` 目录：

```text
zig-lkm/
├── Makefile                 # 调 ./compiler 拿编译器参数，再调内核 Kbuild（仿 virtax）
├── Kbuild                   # obj-m := hello_zig.o；hello_zig-y 组合 C 与 zig.o；CFLAGS_zig.o
├── compiler                 # 读取内核 auto.conf，选择构建内核时的同款 gcc/clang（原样复用）
├── zig-as-c                 # zig build-obj -ofmt=c 的固定参数列表（与 virtax x86_64 一致）
├── zig.c                    # 包装 host.c：#undef noinline、#define __STDC_NO_ATOMICS__ 1
├── zig-kernel/              # zig.h（Zig 官方 0.17.1 运行时头）+ 6 个标准头替身（仅供 zig.o，详解见第 8.3 节）
│   ├── zig.h
│   ├── LICENSE-zig
│   ├── float.h / limits.h / stdarg.h / stdbool.h / stddef.h / stdint.h
├── c/                       # 薄 C 胶水层（碰内核头文件与宏）
│   ├── abi.h                # #define HELLO_ZIG_ABI 1
│   ├── hello_zig.h          # 双向函数原型（对应 virtax 的 c/virtax.h）
│   ├── main.c               # module_init/exit、module_param(who)、MODULE_LICENSE("GPL")
│   └── kernel_ops.c         # hello_zig_log_info* / hello_zig_kmalloc / hello_zig_kfree
├── zig/                     # 模块的主要逻辑（纯 Zig）
│   ├── abi.zig              # pub const version: u32 = 1; export const hello_zig_abi_version
│   ├── kernel.zig           # extern fn 声明与 log / heap 命名空间封装（对应 virtax 的 kernel.zig）
│   ├── greeter.zig          # Greeter 结构体与业务逻辑（对应 virtax 各业务 .zig 文件）
│   └── host.zig             # 根文件：no_panic、comptime 引入子模块、export fn 入口
├── tools/                   # 构建期校验脚本（Python 等价移植自 build.rs 用到的 Rust 模块）
│   ├── check_externs.py     # 移植自 virtax 的 src/externs.rs（含原版测试用例 --self-test）
│   └── check_frames.py      # 移植自 virtax 的 src/frames.rs（含原版测试用例 --self-test）
├── build.sh                 # 编排整个流程（对应 virtax 的 build.rs；用 bash 替代 Cargo/Rust）
├── run-qemu.sh              # 在本项目 QEMU 虚拟机里一键构建、加载、卸载、断言 dmesg
└── README.md                # 本文件：zig-lkm 完整开发、构建原理与实测文档
```

> 关于**哪些代码是 Zig 翻译生成的、`host.c` 在哪里、有没有标注、怎么辨认**，本文下一章（**第 4 章**）做了集中、完整的说明。

与 `virtax` 的对应关系及**有意删改**的地方：

| `virtax/worker/kernel` | 本项目 `zig-lkm` | 说明 |
| --- | --- | --- |
| `compiler`、`zig-as-c`、`zig-kernel/` | 原样复用 | `zig-as-c` 保持 x86_64 参数原样（**不加 `-j1`**，理由见 `virtax` 注释及下文） |
| `Makefile`、`Kbuild`、`zig.c` | 同机制微调 | 模块名改为 `hello_zig`，链接对象列表改为 `c/main.o c/kernel_ops.o zig.o`；`Kbuild` 额外只对 `zig.o` 屏蔽 `unused-function` 和 `declaration-after-statement`（`zig.h` 会带未调用的 `std.Io` vtable 辅助函数，且是 C99 声明风格，而手写的 `c/*.c` 仍然严格检查） |
| `build.rs`（Rust 构建脚本） | `build.sh`（bash） | 用户要求不引入 Rust 工具链；完整保留 `build.rs` 的核心步骤：拷贝固定 `SOURCES` 到干净构建目录 → 强制 `zig version == 0.17.1` → 解析 `zig-as-c` 调 `zig ... -femit-bin=.../host.c zig/host.zig` → 签名校验 → `make ... modules` → 栈帧检查 |
| `src/externs.rs` | `tools/check_externs.py` | Python 等价实现，并额外修复了 C 块注释/行注释里含 `(`、`;` 或前缀名时污染相邻声明解析的问题（有专门回归测试） |
| `src/frames.rs` | `tools/check_frames.py` | Python 等价实现 x86-64 AT&T 反汇编栈帧累加器（含 `push` 挂起计数、gcc 对齐栈保留寄存器 `%r8`~`%r15` 追踪、`.cold` 函数合并），原版单元测试原样搬入并通过 |
| `arm64/`、`hooks.h`、`VIRTAX_TEST_HOOKS`、`version.h`、自研页表/缺页处理代码 | 不引入 | 那些是 `virtax` 内存分配器/页表钩子专有的测试与版本机制；我们只需它的**内核模块骨架与编译链路** |

`zig-kernel/` 里那 6 个小头文件（`stdarg.h`、`stddef.h`、`stdint.h`、`stdbool.h`、`limits.h`、`float.h`）的作用：内核编译环境没有 glibc 开发头文件，而 `zig.h` 会 `#include <stdarg.h>`、`<stdint.h>` 等。`zig-kernel/` 通过 `-I$(src)/zig-kernel` 提供桥接到 `<linux/...>`（如 `<linux/stddef.h>`、`<linux/types.h>`）的极简替代头，让 `host.c` + `zig.h` 能在内核编译环境里顺畅通过。

---

## 4. 哪些代码是 Zig 翻译生成的？有没有标注？（重点说明）

一句话结论：**模块里由 Zig 翻译（`zig build-obj -ofmt=c`）生成的 C 代码就是那个 `host.c` 文件**。它**不在 git 源码目录里**（属于构建产物，每次构建重新生成），并且 **`host.c` 文件本身没有任何“由 Zig 生成”的注释标注**（实测全文件 **0 行注释**）。不过通过下面三层标注/辨认方式（**文件边界标注 → `.ko` 的 DWARF 行号标注 → 符号命名与宏映射标注**），可以 100% 精确知道哪部分代码来自 Zig、哪部分来自手写 C。

### 4.1 文件层面：哪些是手写的，哪些是 Zig 翻译的？（文件边界标注）

> **注意：为什么在上面源码目录里看不到 `host.c`？它是 Zig 翻译后的代码吗？**
>
> 是的，**`host.c` 就是由 Zig 翻译（`zig build-obj -ofmt=c`）生成的 C 代码**。它是构建产物，按惯例**不提交到 git**（已被 `.gitignore` 的 `zig-lkm/build/` 规则忽略），每次构建由 `build.sh` 现场重新生成。生成后它实际存在于两个位置：
>
> - 宿主机：`zig-lkm/build/module/host.c`（同时 `hello_zig.ko` 拷在 `zig-lkm/build/hello_zig.ko`）；
> - 客户机：`/home/ubuntu/hello_zig_build/host.c`（`build.sh --vm` 通过 `tar` over SSH 同步过去的同一目录）。
>
> **一个重要事实：`host.c` 文件本身没有任何“由 Zig 生成”的文字注释头。** 实测本模块生成的 `host.c` 共 86 KB 左右，**注释行数为 `0`**（不像 `bison`/`protobuf` 会在第一行写 `/* Generated by ... */`），它前两行直接是：
> ```c
> #define ZIG_TARGET_MAX_INT_ALIGNMENT 16
> #include "zig.h"
> ```
> 因此项目里对手写与生成代码的**标注方式**是这样分工的：
>
> | 文件 | 来源（是手写的还是生成的？） | 文件里/项目里的标注情况 |
> | --- | --- | --- |
> | `zig/*.zig`（4 个文件） | 手写 Zig 源码 | 我们自己写的源码，里面有中文/英文注释 |
> | **`host.c`** | **Zig 编译器翻译生成（C 后端输出）** | **原文件无任何注释标注**；其生成来源记录在 `zig.c` 注释、本文档和 `build.sh` 的 `[1/5] zig 0.17.1 build-obj -ofmt=c` 构建日志里 |
> | `zig.c` | 手写 C 桥接文件（不是 Zig 生成的） | **顶部注释已明确标注**：`The module's Zig, as the C that Zig writes out of it (host.c, made by the build, never kept in git)...`；正文用 `#include "host.c"` 把生成代码包进来 |
> | `c/main.c`、`c/kernel_ops.c`、`c/abi.h`、`c/hello_zig.h` | 100% 手写 C 胶水层 | 我们自己写的源码，带说明注释 |
> | `build/module/` 下的 `.o`、`.ko`、`Module.symvers`、`modules.order` | 客户机 Kbuild 编译/链接产物 | 全部由编译器/`modpost` 生成，不入 git |
> | 客户机构建目录里的 `hello_zig.mod.c` | **内核 Kbuild 的 `modpost` 自动生成**（放 `MODULE_LICENSE`、vermagic、模块参数表等元数据） | **注意：它不是 Zig 翻译的代码**，是内核构建系统给每个模块自动生成的样板文件 |

补充查看实际生成文件位置的命令（宿主机上可直接执行）：

```bash
ls -la /home/reborn/qemu-lkm-demo/zig-lkm/build/module/host.c
# 查看它的前两行（注意：原文件没有任何生成者注释）：
head -n 2 /home/reborn/qemu-lkm-demo/zig-lkm/build/module/host.c

# 想进客户机看客户机那边的生成物（在仓库根目录执行）：
./ssh-vm.sh 'ls -la /home/ubuntu/hello_zig_build/host.c && head -n 2 /home/ubuntu/hello_zig_build/host.c'
```

**为什么不把 `host.c` 提交进 git，也不手工往它开头加注释？**
- 它是 `build.sh` 每次调用 `zig build-obj -ofmt=c` 全量覆盖重写的中间产物，手工加进去的注释下次构建就会被冲掉；
- 保持 `host.c` 与 Zig 编译器原始输出一字不差，方便随时和编译器直接输出做 `diff` 比对，同时行号也与 Zig 后端报告的源码位置严格一致；
- 所以对它的“标注”统一放在包装它的 `zig.c` 头部注释、构建脚本日志和本文档里，而不是修改生成物。

---

### 4.2 二进制层面：用 DWARF 行号精确查 `.ko` 里的每个函数来自哪里（最权威）

`host.c` 虽然不带注释头，但编译进 `.ko` 后保留了完整的 DWARF 调试信息，可以精确到“哪个源文件的第几行”来辨认机器指令的来源（以下在客户机 `/home/ubuntu/hello_zig_build` 下实测）。

内核 Kbuild 编译时保留了 DWARF 调试信息，且我们的 `Makefile` 传了 `KCFLAGS='-ffile-prefix-map=$(CURDIR)=.'`，把构建路径映射成了 `./host.c`、`./c/main.c` 这样的相对路径。执行：

```bash
objdump -d -l hello_zig.ko
```

输出里每个函数标签下面紧跟的两行就是它的源文件与行号（以下是本次实测抓取的完整结果整理）：

**第 1 组：来自 `./host.c` 的函数 = Zig 翻译后的代码（经 `zig.c` 编译成 `zig.o`）**

| 函数符号名 | DWARF 定位（源文件:行号） | 它是什么 |
| --- | --- | --- |
| `hello_zig_start` | `./host.c:653` | 我们写的 `zig/host.zig` 导出的启动入口 |
| `hello_zig_stop` | `./host.c:608` | 我们写的 `zig/host.zig` 导出的停止入口 |
| `hello_zig_greet_count` | `./host.c:581` | 我们写的 `zig/host.zig` 导出的计数查询 |
| `greeter_Greeter_greet__903` | `./host.c:737` | `zig/greeter.zig` 里 `Greeter.greet` 方法被编译成的内部 C 函数 |
| `Io_Writer_unimplementedSendFile__1499`、`Io_Writer_failingRebase__1495`、`Io_Writer_noopFlush__1428`、`Io_Writer_writeAll__1444`、`Io_Writer_splatByteAll__1448`、`Io_Writer_alignBuffer__1462`、`Io_Writer_printIntAny__func_11__1883...`、`Io_Writer_fixedDrain__1500` 等 | `./host.c:2109` / `:2115` / `:2121` / `:2566` / ... | **Zig 标准库被连带生成进来的辅助代码**：`std.mem.printSentinel` 内部依赖 `std.Io.Writer` 接口表（vtable），C 后端把这些没被调用的 vtable 辅助函数也输出进了 `host.c` 并编进了 `zig.o`（这正是 `Kbuild` 的 `CFLAGS_zig.o` 要对 `zig.o` 屏蔽 `unused-function` 警告的原因！） |

按 `objdump -d -l` 的源文件行号映射条目统计：整个 `.ko` 里有 **264 处映射到 `./host.c`**，手写 C 合计只有 **36 处**（`c/main.c` 15 处、`c/kernel_ops.c` 21 处）——约 **87%** 的指令行映射都来自 Zig 生成的代码，直观印证了“主要逻辑确实是 Zig 写的”。

**第 2 组：来自 `./c/main.c` 的函数 = 手写 C 模块入口（不是 Zig 翻译的）**

```text
<init_module>     ==>  ./c/main.c:19    (c/main.c 里的 hello_zig_init 被 module_init 宏别名成 init_module)
<cleanup_module>  ==>  ./c/main.c:37    (c/main.c 里的 hello_zig_exit 被 module_exit 宏别名成 cleanup_module)
```

**第 3 组：来自 `./c/kernel_ops.c` 的函数 = 手写 C 内核 API 薄封装（不是 Zig 翻译的）**

```text
<hello_zig_log_info>      ==>  ./c/kernel_ops.c:15
<hello_zig_log_info_u64>  ==>  ./c/kernel_ops.c:20
<hello_zig_log_err>       ==>  ./c/kernel_ops.c:25
<hello_zig_kmalloc>       ==>  ./c/kernel_ops.c:30
<hello_zig_kfree>         ==>  ./c/kernel_ops.c:35
```

### 4.3 符号命名层面：看 `__数字` 后缀和 `host.c` 里的 `#define` 映射宏（快速肉眼辨认）

打开 `host.c` 第 443～449 行附近，可以看到 Zig C 后端专门给 `export` 符号生成了映射宏：

```c
#define host_hello_zig_greet_count__222 hello_zig_greet_count
#define abi_hello_zig_abi_version__295 hello_zig_abi_version
#define host_hello_zig_stop__221 hello_zig_stop
#define host_hello_zig_start__220 hello_zig_start
```

规律总结：
- **带 `__数字` 后缀的名字**（例如 `host_hello_zig_start__220`、`greeter_Greeter_greet__903`、`Io_Writer_writeAll__1444`）是 **Zig C 后端的内部命名格式**：`<Zig模块名>_<作用域路径>__<编译器内部编号>`。`nm hello_zig.ko` 里凡是带这种 `__编号` 后缀的小写/下划线函数，都是从 `host.c` 来的 Zig 翻译代码。
- `export fn` 导出的符号（`hello_zig_start` 等 3 个函数 + `hello_zig_abi_version` 常量）因为名字太干净、看不出后缀，单看名字分不清——**这时用方法 A 的 `objdump -d -l` 或 `addr2line` 查行号最准**，它们都会指向 `./host.c`。

---

## 5. `zig-as-c` 编译参数逐条解释（内核态红线）

`zig-as-c` 文件每行一个词（或以 `#` 开头的注释），`build.sh` 读出的参数依次传给 `zig`：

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

| 参数 | 含义与为什么必须这样写 |
| --- | --- |
| `build-obj -ofmt=c` | 不生成 `.o` 机器码，而是让 Zig 的 C 后端输出 C 源代码（默认输出文件名是 `host.c`，我们用 `-femit-bin=<路径>/host.c` 显式指定位置） |
| `-target x86_64-linux-none` | freestanding（无操作系统 libc ABI 假设）目标：`none` 表示没有用户态 C 运行库，避免生成依赖 glibc 行为的代码 |
| `-mcpu=x86_64-sse-sse2-mmx-x87` | **最容易看反的一条！** 在 LLVM/Zig 的 CPU feature 语法里，名字前面的 `-` 是**关闭（disable）**该特性！所以这条的意思是**关闭** SSE、SSE2、MMX、x87，而不是启用它们。Linux 内核正常模块代码里**严禁使用 FPU/SIMD**（否则在内核态污染用户进程的浮点/SIMD 寄存器上下文，轻则用户程序算错数，重则内核直接报错；内核要用 FPU 必须显式 `kernel_fpu_begin()`/`end()` 且有很多限制） |
| `-mno-red-zone` | 关闭 x86-64 SysV ABI 默认的“栈红区”（RSP 下方 128 字节函数可自由使用而不动 RSP）。**用户态**信号处理有内核帮忙跳过红区，但**内核态**中断/异常直接在当前栈顶往下压栈，会踩烂红区里的局部变量，所以内核代码一律 `-mno-red-zone`（内核自身 Kbuild 也带这个参数） |
| `-fno-stack-check` | 关闭栈溢出探测辅助调用（stack-clash probing），避免生成调用外部探测函数的代码 |
| `-O ReleaseSmall` | 优化体积的 release 模式，不带 Debug 模式的巨大安全断言栈开销；这里注意一个细节：内核 Kbuild 自身会给 `c/*.c` 和 `zig.c` 加上内核配置的加固选项（如客户机的 `CONFIG_UBSAN`、栈保护 `__stack_chk_fail` 等），从 `nm -u` 能看到这些符号由内核正常提供，链接完全没问题 |

另外两条硬约束：

1. **`zig.h` 必须与 Zig 编译器版本严格一致**：`host.c` 第一行是 `#include "zig.h"`，里面全是 Zig 编译器内置运行时辅助函数。`build.sh` 强制检查 `zig version` 输出必须等于字符串 `0.17.1`，否则直接退出（本机 `~/.zvm` 下同时存在 `0.15.2`、`0.17.0`、`0.17.1`，脚本不怕拿错版本）。
2. **`pub const panic = std.debug.no_panic;` 必须写在根文件 `zig/host.zig` 里**：Zig 默认 panic 处理会尝试格式化调用栈并写文件描述符 2（stderr），内核模块里没有 `stderr`！用 `std.debug.no_panic` 后，如果发生理论上不可达的路径会走编译器 `unreachable` 陷阱而不是试图调用 OS 写日志；同时我们自己的业务逻辑全部用错误联合返回值把错误显式传回 C 层。

---

## 6. 核心源码讲解

### 1. Zig 如何“调用内核”：`zig/kernel.zig` + `c/kernel_ops.c`

Zig 这边只写平坦 C ABI 的 `extern fn`（指针宽度、整数宽度清晰）：

```zig
extern fn hello_zig_log_info(msg: [*:0]const u8) void;
extern fn hello_zig_log_info_u64(label: [*:0]const u8, value: u64) void;
extern fn hello_zig_log_err(msg: [*:0]const u8, err: c_int) void;
extern fn hello_zig_kmalloc(size: usize) ?*anyopaque;
extern fn hello_zig_kfree(ptr: ?*anyopaque) void;

pub const heap = struct {
    pub fn create(comptime T: type) ?*T {
        const raw = hello_zig_kmalloc(@sizeOf(T)) orelse return null;
        return @ptrCast(@alignCast(raw));
    }
    pub fn destroy(ptr: anytype) void {
        hello_zig_kfree(ptr);
    }
};
```

对应的 C 薄封装 `c/kernel_ops.c`（只 include 内核头，不 include `host.c`）：

```c
void hello_zig_log_info(const char *msg)
{
	pr_info("hello_zig: %s", msg);
}
...
void *hello_zig_kmalloc(u64 size)
{
	return kmalloc((size_t)size, GFP_KERNEL);
}

void hello_zig_kfree(void *ptr)
{
	kfree(ptr);
}
```

`c/hello_zig.h` 中统一用 `u64`/`int`/`const char *` 等固定宽度类型声明原型，且所有跨语言函数（包括 Zig 导出给 C 调用的、C 实现给 Zig 调用的）**全部以 `hello_zig_` 开头**——这是 `check_externs.py` 筛选需要比对的函数集合的依据。

### 2. Zig 的主逻辑：`zig/greeter.zig`

展示了在 C 后端下依然好用的 Zig 语言特性：

- `struct` 字段默认值、方法语法（`self: *Greeter`）、`[]const u8` 切片与边界检查；
- **错误联合 `StartError!*Greeter`** 与 `errdefer kernel.heap.destroy(self)`（出错自动回滚内存）；
- 定长栈缓冲区 + 格式化字符串：注意 **Zig 0.17 标准库 API 变更踩坑**——老教程常见的 `std.fmt.bufPrintZ` 在 0.17.1 已经改名为弃用包装，官方推荐直接用 `std.mem.printSentinel`：

```zig
pub fn greet(self: *Greeter) void {
    self.count += 1;
    var line: [192]u8 = undefined;
    const msg = std.mem.printSentinel(
        &line,
        "Hello, {s}! Greeting #{d} from Zig 0.17.1 (ABI {d}), compiled Zig -> C -> .ko!\n",
        .{ self.name(), self.count, abi.version },
        0, // 第 4 个参数是哨兵值（NUL 结尾），返回 [:0]u8，可直接当 C 字符串指针用
    ) catch "greeting format error\n";
    kernel.log.info(msg.ptr);
}
```

`printSentinel` 格式化出的字符串是以 `\0` 结尾的 `[:0]u8`，所以 `msg.ptr` 能直接作为 `[*:0]const u8` 传给 C 的 `const char *msg` 参数。

### 3. Zig 导出给 C 的入口：`zig/host.zig`

```zig
pub const panic = std.debug.no_panic;

comptime {
    _ = abi;      // 强制分析 abi.zig，使其 export const hello_zig_abi_version 被发出
    _ = greeter;
}

var active: ?*greeter.Greeter = null;

export fn hello_zig_start(abi_from_c: u32, who: [*:0]const u8) callconv(.c) c_int {
    if (abi_from_c != abi.version) return -kernel.E.INVAL;
    if (active != null) {
        kernel.log.err("hello_zig_start called while already active", -kernel.E.INVAL);
        return -kernel.E.INVAL;
    }
    const g = greeter.Greeter.create(std.mem.span(who)) catch |err| {
        const code: c_int = switch (err) {
            error.OutOfMemory => -kernel.E.NOMEM,
            error.InvalidName => -kernel.E.INVAL,
        };
        kernel.log.err("Greeter.create failed", code);
        return code;
    };
    active = g;
    kernel.log.info("Zig logic starting (struct + slice + error union + std.mem.printSentinel working)\n");
    g.greet();
    g.greet();
    return 0;
}

export fn hello_zig_stop() callconv(.c) void { ... }
```

要点：
- 必须用 `export fn ... callconv(.c)`，让 Zig 按 C 调用约定导出全局可见符号，函数名与 C 原型完全一致。
- `std.mem.span(who)` 把 NUL 结尾的 `const char *` 转成 Zig `[]const u8` 切片，`Greeter.create` 再检查长度（非空且 `< 64` 字节）并用 `@memcpy` 拷进结构体自己的定长缓冲区 `name_buf`，不依赖模块参数内存在卸载前的生命周期。
- C 的模块入口 `c/main.c` 负责 `module_init`/`module_exit`/`MODULE_LICENSE("GPL")`，并在调用 `hello_zig_start` **之前**先比对 `hello_zig_abi_version` 与 `HELLO_ZIG_ABI` 宏是否相等。

### 4. 内核接口用多了，`c/` 封装会不会“爆炸”？（含 3 组真实实验与对策）

**直接结论：如果机械地按“1 个内核函数 → 1 个 C 包装函数”去包，数量确实会线性增长，而且每个接口要同步改 3 个地方（`c/*.c` 实现、`c/*.h` 原型、`zig/kernel.zig` 的 `extern fn`）。但真实项目里并不是每个内核接口都需要 C 包装，也不能乱包。** 下面用 `virtax` 真实代码和本机 3 组实测实验说明边界。

#### 先看 `virtax` 自己的真实规模

`virtax` 并没有把所有逻辑都写成薄转发：
- 它的 `zig/kernel.zig` 里有 **108 个 `extern fn`**，**全部带 `virtax_` 前缀**（没有一个直接 `extern` 内核符号）；
- 它的 `c/` 目录也没有把所有封装塞进一个文件，而是按子系统拆成了 **14 个 `.c`/`.h` 文件（不含 LICENSE 共约 2900 行）**：`lock.c`（54 行，9 个函数）、`heap.c`（69 行，9 个函数）、`page.c`、`memory.c`、`file.c`、`inode.c`、`store.c` 等。

为什么 `virtax` 连 `mutex_lock` 都要包一层？看它的 `c/lock.c` 和 `c/heap.c` 就明白了，那里装的**不是纯转发，而是 C 专属语义**：
- `virtax_lock` 锁的是 `static DEFINE_MUTEX(virtax_mutex);`——一个用 C 宏静态初始化在 C 文件里的全局锁（Zig 里没法直接写 `DEFINE_MUTEX` 宏，也不用关心 `struct mutex` 在不同内核 `.config` 下的字节大小）；
- `virtax_alloc(size)` 调的是 `kvzalloc(size, GFP_KERNEL)`——隐藏了 `GFP_KERNEL` 宏常量和 `kvzalloc` 内联函数逻辑，且只暴露“分配策略”而不是把 `kmalloc`/`kcalloc`/`kvmalloc`/`vzalloc` 全包一遍；
- `virtax_copy_to_user(u64 to, ...)` 做了 `(void __user *)(uintptr_t)to` 地址空间指针强转，并把 `copy_to_user` 返回的“未拷贝字节数”转换成 Zig 习惯的 `0` 或 `-EFAULT`。

#### 实验 A：很多内核接口其实可以不写 C 包装，Zig 直接 `extern fn` 调用（已在客户机 insmod 实测通过）

查客户机 `/usr/src/linux-headers-$(uname -r)/Module.symvers`，内核接口分两类：

| 类型 | 实测例子（5.15.0-208-generic `Module.symvers`） | Zig 能否不写 C 包装直接 `extern fn`？ |
| --- | --- | --- |
| **真实导出的函数符号** | `kfree`（`0x037a0cba kfree vmlinux EXPORT_SYMBOL`）、`__kmalloc`、`mutex_lock`、`mutex_unlock`、`msleep`、`filp_open`、`filp_close`、`kernel_read`、`kernel_write`、`strlen`、`memcpy`、`memset` 都在导出表里 | **能！** 参数/返回值是平坦 C ABI（整数、指针、`usize`、`c_int`）且不依赖宏初始化器时，直接在 Zig 写 `extern fn` 即可，**0 行 C 包装**。例如 `extern fn kfree(p: ?*anyopaque) void;`——`hello_zig_kfree` 这种纯转发包装在技术上其实可以省掉（本项目保留它只是为了教学示例统一走 `hello_zig_*` 边界） |
| **宏 / 内联函数 / 非导出内部符号** | `printk`（NOT-EXPORTED，宏，真实符号 `_printk`）、`kmalloc`（NOT-EXPORTED，头文件内联/宏，按 `size` 常量折叠选择 `kmalloc_caches`/`kmem_cache_alloc_trace`/`__kmalloc`，实测 `nm -u` 中 C 的 `kmalloc` 变成了 `kmem_cache_alloc_trace`）、`copy_to_user`（NOT-EXPORTED，内联含 `access_ok`/`__user`，导出的是 `_copy_to_user`）、`udelay`（NOT-EXPORTED）、`mutex_init`（宏，带锁名/lockdep key） | **不能直接 extern 这个名字**（写了也链接不上或宏展开缺失），必须经过 C 宏展开，或者手动改用底层真实导出符号 |

实验 A 实测过程与结果（在客户机 `/tmp` 临时目录测试，测完已清理，未改动仓库代码）：
1. 写了一个只含下面 4 行有效代码的 `direct.zig`（没有任何对应 C 包装函数）：
   ```zig
   extern fn strlen(s: [*:0]const u8) usize;
   extern fn kfree(p: ?*anyopaque) void;
   export fn direct_strlen_test() usize { return strlen("hello direct kernel call"); }
   export fn direct_kfree_from_zig(p: ?*anyopaque) void { kfree(p); }
   ```
2. 用 `zig-as-c` 原版参数跑 `zig build-obj -ofmt=c` 生成 `host.c`，再交客户机 Kbuild 编译 `direct_test.ko`：**退出码 `0`**。`nm -u direct_test.ko` 里直接是 `U kfree` 和 `U strlen`（直接引用 vmlinux 导出符号）。
3. 客户机 `insmod` 后 `dmesg` 真实输出（C 里 `kmalloc` 分配，传给 Zig 直接调 `kfree` 释放）：
   ```text
   direct_test: strlen("hello direct kernel call") from Zig = 24 (expect 24)
   direct_test: Zig freed kmalloc'd pointer directly via extern kfree (no wrapper)
   ```
4. 两个安全性确认：
   - `tools/check_externs.py` 只管 `hello_zig_` 前缀的自家桥接函数（`DEFAULT_PREFIX = "hello_zig_"`），直接 extern 内核的 `strlen`/`kfree` 不会被它误判拦截（拿生成的 `host.c` 实跑 `check_externs.py` 退出码为 `0`）。反过来说，直接 `extern` 内核函数的参数宽度要自己在 Zig 里写对（它没有 C 原型帮你交叉比对）。
   - 客户机 `CONFIG_MODVERSIONS=y`，模块的 ABI 版本 CRC 表存放在 `.ko` 的 `__versions` 段（由 `modpost` 扫描所有 `.o` 的真实未定义符号生成，不依赖 C 头文件 `#include`），因此 Zig 直接 `extern` 内核导出符号同样受 `insmod` 时的 CRC 校验保护。

#### 实验 B：不能“提前把几百个包装写好备着”（`modpost` 会拦截没人调用的坏包装）

在 C 里写了一个**全模块没有任何人调用**的普通包装函数 `void unused_bloat_wrapper(void)`，内部调用内核 `kallsyms` 里存在但**未导出**的内部符号 `__x64_sys_getpid`：
- **不加 `static` 时**：Kbuild 跑到 `modpost` 直接失败（退出码 `2`）：
  ```text
  ERROR: modpost: "__x64_sys_getpid" [...] undefined!
  ```
  原因：`modpost` 检查链接进模块的**所有 `.o` 的全部未定义符号**，不管这个 C 函数有没有被调用；非 `static` 全局函数一定会被编进 `.o`。
- **加上 `static` 后**：GCC `-O2` 会把没人调用的 `static` 死函数整个删掉，Kbuild 编译通过（退出码 `0`），`nm -u` 里也完全没有了 `__x64_sys_getpid`。

#### 控制 `c/` 规模的 4 条实操原则

1. **分流（少写 C）**：先用 `grep -w 符号名 /lib/modules/$(uname -r)/build/Module.symvers` 查一下。如果它是 `EXPORT_SYMBOL`/`EXPORT_SYMBOL_GPL`（本模块 `MODULE_LICENSE("GPL")` 两种都能用）且参数只是普通整数/指针，直接在 Zig 里 `extern fn` 调用（如 `kfree`、`msleep`、`strlen`、`memcpy`），**不写 C 包装**；宏、内联、`__user` 转换、`DEFINE_*` 初始化器才写 C。
2. **包“策略与语义”，不包“1:1 函数转发”**：学 `virtax` 的 `heap.c`——不要分别包 `kmalloc`/`kmalloc_array`/`kcalloc`/`kvmalloc`/`vzalloc` 五六个函数，而是根据你的业务定义一个 `my_alloc(size)`（在 C 里固定好 `GFP_KERNEL` 和分配策略）。一个策略包装顶掉一排内核接口。
3. **按子系统拆文件，复杂内核对象放在 C 侧持有**：接口多了以后，`c/` 目录自然演进成 `c/mem.c`、`c/lock.c`、`c/file.c`，Zig 侧对应 `zig/kernel/mem.zig` 等（在 `Kbuild` 的 `hello_zig-y` 里把新增 `.o` 加进去即可），避免单文件膨胀。`mutex`/`spinlock`/链表头/工作队列这类依赖宏初始化和 `.config` 布局的对象，在 C 文件里静态或动态初始化好，Zig 只通过指针/句柄操作。
4. **接口上百个时用脚本生成（消灭“一处接口改三处”）**：写一个小 Python 生成器（例如 `tools/gen_wrappers.py`），用一张表（包装名、返回类型、参数类型、包含头文件）同时生成 `c/gen_ops.c`、`c/gen_ops.h` 和 `zig/gen_kernel.zig`，在 `build.sh` 里 `check_externs.py` 之前执行。因为三处签名来自同一张表，既不会写漏也不会类型写歪，而且生成物照样受 `check_externs.py` 宽度检查保护。

### 5. 推荐实践：按需封装 + 业务逻辑写在 Zig（为什么这么做 & 扩展模板）

日常开发最舒服、最不容易出错的模式就是：**保留按需的薄 C 封装，在 Zig 里写自己的业务逻辑**。原因与具体写法如下。

#### 为什么这样做最合理？（三点核心原因）

1. **薄 C 封装是隔离“内核宏与内联复杂度”的防火墙**：
   Linux 内核 API 很多不是普通函数，而是“宏 + 头文件内联函数 + 内核配置宏”的混合体（如 `kmalloc` 依赖 `GFP_KERNEL` 与编译期常量分支，`printk` 是展开成 `_printk` 的宏，`DEFINE_MUTEX` 是静态初始化宏且 `struct mutex` 大小随 `.config` 变）。把这些放进 C 薄封装，交给 Kbuild（内核自己的 gcc + 完整内核头文件与 `autoconf.h`）编译，宏怎么展开、结构体多大、底层链接哪个真实符号，**天然和正在运行的内核 100% 一致**。Zig 只隔着平坦 C ABI（整数、指针）调用它，不必去解析内核预处理体系。
2. **“按需封装”把封装数量交给业务决定，并避开 `modpost` 地雷**：
   - 内核有数万个接口，但一个具体模块实际用到的往往只有几十个。用到什么包什么，封装代码量完全可控。
   - 前面实验 B 已证明：非 `static` 的 C 封装即使没人调用，`modpost` 也会检查其引用的未定义内核符号。按需编写、用到才加，天然保证每个封装都是活的代码，不会平白引入未定义符号链接错误。
   - 对于本身就是真实导出符号、参数又简单的接口（如 `kfree`），包 3 行薄 C（统一走 `hello_zig_` 前缀，受 `check_externs.py` 宽度比对保护）或直接在 Zig 写 `extern fn` 都可以，按团队习惯选即可。
3. **为什么业务代码要写在 Zig 而不是顺手堆进 C 封装？**
   - **C 封装越薄越“笨”，分层越健康**：如果业务循环、状态机也塞进 `c/kernel_ops.c`，C 层就从胶水变成了另一个主体，既失去用 Zig 的意义，又模糊了安全边界。C 封装只做三件事：展开宏、转换类型/标志（如 `GFP_KERNEL`、`__user` 指针）、初始化内核对象，一般 3～8 行即可。
   - **Zig 刚好擅长内核 C 写起来最累的事**：
     - `error{...}!T` 错误联合 + `errdefer` 自动回滚资源（替代 C 里极易漏写的多层 `goto err1 / goto err2` 清理链，本项目的 `zig/greeter.zig` 已实际演示）；
     - 切片 `[]u8` 自带长度边界检查，避免越界；
     - `u32`/`u64`/`usize` 宽度明确，不用猜 C 的 `long` 是多少位；
     - 可以在 `zig/kernel.zig` 里做零成本的二次封装（例如把 C 返回的负 `c_int` 错误码映射成 Zig `error.OutOfMemory` 等错误联合），上层业务只跟干净的 Zig API 打交道。

一句话心智模型：**C 薄封装负责把“内核方言”翻译成标准普通话（平坦 C ABI），Zig 负责用普通话写文章（业务逻辑）。按需封装就是写文章缺哪个词，才去字典登记哪个词。**

#### 加一个内核接口时的三问决策法

1. **它在 `Module.symvers` 里是不是真实导出的符号，且参数只是普通整数/指针？** 是 → 可以直接在 `zig/kernel.zig` 写 `extern fn`（0 行 C），或者包一层 3 行薄 C 纳入 `check_externs.py` 保护。
2. **它是不是宏、头文件内联函数、带 `__user` 地址空间转换，或依赖 `GFP_KERNEL`/`DEFINE_*` 等宏？** 是 → 必须包 C（在 C 里完成宏展开并把固定标志参数定死，让 Zig 侧调用尽量简单）。
3. **这层封装里有没有写业务判断/循环？** 如果有且超过十几行，说明分层位置偏了，应把算法挪回 Zig，C 只保留底层内核原语调用。

#### 按需扩展新内核接口的 4 步代码模板（照抄改名字即可）

下面以“按需增加单调时钟读取 `ktime_get_ns`（内核内联函数）和毫秒睡眠 `msleep`”为例，给出可直接套用的 4 处改动模板（这是按本项目风格编写的扩展示例骨架）：

**第 1 步：在 `c/kernel_ops.c` 写薄 C 实现（头文件在文件顶部统一 include 也行）**

```c
#include <linux/ktime.h>
#include <linux/delay.h>

u64 hello_zig_ktime_ns(void)
{
	return ktime_get_ns(); // 内联函数在 C 编译单元里正常展开
}

void hello_zig_msleep(u32 msecs)
{
	msleep(msecs);
}
```

**第 2 步：在 `c/hello_zig.h` 的 `/* Implemented in C ... */` 区域加两行原型**

```c
u64 hello_zig_ktime_ns(void);
void hello_zig_msleep(u32 msecs);
```
> 注意类型对应：C 的 `u32`（或 `unsigned int`）对应 Zig 的 `u32`，`u64` 对应 `u64`，`int`/`c_int` 对应 `int`/`c_int`，指针统一对应 `void *` 或 `[*:0]const u8`——`tools/check_externs.py` 会自动比对这些宽度。原型名必须保持 `hello_zig_` 前缀。

**第 3 步：在 `zig/kernel.zig` 加 `extern fn` 声明，并顺手封装成 Zig 风格接口**

```zig
extern fn hello_zig_ktime_ns() u64;
extern fn hello_zig_msleep(msecs: u32) void;

pub const time = struct {
    pub const nowNs = hello_zig_ktime_ns;

    pub fn sleepMs(ms: u32) void {
        hello_zig_msleep(ms);
    }

    pub fn nsToMs(ns: u64) u64 {
        return ns / 1_000_000;
    }
};
```

**第 4 步：在业务 `.zig` 文件里写自己的逻辑，并在 `zig/host.zig` 引入**

如果业务写在新文件（例如 `zig/monitor.zig`）里，除了正常的 `const kernel = @import("kernel.zig");` 之外，还要在 `zig/host.zig` 顶部照 `greeter` 的样子加两行，确保它的导出符号被编译进 `host.c`：

```zig
const monitor = @import("monitor.zig");

comptime {
    _ = abi;
    _ = greeter;
    _ = monitor; // 新增：让编译器分析并生成该文件里被引用的导出/业务代码
}
```

随后直接跑 `./zig-lkm/build.sh --vm`（或 `./zig-lkm/run-qemu.sh`），`check_externs.py` 签名宽度检查、Kbuild 编译、`check_frames.py` 栈帧检查和 FPU 指令检查都会自动执行。

---

## 7. 三道安全防线（移植自 `virtax` `build.rs` 并实测拦截）

`virtax` 的构建脚本不只是调一下编译器，它在编译前后做了三道防线。我们完整移植并做了真实负向测试：

### 防线 1：跨编译单元函数签名宽度比对（`tools/check_externs.py`）

**问题**：`zig.c` 里故意**不** `#include "c/hello_zig.h"`（和 `virtax` 一样，`zig.c` 只 include `host.c`），于是 `zig.o` 和 `c/main.o` / `c/kernel_ops.o` 是两个**独立的 C 编译单元**。如果你在 `zig/kernel.zig` 把 `extern fn hello_zig_log_info` 参数写成 `u64`（返回 `u64` 或参数少写一个），而 C 头文件写的是 `void(const char *)`，**gcc 编译时一声不吭，链接也成功**，直到运行时才因为寄存器约定不匹配踩内存崩溃！

**原理**：脚本从 `host.c` 中挑出所有 `zig_extern ... hello_zig_*` 声明（`host.c` 自动生成的 extern 声明），与 `c/hello_zig.h` 去掉注释和预处理行后按 `;` 切分的原型逐一比对“参数个数、每个参数宽度（void / pointer / N bytes）、返回宽度”。返回类型映射表覆盖 `void`、`u32`/`int`/`uint32_t`、`u64`/`size_t`/`uintptr_t`/`unsigned long`、`u8`/`char`、任意带 `*` 的指针（一律视为 8 字节 pointer）。

**负向测试 1（真实运行）**：在临时副本里把 `c/hello_zig.h` 的 `void hello_zig_stop(void);` 改成 `unsigned long hello_zig_stop(void);`，跑 `build.sh --vm`：

```text
[2/5] Checking Zig <-> C function signatures (host.c vs c/hello_zig.h)
/tmp/.../host.c: 1 function signature mismatch(es) against .../c/hello_zig.h:
  - hello_zig_stop is () returning void to the Zig and () returning 8 bytes in header
# 退出码 = 1，Kbuild 根本不会执行
```

### 防线 2：ABI 版本号双重确认（`c/abi.h` ↔ `zig/abi.zig`）

`c/abi.h` 定义 `#define HELLO_ZIG_ABI 1`，`zig/abi.zig` 定义 `pub const version: u32 = 1` 并 `export const hello_zig_abi_version: u32 = version`。C 和 Zig 两边各自独立维护版本宏/常量，模块加载时先比对编译进两边的值，再比对 `hello_zig_start` 运行时传入的 `HELLO_ZIG_ABI`。防止改了接口忘了同步某一边。

**负向测试 2（真实运行）**：在临时副本里只把 `c/abi.h` 改成 `#define HELLO_ZIG_ABI 2`（Zig 保持 `1`）。因为两边类型没变，编译和签名宽度校验都通过（这是预期的，ABI 版本检查在加载时做），但 `insmod` 时：

```text
insmod exit code = 1 (expected non-zero)
insmod output: insmod: ERROR: could not insert module ./hello_zig.ko: Invalid parameters
[ 5601.459759] hello_zig: abi.zig says ABI 1 and abi.h 2: the module is not built from one ABI
module NOT loaded (as expected)
```

### 防线 3：栈帧深度检查 + FPU/SIMD 零指令检查（`tools/check_frames.py`）

内核栈非常小（x86-64 上通常 16 KiB，还要被中断嵌套、系统调用深层调用链共用），绝不能让某个函数一下 `sub $0x2000, %rsp` 干掉半个栈。

- `check_frames.py` 读取 `objdump -d --no-show-raw-insn hello_zig.ko`（AT&T 语法），逐函数累加所有让 `%rsp` 下移的字节数和 `push` 的 8 字节，正确处理：
  - `sub $0x.., %rsp` / `add $-0x.., %rsp` / `leaq -0x..(%rsp), %rsp` / 32 位 `subq/addq/leaq`；
  - `push` 后紧跟 `pop` 不计入峰值（模拟 push/pop 配对），`cmp`/`test` 不改 `%rsp`；
  - gcc 为栈对齐生成的 `lea 0x8(%rsp), %r10; and $-16, %rsp; ... lea -0x8(%r10), %rsp` 模式（追踪 `%r8`~`%r15` 是否被覆盖，覆盖了就报错要求人工看）；
  - 遇到无法静态确定栈移动量的指令（`enter`、`call __chkstk`、`mov %rax, %rsp` 等）**宁可报错拒绝，也不漏报**；
  - 把 `foo.cold` / `foo.cold.12` 的栈帧合并计入 `foo`（防止冷路径函数栈帧被藏在小函数里）。
- 阈值取自内核配置的 `CONFIG_FRAME_WARN`（本客户机为 `1024` 字节），超过即判构建失败。
- 我们的 `build.sh` 还在 `.ko` 反汇编里额外 grep `xmm*`/`ymm*`/`zmm*` 向量寄存器，一旦非零立即报错。

两个 Python 校验工具都支持 `--self-test`，里面**原样收录了 `virtax` 的 `src/externs.rs` 和 `src/frames.rs` 的 Rust 单元测试断言**，已实测全部通过：

```text
check_externs.py self-test: PASS
check_frames.py self-test: PASS
```

本模块正式构建的实测栈帧结果（最大栈帧仅 264 字节，余量非常充足）：

```text
[4/5] Checking .ko stack frames (max allowed: 1024 bytes, CONFIG_FRAME_WARN)
module.ko: 20 functions read, 19 with a frame, 6 of them moving the stack pointer, largest greeter_Greeter_greet__903 264
```

---

## 8. 构建脚本与 Kbuild 细节说明

### 1. `Makefile` 与 `compiler`：为什么要用“内核同款编译器”

`Makefile`（与 `virtax` 一致）先执行 `./compiler <KERNELDIR>` 拿到一串 `make` 变量覆盖参数，再调内核 Kbuild：

```make
KERNELDIR ?= /lib/modules/$(shell uname -r)/build

modules:
	words=$$(sh ./compiler '$(KERNELDIR)') && \
	$(MAKE) -C '$(KERNELDIR)' M='$(CURDIR)' $$words \
		KCFLAGS='-ffile-prefix-map=$(CURDIR)=.' modules
```

`compiler` 脚本读取 `$(KERNELDIR)/include/config/auto.conf` 里的 `CONFIG_CC_IS_GCC`、`CONFIG_GCC_VERSION`、`CONFIG_CC_IS_CLANG` 等，如果内核是用 GCC 11 编译的，它会优先找 `gcc-11` 或 `gcc`，并传入 `CC=...`（避免内核编译用 GCC 而模块用了系统默认 Clang 导致 `Invalid module format` 或 ABI 不一致）。`-ffile-prefix-map=$(CURDIR)=.` 把编译路径前缀映射成 `.`，保证可复现构建（路径不嵌进 `.ko` 调试信息里）。

### 2. 编译输出里两条“看着像问题但正常”的提示

实测客户机 Kbuild 输出里有这两段：

1. `warning: the compiler differs from the one used to build the kernel`
   ```text
   The kernel was built by: gcc (Ubuntu 11.4.0-1ubuntu1~22.04.3) 11.4.0
   You are using:           gcc (Ubuntu 11.4.0-1ubuntu1~22.04.5) 11.4.0
   ```
   原因：Ubuntu 22.04 仓库里的 `gcc-11` 软件包从 `22.04.3` 更新到了 `22.04.5`（内核头包构建后 apt 升级了 gcc 补丁包）。**主版本和完整编译器版本 `11.4.0` 完全一致**，内核检测字符串是整行比对所以提示 warning，对模块 ABI 没有任何影响（`insmod` 正常通过 `vermagic` 与 `MODVERSIONS` CRC 校验）。
2. `Skipping BTF generation for ... due to unavailability of vmlinux`
   原因：客户机只安装了 `linux-headers-5.15.0-208-generic`，没有安装带完整 DWARF 调试信息的 `/usr/lib/debug/boot/vmlinux-...`（`linux-image-...-dbgsym`）。内核编译模块时顺手生成 BTF（BPF 类型格式信息）需要 vmlinux 的 BTF 做基础，找不到就跳过。**BTF 只影响 BPF CO-RE / 高级调试，不影响普通内核模块的加载与运行。**

### 3. `zig-kernel/` 目录详解：Zig 生成的 C 在无 libc 内核里编译的“适配垫片”

一句话概括 **`zig-kernel/` 的作用**：它是专门给 **Zig 翻译出来的 `host.c`** 准备的“**编译运行时头文件（`zig.h`）+ 内核版 C 标准头替身（6 个小头文件）**”，让这份按标准 C 语法生成的代码，能在**没有 glibc/libc 的 Linux 内核环境**里，用内核自己的 `gcc` 正常编译通过。

它**只服务于 `zig.o` 这一个编译目标**——由 `Kbuild` 里这一行精确指定：
```makefile
CFLAGS_zig.o := -I$(src)/zig-kernel
```
手写的 `c/main.c`、`c/kernel_ops.c` 完全不使用这个目录，它们走内核正常的头文件路径。这套目录结构照搬自 `virtax` 的 `worker/kernel/zig-kernel`。

#### 3.1 `zig.h`（248,901 字节，6795 行）：Zig C 后端的“运行时底座”

`host.c` 输出的第二行就是 `#include "zig.h"`。Zig 的 C 后端输出的很多底层操作并不是直接写成普通 C 语句，而是调用 `zig.h` 里的宏和内联函数。

实测本项目 `host.c` 中使用的 `zig.h` 符号示例：
- `zig_static_assert`、`zig_alignOf`（各出现 86 次：静态断言和对齐计算）；
- `zig_u128`（128 位整数类型）；
- `zig_u64_bitCast_u64`（出现 51 次）、`zig_u8_intCast_u64`（出现 8 次）等位转换/整数转换辅助函数；
- `zig_unreachable` 等控制流辅助宏。

它在内核无 libc 环境下能工作，靠以下几个机制配合：
1. **不依赖 `<stdio.h>` 和 `<string.h>`**：`zig.h` 不包含这两个头，而是在第 588～590 行自己声明 `memcpy`/`memset`/`memmove` 原型（参数带 `zig_restrict`），链接时直接链到**内核自己导出的 `memcpy`/`memset`/`memmove` 符号**。这也是 `Kbuild` 给 `zig.o` 屏蔽 `builtin-declaration-mismatch` 警告的原因（声明细节与 gcc 内建原型写法略不同，但 ABI 与内核符号一致）。
2. **第 1 行 `#undef linux`**：`zig.h` 第一行就是 `#undef linux`——因为 Linux 内核 C 编译默认会定义名为 `linux` 的宏（`#define linux 1`），`zig.h` 先取消它防止标识符撞车。
3. **原子操作靠 `zig.c` 配合切到 GCC 内建**：`zig.h` 默认在 `#if (__STDC_VERSION__ >= 201112L && !defined(__STDC_NO_ATOMICS__)) ...` 分支 `#include <stdatomic.h>` 并使用 `atomic_compare_exchange_*`；内核环境没有 libc `stdatomic.h`，所以 `zig.c` 在包含 `host.c` 前定义了 `#define __STDC_NO_ATOMICS__ 1`，让 `zig.h` 走备用的 `__atomic_*` GCC 编译器内建宏分支（第 6374 行往后），由内核 gcc 直接生成 CPU 原子指令。
4. **版本必须与 Zig 编译器严格一致**：`host.c` 调用的辅助函数签名由当前 Zig 版本决定，`zig.h` 也必须来自同一个 Zig 版本。所以 `build.sh` 和 `virtax` 的 `build.rs` 都会强制检查 `zig version` 必须是固定版本（本项目为 `0.17.1`）。

#### 3.2 `zig.h` 和 `LICENSE-zig` 到底是哪个官方项目的？（文件位置与哈希实证）

之前只说“Zig 官方”确实不够直观，这里给出可以直接打开核对的具体位置与验证证据：

- **官方项目名称**：**Zig 编程语言官方编译器项目 `ziglang/zig`**（官网 [`https://ziglang.org`](https://ziglang.org)，GitHub 源码仓库 [`https://github.com/ziglang/zig`](https://github.com/ziglang/zig)）。
- **在上游仓库里的路径**：仓库根目录下的 **`lib/zig.h`**（已通过 SSH 拉取 `ziglang/zig` `master` 的 `git ls-tree -r --name-only HEAD` 核实，树中同时存在 `LICENSE`、`lib/zig.h` 和旧引导编译器遗留的 `stage1/zig.h`——我们用的是 **`lib/zig.h`**，不是 `stage1/zig.h`。GitHub 上对应浏览地址为 `https://github.com/ziglang/zig/blob/master/lib/zig.h`）。
- **在你本机电脑上的具体位置（最容易直接查看的地方）**：Zig 官方工具链发行包解压后的 `lib/` 目录里就自带这个文件，本机路径是：
  ```text
  /home/reborn/.zvm/0.17.1/lib/zig.h
  ```
  它的许可证文件在本机对应：
  ```text
  /home/reborn/.zvm/0.17.1/LICENSE
  ```
- **流转链路**：Zig 官方编译器发行包（`lib/zig.h` + `LICENSE`） → `virtax` 作者把它们原样拷贝到仓库的 `worker/kernel/zig-kernel/zig.h` 并给许可证改名为 `LICENSE-zig` → 我们本项目从 `virtax` 原样沿用这两个文件。

**实测哈希与逐字节比对结果（你可以直接复制下面命令自己验证）**：

```bash
# 查看本机官方 Zig 0.17.1 安装目录里的原始 zig.h（248901 字节）
ls -la /home/reborn/.zvm/0.17.1/lib/zig.h

# 三方 SHA256 对比：官方工具链原始文件 == 本项目 zig-kernel/zig.h
sha256sum /home/reborn/.zvm/0.17.1/lib/zig.h /home/reborn/qemu-lkm-demo/zig-lkm/zig-kernel/zig.h
cmp /home/reborn/.zvm/0.17.1/lib/zig.h /home/reborn/qemu-lkm-demo/zig-lkm/zig-kernel/zig.h && echo "zig.h 逐字节一致"

# 对比许可证文件
cmp /home/reborn/.zvm/0.17.1/LICENSE /home/reborn/qemu-lkm-demo/zig-lkm/zig-kernel/LICENSE-zig && echo "LICENSE 逐字节一致"
```

实测结果（本机命令真实输出整理）：
- `zig.h` SHA256（官方安装目录、我们项目、以及 `virtax` 原仓库三处完全一致）：
  `e3522497909b4187bf82345089afc98e9b48e82c7ab9f840bba8805f99a16eff`
- `LICENSE-zig` SHA256（与官方安装目录 `LICENSE` 及 `virtax` 的 `LICENSE-zig` 完全一致）：
  `5c537d6853e005298a285d508cff9ac7192cea23576c840d485b2b586a7ff177`
- `LICENSE-zig` 文件内容开头为：
  ```text
  The MIT License (Expat)

  Copyright (c) Zig contributors
  ```
  注意版权方写的是 **`Zig contributors`**（Zig 贡献者集体），不是某一个人名。

> 补充说明一个网络核查细节：通过 `git ls-remote` 查询官方 GitHub 仓库 `git@github.com:ziglang/zig.git` 时，当前公开 tag 按版本号排最高只到 `0.15.2`，公开分支只有 `0.15.x` 和 `master`（没有名为 `0.17.1` 的 tag 或分支）。本机的 `0.17.1` 是通过 zvm 安装的工具链发行版本（`zig version` 输出 `0.17.1`），因此核对 `zig.h` 是否匹配当前编译器，**最可靠的方法是 `cmp` 本机工具链目录里的 `~/.zvm/0.17.1/lib/zig.h`**（也就是上面命令验证的方式），不要靠猜 GitHub tag 链接。`build.sh` 里那句报错提示 `zig-kernel/zig.h is the one of zig 0.17.1` 说的就是这个对应关系。

#### 3.3 六个精简标准头文件（总共不到 2 KB）：专门接住 `zig.h` 的 `#include`

`zig.h` 会按顺序包含 `<stdarg.h>`、`<stddef.h>`、`<limits.h>`、`<stdbool.h>`、`<stdint.h>`、`<float.h>`。内核编译默认不搜索 glibc 的头文件目录（无 libc 环境），因此 `zig-kernel/` 提供同名文件，靠 `-I$(src)/zig-kernel` 优先被找到：

| 文件 | 实际内容 | 为什么这样写（内核环境的原因） |
| --- | --- | --- |
| `stdarg.h` | `#include <linux/stdarg.h>` | 直接使用内核自带的可变参数宏（`va_list` 等） |
| `stddef.h` | `#include <linux/stddef.h>` + `<linux/types.h>` | 使用内核的 `size_t`、`ptrdiff_t`、`offsetof`、`NULL`，保证与内核 ABI 完全一致 |
| `stdbool.h` | `#include <linux/types.h>` | 直接使用内核定义的 `bool`、`true`、`false` |
| `stdint.h` | 包含 `<linux/types.h>` 和本目录 `"limits.h"`，并补 `intptr_t`、`INT8_MIN`～`UINT64_MAX`、`INT64_C(c)`/`UINT64_C(c)` 等宏 | 内核头习惯用 `u8/u32/u64` 短名，不一定给全 `UINT64_C(x)` 这种字面量后缀宏，而 `zig.h` 和 `host.c` 大量使用（例如 `host.c` 里的 `UINT16_C(0)`） |
| `limits.h` | 把 `INT_MAX`、`LONG_MAX`、`UINT_MAX` 等全部重写成纯数字表达式（如 `(-9223372036854775807L - 1)`） | **关键原因**：预处理器 `#if` 表达式里**不允许出现 C 类型强制转换（cast）**。若宏值带 cast 放进 `#if` 会直接触发预处理器语法错误；重写成纯整数表达式后，`#if` 才能安全求值 |
| `float.h` | **空文件**（只有一行说明注释，无任何宏定义） | 编译参数 `-mcpu=x86_64-sse-sse2-mmx-x87` 已禁用硬件浮点，内核态代码也不允许随意使用 FPU。只需文件存在使 `#include <float.h>` 不报错即可；`zig.h` 检测不到浮点宏时会触发 `-Wundef`（`#if` 中使用未定义标识符）警告，已由 `Kbuild` 只对 `zig.o` 加的 `-Wno-undef` 屏蔽 |

另外 `zig.h` 中 `<emmintrin.h>` 的引用只出现在 MSVC（`ZIG_TARGET_ABI_MSVC`）分支，Linux GCC 分支根本不会包含它；`<intrin.h>` 同理是 MSVC 专用。

#### 3.4 完整的头文件包含关系图

```text
Kbuild 编译 zig.c（只对 zig.o 加 -I$(src)/zig-kernel）
  └── zig.c
      ├── #include <linux/types.h>            ← 内核基础类型
      ├── #undef noinline                     ← 内核把 noinline 定义为宏，而 zig.h 用 #ifdef noinline 探测同名属性，先取消宏防撞车
      ├── #define __STDC_NO_ATOMICS__ 1        ← 让 zig.h 原子操作走 GCC __atomic_* 内建，而不是 <stdatomic.h>
      └── #include "host.c"                   ← Zig 编译器生成的 C（业务逻辑全在这里）
          ├── #define ZIG_TARGET_MAX_INT_ALIGNMENT 16
          └── #include "zig.h"                ← 来自 zig-kernel/zig.h（Zig 0.17.1 官方运行时底座）
              ├── #include <stdint.h> 等 6 个头 ← 命中 zig-kernel/ 中的精简内核版替身
              └── 声明 memcpy/memset/memmove     ← 链接时直接解析到内核导出的同名符号
```

**总结**：`zig-kernel/` 平时不需要你修改，也不需要往里面写业务代码。`zig.h` 负责提供 Zig 语言底层语义对应的 C 辅助实现；6 个小头文件负责在内核无 libc 的环境里给 `zig.h` 提供刚好够用、类型宽度正确、能在 `#if` 里安全求值的标准头定义。

### 4. 未来展望：如果 Zig 能力变强，这套方式和这些“hack”会不会被移除？

**结论先行：未来 Zig 能力变强，确实可以去掉一部分“因为绕道 C 后端（`zig build-obj -ofmt=c`）而产生的补丁和 hack”（例如 `zig-kernel/` 替身头、`zig.c` 宏补丁、`Kbuild` 针对 `zig.o` 的一串警告豁免）；但有另一部分麻烦并不是 Zig 的锅，而是 Linux 内核本身的架构决定的，只要 Linux 内核还用 C 宏和内联函数暴露 API，它们就不会消失。**

更重要的是：目前 `virtax` 选择 `Zig → C → Kbuild` 而不直接 `zig build-obj` 输出原生 `.o`，不只是因为 Zig 能力不够，还因为**走 Kbuild 用内核自己的 gcc 编译能带来一些直接生成 `.o` 很难替代的指令级安全性**。下面分三类把现在看到的“hack”拆开看。

#### 第一类：纯粹因为“绕道 C 后端生成 `host.c` 再交给 gcc 编译”产生的补丁 —— **未来有望去掉**

如果未来 Zig 的原生代码生成后端直接产出符合内核要求的 `.o` 对象文件、由 Kbuild 负责链接，不再生成中间 `host.c`，下面这些补丁就失去了存在土壤：

| 现在的补丁 / hack | 存在原因（属于 C 后端转换链路的问题） | 未来若直编 `.o` 的命运 |
| --- | --- | --- |
| `zig-kernel/` 里的 `zig.h` 和 6 个标准头替身 | `zig.h` 是面向通用用户态 C 环境设计的运行时头，默认要 `<stdint.h>`、`<float.h>`，内核无 libc 只能手工做替身 | **有望整个目录删掉**：不再需要 gcc 编译 `host.c`/`zig.h`，自然不需要这些头 |
| `zig.c` 里的 `#undef noinline` 和 `#define __STDC_NO_ATOMICS__ 1` | `noinline` 是内核头宏，与 `zig.h` 的 `#ifdef noinline` 撞名；内核无 `<stdatomic.h>` | **直接消失**：没有 C 预处理这一道工序，宏撞车和头文件缺失问题不复存在 |
| `Kbuild` 里 `CFLAGS_zig.o` 的一大串 `-Wno-*` | `host.c`/`zig.h` 是 C99 声明风格、生成未调用的 `std.Io` vtable 函数、自声明带 `restrict` 的 `memcpy` 原型，触发内核 C 编码规范警告 | **全部不需要**：`host.c` 不再由 gcc 编译，就不会有这些 gcc 警告 |
| 手写维护 `zig-kernel/zig.h` 与 `zig version` 严格一致 | `host.c` 与 `zig.h` 版本必须配套 | 不再需要随项目维护 `zig.h` 副本（但 `zig` 编译器自身版本与内核兼容性仍需管理） |

另外，随着 Zig 的 C 互操作演进（0.17.1 已经把旧的编译期 C 导入内置函数移除，统一改为基于 Aro 前端的 `zig translate-c` 子命令），未来 `zig translate-c` 对 GNU C 扩展、宏常量的解析能力继续增强，**很多简单的 `extern fn` 声明和常量定义可以由工具自动生成**，减少手写 `zig/kernel.zig` 声明的工作量。

#### 第二类：C 链接机制与 Linux 内核本身的固有特性 —— **不是 Zig 变好就能消除的**

1. **内核 API 的宏、内联函数和 `.config` 布局依赖（决定了薄边界封装大概率长期存在）**：
   - `printk` 是宏（真实符号 `_printk`）、`kmalloc` 是带 `GFP_KERNEL` 的内联/宏逻辑、`DEFINE_MUTEX` 是静态初始化宏、`struct file` 等布局由 `autoconf.h` 决定。
   - 这是 **Linux 内核选择用 C 预处理器和内联函数暴露接口**决定的。即使未来 `zig translate-c` 强到能直接翻译内核头，能把宏和内联函数自动变成 Zig 内联代码，那也只是把“手写的 C 薄封装”换成“工具自动生成的 Zig 内联适配代码”，**边界适配层本身不会凭空消失，只是维护方式更自动化了**。
2. **跨编译单元的函数签名检查（`tools/check_externs.py`）不一定能省**：
   - C 语言链接器（`ld`）和 `modpost` **只按符号名字符串链接，完全不检查函数参数和返回值的字节宽度**。所以只要 Zig 和 C 分别编译成独立 `.o` 再链接，且接口声明手写维护在两处，签名写歪就可能悄悄链接成功再运行崩溃。
   - 因此只要还是“两份手写声明 + 两个编译单元”，`check_externs.py` 这类静态比对就仍有价值（本项目中它只在 `build.sh` 构建期运行，已经通过 Python 等价移植，不依赖 Rust）。只有做到“接口声明只有一个源头（自动生成两边）”或“开启跨语言 LTO 链接期类型检查”，这类脚本才会变得多余。
3. **编译器版本与内核严格对齐的要求（`compiler` 脚本）**：
   - 内核的 `vermagic`、GCC 插件、`CONFIG_LTO_CLANG` / `CONFIG_CFI_CLANG` 等机制要求模块与内核使用匹配的工具链，这是内核自身的构建规则，不是 Zig 的 hack。

#### 第三类：为什么 `virtax` 现在非要用 C 后端绕一道，而不直接让 Zig 编出 `.o`？（未来直编 `.o` 必须跨过的 3 道硬门槛）

这一点很关键：**就算明天 Zig 能完美生成 `.o`，也不代表直接替换 C 后端就一定更好**，因为现在走 Kbuild gcc 编译 C 帮我们自动解决了三个非常棘手的内核指令层问题：

1. **FPU/SIMD（SSE/AVX/x87）零污染的绝对保证**：
   - LLVM 等后端在优化时非常喜欢“顺手”使用 SSE 寄存器——哪怕你的 Zig 代码里一个浮点数都没有！例如用 `xmm` 寄存器做 16 字节内存清零、对齐的结构体拷贝（`movaps`），这在内核里会直接破坏用户进程或内核保存的 FPU 上下文，造成随机死机。
   - 现在把代码变成 C 交给 Kbuild gcc，Kbuild 强制传入 `-mno-80387 -mno-sse -mno-sse2 -mno-mmx` 等内核专用选项，gcc 后端严格遵守内核约定连结构体拷贝都不用 SSE。我们实测编译出的 `hello_zig.ko` FPU/SIMD 指令数为 `0`，就是靠内核 gcc 兜底的。
   - 未来 Zig 直编 `.o` 要进内核，必须保证其后端在关闭浮点特性后，**连内部自动生成的 `memcpy` 内联展开、结构体拷贝、向量 lowering 都 100% 不会漏出任何一条 SSE/x87 指令**。
2. **内核专属安全缓解与插桩指令的精确生成（`__x86_return_thunk`、`__fentry__`、栈金丝雀）**：
   - 看我们 `hello_zig.ko` 真实的 `nm -u` 未定义符号列表，里面有 `__fentry__` 和 `__x86_return_thunk`：这是 Kbuild 给每个 C 文件自动加上 `-mfunction-return=thunk-extern`（防御 CPU Retbleed 漏洞）、`-mfentry`/`-pg`（支持 ftrace 动态插桩）后由 gcc 自动插入的。
   - 还有栈保护（Stack Protector）的金丝雀（canary）：Linux 内核把栈保护随机值存在**每个任务的 `task_struct` / per-cpu 区域（通过 `%gs` 段寻址）**，而 Zig 默认面向用户态程序，其栈保护机制读的是用户态 TLS（`%fs:0x28`）——如果内核里用错 TLS 段寄存器寻址，轻则校验失败 panic，重则直接缺页异常。此外还有 retpoline 间接跳转防护、UBSAN、KASAN 影子内存插桩等。
   - **现在走 C 后端的最大红利就在这里：这些跟 CPU 微架构漏洞、内核调试框架深度绑定的机器码细节，全部由内核官方 Kbuild + gcc 按当前内核编译时的配置原样生成，Zig 一行都不用管。** 如果 Zig 直编 `.o`，就必须让 Zig 的目标平台（target）完整复刻 Linux 内核这一整套代码生成约定，任何一项没对齐都可能造成安全漏洞或启动崩溃。
3. **内核 LTO / CFI / GCC 插件兼容性**：
   - 如果内核是用 `CONFIG_LTO_CLANG=y`（全程序链接时优化）或 `CONFIG_CFI_CLANG=y`（控制流完整性）构建的：C 文件会被 Clang 编成特定版本的 LLVM bitcode，最后统一链接优化并插入 CFI 类型签名校验。外部编译器生成的机器码 `.o` 如果缺少 CFI 元数据，或者 LLVM 版本与内核构建版本不一致，都会遇到链接或运行时检查问题。
   - GCC 内核若开启 `CONFIG_GCC_PLUGIN_RANDSTRUCT`（编译期随机打乱结构体字段顺序），也必须通过加载了该插件的内核 gcc 才能得到正确结构体偏移。

#### 横向印证：看看原生就能编译 `.o` 的 Rust for Linux 是怎么做的

Rust 语言本身就能直接编译出原生 `.o`（完全不需要“先翻译成 C 再 gcc 编译”这一步），按理说应该“没有 hack”了吧？但看 Linux 官方 **Rust for Linux** 项目的实际做法：
- 仍然要用 `bindgen`（地位相当于 `zig translate-c`）从内核 C 头文件生成 Rust 绑定，而且**宏函数、`DEFINE_*`、复杂宏常量 `bindgen` 也翻译不了**，社区专门写了辅助工具和过程宏去从 C 预处理器提取常量值、手写 `kernel` crate 封装 `printk` 等宏；
- 依然在 Kbuild 里深度集成并**强制绑定特定版本的 `rustc` 与 `LLVM`**（内核 `rustc` 版本检查比 gcc 版本检查还要严格）；
- 同样保留了一层很薄的 C shim（`rust/helpers.c`）专门处理那些必须用 C 宏或内联函数才能表达的内核接口！

这说明：**“C 宏/内联边界适配 + 工具链版本绑定 + 内核安全代码生成约定”是 Linux 内核模块开发的通用复杂度，并不是 Zig 独有的缺陷。** Zig 用“转 C 交 Kbuild gcc”绕开了宏翻译和机器码细节对齐；Rust 用“bindgen + C helper + 严格绑定 rustc”正面处理同一组问题，只是取舍不同。

#### 一句话总结未来趋势

- **大概率会变少/消失的**：`zig-kernel/` 那套给 `zig.h` 打补丁的替身头、`zig.c` 预处理宏补丁、`CFLAGS_zig.o` 的警告豁免——前提是未来 Zig 直编 `.o` 能原生支持内核栈保护模型、return thunk、绝对零 FPU 指令和内核 LTO/CFI 规则。
- **大概率长期保留（但形式会更自动化）**：按需的内核接口适配层（手写的薄 C 封装，或未来由增强版 `zig translate-c` 自动生成的 Zig 包装）和接口签名一致性校验。
- **不会过时的核心思想**：把碰内核宏/布局的不可控边界压到极薄，把业务逻辑放在 Zig 这种内存安全、带错误回滚的语言里写——这才是这套架构真正值钱的地方，而不是那几行 C 包装代码本身。

---

## 9. 完整实测记录（正向 + 逆向验证）

执行 `./zig-lkm/run-qemu.sh`（完整日志退出码 `EXIT_CODE=0`）的关键输出如下。

### 1. 构建与静态检查（宿主机 Zig 0.17.1 → 客户机 Kbuild）

```text
=== 1. Building Zig LKM (zig -> host.c -> guest Kbuild -> .ko) ===
[1/5] zig 0.17.1 build-obj -ofmt=c -> .../zig-lkm/build/module/host.c
      flags: -target x86_64-linux-none -mcpu=x86_64-sse-sse2-mmx-x87 -mno-red-zone -fno-stack-check -O ReleaseSmall
[2/5] Checking Zig <-> C function signatures (host.c vs c/hello_zig.h)
8 functions between the module's Zig and its C, each as .../c/hello_zig.h has it
[3/5] Kbuild (QEMU guest via SSH): syncing .../build/module -> guest:/home/ubuntu/hello_zig_build
  CC [M]  /home/ubuntu/hello_zig_build/c/main.o
  CC [M]  /home/ubuntu/hello_zig_build/c/kernel_ops.o
  CC [M]  /home/ubuntu/hello_zig_build/zig.o
  LD [M]  /home/ubuntu/hello_zig_build/hello_zig.o
  MODPOST /home/ubuntu/hello_zig_build/Module.symvers
  CC [M]  /home/ubuntu/hello_zig_build/hello_zig.mod.o
  LD [M]  /home/ubuntu/hello_zig_build/hello_zig.ko
  BTF [M] /home/ubuntu/hello_zig_build/hello_zig.ko
[4/5] Checking .ko stack frames (max allowed: 1024 bytes, CONFIG_FRAME_WARN)
module.ko: 20 functions read, 19 with a frame, 6 of them moving the stack pointer, largest greeter_Greeter_greet__903 264
[5/5] Done: .../zig-lkm/build/hello_zig.ko
```

编译过程中我们手写的 `c/main.c`、`c/kernel_ops.c` 零警告（`-Werror` 严格标准下通过），屏蔽了生成代码特定告警的 `zig.o` 也干净通过；Zig 格式化用到的 `memcpy`/`memset`/`memmove` 在 `Module.symvers` 里都有内核导出项（`EXPORT_SYMBOL`），由内核 MODPOST 自动加上 CRC 版本信息。

### 2. 客户机加载、传参、卸载与 `dmesg`

```text
--- Test A: insmod with default parameter (who="world") ---
hello_zig 16384 0 - Live 0x0000000000000000 (OE)
module param who = world
--- Test B: insmod with custom parameter (who='lkm-learn') ---
module param who = lkm-learn
--- modinfo of hello_zig.ko ---
filename:       /home/ubuntu/hello_zig_build/./hello_zig.ko
description:    Hello world Linux kernel module written mainly in Zig 0.17.1 (Zig -> C via -ofmt=c, then Kbuild)
license:        GPL
vermagic:       5.15.0-208-generic SMP mod_unload modversions 
parm:           who:Who the Zig module says hello to (default: world) (charp)
--- Leaving module loaded for interactive inspection ---
Module                  Size  Used by
hello_zig              16384  0

=== sudo dmesg produced by this test ===
[ 5658.684112] hello_zig: Zig logic starting (struct + slice + error union + std.mem.printSentinel working)
[ 5658.685364] hello_zig: Hello, world! Greeting #1 from Zig 0.17.1 (ABI 1), compiled Zig -> C -> .ko!
[ 5658.685390] hello_zig: Hello, world! Greeting #2 from Zig 0.17.1 (ABI 1), compiled Zig -> C -> .ko!
[ 5658.928252] hello_zig: Goodbye from Zig! Total greetings sent: 2
[ 5659.141398] hello_zig: Zig logic starting (struct + slice + error union + std.mem.printSentinel working)
[ 5659.141582] hello_zig: Hello, lkm-learn! Greeting #1 from Zig 0.17.1 (ABI 1), compiled Zig -> C -> .ko!
[ 5659.141599] hello_zig: Hello, lkm-learn! Greeting #2 from Zig 0.17.1 (ABI 1), compiled Zig -> C -> .ko!
[ 5659.376988] hello_zig: Goodbye from Zig! Total greetings sent: 2
[ 5659.573899] hello_zig: Zig logic starting (struct + slice + error union + std.mem.printSentinel working)
[ 5659.574073] hello_zig: Hello, world! Greeting #1 from Zig 0.17.1 (ABI 1), compiled Zig -> C -> .ko!
[ 5659.574087] hello_zig: Hello, world! Greeting #2 from Zig 0.17.1 (ABI 1), compiled Zig -> C -> .ko!

ALL CHECKS PASSED: Zig-generated logic loaded, greeted, freed and unloaded cleanly.
```

几个常见疑问解释：

- **为什么 `lsmod` 后面有 `(OE)`，`/sys/module/hello_zig/taint` 是 `OE`？**
  - `O` = **O**ut-of-tree module（树外编译的第三方模块，不是内核源码树内一起编的）；
  - `E` = unsigned module（模块没有用内核信任密钥签名）。Ubuntu 默认没有开启强制模块签名（`CONFIG_MODULE_SIG_FORCE` 未开），且 QEMU 未开 Secure Boot lockdown，所以未签名也能正常 `insmod`；模块 `MODULE_LICENSE("GPL")` 已声明 GPL 许可证，所以**不会**带闭源模块的 `P` taint 标记。
- **为什么直接敲 `dmesg` 报 `Operation not permitted`？**
  Ubuntu 默认设置 `kernel.dmesg_restrict=1`，内核日志 ring buffer 只有 root（或 `CAP_SYSLOG`）能读。在客户机里看日志请用 **`sudo dmesg`**（之前的 `hello_lkm` 脚本里也是 `sudo dmesg`）。

### 3. 逆向证据 1：`nm` 符号表证明 C 与 Zig 真正链接成了一个模块

在客户机 `/home/ubuntu/hello_zig_build` 下执行 `nm -u hello_zig.ko`（未定义、需要从内核导入的符号）：

```text
                 U __fentry__
                 U __kmalloc
                 U __stack_chk_fail
                 U __ubsan_handle_load_invalid_value
                 U __ubsan_handle_out_of_bounds
                 U __x86_indirect_thunk_rax
                 U __x86_return_thunk
                 U _printk
                 U kfree
                 U memcpy
                 U memset
                 U param_ops_charp
```

可以看到：
- `hello_zig_log_info`、`hello_zig_kmalloc` 等跨语言调用**一个都不在未定义符号列表里**——Zig 调的 C 封装由 `c/kernel_ops.o` 提供，C 调的 `hello_zig_start`/`stop` 由 `zig.o` 提供，在模块内部已全部闭环。
- 需要内核提供的只有 `_printk`（我们的 C 封装用 `pr_info` 展开后调它）、`__kmalloc`/`kfree`（C 封装里的 `kmalloc`/`kfree`）、`memcpy`/`memset`（Zig 切片拷贝生成）以及内核自带的编译器加固符号（`__stack_chk_fail`、`__ubsan_*`、`__x86_*` thunk）。

同时 `nm hello_zig.ko` 能看到两边的全局符号都定义在同一个 `.ko` 里：

```text
00000000000004d0 t greeter_Greeter_greet__903
00000000000007b0 T hello_zig_greet_count
0000000000000020 T hello_zig_kfree
0000000000000000 T hello_zig_kmalloc
0000000000000000 T hello_zig_log_info
0000000000000820 T hello_zig_start
00000000000007d0 T hello_zig_stop
```

对 `.ko` 全量反汇编统计 SSE/AVX/x87 指令（`xmm`/`ymm`/`zmm`/`fld`/`fst`/`movss`/`movsd`/`movaps` 等）的数量为 **`0`**。

### 4. 逆向证据 2：看生成的 `host.c` 长什么样

打开构建产物 `zig-lkm/build/module/host.c`（该文件由脚本生成，不入 git），可以清楚看到 Zig 是如何映射为纯 C 的：

- 导出符号用宏映射成干净的 C 符号名（`host.c` 内部函数名带编译器消歧后缀 `__220`）：
  ```c
  #define host_hello_zig_start__220 hello_zig_start
  ```
- Zig 入口函数签名（`u32` → `uint32_t`，`[*:0]const u8` → `uint8_t const *`，`c_int` → `signed int`）：
  ```c
  signed int host_hello_zig_start__220(uint32_t const a0, uint8_t const *const a1) {
   struct greeter_Greeter_976 *t1;
   struct slice_u8_50 t3;
   struct slice_u8_49 t4;
   struct errunion_ptr_greeter_Greeter_978 t5;   /* 错误联合变成 struct { error, payload } */
   ...
   t0 = a0 != UINT32_C(1);
   if (t0) {
    return -22;                                 /* 我们的 -kernel.E.INVAL (-22) */
   }
  ```
- `Greeter.greet` 里 `self.count += 1` 和 `std.mem.printSentinel(...)` 对应的 C 片段：
  ```c
  static void greeter_Greeter_greet__903(struct greeter_Greeter_976 *const a0) {
   ...
   struct slice_u8_50 t6;                        /* Zig 的 []u8 变成 { ptr, len } 结构体 */
   struct tuple_3_slice_u8_u64_u32_1235 t10;     /* 格式化参数元组 .{ name, count, version } */
   struct errunion_slice_u8_1239 t11;            /* printSentinel 返回的错误联合 */
   ...
   t3 = (uint64_t *)&t2->count;
   t4 = (*t3);
   t4 = t4 + UINT64_C(1);
   (*t3) = t4;                                   /* self.count += 1 */
   ...
   t11 = mem_printSentinel__func_3__1222(t7, t10);
   t12 = t11.error == UINT16_C(0);               /* 检查 error union 是否无错误 */
   if (t12) {
    t13 = t11.payload;
    ...
   } else {
    t6 = (struct slice_u8_50){((uint8_t const *)&__anon_1244),(uintptr_t)22ul}; /* catch 兜底字符串 */
   }
  ```

所有 Zig 高层抽象（结构体方法、切片、元组、错误联合、错误回滚）都被 C 后端展平成了普通 C 结构体和控制流，再交给内核自己的 gcc 11.4.0 按内核编译选项（`-fno-strict-aliasing`、retpoline/return thunk、栈保护、UBSAN 等）编译成原生内核机器码。

---

## 10. 日常使用与手动交互命令速查

在**宿主机**（仓库根目录 `/home/reborn/qemu-lkm-demo`）：

```bash
# 1. 一键构建 + 在客户机完成正反两次加载/卸载测试 + 自动断言日志（最推荐）
./zig-lkm/run-qemu.sh

# 2. 只构建（宿主机跑 Zig + check_externs，客户机跑 Kbuild，产物拉回 zig-lkm/build/hello_zig.ko）
./zig-lkm/build.sh --vm

# 3. 只运行两个校验工具的自带单元测试（无需 QEMU）
python3 zig-lkm/tools/check_externs.py --self-test
python3 zig-lkm/tools/check_frames.py --self-test

# 4. 在已有匹配内核头文件的 Linux 机器上纯本地构建（不经 SSH，行为等价 virtax build.rs）
KERNELDIR=/lib/modules/$(uname -r)/build ./zig-lkm/build.sh
```

在**客户机**（先 `./ssh-vm.sh` 登录进去）手动操作：

```bash
cd /home/ubuntu/hello_zig_build

sudo insmod ./hello_zig.ko                  # 默认 who="world"，Zig 打印 2 次问候
sudo insmod ./hello_zig.ko who="Zig世界"     # UTF-8 中文也可传（限制：1~63 字节，且不能含 0x20/0xA0 等被内核当空白的字节，见第 11 章踩坑表）
cat /sys/module/hello_zig/parameters/who    # 查看模块参数
sudo lsmod | grep hello_zig
sudo dmesg | tail -n 10                     # 必须加 sudo（dmesg_restrict=1）

sudo rmmod hello_zig                        # 调用 Zig 的 hello_zig_stop -> Greeter.destroy -> kfree
sudo dmesg | tail -n 3                      # 看到 Goodbye from Zig! Total greetings sent: 2
```

## 11. 踩坑与排错清单

| 现象 | 原因与解决方法 |
| --- | --- |
| `error: root source file struct 'fmt' has no member named 'bufPrintZ'` | Zig 0.17 对 `std.fmt` 做了重构，改用 `std.mem.printSentinel(buf, fmt, args, 0)`（或 `std.fmt.bufPrint` 非 NUL 结尾版本） |
| 链接时报 `undefined reference to 'printk'` | 内核 `printk` 是宏，符号名是 `_printk` 且带 `printk_index_wrap` 内联逻辑；不要在 Zig 里 `extern fn printk`，通过 C 薄封装调用 `pr_info`/`pr_err` |
| `zig.h` 编译报一堆类型/宏找不到 | 检查是否忘了在 `zig.c` 里写 `#undef noinline`（内核宏 `noinline` 会干扰 `zig.h` 的 `#ifdef noinline` 检测）和 `#define __STDC_NO_ATOMICS__ 1`；检查 `CFLAGS_zig.o` 是否带 `-I$(src)/zig-kernel` |
| `zig` 生成的 C 报 implicit declaration / builtin 类型冲突警告 | `zig.h` 自己声明了 `memcpy`/`memset`/`memmove`，与内核 `<linux/string.h>` 原型写法略有差异；在 `CFLAGS_zig.o` 里用 `$(call cc-disable-warning,...)` 仅对 `zig.o` 关闭 `builtin-declaration-mismatch`、`incompatible-library-redeclaration` 等告警 |
| 构建脚本莫名被 `.gitignore` 忽略（如 `tools/` 目录） | 原 `.gitignore` 里 `tools/` 是匹配**任意层级**的 `tools` 目录，会把 `zig-lkm/tools/` 也忽略。本次已把根目录专用的缓存目录规则改成根锚定写法 `/tools/`、`/seed/`、`/keys/`、`/run/`，子项目源码目录不再受影响 |
| `host.c` 已经手改，重新 `make` 却不更新 | `host.c` 是由 `zig build-obj -ofmt=c` 生成的中间文件，切勿手改！永远改 `zig/*.zig` 后重新运行 `build.sh` 或 `run-qemu.sh` |
| **传 UTF-8 中文参数时字符串莫名被截断（`who="Zig内核"` 打印成 `Zig内\xe6`）** | **内核 `0xA0` 字节坑（本次实测挖出并精确定位根因）**：`核` 的 UTF-8 编码是 `E6 A0 B8`，`你` 是 `E4 BD A0`，`码` 是 `E7 A0 81`——它们的字节里都含 **`0xA0`**！实测用 `strace -e trace=finit_module` 抓包，看到 `insmod` 传给内核系统调用的参数完整无缺（`finit_module(3, "who=ab\240cd", 0)`，其中 `\240` 即八进制 `0xA0`），说明不是 shell、`sudo` 或 kmod 截断，而是**内核自己**截断的：内核 `include/linux/ctype.h` 的 `isspace()` 查 `_ctype[]` 表，该表把 `0xA0`（Latin-1 不间断空格 NBSP）也标了 `_S`（空白）标志，导致 `kernel/params.c` 的 `next_arg()` 把 `0xA0` 当普通空格切开参数！决定性对照实验：执行 `sudo insmod hello_zig.ko "who=ab$(printf '\xa0')who=second"`，`/sys/module/hello_zig/parameters/who` 的值变成 **`second`**（和传真空格 `"who=ab who=second"` 结果完全一致，因为 `0xA0` 后的 `who=second` 被当成了下一个参数解析！而若 `0xA0` 后只是无 `=` 的残片，则被内核当多余参数忽略）。同理，即使执行 `sudo insmod ./hello_zig.ko "who=hello world"`（shell 已把整段作为一个 argv 传入，`finit_module` 收到完整字符串），实测 `who` 的值依然只有 `hello`——因为内核参数解析器面对的是一整条字符串缓冲区，**并不感知 shell 的引号边界**，一律按空白符切分。所以给内核模块传字符串参数时，若参数值含非 ASCII 字节（UTF-8 多字节汉字等）甚至普通空格，都可能被内核 `next_arg()` 按空白符拆分；需要复杂字符串时，要么确保字节序列不含 `0x20`/`0xA0` 等空白字节（如 `who="Zig世界"` 实测 9 字节完整打印，ASCII 无空格字符串也完全正常），要么改用数值/字节数组参数自行编码传输 |
