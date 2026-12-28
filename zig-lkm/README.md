# zig-lkm：用 Zig 0.17.1 编写、经 C 后端转 Kbuild 编译的 Hello World 内核模块

目录布局、编译参数与构建链路严格对齐 [`boxd-sh/virtax` 的 `worker/kernel`](https://github.com/boxd-sh/virtax/tree/main/worker/kernel)：

- **主要逻辑用 Zig 写**（`zig/greeter.zig`、`zig/host.zig`）：结构体方法、切片、错误联合、`errdefer`、`std.mem.printSentinel` 格式化。
- **Zig 不直接 `@cImport` 内核头**：通过 `zig/kernel.zig` 的 `extern fn` 调用 `c/kernel_ops.c` 里的薄封装（`pr_info` / `kmalloc` / `kfree`）。
- **Zig → C → `.ko`**：
  1. 宿主机用 `zig build-obj -ofmt=c`（参数见 `zig-as-c`）把 `zig/host.zig` 编译成 `host.c`；
  2. `tools/check_externs.py` 比对 `host.c` 与 `c/hello_zig.h` 的函数签名宽度；
  3. 客户机（目标内核 `5.15.0-208-generic`）用 `./compiler` 选内核同款 gcc，跑内核官方 Kbuild（`Makefile` + `Kbuild` + `zig.c`）链接出 `hello_zig.ko`；
  4. `tools/check_frames.py` 检查 `.ko` 各函数栈帧不超过 `CONFIG_FRAME_WARN`（1024 字节），并检查无 SSE/AVX 向量指令；
  5. 客户机内 `insmod` / 传参 `who=` / `dmesg` / `rmmod` 验证，外加 ABI 版本号不一致的运行时拒绝加载保护。

## 快速运行（宿主机仓库根目录）

```bash
./zig-lkm/run-qemu.sh            # 一键：构建 + 客户机正反两轮加载/卸载测试 + dmesg 断言
./zig-lkm/build.sh --vm          # 只构建，产出 zig-lkm/build/hello_zig.ko
python3 zig-lkm/tools/check_externs.py --self-test
python3 zig-lkm/tools/check_frames.py --self-test
```

详细的架构说明、逐参数解释、负向拦截实测输出和逆向证据见上级目录 [`../README.md`](../README.md) **第 11 章**。

> `build/` 目录（含 `host.c`、`.o`、`.ko`、反汇编文件）全部由 `build.sh` 生成，已被 `.gitignore` 忽略，请勿手改生成物。
> `zig-kernel/` 下的 `zig.h` 来自 Zig 0.17.1 官方发行版（与 `virtax` 中的副本逐字节一致），`LICENSE-zig` 为对应许可证，其余 6 个头文件沿用 `virtax` 的内核环境桥接写法。
