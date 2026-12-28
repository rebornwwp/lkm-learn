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
- 第 11 章：用 Zig 0.17.1 编写内核模块（`zig build-obj -ofmt=c` 转 C 后交内核 Kbuild 编译，对齐 `virtax/worker/kernel`；入口导引与一键运行，**完整文档见 [`zig-lkm/README.md`](zig-lkm/README.md)**）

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

除了纯 C 的 `hello_lkm`，仓库里还有一个用 **Zig 0.17.1** 编写的内核模块示例 [`zig-lkm/`](zig-lkm/)，已在 QEMU 客户机（`5.15.0-208-generic`）实测完成编译、`insmod` 加载、参数传递、`dmesg` 日志验证与 `rmmod` 卸载。

它的目录结构、`zig-as-c` 编译参数、`compiler` 编译器选择脚本和 Kbuild 构建链路均严格对齐 [`boxd-sh/virtax`](https://github.com/boxd-sh/virtax/tree/main/worker/kernel) 的 `worker/kernel`：

- **主要逻辑在 Zig**（`zig-lkm/zig/`：结构体方法、切片、错误联合、`errdefer`、字符串格式化）。Zig 0.17.1 中 C→Zig 的官方翻译工具是 `zig translate-c`（0.16.0 时代的旧内置 C 导入函数已在 0.17.1 移除）；本项目按 `virtax` 架构不对内核头做 C→Zig 翻译，而是在 Zig 里用 `extern fn` 声明调用薄 C 封装；
- **薄 C 胶水层**（`zig-lkm/c/`）：负责 `module_init`/`module_exit`、`MODULE_LICENSE("GPL")`、`pr_info`/`kmalloc`/`kfree` 封装与 ABI 版本号检查；
- **编译链路**：宿主机用 `zig build-obj -ofmt=c` 把 Zig 转成 `host.c` → SSH 传给 QEMU 客户机 → 客户机用自己的内核头文件和 `gcc 11.4.0` 跑 Kbuild 链接成 `hello_zig.ko`；
- **安全防线**：移植了 `virtax` 的函数签名宽度比对、ABI 版本号运行时校验、栈帧深度（≤ `CONFIG_FRAME_WARN`）与内核禁用 SSE/x87 指令检查，均做过真实正/负向测试。

> **完整文档统一维护在 [`zig-lkm/README.md`](zig-lkm/README.md)**（含目录对照、逐参数解释、源码讲解、正负向实测输出、`nm` 与 `host.c` 逆向证据，以及内核参数 `0xA0` 空白字符截断的踩坑调查）。本节只做入口导引，避免两处重复维护。

一键在宿主机复现（无需宿主机 `sudo`）：

```bash
./zig-lkm/run-qemu.sh
```

客户机内实测 `dmesg` 输出摘录：

```text
hello_zig: Zig logic starting (struct + slice + error union + std.mem.printSentinel working)
hello_zig: Hello, world! Greeting #1 from Zig 0.17.1 (ABI 1), compiled Zig -> C -> .ko!
hello_zig: Hello, world! Greeting #2 from Zig 0.17.1 (ABI 1), compiled Zig -> C -> .ko!
hello_zig: Goodbye from Zig! Total greetings sent: 2
```
