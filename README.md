# QEMU Ubuntu 22.04 + Hello World 内核模块（insmod / rmmod）实战记录

## 目录导航

**第一部分：Hello World 内核模块实战（第 1～5 章）**
- 第 1 章：快速上手（一键脚本 `start-vm.sh` / `run-lkm.sh` / `stop-vm.sh` 等）
- 第 2 章：手动在虚拟机里编译、`insmod`、`lsmod`、`dmesg`、`rmmod`（Kbuild 原理）
- 第 3 章：目录与文件说明（overlay、seed ISO、密钥、日志等），如何恢复出厂状态
- 第 4 章：`start-vm.sh` 展开的完整 QEMU 命令与参数解释（含 ext4 seed 不被识别等踩坑）
- 第 5 章：常见问题（KVM 加速开启方法、端口冲突、Invalid module format、Secure Boot）

**第二部分：QEMU 基础使用手册（第 6～10 章）**
- 第 6 章：QEMU 基本模型（进程/KVM/TCG）、参数写法、总线与设备名（`vda`/`sr0`）、BIOS/UEFI
- 第 7 章：磁盘镜像 `qemu-img` / `qemu-io`（raw vs qcow2、稀疏文件、镜像锁 `-U`、backing file/COW、convert/resize、离线快照、提取文件）
- 第 8 章：三种快照/沙盒对比（`-snapshot` 一次性实验机、离线 `qemu-img snapshot`、在线 `savevm`/`loadvm`）
- 第 9 章：运行中环境操作（开关机安全等级、Monitor/`monitor.sh`、串口控制台、NAT/hostfwd 网络、scp/9p/挂数据盘）
- 第 10 章：一页速查表（Cheat Sheet，直接复制命令）

**第三部分：用 Zig 0.17.1 编写 Linux 内核模块（第 11 章）**
- 第 11 章：严格对齐 [`boxd-sh/virtax`](https://github.com/boxd-sh/virtax/tree/main/worker/kernel) `worker/kernel` 结构与编译链路：`zig build-obj -ofmt=c` 把 Zig 转成 C，再交内核 Kbuild 编成 `hello_zig.ko`（含目录对照、参数原理、三道安全防线、正负向实测输出）

---

本目录是一套**已在当前机器实际跑通**的 QEMU + Ubuntu 22.04（jammy）环境，并在虚拟机内成功完成了 `hello_lkm.ko` 的编译、`insmod` 加载、`lsmod`/`dmesg` 验证、`rmmod` 卸载以及重启后重新加载。

源码仓库：**https://github.com/rebornwwp/lkm-learn**

实测结果：

- 虚拟机系统：`Ubuntu 22.04.5 LTS`
- 虚拟机内核：`5.15.0-208-generic`（`uname -r`）
- 宿主机环境：WSL2 Ubuntu 22.04；`/dev/kvm` 存在但当前用户不在 `kvm` 组，因此脚本自动使用 **TCG 软件模拟**（无需 root）
- 模块加载后实测 `lsmod` 与 `/sys/module` 输出：
  ```text
  --- lsmod | grep hello_lkm ---
  hello_lkm              16384  0
  --- /sys/module/hello_lkm ---
  drwxr-xr-x 5 root root 0 Dec 28 14:11 /sys/module/hello_lkm
  ```
- `modinfo hello_lkm.ko` 实测关键字段（`vermagic` 与运行内核一致）：
  ```text
  filename:       /home/ubuntu/hello_lkm/hello_lkm.ko
  description:    Hello world Linux kernel module for QEMU demo
  license:        GPL
  vermagic:       5.15.0-208-generic SMP mod_unload modversions
  ```
- 模块加载时 `dmesg` 实际输出：
  ```text
  [   95.254570] hello_lkm: loading out-of-tree module taints kernel.
  [   95.256153] hello_lkm: module verification failed: signature and/or required key missing - tainting kernel
  [   95.261546] hello_lkm: Hello, world! (from QEMU Ubuntu kernel module)
  ```
  （前两条是未签名树外模块的正常提示；QEMU 默认未开启 Secure Boot lockdown，所以可以正常 `insmod`。）
- 模块卸载时 `dmesg` 实际输出：
  ```text
  hello_lkm: Goodbye, world! (module unloaded)
  ```

---

## 1. 快速上手（脚本方式）

所有脚本都不需要宿主机 `sudo`。

```bash
cd /home/reborn/qemu-lkm-demo

# 启动 QEMU（后台守护进程方式运行，自动做镜像下载、seed ISO、overlay 盘、等待 SSH/cloud-init）
./start-vm.sh

# 在客户机内自动准备头文件/build-essential、编译 hello_lkm.ko、执行 insmod 并打印 lsmod + dmesg
./run-lkm.sh

# SSH 登录到虚拟机交互操作（用户名 ubuntu，免密 sudo；密码也是 ubuntu）
./ssh-vm.sh

# 卸载模块并查看 dmesg 中的 Goodbye 日志
./run-lkm.sh rmmod

# 关闭虚拟机
./stop-vm.sh
```

`run-lkm.sh` 还支持 `./run-lkm.sh build`（只在客户机内编译并显示 `modinfo`，不执行 `insmod`）。

> `insmod` 只在当前这次开机内有效：虚拟机重启后模块不会自动加载，重新运行 `./run-lkm.sh` 即可（第二次因为编译环境已装好，几秒钟就能完成）。

---

## 2. 手动在虚拟机里操作（理解原理）

脚本本质上是自动帮你执行了下面这些步骤。SSH 进虚拟机后也可以完全手动做：

```bash
cd /home/reborn/qemu-lkm-demo
./ssh-vm.sh
```

进入虚拟机（`ubuntu@qemu-lkm`）后：

```bash
# 1) 安装与当前运行内核严格匹配的头文件 + 编译工具（需要联网）
sudo apt-get update
sudo apt-get install -y linux-headers-$(uname -r) build-essential

# 2) 编译模块（源码位于 ~/hello_lkm/）
cd ~/hello_lkm
make clean
make

# 生成物：hello_lkm.ko（可用 modinfo hello_lkm.ko 查看 vermagic 等信息）
modinfo hello_lkm.ko

# 3) 加载模块
sudo insmod hello_lkm.ko

# 4) 验证模块已在内核中
lsmod | grep hello_lkm
ls -ld /sys/module/hello_lkm
sudo dmesg | tail -n 10

# 5) 卸载模块
sudo rmmod hello_lkm
lsmod | grep hello_lkm || echo "unloaded"
sudo dmesg | tail -n 5
```

`module/Makefile` 使用的是 Linux 内核标准的 **Kbuild 外部模块**写法：

```make
obj-m += hello_lkm.o
KDIR ?= /lib/modules/$(shell uname -r)/build

all:
	$(MAKE) -C $(KDIR) M=$(CURDIR) modules
```

**为什么要在客户机里编译（或用完全匹配的 headers）？**
内核模块的 `vermagic`（内核版本、SMP/preempt 配置、符号 CRC 等）必须和正在运行的内核一致，否则 `insmod` 会报 `Invalid module format` 并在 `dmesg` 中给出 `version magic ... should be ...` 提示。在客户机里对 `linux-headers-$(uname -r)` 编译可以 100% 保证一致。

---

## 3. 目录与文件说明

```text
qemu-lkm-demo/
├── README.md                         # 本文档
├── download-image.sh                 # 下载官方 jammy cloud image 并校验 SHA256（已下载）
├── start-vm.sh                       # 生成 cloud-init seed ISO + overlay 盘并启动 QEMU（后台）
├── stop-vm.sh                        # 通过 SSH 让客户机优雅关机（失败则走 monitor quit）
├── ssh-vm.sh                         # 使用项目专用密钥/配置 SSH 登录虚拟机
├── monitor.sh                        # 向运行中的 QEMU 发送 HMP 监控命令（免装 socat）
├── run-lkm.sh                        # 客户机内自动准备编译环境、make、insmod/rmmod 验证
├── playground/                       # qemu-img/qemu-io/快照离线实验小镜像（sparse，总实占 <1MB）
├── module/
│   ├── hello_lkm.c                   # Hello world 内核模块源码（module_init / module_exit）
│   └── Makefile                      # Kbuild Makefile
├── images/
│   ├── jammy-server-cloudimg-amd64.img  # Ubuntu 官方基础镜像（只读使用，SHA256 已验证）
│   ├── SHA256SUMS
│   └── ubuntu-lkm.qcow2              # 虚拟机的可写 qcow2 overlay 盘（改动都写在这里）
├── seed/
│   ├── user-data                     # cloud-init 配置：ubuntu 用户、SSH 公钥、密码 ubuntu、NOPASSWD sudo
│   ├── meta-data                     # instance-id / local-hostname
│   ├── iso-root/                     # 打包进 ISO 根目录的文件
│   └── seed.iso                      # ISO9660，卷标 cidata（NoCloud 数据源）
├── keys/
│   ├── id_ed25519                    # 项目专用 SSH 私钥（不动 ~/.ssh）
│   └── id_ed25519.pub
├── tools/                            # 本地免 root 解包的 genisoimage（用于生成 seed.iso）
├── run/
│   ├── qemu.pid                      # QEMU 进程 PID
│   ├── monitor.sock                  # QEMU monitor unix socket
│   ├── ssh_config                    # 本项目专用 SSH client 配置
│   └── known_hosts
└── logs/
    ├── serial.log                    # 虚拟机串口控制台完整输出（排障首选）
    └── demo-run.log                  # 一次完整演示运行日志
```

### 基础镜像与 Overlay 的关系
`start-vm.sh` 用 `qemu-img create -b <base.img> ubuntu-lkm.qcow2` 创建写时复制（qcow2 backing file）盘。官方 `jammy-server-cloudimg-amd64.img` 永远不会被写入；所有虚拟机内的修改都保存在 `ubuntu-lkm.qcow2` 里。

如果想把虚拟机**彻底恢复到出厂首次开机状态**（会丢失客户机内安装的包和改动）：

```bash
./stop-vm.sh
rm -f images/ubuntu-lkm.qcow2
./start-vm.sh
```

### 哪些文件会推送到 GitHub？（`.gitignore` 与全新 clone 说明）

仓库地址：`https://github.com/rebornwwp/lkm-learn`（公开仓库）。

仓库里**只提交源码、脚本和小文本文件**，以下内容通过 `.gitignore` 排除，不会被提交：

- `keys/`：**SSH 私钥安全红线，不管多小都绝不传公开仓库**。
- `images/*.img`、`images/*.qcow2`、`*.raw` 等：700MB～1.3GB 的虚拟机镜像（超 GitHub 100MB 限制）及二进制盘；`images/SHA256SUMS`（7KB 校验清单）会提交。
- `run/`：运行时的 pid、monitor socket、含本机绝对路径的 `ssh_config`。
- `seed/`、`tools/`：`start-vm.sh` 每次启动都会自动重新生成的配置和第三方工具缓存。
- `playground/`：本地 `qemu-img` 离线练手目录（含 64MB 稀疏 raw 镜像）。
- `*.o`、`*.ko`、`Module.symvers` 等内核模块编译产物。

**从 GitHub 全新 clone 后如何直接跑起来**（被忽略的文件全部由 `start-vm.sh` 自动补齐）：

```bash
# 1. 准备宿主机依赖（Ubuntu 宿主机，如 WSL2 Ubuntu 22.04）
sudo apt-get update
sudo apt-get install -y qemu-system-x86 qemu-utils curl openssh-client netcat-openbsd python3

# 2. 克隆仓库
git clone https://github.com/rebornwwp/lkm-learn.git
cd lkm-learn

# 3. 一条命令启动：会自动下载并校验镜像、生成专用 SSH 密钥、生成 seed.iso 和 overlay、启动 QEMU
./start-vm.sh

# 4. 编译并在客户机内 insmod hello_lkm.ko
./run-lkm.sh
```

> 注意：如果你是从 git 仓库 clone 下来的，脚本文件可能未带可执行位（`git` 默认会保留提交的 `+x` 权限，若异常可用 `chmod +x *.sh` 修复）。镜像下载需要能访问 `cloud-images.ubuntu.com` 的网络。

---

## 4. `start-vm.sh` 实际展开的核心 QEMU 命令

默认等价于（路径换成绝对路径）：

```bash
qemu-system-x86_64 \
  -name ubuntu-lkm \
  -machine pc,accel=tcg \
  -cpu max \
  -smp 2 \
  -m 4096 \
  -rtc base=utc \
  -drive file=images/ubuntu-lkm.qcow2,if=virtio,format=qcow2 \
  -cdrom seed/seed.iso \
  -netdev user,id=net0,hostfwd=tcp:127.0.0.1:10022-:22 \
  -device virtio-net-pci,netdev=net0 \
  -display none \
  -serial file:logs/serial.log \
  -monitor unix:run/monitor.sock,server,nowait \
  -pidfile run/qemu.pid \
  -daemonize
```

要点解释：

- **`-cdrom seed/seed.iso`**：cloud-init 的 `NoCloud` 数据源查找卷标为 `cidata` 的 ISO9660/VFAT 文件系统，从中读取 `user-data` 和 `meta-data`，从而注入 SSH 公钥、设置密码和免密 sudo。
  - 注意：实测这里**不要用 ext4 的 cidata 盘**（新版 cloud-init 的 `ds-identify` 没识别它，会 fallback 到 `DataSourceNone`），标准 ISO9660 最稳妥。
  - 没有安装 `cloud-localds` / `genisoimage` 也没关系：`start-vm.sh` 会用 `apt-get download genisoimage` + `dpkg-deb -x` 在 `tools/` 下本地解包运行，不需要 sudo。
- **`-netdev user,...,hostfwd=tcp:127.0.0.1:10022-:22`**：用户态 NAT 网络，客户机自动 DHCP 获得 `10.0.2.15` 并可访问外网（apt 下载）；同时把宿主机 `127.0.0.1:10022` 转发到客户机 22 端口供 SSH 使用。
- **`-display none -serial file:logs/serial.log`**：不需要图形窗口，串口输出全部落到日志文件。
- **`-daemonize`**：QEMU 放到后台运行；关闭用 `./stop-vm.sh`（不要直接杀进程，避免 qcow2 异常断电）。

---

## 5. 常见问题

1. **开启 KVM 加速（可选，速度会快很多）**
   当前 `/dev/kvm` 权限为 `crw-rw---- root:kvm`，当前用户不在 `kvm` 组，所以默认走 TCG。若有 sudo 权限：
   ```bash
   sudo usermod -aG kvm $USER
   ```
   然后在 Windows PowerShell 执行 `wsl --shutdown` 重新打开 WSL，之后 `./start-vm.sh` 会自动检测到 `/dev/kvm` 可读写并启用 `accel=kvm -cpu host`。

2. **10022 端口被占用**
   用环境变量指定别的端口启动（`ssh_config` 会同步更新）：
   ```bash
   SSH_PORT=10023 ./start-vm.sh
   ```

3. **`insmod: ERROR: could not insert module ... Invalid module format`**
   几乎都是模块编译时的 kernel headers 与 `uname -r` 不一致导致的。确认是在当前运行的这台虚拟机里用 `make -C /lib/modules/$(uname -r)/build` 编译的。

4. **`insmod: ERROR: could not insert module ... Operation not permitted`**
   检查是否需要 `sudo`；若开启了 Secure Boot + Lockdown 且模块未签名，内核会拒绝加载未签名模块。本环境默认 SeaBIOS、无 Secure Boot，未遇到此限制（只会有 taint 提示）。

5. **看启动卡在哪里**
   查看串口日志：`tail -f logs/serial.log`。

---

# 第二部分：QEMU 基础使用手册（镜像 + 运行中环境）

## 6. 先理解 QEMU 的基本模型

- **一个 QEMU 进程 ≈ 一台虚拟机**。`qemu-system-x86_64` 启动后，它模拟主板（`-machine`）、CPU（`-cpu`、`-smp`、`-accel`）、内存（`-m`），并把你指定的磁盘、网卡、光驱等设备挂到这台虚拟机上。
- **KVM 和 TCG 是什么**：
  - `-accel kvm`：借助 CPU 硬件虚拟化，让虚拟机直接跑宿主机 CPU 指令，速度快（需要 `/dev/kvm` 权限）。
  - `-accel tcg`：QEMU 用动态二进制翻译（Tiny Code Generator）模拟指令，纯软件执行，不需要 KVM 权限，但慢。我们当前因为 `/dev/kvm` 权限不够用的就是它。
- **命令参数的两种写法**（经常看到两种教程写法不一样，本质一样）：
  - **快捷写法**：`-hda disk.img`、`-cdrom seed.iso`、`-nic user,model=virtio-net-pci`、`-m 4096`、`-smp 2`。
  - **显式分离“后端（存储/网络连接）”和“前端（呈现给客户机的设备）”**（复杂场景推荐）：
    - `-drive file=disk.qcow2,if=virtio,format=qcow2` 或 `-drive file=...,if=none,id=d0,format=qcow2 -device virtio-blk-pci,drive=d0`
    - `-netdev user,id=n0,hostfwd=...` + `-device virtio-net-pci,netdev=n0`（等价于快捷写法 `-nic user,model=virtio-net-pci,hostfwd=...`）
  - **强烈建议总是显式写 `format=qcow2` 或 `format=raw`**：不写时 QEMU 会做格式探测，会打印安全警告并限制某些特性（防止恶意镜像伪造头文件跳格式）。
- **常见磁盘接口与虚拟机里看到的设备名**（为什么系统盘叫 `vda`、光驱叫 `sr0`）：

  | QEMU 参数写法 | 模拟的总线/设备 | 客户机 Linux 中的名字 | 备注 |
  |---|---|---|---|
  | `-drive ...,if=virtio` | virtio-blk（半虚拟化块设备） | `/dev/vda`、`/dev/vdb`… | 性能最好，Linux 云镜像标配 |
  | `-drive ...,if=ide` / `-hda` | IDE | `/dev/sda`、`/dev/sdb`… | 老兼容方式 |
  | `-cdrom xxx.iso` | IDE 光驱 | `/dev/sr0`（挂载点看里面 ISO） | 等价于 `-drive ...,media=cdrom` |
  | `-device nvme,drive=...` | NVMe SSD | `/dev/nvme0n1` | 搭配 `-drive if=none,id=...,file=...` |
  | `virtio-scsi` (`-device virtio-scsi-pci` + `scsi-hd`) | SCSI | `/dev/sda`… | 适合多盘/热插拔场景 |

  在当前虚拟机里 `lsblk` 的实测结果就对应上了：
  ```text
  NAME      SIZE TYPE MOUNTPOINTS
  fd0         4K disk                 <- QEMU pc 机型默认带的软驱控制器（没有插软盘）
  sr0       366K rom                  <- 我们的 -cdrom seed/seed.iso
  vda        20G disk                 <- 我们的 virtio 系统盘 ubuntu-lkm.qcow2
  ├─vda1   19.9G part /
  ├─vda14     4M part
  └─vda15   106M part /boot/efi
  ```
- **`-cpu` 和固件（BIOS/UEFI）也会影响内核模块加载**：
  - KVM 时常用 `-cpu host`（把宿主机 CPU 特性透传给客户机）；TCG 时常用 `-cpu max` 或默认 `qemu64`。
  - 我们默认用 QEMU 自带的 **SeaBIOS** 启动（无 Secure Boot），所以未签名的 `hello_lkm.ko` 可以直接 `insmod`。
  - 如果改用 **OVMF（UEFI 固件，如 `-bios /usr/share/OVMF/OVMF_CODE.fd`）并开启 Secure Boot + Lockdown**，未签名模块 `insmod` 会被内核拒绝（报 `Operation not permitted` / `Key was rejected by service`），这与 QEMU 本身无关，是客户机内核安全策略生效了。

---

## 7. 磁盘镜像操作（`qemu-img` / `qemu-io`）

### 7.1 raw 和 qcow2 的区别

| 特性 | `raw` | `qcow2`（QEMU Copy-On-Write v2） |
|---|---|---|
| 本质 | 一块盘的逐字节原样拷贝（像直接 dd 出来） | QEMU 私有容器格式（有头部、L1/L2 映射表、refcount 表） |
| 支持 backing file（只存增量） | 不支持 | 支持（核心特性） |
| 支持内部快照（存在文件内部） | 不支持 | 支持 |
| 压缩存储（`qemu-img convert -c`） | 不支持 | 支持（只读解压块/写压缩块） |
| 普通工具直接读 | `mount`、`debugfs` 等可直接读（无分区表时） | **不能**直接 `mount`/`debugfs`（需先转 raw 或用专门工具） |
| 适用场景 | 最朴素透明、跨工具兼容、性能好 | QEMU 日常使用、模板分发、COW 叠加盘、快照 |

注意：**raw 镜像只是字节流**。它里面可能是一张完整的 MBR/GPT 分区表（分区里才是文件系统），也可能像我们做实验时那样，一整个 raw 文件直接就是一个文件系统。

### 7.2 稀疏文件（Sparse）：为什么 4 个 64M 的文件只占 924K？

我们在 `playground/` 里实测：

```bash
qemu-img create -f raw base.raw 64M
ls -lh base.raw     # 显示 64M（逻辑大小 / apparent size）
du -h base.raw      # 显示 4.0K（磁盘实际占用！全 0 的块根本没有真正写进硬盘扇区）
```

接着在 `base.raw` 里直接格式化 ext4 并写入一个文件（纯用户态，无需 root）：

```bash
mkfs.ext4 -q -F -O ^has_journal -L DEMO64 base.raw
echo 'hello from inside raw disk image!' > hello.txt
debugfs -w -R "write hello.txt hello.txt" base.raw
debugfs -R "cat hello.txt" base.raw      # 输出：hello from inside raw disk image!
du -h base.raw                           # 现在实际占用了 144K
```

最后 `playground` 里 3 个 64M 的 raw 加几个 qcow2，`ls -lh` 看着超过 256M，但 `du -sh .` 实测只有 **924K**。这就是稀疏文件：未写过或全零的区域在文件系统里不占真实磁盘块。

### 7.3 创建、查看信息、镜像锁（`-U`）

常用命令：

```bash
qemu-img create -f qcow2 disk.qcow2 20G        # 创建 20G qcow2（默认 sparse，刚建时只有几百KB）
qemu-img create -f raw rawdisk.img 1G          # 创建 raw
qemu-img info disk.qcow2                       # 查看格式、虚拟大小、实际大小、backing file 等
qemu-img info --backing-chain overlay.qcow2    # 查看整条 backing file 依赖链（本层 -> 父层 -> ...）
```

**真实踩到的“镜像锁”问题**：
当虚拟机正在运行时，直接执行 `qemu-img info images/ubuntu-lkm.qcow2` 报错：

```text
qemu-img: Could not open 'images/ubuntu-lkm.qcow2': Failed to get shared "write" lock
Is another process using the image [images/ubuntu-lkm.qcow2]?
```

原因：`qemu-img` 很多子命令默认以**读写方式**打开镜像，而正在运行的 QEMU 对该文件加了**独占写锁**（防止两个进程同时写一个盘把文件系统写坏）。这是好事！
- 只是想看运行中镜像的头部元数据，可以加 `-U`（`--force-share`，以共享方式打开）：

  ```bash
  qemu-img info -U images/ubuntu-lkm.qcow2
  # 实测输出（虚拟容量 20 GiB，实际只占 1.19 GiB，因为是从 700MB 的基础镜像长出来的增量盘）：
  # image: .../ubuntu-lkm.qcow2
  # file format: qcow2
  # virtual size: 20 GiB (21474836480 bytes)
  # disk size: 1.19 GiB
  # backing file: .../jammy-server-cloudimg-amd64.img
  ```

  注意 `-U` 只是允许“和正在运行的 QEMU 同时打开”，看到的数据可能是虚拟机正在写入瞬间的状态，不保证一致性；**绝对不能用 `-U` 去对运行中的镜像做写操作**。

### 7.4 backing file 与写时复制（COW，Overlay）

我们主环境用的就是这个机制：

```bash
# 基于只读 base.qcow2 创建一层增量盘（-b 指定父盘路径，-F 指定父盘格式）
qemu-img create -f qcow2 -F qcow2 -b /abs/path/base.qcow2 overlay.qcow2

# 如果父盘是 raw 格式，-F 就写 raw：
qemu-img create -f qcow2 -F raw -b /abs/path/base.raw overlay.qcow2
```

工作原理：客户机读某个块时，如果 overlay 里还没写过这块，就去 backing file 里读；一旦写入某块，就只写进最上面的 overlay。因此：

- `base.qcow2` 完全不变，可以拿它同时给 10 台虚拟机当公共底包，每台各自用一个 overlay。
- **铁律：只要还有子 overlay 在引用某个 backing file，就绝对不要修改或删除这个 backing file**（改了会导致所有子 overlay 里的数据错位损坏！）。移动父文件路径会导致子盘找不到父盘，可以用 `qemu-img rebase -b /new/path/base.qcow2 -F qcow2 overlay.qcow2` 修复指向。

### 7.5 格式转换、合并（扁平化）与压缩（`qemu-img convert`）

```bash
# qcow2 转 raw（同时会把 backing chain 的所有层合并成完整独立的一份！）
qemu-img convert -f qcow2 -O raw overlay.qcow2 flat.raw

# raw 转 qcow2
qemu-img convert -f raw -O qcow2 flat.raw standalone.qcow2

# 压缩 qcow2（适合做模板归档分发，体积小，运行时读压缩块略耗 CPU；源盘必须离线）
qemu-img convert -c -O qcow2 standalone.qcow2 standalone-compact.qcow2
```

`convert` 是“合并多层 overlay 为一张独立盘”最安全的标准方法（关机状态下做）。转出的 `flat.raw` 如果是一整个文件系统（无分区表），就能直接 `debugfs -R "ls -l /" flat.raw` 查看里面的文件。

### 7.6 扩容 `qemu-img resize`（改盘容量 ≠ 改文件系统大小）

- **虚拟机必须关机后操作**（离线修改）：
  ```bash
  qemu-img resize disk.qcow2 40G          # 扩容到 40G
  qemu-img resize --shrink disk.qcow2 10G # 缩容（危险，必须先 shrink 客户机内文件系统，否则丢数据）
  ```
- **只改了虚拟硬盘大小，客户机里的分区和文件系统不会自动变大！**
  - `lsblk` 看的是块设备/分区大小，`df -h` 看的是文件系统可用大小。
  - 分区扩容进客户机后执行：`sudo growpart /dev/vda 1` 然后 `sudo resize2fs /dev/vda1`（ext4）。
  - 我们主环境 `start-vm.sh` 就是做了 `qemu-img resize ubuntu-lkm.qcow2 20G`（把原始 2.2G 虚拟盘扩到 20G），然后靠 cloud-init 默认的 `growpart` 自动把 `/dev/vda1` 扩成了 `19.9G`（见上面 `lsblk` 输出）。

### 7.7 离线内部快照 `qemu-img snapshot` 与块级工具 `qemu-io`

**前提：虚拟机必须关机**（镜像没有被运行中的 QEMU 占用）。仅支持 `qcow2` 等有内部快照能力的格式（不支持 raw）。

```bash
qemu-img snapshot -c snap1 test.qcow2   # 创建名为 snap1 的离线磁盘快照（只存盘状态，不存内存）
qemu-img snapshot -l test.qcow2         # 列出快照（看 ID、TAG、日期）
qemu-img snapshot -a snap1 test.qcow2   # 回滚到 snap1（会丢弃 snap1 之后的所有磁盘改动！）
qemu-img snapshot -d snap1 test.qcow2   # 删除 snap1
```

**我们在 `playground/` 里的实测验证（含一个关键坑）**：

1. 先创建测试盘并打快照：
   ```bash
   qemu-img convert -f raw -O qcow2 base.raw test.qcow2
   qemu-img snapshot -c snap1 test.qcow2
   qemu-img snapshot -l test.qcow2
   # 输出：
   # ID        TAG               VM SIZE                DATE     VM CLOCK     ICOUNT
   # 1         snap1                 0 B 2026-12-28 22:21:22 00:00:00.000          0
   ```
2. **坑：`qemu-img convert` 往已有 qcow2 覆盖写会清空内部快照！**
   第一次实验时我们用 `qemu-img convert ... empty.raw test.qcow2` 去改 `test.qcow2` 的内容，结果 `convert` 把 `test.qcow2` 当新文件重新格式化了，里面存的快照表一起没了，随后 `snapshot -a` 报：
   `qemu-img: Could not apply snapshot 'snap1': Failed to load snapshot: No such file or directory`。
3. **正确做法：用 `qemu-io` 按字节偏移读写磁盘，保留 qcow2 容器和快照元数据**（或启动客户机进去写文件后关机）：

   ```bash
   qemu-io -c 'read -v 1024 64' test.qcow2      # 查看偏移 1024 开始的 64 字节（比如 ext4 superblock）
   qemu-io -c 'write -P 0xaa 32768 8192' test.qcow2  # 从偏移 32768 起写 8192 字节的 0xaa 图案
   qemu-img compare base.raw test.qcow2         # 比较两个盘内容是否一致
   # 输出：Content mismatch at offset 32768!（compare 退出码 1 表示不同，0 表示完全相同）

   qemu-img snapshot -a snap1 test.qcow2        # 回滚快照！
   qemu-img compare base.raw test.qcow2         # 再次比较
   # 输出：Images are identical.（内容真的 100% 恢复回快照时刻了！）
   ```

   > `qemu-io` 很适合在没有挂载条件时直接看/改磁盘原始扇区；`qemu-img compare A B` 常用来验证快照/克隆结果。

### 7.8 怎么从宿主机看镜像里的文件？

按方便和安全程度排序：

1. **首选：SSH 进运行中的虚拟机用 `scp`/`rsync`**（一致性最好，永远不碰底层块设备）。
2. **关机后的离线镜像**：
   - raw：里面有分区表时用 `fdisk -l xxx.raw` 看分区偏移（如 1048576 字节），`sudo mount -o loop,ro,offset=1048576 xxx.raw /mnt`；没分区表直接 `sudo mount -o loop,ro xxx.raw /mnt`（只读 `ro` 最安全），或者用 `debugfs` 免挂载读取。
   - qcow2：先 `qemu-img convert -O raw xxx.qcow2 /tmp/view.raw`（关机状态下），再按上面 raw 的方法只读查看；看完删 `/tmp/view.raw`。
   - 也可以用 QEMU 自带工具（需要宿主机 root 和 `nbd` 内核模块）：`sudo modprobe nbd max_part=8`，`sudo qemu-nbd --connect=/dev/nbd0 -r disk.qcow2`，然后 `mount -o ro /dev/nbd0p1 /mnt`，用完 `umount` 后 `sudo qemu-nbd --disconnect /dev/nbd0`。或 `libguestfs` 的 `guestfish`（自带隔离内核，不需要宿主机 root）。

---

## 8. 三种“快照 / 防改坏”方式的区别与选择

新手最容易把这几个混在一起，它们的层级完全不同：

| 方式 | 作用时机 | 保存内容 | 存在哪 | 适用场景 |
|---|---|---|---|---|
| `-snapshot` 启动参数 | 开机时指定 | 无（不写盘） | 临时文件，退出 QEMU 自动删除 | **随手试系统/破坏性实验**：随便装、随便删，关机后镜像干净如初 |
| `qemu-img snapshot` | **必须关机**（离线） | 仅磁盘块 | qcow2 文件内部 | 离线盘做一个还原点 |
| Monitor 的 `savevm` / `loadvm` | **开机运行中**（在线） | 内存 + CPU 寄存器 + 磁盘（完整运行现场，像“睡眠/休眠”） | qcow2 文件内部 | 调试断点、复现内核 bug 时把现场冻住随时恢复 |
| 外部快照（新建 qcow2 overlay 链） | 离线或配合 QMP `blockdev-snapshot-create` | 磁盘块（新起一层 COW） | 独立的 `.qcow2` 文件 | 模板克隆、正式环境快照（`libvirt`/`virt-manager` 默认多用这种方式管理） |

### 8.1 最推荐新手用的“一次性沙盒”：`-snapshot`

下面这条命令可以直接复制运行（先确认主虚拟机没在占用你要用的端口；这里用的是独立端口 `10023`，只读共享 `base.img` 和 `seed.iso`）：

```bash
cd /home/reborn/qemu-lkm-demo

# -snapshot 让所有对磁盘写入都进入临时文件，退出后自动丢弃，绝不修改 base 镜像
qemu-system-x86_64 \
  -name ubuntu-throwaway \
  -machine pc,accel=tcg -cpu max -smp 2 -m 2048 \
  -drive file=images/jammy-server-cloudimg-amd64.img,if=virtio,format=qcow2 \
  -cdrom seed/seed.iso \
  -snapshot \
  -nic user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:10023-:22 \
  -nographic
```

因为是全新临时盘 + 同一个 `seed.iso`（里面有 `ubuntu` 密码和 SSH key），这台实验机会重新走一遍首次初始化：
- 可以在当前终端直接用**串口登录**：用户名 `ubuntu`，密码 `ubuntu`。
- 也可以在另一个终端 `ssh -p 10023 ubuntu@127.0.0.1`（用我们的密钥 `-i keys/id_ed25519`，或密码 `ubuntu`）。
- **前台 `-nographic` 模式的快捷键**（非常重要）：
  - `Ctrl+A` 然后按 `c`：在【虚拟机串口控制台】和【QEMU Monitor 命令行】之间来回切换（进入 Monitor 后就是 `(qemu)` 提示符）。
  - `Ctrl+A` 然后按 `h`：查看 `-nographic` 的所有快捷键帮助。
  - `Ctrl+A` 然后按 `x`：**立即退出 QEMU 进程**（注意这相当于直接断电，不是优雅关机！在 `-snapshot` 临时盘下无所谓，正式盘上慎用）。
  - 想优雅关机：正常登录后在虚拟机里执行 `sudo poweroff`。

### 8.2 运行中的整机快照（Monitor `savevm` / `loadvm`）

在 Monitor（或 `./monitor.sh`）里：

```bash
./monitor.sh "savevm before_test"     # 保存当前内存+CPU+磁盘现场到 qcow2 内部
./monitor.sh "info snapshots"         # 查看快照（HMP 命令，不是 qemu-img）
./monitor.sh "loadvm before_test"     # 恢复到该现场（网络连接、内存变量都会回到当时状态）
./monitor.sh "delvm before_test"      # 删除该快照
```

注意限制：
- 虚拟机磁盘需要是 `qcow2`；挂载的 `raw` 盘、`if=virtio` 直通的 raw 镜像、只读 CD-ROM 等可能导致内部快照失败或不可保存状态（不同版本行为不同，`savevm` 若报错看报错里的设备名）。
- 恢复（`loadvm`）后客户机里的时钟和 TCP 连接会跳变（时间回到过去，已建立的 SSH 连接通常会断开重连），这是正常现象。

---

## 9. 运行中环境的操作（开关机、Monitor、串口、网络、文件共享）

### 9.1 开机、关机、暂停、复位：哪些会丢数据？

| 操作 | 对应命令 | 性质 |
|---|---|---|
| **正常关机（最推荐）** | 客户机里 `sudo poweroff`（或我们的 `./stop-vm.sh`） | 客户机自己走关机流程：停服务、卸载文件系统、刷盘，最安全 |
| **模拟按电源键（优雅关机）** | `./monitor.sh "system_powerdown"` | 通过 ACPI 给虚拟机发“电源键按下”事件，Linux 收到后触发 `poweroff`（取决于 guest 是否响应 ACPI） |
| **暂停 CPU / 继续 CPU** | `./monitor.sh "stop"` / `./monitor.sh "cont"` | 只是把虚拟机 vCPU 冻住，内存和进程状态原样保留，`cont` 后接着跑（不丢数据） |
| **硬重启（按 Reset 键）** | `./monitor.sh "system_reset"` | 立刻重启虚拟机硬件，相当于没保存的文件直接丢（类似断电重启） |
| **退出 QEMU 进程** | `./monitor.sh "quit"` 或对 QEMU 进程 `kill`（默认 SIGTERM） | **立刻结束 QEMU 进程，相当于拔电源线！** qcow2 可能有脏缓存没刷回磁盘，非紧急情况不要用 |
| **强杀进程** | `kill -9 <pid>` | 比拔电源还猛（进程无任何清理机会），只在 QEMU 卡死无响应时用 |

我们日常习惯：
- 平时用 `./stop-vm.sh`（它走 SSH `sudo poweroff`，只有超时后才 fallback 到 monitor `quit`）。
- 临时应急也可以用 `./monitor.sh "system_powerdown"`，然后观察串口日志 `logs/serial.log` 看到关机完成、`run/qemu.pid` 进程消失即可。

### 9.2 QEMU Monitor：不登录客户机就能控制虚拟机

QEMU 有两种 Monitor 协议：
- **HMP（Human Monitor Protocol）**：给人看的命令行文本界面，提示符 `(qemu)`。我们启动参数里的 `-monitor unix:run/monitor.sock,server,nowait` 就是开 HMP。
- **QMP（QEMU Machine Protocol）**：给程序看的 JSON 协议（比如 `{"execute": "query-status"}`），用 `-qmp unix:...,server,nowait` 开启。`libvirt`、`virsh`、`virt-manager` 这些上层管理工具底层就是通过 QMP 控制 QEMU 的。

为了方便直接玩 HMP，项目里写了 **`./monitor.sh`**（用 Python 直连 unix socket，自动处理 HMP 的行重绘控制字符，不需要安装 `socat`）：

```bash
./monitor.sh                  # 不带参数时列出常用示例
./monitor.sh "help"           # 列出当前 QEMU 支持的所有 HMP 命令
./monitor.sh "info status"    # 查看虚拟机运行状态（running / paused / shutdown）
./monitor.sh "info block"     # 查看挂接了哪些磁盘/光驱、格式、backing file
./monitor.sh "info network"   # 查看网卡型号、MAC、网络后端
./monitor.sh "info vcpus"     # 查看 vCPU 信息
./monitor.sh "info qtree"     # 查看 QEMU 内部设备树（输出较长）
./monitor.sh "info registers" # 查看客户机 CPU 寄存器（调试内核神器）
```

实测输出（均已验证）：

```text
$ ./monitor.sh "info status"
VM status: running

$ ./monitor.sh "stop" && ./monitor.sh "info status"
VM status: paused

$ ./monitor.sh "cont" && ./monitor.sh "info status"
VM status: running

$ ./monitor.sh "info block"
virtio0 (#block138): .../images/ubuntu-lkm.qcow2 (qcow2)
    Cache mode:       writeback
    Backing file:     .../images/jammy-server-cloudimg-amd64.img (chain depth: 1)
ide1-cd0 (#block530): .../seed/seed.iso (raw, read-only)
    Removable device: locked, tray closed
...

$ ./monitor.sh "info network"
virtio-net-pci.0: index=0,type=nic,model=virtio-net-pci,macaddr=52:54:00:12:34:56
 \ net0: index=0,type=user,net=10.0.2.0,restrict=off
```

其他实用的 HMP 命令：
- `./monitor.sh "sendkey ctrl-alt-delete"`：向客户机发送 `Ctrl+Alt+Del` 组合键（内核默认会触发重启）。`sendkey` 也能发普通按键如 `sendkey a`，在客户机网络/SSH 坏了、需要往串口控制台敲命令时有用。
- 热插拔磁盘/设备相关的是 HMP `drive_add` 和 `device_add`（例如 `device_add virtio-blk-pci,...`），不同 QEMU 版本参数细节差异较大，可在 Monitor 里用 `./monitor.sh "help drive_add"` 和 `./monitor.sh "help device_add"` 自查语法。新手建议优先关机后改 `start-vm.sh` 参数再启动，简单可靠。

### 9.3 串口控制台（Serial Console）的几种模式

Linux 内核启动参数里的 `console=ttyS0`（我们的内核命令行里有 `root=LABEL=cloudimg-rootfs ro console=tty1 console=ttyS0`）决定了内核日志会同时输出到串口设备 `ttyS0`，同时 `ttyS0` 上会运行一个 `getty` 登录服务（所以可以直接用用户名密码登录）。

`-serial` 参数决定 QEMU 把这块虚拟串口接到哪里：

| `-serial` 参数 | 效果 | 适用场景 |
|---|---|---|
| `-serial file:logs/serial.log`（本项目默认） | 串口输出写入文件，**不能往里打字** | 后台守护进程运行，留完整启动/内核日志（`tail -f` 看） |
| `-nographic` 或 `-serial stdio`（前台运行） | 串口直接绑到当前终端，可打字交互 | 调试启动失败、cloud-init 没注入 SSH key 时的兜底救命通道 |
| `-serial unix:run/serial.sock,server,nowait` | 串口绑到 unix socket | 守护进程模式下还想用 `socat`/`nc -U` 连进去打字交互 |

**为什么 `-nographic` 是新手排障神器？**
如果 SSH 连不上、网络配错、cloud-init 没拿到 seed，只要虚拟机还能开串口登录，就能通过串口进去改配置。本项目已经在 cloud-init 里把 `ubuntu` 用户的密码设成了 **`ubuntu`** 并允许密码登录（`ssh_pwauth: true`、`plain_text_passwd: ubuntu`），所以串口下用 `ubuntu` / `ubuntu` 也能登进去。

> 补充：如果前台运行想临时退出 `-nographic` 又不想杀虚拟机，看终端类型；最安全的办法是登录进去 `sudo poweroff`，或另开终端 `./monitor.sh "system_powerdown"`（前提是 monitor socket 存在）。**不要习惯性按 `Ctrl+A x`**，它是直接退出 QEMU 进程。

### 9.4 网络基础：为什么客户机能上网，我们又能从宿主机 SSH 进去？

本项目用的是 **User-mode Networking（SLIRP，用户态 NAT）**：

```bash
-netdev user,id=net0,hostfwd=tcp:127.0.0.1:10022-:22 \
-device virtio-net-pci,netdev=net0
# 简写等价于：-nic user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:10022-:22
```

1. QEMU 进程内部模拟了一个路由器（不需要宿主机 root，也不需要建 bridge/tap）。
2. 客户机通过 DHCP 拿到：
   - IP：`10.0.2.15`
   - 默认网关：`10.0.2.2`（代表宿主机）
   - DNS：`10.0.2.3`（转发宿主机 DNS 请求）
   所以在客户机里 `ping`/`apt-get` 访问外网，实际上是 QEMU 进程在宿主机上用普通 socket 代发的，NAT 自动穿透出去。
3. **默认情况下外部连不进客户机**（因为客户机在 NAT 后面）。`hostfwd=tcp:127.0.0.1:10022-:22` 的作用就是打洞：
   - 格式：`hostfwd=协议:宿主机监听IP:宿主机端口-:客户机端口`
   - `hostfwd=tcp:127.0.0.1:10022-:22`：只允许**本机**（127.0.0.1）访问宿主机的 10022 端口，流量转发到客户机 `10.0.2.15:22`。这样最安全。
   - `hostfwd=tcp::10022-:22`（省略 IP）：监听 `0.0.0.0:10022`，局域网其他机器也能连你的虚拟机（注意安全）。
   - 在 Windows 宿主机上用 WSL2 时，因为 WSL2 默认有 `localhostForwarding`，在 Windows 浏览器/SSH 里访问 `127.0.0.1:10022` 也能连到这台虚拟机。

其他常见网络模式：
- **只内网不通外网（恶意样本/病毒分析沙盒）**：`restrict=on`，例如 `-nic user,model=virtio-net-pci,restrict=on`，切断客户机对外部和宿主机的访问。
- **完全无网卡**：`-nic none`。
- **桥接模式（让客户机直接出现在局域网里，像一台独立物理机，拿到局域网真实 IP）**：需要宿主机 root 建 `tap` 网卡和网桥（或复用已有 bridge），参数形如 `-netdev bridge,id=n0,br=br0` 或 `-netdev tap,id=n0,ifname=tap0,script=no` + `-device virtio-net-pci,netdev=n0`。简单本地玩一般用不着，user NAT + `hostfwd` 已经够 90% 场景。

### 9.5 宿主机 ↔ 客户机传文件 / 共享目录

1. **最简单（本项目已在用）：`scp` 走 SSH 通道**

   ```bash
   cd /home/reborn/qemu-lkm-demo
   # 宿主机 -> 客户机（放到客户机 ubuntu 家目录下）
   scp -F run/ssh_config module/hello_lkm.c lkm:~/hello_lkm/
   # 客户机 -> 宿主机（把编译好的 ko 拉回宿主机看看）
   scp -F run/ssh_config lkm:~/hello_lkm/hello_lkm.ko ./playground/
   ```

2. **挂载宿主机目录给客户机（9p 文件系统共享）**
   启动 QEMU 时加一个参数（`-virtfs` 是 9p 共享的快捷写法）：

   ```bash
   -virtfs local,path=/home/reborn/qemu-lkm-demo/module,mount_tag=hostshare,security_model=none,id=share0
   ```

   然后在客户机里挂载：

   ```bash
   sudo mkdir -p /mnt/share
   sudo mount -t 9p -o trans=virtio,version=9p2000.L hostshare /mnt/share
   ls /mnt/share   # 直接看到宿主机 module/ 目录里的文件！
   ```

   注意：
   - 需要在启动参数里加（所以得关机改 `start-vm.sh` 再启动）。
   - `security_model=none` 表示以 QEMU 进程在宿主机上的用户权限读写该目录，简单方便；`security_model=passthrough` 保留客户机 uid/gid（通常需要 root 跑 QEMU）；`mapped-xattr` 把客户机属主映射到宿主机扩展属性里，适合非 root 跑 QEMU 且想隔离权限。
   - 9p 性能适合代码/小文件交换，重度 IO 不如直接放虚拟磁盘里。

3. **给虚拟机额外挂一块数据盘**

   ```bash
   # 先离线创建一块 2G 空盘
   qemu-img create -f qcow2 images/data.qcow2 2G
   # 在 start-vm.sh 的 qemu-system-x86_64 参数里加一行：
   #   -drive file="$IMG_DIR/data.qcow2",if=virtio,format=qcow2 \
   # 启动后在客户机里会出现 /dev/vdb，按普通 Linux 新硬盘格式化挂载即可：
   #   sudo mkfs.ext4 /dev/vdb
   #   sudo mkdir -p /mnt/data && sudo mount /dev/vdb /mnt/data
   ```

---

## 10. 一页速查表（Cheat Sheet）

```bash
# ===== 镜像管理（离线 / 未挂载给运行中虚拟机时用） =====
qemu-img create -f qcow2 disk.qcow2 20G        # 新建 qcow2（稀疏）
qemu-img create -f qcow2 -F qcow2 -b base.qcow2 overlay.qcow2  # 基于 base 建增量盘（用绝对路径最稳）
qemu-img info disk.qcow2                       # 看详情（运行中的盘加 -U：qemu-img info -U ...）
qemu-img info --backing-chain overlay.qcow2    # 看增量依赖链
qemu-img convert -f qcow2 -O raw a.qcow2 a.raw # 格式转换 / 扁平化合并 backing chain
qemu-img convert -c -O qcow2 a.qcow2 small.qcow2  # 转压缩 qcow2（归档模板）
qemu-img resize disk.qcow2 40G                 # 扩容（客户机里还需 growpart + resize2fs）
qemu-img compare a.img b.img                   # 比较两块盘内容（退出码 0 相同 / 1 不同）
qemu-img snapshot -l disk.qcow2                # 离线列出快照
qemu-img snapshot -c snap1 disk.qcow2          # 离线创建盘快照
qemu-img snapshot -a snap1 disk.qcow2          # 离线回滚到快照
qemu-img snapshot -d snap1 disk.qcow2          # 离线删除快照
qemu-io -c 'read -v 0 512' disk.qcow2          # 读指定偏移字节，不破坏 qcow2 结构
qemu-io -c 'write -P 0xaa 0 4096' disk.qcow2   # 按偏移写数据块（离线调试用）

# ===== 运行环境控制 =====
./start-vm.sh                                  # 启动本项目虚拟机（后台 daemon）
./ssh-vm.sh                                    # SSH 进客户机（密码 ubuntu，免密 sudo）
./monitor.sh "info status"                     # 查运行状态（running / paused）
./monitor.sh "info block"                      # 查挂载的磁盘/光驱
./monitor.sh "stop"                            # 冻结 CPU（不丢状态）
./monitor.sh "cont"                            # 恢复 CPU
./monitor.sh "system_powerdown"                # 发 ACPI 电源键，让客户机优雅关机
./stop-vm.sh                                   # 通过 SSH sudo poweroff 优雅关机
# 硬复位（会丢未保存数据，慎用）：
./monitor.sh "system_reset"

# ===== 临时沙盒启动（完全不写基础镜像，Ctrl+A c 切串口/monitor，sudo poweroff 关机） =====
qemu-system-x86_64 -machine pc,accel=tcg -m 2048 -smp 2 \
  -drive file=images/jammy-server-cloudimg-amd64.img,if=virtio,format=qcow2 \
  -cdrom seed/seed.iso -snapshot \
  -nic user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:10023-:22 \
  -nographic
```

---

# 第三部分：用 Zig 0.17.1 编写 Linux 内核模块

## 11. Zig + C 混合内核模块实战（严格对齐 `virtax/worker/kernel`）

本章的目标：**用本机的 Zig 0.17.1 编写 Linux 内核模块，主要逻辑全部写在 Zig 里**，并且**目录结构、编译参数、构建链路与 [`boxd-sh/virtax`](https://github.com/boxd-sh/virtax/tree/main/worker/kernel) 仓库的 `worker/kernel` 保持一致**——不是用 `zig build` 直接产出 `.ko`，而是**先用 Zig 编译器的 C 后端把 Zig 转成 C（`host.c`），再交给内核官方的 Kbuild 用内核同款编译器编译、链接成 `.ko`**。

本章所有命令、报错拦截、正负向测试均在当前机器真实运行通过。

### 11.1 实测结论与运行环境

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

### 11.2 先澄清概念：`zig translate-c` 不是我们要用的东西

很多人第一反应是用 `zig translate-c`，这里必须区分清楚：

| 工具/命令 | 方向 | 在 `virtax` / 本项目中的角色 |
| --- | --- | --- |
| `zig translate-c` | **C → Zig** | 把 `.h`/`.c` 翻译成 Zig 语法（类似 `@cImport`），**不是**我们的链路 |
| `zig build-obj -ofmt=c` | **Zig → C** | Zig 编译器的 **C 后端（C backend）**，把 Zig 源码输出成等价的 C 文件 `host.c` |

#### 为什么 `virtax` 不让 Zig 直接 `@cImport` 内核头文件？

`virtax` 采用的架构是 **Zig 完全不碰 Linux 内核头文件**，中间隔一层极薄的 C 封装：

1. **内核里的很多“函数”其实是宏或内联包装**：例如客户机 5.15 内核里 `printk` 是宏：
   ```c
   #define printk(fmt, ...) printk_index_wrap(_printk, fmt, ##__VA_ARGS__)
   ```
   `Module.symvers` 里实际导出的符号是 `_printk`（`0x92997ed8 _printk vmlinux EXPORT_SYMBOL`），根本没有叫 `printk` 的可链接函数符号。在 Zig 里写 `extern fn printk(...)` 会在链接阶段直接报 undefined symbol。
2. **内核头文件不是给普通用户态编译器前端设计的**：大量 GNU C 扩展、`__attribute__`、汇编内联、条件编译配置宏，直接喂给 Clang 前端（`@cImport` 底层是 libclang）既慢又容易炸。
3. **清晰的安全边界**：所有碰内核 API（`pr_info`、`kmalloc`、`kfree`、`module_init`、`MODULE_LICENSE`）的地方都是几行短小的 C，一眼能审完；复杂的业务逻辑（状态机、数据结构、字符串处理、错误处理）全在内存安全、有 `slice`/`errdefer`/错误联合体的 Zig 里写。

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

---

### 11.3 目录结构：与 `virtax/worker/kernel` 逐项对照

我们的代码位于仓库的 `zig-lkm/` 目录：

```text
zig-lkm/
├── Makefile                 # 调 ./compiler 拿编译器参数，再调内核 Kbuild（仿 virtax）
├── Kbuild                   # obj-m := hello_zig.o；hello_zig-y 组合 C 与 zig.o；CFLAGS_zig.o
├── compiler                 # 读取内核 auto.conf，选择构建内核时的同款 gcc/clang（原样复用）
├── zig-as-c                 # zig build-obj -ofmt=c 的固定参数列表（与 virtax x86_64 一致）
├── zig.c                    # 包装 host.c：#undef noinline、#define __STDC_NO_ATOMICS__ 1
├── zig-kernel/              # zig.h（Zig 0.17.1 官方）+ 6 个桥接 <linux/...> 的精简 libc 头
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
└── README.md                # 子目录速览（详细文档见仓库根 README 第 11 章）
```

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

### 11.4 `zig-as-c` 编译参数逐条解释（内核态红线）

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

### 11.5 核心源码讲解

#### 1. Zig 如何“调用内核”：`zig/kernel.zig` + `c/kernel_ops.c`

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

#### 2. Zig 的主逻辑：`zig/greeter.zig`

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

#### 3. Zig 导出给 C 的入口：`zig/host.zig`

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

---

### 11.6 三道安全防线（移植自 `virtax` `build.rs` 并实测拦截）

`virtax` 的构建脚本不只是调一下编译器，它在编译前后做了三道防线。我们完整移植并做了真实负向测试：

#### 防线 1：跨编译单元函数签名宽度比对（`tools/check_externs.py`）

**问题**：`zig.c` 里故意**不** `#include "c/hello_zig.h"`（和 `virtax` 一样，`zig.c` 只 include `host.c`），于是 `zig.o` 和 `c/main.o` / `c/kernel_ops.o` 是两个**独立的 C 编译单元**。如果你在 `zig/kernel.zig` 把 `extern fn hello_zig_log_info` 参数写成 `u64`（返回 `u64` 或参数少写一个），而 C 头文件写的是 `void(const char *)`，**gcc 编译时一声不吭，链接也成功**，直到运行时才因为寄存器约定不匹配踩内存崩溃！

**原理**：脚本从 `host.c` 中挑出所有 `zig_extern ... hello_zig_*` 声明（`host.c` 自动生成的 extern 声明），与 `c/hello_zig.h` 去掉注释和预处理行后按 `;` 切分的原型逐一比对“参数个数、每个参数宽度（void / pointer / N bytes）、返回宽度”。返回类型映射表覆盖 `void`、`u32`/`int`/`uint32_t`、`u64`/`size_t`/`uintptr_t`/`unsigned long`、`u8`/`char`、任意带 `*` 的指针（一律视为 8 字节 pointer）。

**负向测试 1（真实运行）**：在临时副本里把 `c/hello_zig.h` 的 `void hello_zig_stop(void);` 改成 `unsigned long hello_zig_stop(void);`，跑 `build.sh --vm`：

```text
[2/5] Checking Zig <-> C function signatures (host.c vs c/hello_zig.h)
/tmp/.../host.c: 1 function signature mismatch(es) against .../c/hello_zig.h:
  - hello_zig_stop is () returning void to the Zig and () returning 8 bytes in header
# 退出码 = 1，Kbuild 根本不会执行
```

#### 防线 2：ABI 版本号双重确认（`c/abi.h` ↔ `zig/abi.zig`）

`c/abi.h` 定义 `#define HELLO_ZIG_ABI 1`，`zig/abi.zig` 定义 `pub const version: u32 = 1` 并 `export const hello_zig_abi_version: u32 = version`。C 和 Zig 两边各自独立维护版本宏/常量，模块加载时先比对编译进两边的值，再比对 `hello_zig_start` 运行时传入的 `HELLO_ZIG_ABI`。防止改了接口忘了同步某一边。

**负向测试 2（真实运行）**：在临时副本里只把 `c/abi.h` 改成 `#define HELLO_ZIG_ABI 2`（Zig 保持 `1`）。因为两边类型没变，编译和签名宽度校验都通过（这是预期的，ABI 版本检查在加载时做），但 `insmod` 时：

```text
insmod exit code = 1 (expected non-zero)
insmod output: insmod: ERROR: could not insert module ./hello_zig.ko: Invalid parameters
[ 5601.459759] hello_zig: abi.zig says ABI 1 and abi.h 2: the module is not built from one ABI
module NOT loaded (as expected)
```

#### 防线 3：栈帧深度检查 + FPU/SIMD 零指令检查（`tools/check_frames.py`）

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

### 11.7 构建脚本与 Kbuild 细节说明

#### 1. `Makefile` 与 `compiler`：为什么要用“内核同款编译器”

`Makefile`（与 `virtax` 一致）先执行 `./compiler <KERNELDIR>` 拿到一串 `make` 变量覆盖参数，再调内核 Kbuild：

```make
KERNELDIR ?= /lib/modules/$(shell uname -r)/build

modules:
	words=$$(sh ./compiler '$(KERNELDIR)') && \
	$(MAKE) -C '$(KERNELDIR)' M='$(CURDIR)' $$words \
		KCFLAGS='-ffile-prefix-map=$(CURDIR)=.' modules
```

`compiler` 脚本读取 `$(KERNELDIR)/include/config/auto.conf` 里的 `CONFIG_CC_IS_GCC`、`CONFIG_GCC_VERSION`、`CONFIG_CC_IS_CLANG` 等，如果内核是用 GCC 11 编译的，它会优先找 `gcc-11` 或 `gcc`，并传入 `CC=...`（避免内核编译用 GCC 而模块用了系统默认 Clang 导致 `Invalid module format` 或 ABI 不一致）。`-ffile-prefix-map=$(CURDIR)=.` 把编译路径前缀映射成 `.`，保证可复现构建（路径不嵌进 `.ko` 调试信息里）。

#### 2. 编译输出里两条“看着像问题但正常”的提示

实测客户机 Kbuild 输出里有这两段：

1. `warning: the compiler differs from the one used to build the kernel`
   ```text
   The kernel was built by: gcc (Ubuntu 11.4.0-1ubuntu1~22.04.3) 11.4.0
   You are using:           gcc (Ubuntu 11.4.0-1ubuntu1~22.04.5) 11.4.0
   ```
   原因：Ubuntu 22.04 仓库里的 `gcc-11` 软件包从 `22.04.3` 更新到了 `22.04.5`（内核头包构建后 apt 升级了 gcc 补丁包）。**主版本和完整编译器版本 `11.4.0` 完全一致**，内核检测字符串是整行比对所以提示 warning，对模块 ABI 没有任何影响（`insmod` 正常通过 `vermagic` 与 `MODVERSIONS` CRC 校验）。
2. `Skipping BTF generation for ... due to unavailability of vmlinux`
   原因：客户机只安装了 `linux-headers-5.15.0-208-generic`，没有安装带完整 DWARF 调试信息的 `/usr/lib/debug/boot/vmlinux-...`（`linux-image-...-dbgsym`）。内核编译模块时顺手生成 BTF（BPF 类型格式信息）需要 vmlinux 的 BTF 做基础，找不到就跳过。**BTF 只影响 BPF CO-RE / 高级调试，不影响普通内核模块的加载与运行。**

---

### 11.8 完整实测记录（正向 + 逆向验证）

执行 `./zig-lkm/run-qemu.sh`（完整日志退出码 `EXIT_CODE=0`）的关键输出如下。

#### 1. 构建与静态检查（宿主机 Zig 0.17.1 → 客户机 Kbuild）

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

#### 2. 客户机加载、传参、卸载与 `dmesg`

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

#### 3. 逆向证据 1：`nm` 符号表证明 C 与 Zig 真正链接成了一个模块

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

#### 4. 逆向证据 2：看生成的 `host.c` 长什么样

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

### 11.9 日常使用与手动交互命令速查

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
sudo insmod ./hello_zig.ko who="Zig世界"     # UTF-8 中文也可传（限制：1~63 字节，且不能含 0x20/0xA0 等被内核当空白的字节，见 11.10 踩坑表）
cat /sys/module/hello_zig/parameters/who    # 查看模块参数
sudo lsmod | grep hello_zig
sudo dmesg | tail -n 10                     # 必须加 sudo（dmesg_restrict=1）

sudo rmmod hello_zig                        # 调用 Zig 的 hello_zig_stop -> Greeter.destroy -> kfree
sudo dmesg | tail -n 3                      # 看到 Goodbye from Zig! Total greetings sent: 2
```

### 11.10 踩坑与排错清单

| 现象 | 原因与解决方法 |
| --- | --- |
| `error: root source file struct 'fmt' has no member named 'bufPrintZ'` | Zig 0.17 对 `std.fmt` 做了重构，改用 `std.mem.printSentinel(buf, fmt, args, 0)`（或 `std.fmt.bufPrint` 非 NUL 结尾版本） |
| 链接时报 `undefined reference to 'printk'` | 内核 `printk` 是宏，符号名是 `_printk` 且带 `printk_index_wrap` 内联逻辑；不要在 Zig 里 `extern fn printk`，通过 C 薄封装调用 `pr_info`/`pr_err` |
| `zig.h` 编译报一堆类型/宏找不到 | 检查是否忘了在 `zig.c` 里写 `#undef noinline`（内核宏 `noinline` 会干扰 `zig.h` 的 `#ifdef noinline` 检测）和 `#define __STDC_NO_ATOMICS__ 1`；检查 `CFLAGS_zig.o` 是否带 `-I$(src)/zig-kernel` |
| `zig` 生成的 C 报 implicit declaration / builtin 类型冲突警告 | `zig.h` 自己声明了 `memcpy`/`memset`/`memmove`，与内核 `<linux/string.h>` 原型写法略有差异；在 `CFLAGS_zig.o` 里用 `$(call cc-disable-warning,...)` 仅对 `zig.o` 关闭 `builtin-declaration-mismatch`、`incompatible-library-redeclaration` 等告警 |
| 构建脚本莫名被 `.gitignore` 忽略（如 `tools/` 目录） | 原 `.gitignore` 里 `tools/` 是匹配**任意层级**的 `tools` 目录，会把 `zig-lkm/tools/` 也忽略。本次已把根目录专用的缓存目录规则改成根锚定写法 `/tools/`、`/seed/`、`/keys/`、`/run/`，子项目源码目录不再受影响 |
| `host.c` 已经手改，重新 `make` 却不更新 | `host.c` 是由 `zig build-obj -ofmt=c` 生成的中间文件，切勿手改！永远改 `zig/*.zig` 后重新运行 `build.sh` 或 `run-qemu.sh` |
| **传 UTF-8 中文参数时字符串莫名被截断（`who="Zig内核"` 打印成 `Zig内\xe6`）** | **内核 `0xA0` 字节坑（本次实测挖出并精确定位根因）**：`核` 的 UTF-8 编码是 `E6 A0 B8`，`你` 是 `E4 BD A0`，`码` 是 `E7 A0 81`——它们的字节里都含 **`0xA0`**！实测用 `strace -e trace=finit_module` 抓包，看到 `insmod` 传给内核系统调用的参数完整无缺（`finit_module(3, "who=ab\240cd", 0)`，其中 `\240` 即八进制 `0xA0`），说明不是 shell、`sudo` 或 kmod 截断，而是**内核自己**截断的：内核 `include/linux/ctype.h` 的 `isspace()` 查 `_ctype[]` 表，该表把 `0xA0`（Latin-1 不间断空格 NBSP）也标了 `_S`（空白）标志，导致 `kernel/params.c` 的 `next_arg()` 把 `0xA0` 当普通空格切开参数！决定性对照实验：执行 `sudo insmod hello_zig.ko "who=ab$(printf '\xa0')who=second"`，`/sys/module/hello_zig/parameters/who` 的值变成 **`second`**（和传真空格 `"who=ab who=second"` 结果完全一致，因为 `0xA0` 后的 `who=second` 被当成了下一个参数解析！而若 `0xA0` 后只是无 `=` 的残片，则被内核当多余参数忽略）。同理，即使执行 `sudo insmod ./hello_zig.ko "who=hello world"`（shell 已把整段作为一个 argv 传入，`finit_module` 收到完整字符串），实测 `who` 的值依然只有 `hello`——因为内核参数解析器面对的是一整条字符串缓冲区，**并不感知 shell 的引号边界**，一律按空白符切分。所以给内核模块传字符串参数时，若参数值含非 ASCII 字节（UTF-8 多字节汉字等）甚至普通空格，都可能被内核 `next_arg()` 按空白符拆分；需要复杂字符串时，要么确保字节序列不含 `0x20`/`0xA0` 等空白字节（如 `who="Zig世界"` 实测 9 字节完整打印，ASCII 无空格字符串也完全正常），要么改用数值/字节数组参数自行编码传输 |
