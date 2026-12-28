# 宿主内核层：AMD R9700 P2P 使能（rvocs-kernel）

本仓库只交付**用户态**镜像：ROCm/HIP、torch/triton/vLLM 全在镜像里，`/dev/kfd`、
`/dev/dri` 由宿主提供。宿主 `amdgpu` 模块的 **PCIe P2P 使能**属于内核层，由独立仓库
[`RVOCs-org/rvocs-kernel`](https://github.com/RVOCs-org/rvocs-kernel) 交付，本仓库通过
`config/stack.lock` 锁定其 commit。

## 1. 为什么不在镜像里

| 维度 | 用户态（本仓库） | 内核层（rvocs-kernel） |
| --- | --- | --- |
| 产物 | OCI 镜像 | `amdgpu.ko.zst` / DKMS 包 |
| 生效方式 | `docker run` | 覆盖 `/lib/modules/<kver>/...` + **重启** |
| 失败代价 | 容器起不来 | 可能 brick 机器（本平台严禁 `modprobe -r amdgpu`） |
| 节奏 | 跟 ROCm 版本 | 跟内核 ABI（vermagic + modversions） |
| 许可 | 项目许可 | GPL-2.0 |

把两者塞进同一条 CI 流水线，等于让每次镜像构建都握着一把能 brick 机器的扳手。

## 2. 版本锁

`config/stack.lock`（可被 bash source）是唯一"组合"声明：

```bash
KERNEL_P2P_REPO / KERNEL_P2P_REF / KERNEL_P2P_COMMIT   # 内核层 pin（40-hex）
KERNEL_P2P_VERIFIED_KERNELS / KERNEL_P2P_MIN_KERNEL     # 内核线
STACK_IMAGE / STACK_IMAGE_DIGEST                        # 用户态镜像 pin
```

- `ci/check-pins.sh` 第 4 节校验：pin 必须是完整 sha，且与远端分支做交叉核对（离线时降级为告警）。
- 锁文件**不参与** `scripts/build.sh` 的任何 stage，镜像构建不会读它。

## 3. 兼容矩阵

| 内核线 | 模块 | 状态 | 证据 |
| --- | --- | --- | --- |
| `7.0.0-43-generic` (riscv64, Ubuntu 26.04) | `08d71c4` | 编译 + DKMS 已验证；运行时 P2P **待测** | `build.sh` 产物 md5 `246a3a81`，vermagic 匹配；DKMS install/restore 往返通过 |
| `7.0.0-31-generic` | — | 仅用户态基线（旧 amdgpu 有缺陷） | 本仓库 `docs/RISCV.md` |
| `7.2.11-300.rv64.fc45.riscv64` (riscv64, Fedora 45) | `7001` | `7.2.11-300.p2p1.fc45.riscv64` 在 `192.168.0.102` 4×R9700 上四卡全部初始化，P2P full mesh/正确性 **PASS**，稳态 SDMA payload 平均 50.71 GB/s；历史 `.236` 三卡/第4卡 BAR 问题见 §9.3–§9.7，本次见 §10 | §9.3–§9.7、§10 |
| 其他内核线 | — | 需按 `work/src/ksrc-<kver>` 重建（`--rebase` 尚未实现） | — |

**不提供预编译 `.ko`**：`vermagic` + `modversions` CRC 按内核唯一，跨内核必然 `Invalid module format`。

## 4. 命令

```bash
./scripts/host/kernel-p2p.sh status    # pin / 内核 / GPU 数 / in-tree 与 stock 模块 / driver 检出
./scripts/host/kernel-p2p.sh fetch     # 按 pin 克隆到 work/host/kernel-p2p
./work/host/rvocs-kernel/kb module build --series amdkfd-indirect-link   # 编译（复用 work/src/ksrc-*）
sudo ./work/host/rvocs-kernel/kb module install --series amdkfd-indirect-link work/out/amdgpu_p2p.ko.zst
sudo reboot                                           # 必须重启，禁止 rmmod
./scripts/host/kernel-p2p.sh verify    # 需要 >=2 张同 Switch 的 R9700
```

## 5. 验证判据

1. `modinfo amdgpu | grep vermagic` == `uname -r`；
2. `/sys/class/kfd/kfd/topology/nodes/*/properties` 中同 Switch GPU 节点 `p2p_links_count >= 1`（本平台期望 3）；
3. `dmesg` 出现 `kfd: indirect link creation failed (-12)` 且建链继续（补丁生效标志）；
4. HIP peer bandwidth（`tests/p2p_bw_multi.hip`）> 宿主内存往返基线。

## 6. 证据状态

- **已验证（Fedora 45 / riscv64，当前）**：`7.2.11-300.p2p1.fc45.riscv64` 在 `192.168.0.102` 4×R9700 上四卡全部初始化，KFD 每卡 `p2p_links_count=3`，HIP full mesh、12 个有向对的 SDMA/kernel pull/kernel push 数据校验全部 PASS；稳态 SDMA payload 平均 `50.71 GB/s`（详见 §10）。
- **已验证（构建/模块层）**：编译（`-j80`，2.5 min）、`vermagic` 匹配、DKMS install/restore 往返、备份策略（md5 边车 + 轮转）。
- **未验证**：`7.0.0-43-generic`（Ubuntu 26.04）的 `rvocs-kernel` 运行时 P2P；该线目前仅完成编译/DKMS 验证。

## 7. 回滚

```bash
sudo ./work/host/rvocs-kernel/kb module restore --series amdkfd-indirect-link   # 用 /root 备份 + .md5 边车还原
sudo ./work/host/rvocs-kernel/kb module restore --series amdkfd-indirect-link --reinstall
sudo reboot
```

## 8. 上游化

功能核心是 4 行：`kfd_create_indirect_link_prop()` 失败时不应跳过直接 P2P 建链
（`drivers/gpu/drm/amd/amdkfd/kfd_topology.c`）。该缺陷在 `torvalds/linux` master 仍在。
上游合入后，本层可整块归档，`docs/` 与 `config/stack.lock` 同步删除即可，不影响镜像流水线。

## 9. Fedora 45 / riscv64 移植说明（7.2.11-300.rv64.fc45.riscv64）

> 状态（2026-12-25）：已完成 `7.2.11-300.p2p1.fc45.riscv64` 内核 RPM 编译、安装、启动及三卡 P2P 首轮运行时验证；P2P 为**部分通过**：GPU1↔GPU2 双向数据正确，涉及 GPU0 的拷贝仅在 HIP current device=GPU0 时数据正确（详见 §9.6–§9.7）。stock `7.2.11-300.rv64.fc45.riscv64` 保留。
> 测试机：`192.168.0.236`，测试时为 4×R9700（3 张完成初始化；只在这 3 张卡之间验证 P2P），当前运行内核 `7.2.11-300.p2p1.fc45.riscv64`。
> 后续（2026-12-28）：在 `192.168.0.102` 上通过 GRUB PCI 参数解决第 4 张 GPU BAR 分配问题后，4 张 R9700 全部初始化并 full mesh P2P PASS，详见 §10。

### 9.1 根因：Fedora 源配置已含 P2P 选项，但被 olddefconfig 依赖裁剪

`kernel-7.2.11-300.rv64.fc45.src.rpm` 中的 `kernel-riscv64-fedora.config` 已经写有：

```text
CONFIG_HSA_AMD=y
CONFIG_HSA_AMD_P2P=y
CONFIG_HSA_AMD_SVM=y
CONFIG_DEVICE_PRIVATE=y
CONFIG_PCI_P2PDMA=y
CONFIG_ZONE_DEVICE=y
```

但同时存在：

```text
# CONFIG_MEMORY_HOTPLUG is not set
（CONFIG_MEMORY_HOTREMOVE 未配置）
```

`kernel.spec` 在构建阶段执行 `make ARCH=$Arch olddefconfig`。Kconfig 依赖链为：

```text
MEMORY_HOTPLUG -> MEMORY_HOTREMOVE -> ZONE_DEVICE -> PCI_P2PDMA -> HSA_AMD_P2P
```

因此上述 `=y` 选项在最终 `/boot/config-7.2.11-300.rv64.fc45.riscv64` 中全部被裁剪，实际只剩：

```text
CONFIG_ARCH_ENABLE_MEMORY_HOTPLUG=y
# CONFIG_MEMORY_HOTPLUG is not set
CONFIG_HSA_AMD=y
```

结果 `kfd_topology.c` 中直接 P2P 建链代码被 `#if defined(CONFIG_HSA_AMD_P2P)` 编译掉；仅替换 `amdgpu.ko` 不会生效，必须连同内核配置一起重建内核。

本地对照实验（Fedora `linux-7.2.11` 源码，`make ARCH=riscv olddefconfig`）：

- 原始 `kernel-riscv64-fedora.config`：`olddefconfig` 后只剩 `CONFIG_ARCH_ENABLE_MEMORY_HOTPLUG=y`、`CONFIG_HSA_AMD=y`、`# CONFIG_MEMORY_HOTPLUG is not set`，与真实 `/boot/config-7.2.11-300.rv64.fc45.riscv64` 一致。
- 仅追加 `CONFIG_MEMORY_HOTPLUG=y`、`CONFIG_MEMORY_HOTREMOVE=y`：`olddefconfig` 后 `MEMORY_HOTPLUG`、`MEMORY_HOTREMOVE`、`ZONE_DEVICE`、`PCI_P2PDMA`、`DEVICE_PRIVATE`、`HSA_AMD`、`HSA_AMD_P2P`、`HSA_AMD_SVM` 全部保留为 `=y`（另有已启用的 `ARCH_ENABLE_MEMORY_HOTPLUG=y`），证明不必手工重复开启全部 P2P 选项。

### 9.2 补丁应用情况

- `%prep` 实际应用的补丁顺序（`kernel.spec` 第 1217/1221 行声明，第 2190–2198 行应用）：
  1. `Patch1: patch-%{patchversion}-redhat.patch` → `/opt/kernel-p2p/src/patch-7.2-redhat.patch`：Fedora 7.2 SRPM 自带的 `redhat` 基础补丁，由 `ApplyOptionalPatch patch-7.2-redhat.patch` 应用；不是本项目新增的 P2P 补丁。
  2. `Patch999999: linux-kernel-test.patch` → `/opt/kernel-p2p/src/linux-kernel-test.patch`：由 `stage2_prep.sh` 用 `7001-drm-amdkfd-dont-abort-topology-on-indirect-link.patch` 覆盖（`install -m 644`，`cmp` 返回 `0`）；由 `ApplyOptionalPatch linux-kernel-test.patch` 应用，是本次唯一的自定义 P2P 功能补丁。
- 除上述两个 patch 外，`kernel.spec` 的 patch 声明区没有其他自定义 patch；`%prep` 日志中也只出现上述两次 `ApplyOptionalPatch` 调用。
- 功能补丁：`series/7.0/amdkfd-indirect-link/patches/7001-drm-amdkfd-dont-abort-topology-on-indirect-link.patch`
- 目标文件：`drivers/gpu/drm/amd/amdkfd/kfd_topology.c`
- 在 Fedora SRPM `linux-7.2.11` 源码树执行 `git apply --check --verbose` 成功：
  `Hunk #1 succeeded at 1579 (offset 3 lines).`
- Fedora RPM 构建路径不直接改动解包源码，而是将 `7001` 复制为 `linux-kernel-test.patch`；`kernel.spec` 已声明 `Patch999999: linux-kernel-test.patch`，由 `%prep` 的 `ApplyOptionalPatch` / `git apply` 自动应用。
- `rpmbuild -bp` 预处理已通过，补丁后的 `kfd_topology.c` 曾确认出现：
  `pr_warn("kfd: indirect link creation failed (%d), continue with direct p2p\n", ret);`
- 该补丁为通用 KFD 修复，不依赖 Ubuntu ABI；`7002-drm-amdgpu-p2pchk-diagnostics.patch` 为可选诊断补丁。
- 完整 patch 清单、构建/安装/启动证据见 §9.7。

### 9.3 实施步骤（已获用户授权执行）

1. 构建机与源包：
   - 测试机：`192.168.0.236`（构建时记录：80 vCPU / 503 GiB RAM / `/dev/nvme0n1p3` 约 1.3 TiB 可用 / `/tmp` 252 GiB tmpfs）。
   - SRPM：`https://koji.hox.org.cn/kojifiles/packages/kernel/7.2.11/300.rv64.fc45/src/kernel-7.2.11-300.rv64.fc45.src.rpm`，上传到 `/opt/kernel-p2p/`，SHA256 与本地一致：
     `6138F49570BD457B70381B96315B076E28741FCAD2FF710A7A34F9434353BB52`。
2. 解包 SRPM 并安装 spec 构建依赖（服务器脚本 `/opt/kernel-p2p/stage1_extract_builddep.sh`）：
   ```bash
   cd /opt/kernel-p2p/src
   rpm2cpio /opt/kernel-p2p/kernel-7.2.11-300.rv64.fc45.src.rpm | cpio -idmv
   dnf builddep -y --spec \
     --with baseonly --without debuginfo --without doc --without kmap \
     kernel.spec
   ```
   `dnf builddep` 安装 16 个包（含 `clang-libs`/`llvm-libs`、`rust-src`/`clippy`/`rustfmt`/`bindgen-cli`、`glibc-static`、`kernel-rpm-macros`、`libomp`/`compiler-rt` 等）；下载约 92 MiB，实测约 50–100 KiB/s，耗时约 12 分钟。
   注意：stage1 脚本会 `rm -rf /opt/kernel-p2p/src` 后重新解包；源码修改完成后不要再次运行 stage1。
3. 补丁与配置输入：
   - 将 `7001` 复制为 `/opt/kernel-p2p/src/linux-kernel-test.patch`（spec 第 1221 行 `Patch999999`，`%prep` 自动应用）。
   - `/opt/kernel-p2p/src/kernel-local` 写入：
     ```text
     CONFIG_MEMORY_HOTPLUG=y
     CONFIG_MEMORY_HOTREMOVE=y
     ```
     SRPM 内其他架构的 Fedora 配置均已同时开启这两个选项，仅 RISC-V 为关闭；因此 arch-neutral 的 `kernel-local` 不会改变其他架构的有效配置。
   - Fedora `%prep` 运行 `./process_configs.sh -w -n -c 7.2.11`，会检查全部 20 个架构/变体配置。启用 `MEMORY_HOTPLUG` 后，RISC-V 上新出现可选符号 `CONFIG_ACPI_HOTPLUG_MEMORY`（`drivers/acpi/Kconfig`，`depends on MEMORY_HOTPLUG`，默认 `n`；它是 ACPI 内存设备热插拔驱动，不是 `ZONE_DEVICE`/`HSA_AMD_P2P` 所需）。严格 `-n -c` 校验要求显式设置该符号，因此在 4 个 RISC-V 源配置（`kernel-riscv64-fedora.config`、`kernel-riscv64-debug-fedora.config`、`kernel-riscv64-rt-fedora.config`、`kernel-riscv64-rt-debug-fedora.config`）中追加：
     ```text
     # CONFIG_ACPI_HOTPLUG_MEMORY is not set
     ```
     注意：必须使用上述规范未设置行；写成 `CONFIG_ACPI_HOTPLUG_MEMORY=n` 会被 `checkoptions` 判为与生成结果字面不一致。也不要放进 `kernel-local`，否则会在 aarch64/x86_64 上覆盖已有的 `=y`；ppc64le/s390x 无此 ACPI 符号。
4. 执行 `rpmbuild -bp` 预处理校验（脚本 `/opt/kernel-p2p/stage2_prep.sh`）：
   ```bash
   TOP=/opt/kernel-p2p/work/rpmbuild
   export RPM_BUILD_NCPUS=32
   export TMPDIR=/opt/kernel-p2p/work/tmp TMP=/opt/kernel-p2p/work/tmp TEMP=/opt/kernel-p2p/work/tmp
   rpmbuild -bp \
     --define "_topdir $TOP" \
     --define "_sourcedir /opt/kernel-p2p/src" \
     --define "_specdir /opt/kernel-p2p/src" \
     --define "_builddir $TOP/BUILD" \
     --define "_buildrootdir $TOP/BUILDROOT" \
     --define "_rpmdir /opt/kernel-p2p/rpms" \
     --define "_srcrpmdir $TOP/SRPMS" \
     --define "_tmppath /opt/kernel-p2p/work/tmp" \
     --define "_smp_mflags -j32" \
     --define "_smp_ncpus_max 32" \
     --with baseonly --without debuginfo --without doc --without kmap \
     kernel.spec
   ```
   `%prep` 成功后生成的 `configs/kernel-7.2.11-riscv64.config` 已核对包含：
   ```text
   CONFIG_MEMORY_HOTPLUG=y
   CONFIG_MEMORY_HOTREMOVE=y
   CONFIG_ZONE_DEVICE=y
   CONFIG_PCI_P2PDMA=y
   CONFIG_DEVICE_PRIVATE=y
   CONFIG_HSA_AMD=y
   CONFIG_HSA_AMD_P2P=y
   CONFIG_HSA_AMD_SVM=y
   # CONFIG_ACPI_HOTPLUG_MEMORY is not set
   ```
5. 使用同一套 `rpmbuild` 宏参数执行 `rpmbuild -bb --with baseonly --without debuginfo --without doc --without kmap kernel.spec` 编译 RPM；实际脚本 `/opt/kernel-p2p/stage3_build.sh` 默认 `RPM_BUILD_NCPUS=64`，并使用 `_smp_mflags -j64` / `_smp_ncpus_max 64`。构建前须将 `kernel.spec` 的 `%define buildid .rv64` 改为 `%define buildid .p2p1`，生成独立版本 `7.2.11-300.p2p1.fc45.riscv64`，避免覆盖 stock 内核 NVR；`rpmbuild -bb` 每次都会重新执行 `%prep` 并重建源码树，已编译的 `.o` 不会复用。不要使用 Ubuntu 的 `scripts/build.sh`。窗口模块为 `.ko.xz`，不是 Ubuntu 的 `.ko.zst`；需保留 stock 内核用于回滚。
6. 安装新内核 RPM 并重启；严禁 `modprobe -r amdgpu`。启动前确认 GRUB 仍保留旧内核入口。
7. 启动后验收（按用户要求仅验证已初始化的 3 张 R9700，不处理第 4 张 BAR0 问题）：
   - `/boot/config-$(uname -r)` 中包含 `CONFIG_HSA_AMD_P2P=y`、`CONFIG_MEMORY_HOTPLUG=y`、`CONFIG_MEMORY_HOTREMOVE=y`；
   - `dmesg` 出现 `kfd: indirect link creation failed (-12), continue with direct p2p`（括号内错误码以实际日志为准）；
   - `/sys/class/kfd/kfd/topology/nodes/*/properties` 中 3 张卡之间 `p2p_links_count > 0`（同 Switch 3 卡预期每卡 2 条直接 P2P link）；
   - 容器内 HIP/torch `can_device_access_peer` 为真，并运行跨卡带宽测试。
8. 回滚：通过 GRUB 选择旧内核启动，保留原 stock 内核与模块；不要在运行中卸载 `amdgpu`。

### 9.4 当前阻塞与预期

- 当前 4 张 R9700 只有 3 张完成初始化：第 4 张 `000f:0f:00.0` 已被 PCIe 枚举且链路为 `32GT/s x16`，但 `000f:02:04.0`/`000f:0d:00.0`/`000f:0e:00.0` 的 64-bit prefetchable window `0x810000000` 以及 `000f:0f:00.0` 的 BAR0 `0x800000000` 无法分配（`can't assign; no space`），`amdgpu` 报 `Problem resizing BAR0 (-22)`，随后 `gmc_v12_0` 初始化失败（`failed -19`）并放弃该卡。这是 PCIe BAR/MMIO 预取窗口资源分配问题；当前日志不支持“电源不足”，且 BMC SEL 无本次启动的掉电/PSU 告警，PSU 功耗传感器为 disabled。该问题与 KFD P2P 补丁无关，需单独排查 BIOS/固件、Above 4G/Resizable BAR、PCIe window 与 `pci=realloc`；用户已明确本次只在这 3 张已初始化 GPU 之间验证 P2P。
- 当前 Secure Boot 未启用；若后续开启 Secure Boot，需要额外处理 kernel/module 签名。
- `rvocs-kernel` 尚未提供 Fedora 验证记录，本移植属于实验性路径，不代表上游已支持。

### 9.5 实际操作记录与排障（2026-12-24）

- 远程目录布局：`/opt/kernel-p2p/src`（解包源码与 spec）、`/opt/kernel-p2p/logs`（日志/PID）、`/opt/kernel-p2p/work/rpmbuild`（`rpmbuild` topdir）、`/opt/kernel-p2p/rpms`（RPM 输出）。
- 长任务使用 `setsid -f`/`nohup` + PID 文件；复杂远程命令先本地写脚本、`bash -n` 与 CR 检查、再 `pscp` 上传并用 `plink ... 'bash /opt/kernel-p2p/<script>.sh'` 执行，避免 PowerShell 对 `plink` 参数中双引号和管道的破坏。
- stage1：`/opt/kernel-p2p/logs/stage1.log` 显示 `SRPM_EXTRACTED`、`dnf builddep` 最终 `Complete!`；`dnf` 曾长时间停在 14/16（`clang-libs`/`llvm-libs`），通过 `/proc/<pid>/io` 持续增长确认下载未停滞。
- 第一次 `%prep` 失败：
  ```text
  Found unset config items in riscv riscv64, please set them to an appropriate value
  CONFIG_ACPI_HOTPLUG_MEMORY=n
  ```
  原因：启用 `MEMORY_HOTPLUG` 后新暴露可选 ACPI 符号，Fedora `-n` 校验要求显式声明。
- 第二次 `%prep` 失败（写成 `CONFIG_ACPI_HOTPLUG_MEMORY=n` 后）：
  ```text
  Error: Mismatches found in configuration files for riscv riscv64
  Found # CONFIG_ACPI_HOTPLUG_MEMORY is not set, after generation, had CONFIG_ACPI_HOTPLUG_MEMORY n in Source tree
  ```
  修正为规范未设置行 `# CONFIG_ACPI_HOTPLUG_MEMORY is not set`。
- 第三次 `%prep`：日志 `/opt/kernel-p2p/logs/stage2_prep3.log` 中 `rpmbuild -bp` 的 `%prep` 内部以 `+ exit 0` 结束并打印 `== prep complete ==`；随后脚本用于打印最终配置/补丁标记的 `find -maxdepth 2` 过浅，`BUILDROOT_DIR=` 为空，导致 `ls: cannot access '/configs/kernel-7.2.11-riscv64.config'` 而中止；这属于汇总命令问题，不影响 `%prep` 成功。最终配置与补丁生效改由 §9.7 中安装后的 `config`、`dmesg` 和 `amdgpu.ko.xz` 字符串证据确认。
- 第 4 次（最终）构建准备：为避免与 stock 内核 `7.2.11-300.rv64.fc45.riscv64` 冲突，将 `/opt/kernel-p2p/src/kernel.spec` 的 `%define buildid .rv64` 改为 `%define buildid .p2p1`，目标版本为 `7.2.11-300.p2p1.fc45.riscv64`；已核对 spec 第 195 行。
- 最终构建命令：`setsid -f bash /opt/kernel-p2p/stage3_build.sh >/dev/null 2>&1 </dev/null`，脚本默认 64 并发（`RPM_BUILD_NCPUS=64`），日志 `/opt/kernel-p2p/logs/stage3_build.log`，PID 文件 `/opt/kernel-p2p/logs/stage3_build.pid`。2026-12-24 21:50:40 启动，PID 165516（rpmbuild 165523）；通过 `%prep`/config/olddefconfig 后进入 `%build`（日志第 1260 行 `Executing(%build)`），编译 `vmlinuz.efi`，21:53 左右观测到约 30 个 `cc1`、4 个 `ld`，内存约 8 GiB/503 GiB，无 OOM。
- 2026-12-24 21:55 应用户要求暂停构建：执行 `/opt/kernel-p2p/stop_stage3.py`（已改为多轮扫描并清理 `stage3_build.sh`/`rpmbuild`/`rpm-tmp`/`make`/`cc1`/`rustc` 及构建树 cwd 进程），最终状态 `round=1 targets=0 clean=1`；`status_stage3.sh` 显示 `STAGE3_DONE`、`--- top build processes ---` 为空；已确认无 `rpmbuild`/`make`/`cc1` 残留，内存恢复约 4 GiB。未生成 RPM，`/opt/kernel-p2p/rpms` 为空。
- 暂停后服务器曾短暂离线并重启：重新连接后 `uptime` 为 0 min，`last` 显示上一引导为 `Dec 24 20:44–21:55`，根盘设备名由 `nvme0n1p3` 重枚举为 `nvme1n1p3`。重启后系统时钟回退为 `2026-09-29T08:00`（RTC 为 `2025-01-01`；`chrony` 未安装、`systemd-timesyncd` 不可用、NTP inactive）；已于 2026-12-25 09:13 CST 用 `date -u -s ...; hwclock --systohc` 将系统时间和 RTC 校准到当前时间（`timedatectl` 仍显示 `System clock synchronized: no`）。重启后已复核 `kernel.spec` 仍为 `%define buildid .p2p1`、构建日志保留、无构建进程、未生成 RPM；恢复构建前务必再次核对 `date -Is`，避免源码时间戳晚于系统时钟导致 make clock skew / RPM 时间戳异常。
- 暂停后保留 `/opt/kernel-p2p/src` 的配置/补丁/spec 修改和 `/opt/kernel-p2p/work/rpmbuild/BUILD/kernel-7.2.11-build/kernel-7.2.11/linux-7.2.11-300.p2p1.fc45.riscv64` 中的部分编译产物；但下次 `rpmbuild -bb` 会重新执行 `%prep` 并重建源码树，部分 `.o` 不会增量复用。
- 恢复步骤（明日用户确认后）：
  ```bash
  # 0) 核对系统时间（服务器无 NTP，重启后若偏差需手动校准）
  date -Is
  # 1) 确认 buildid 仍为 .p2p1
  grep -n '^%define buildid' /opt/kernel-p2p/src/kernel.spec
  # 2) 重新启动 64 并发构建
  setsid -f bash /opt/kernel-p2p/stage3_build.sh >/dev/null 2>&1 </dev/null
  # 3) 查看状态/日志
  bash /opt/kernel-p2p/status_stage3.sh
  ```
- 待办：RPM 生成后按 §9.3 第 6–8 步安装、确认 GRUB 保留 stock 内核入口、重启，并仅在 3 张已初始化 R9700 上完成 §9.3 第 7 步验收；不要触碰第 4 张 BAR0 异常 GPU，也不要 `modprobe -r amdgpu`。

### 9.6 Fedora `.p2p1` 构建、启动与三卡 P2P 验证结果（2026-12-25）

> §9.5 中“暂停构建、尚未生成 RPM”为 2026-12-24 的历史状态；2026-12-25 已恢复构建完成、安装并启动。

- **构建/安装**：已生成并安装 RPM `kernel-7.2.11-300.p2p1.fc45.riscv64`（含 `kernel-core`、`kernel-modules`、`kernel-modules-core` 等）；`/boot/vmlinuz-7.2.11-300.p2p1.fc45.riscv64`、`/boot/initramfs-7.2.11-300.p2p1.fc45.riscv64.img`、`/boot/config-7.2.11-300.p2p1.fc45.riscv64` 和 `/lib/modules/7.2.11-300.p2p1.fc45.riscv64/kernel/drivers/gpu/drm/amd/amdgpu/amdgpu.ko.xz` 均存在；`modinfo` 显示 vermagic 为 `7.2.11-300.p2p1.fc45.riscv64 SMP preempt mod_unload riscv`。
- **启动配置**：当前 BLS entry 已恢复完整 options（`console=ttyS0,115200 console=tty0 earlycon=sbi amdgpu.runpm=0 pcie_aspm=off cma=1024M`）；`grubenv` 的 `saved_entry` 指向 `.p2p1`；stock `7.2.11-300.rv64.fc45.riscv64` 入口和包仍保留。启动排障中曾发现新 BLS entry 缺少串口/GPU 参数，已用 `/mnt/fedora-root/root/bls-backup-20261225` 备份并修复；未从串口/BMC 日志确认 kernel panic stack，因此不把该启动异常记录为已证实的 panic 根因。
- **内核配置**：`/boot/config-...` 包含 `CONFIG_MEMORY_HOTPLUG=y`、`CONFIG_MEMORY_HOTREMOVE=y`、`CONFIG_ZONE_DEVICE=y`、`CONFIG_PCI_P2PDMA=y`、`CONFIG_HSA_AMD=y`、`CONFIG_HSA_AMD_P2P=y`。
- **补丁生效**：`dmesg` 出现 3 次 `amdgpu: kfd: indirect link creation failed (-12), continue with direct p2p`，与 `7001` 补丁的 fallback 路径一致。

#### 三卡拓扑与 KFD 状态

| HIP 序号 | PCI 地址 | KFD node | p2p_links_count |
| --- | --- | --- | --- |
| GPU0 | `000f:06:00.0` | `2` | `2` |
| GPU1 | `000f:09:00.0` | `3` | `2` |
| GPU2 | `000f:0c:00.0` | `4` | `2` |

- 三卡均为 `Navi 48 / Radeon AI PRO R9700 [1002:7551]`，均位于同一 `PEX890xx` switch 下；链路均为 `32GT/s x16`，BAR0 当前 32GB、BAR2 256MB，端点 `ACSCtl` 全为 disabled。
- KFD `p2p_links` 均存在，`type=2`、`weight=40`、`max_bandwidth=64000`：

| from → to | flags | recommended_sdma_engine_id_mask |
| --- | --- | --- |
| `2 -> 3` | `3` | `0` |
| `2 -> 4` | `3` | `0` |
| `3 -> 2` | `15` | `3` |
| `3 -> 4` | `3` | `0` |
| `4 -> 2` | `15` | `3` |
| `4 -> 3` | `15` | `3` |

- HIP `hipDeviceCanAccessPeer` 所有 6 个方向为 `YES`，`hipDeviceEnablePeerAccess` 所有 6 个方向为 `OK`。
- 每卡 H2D 回读与 GPU 内部 D2D 自拷贝全部 `OK`，排除了单卡显存/测试缓冲区问题。

#### HIP `hipMemcpyPeer` 数据校验矩阵

测试使用 64 MiB 缓冲区、10 次迭代，目标缓冲区先填 `0xAA`，拷贝后逐字节校验；`/tmp/hip_p2p_bw_modes2` 与 16 MiB 的 `/tmp/hip_p2p_self` 结果一致。

| 传输方向 | `current device = 源 GPU` | `current device = 目的 GPU` |
| --- | --- | --- |
| GPU0 -> GPU1 | **OK，16.86 GB/s** | **BAD，目标全 0** |
| GPU0 -> GPU2 | **OK，48.84 GB/s** | **BAD，目标全 0** |
| GPU1 -> GPU0 | **BAD，目标仍为 0xAA** | **OK，45.68 GB/s** |
| GPU2 -> GPU0 | **BAD，目标仍为 0xAA** | **OK，46.27 GB/s** |
| GPU1 -> GPU2 | **OK，49.87 GB/s** | **OK，47.00 GB/s** |
| GPU2 -> GPU1 | **OK，51.59 GB/s** | **OK，47.43 GB/s** |

#### 结论与后续

- **部分通过，不是三卡完整双向可用**：GPU1 ↔ GPU2 在两种 current device 下均数据正确、约 47–52 GB/s；涉及 GPU0 的拷贝只有在 current device 为 GPU0 时成功。
- 当 current device 为 GPU1/GPU2 时，`hipMemcpyPeer` 会返回成功但数据错误/未写入；因此不能只检查 API 返回码，必须做数据校验。
- KFD link flags 呈现方向性差异（GPU0 出发 `flags=3`，GPU1/GPU2 指向 GPU0 为 `flags=15`），但当前还不能确认根因是 KFD flags、HIP runtime 还是 SDMA/主板 PCIe 行为；下一步需用 `hipMemcpyPeerAsync` + 显式 stream、KFD 映射和 SDMA 选择继续排查。
- 第 4 张 GPU `000f:0f:00.0` 已枚举但未初始化：其 `000f:02:04.0`/`0d`/`0e` 桥窗口和 GPU BAR0 `0x800000000`/BAR2 `0x10000000` 均因 `can't assign; no space` 失败，随后 `Problem resizing BAR0 (-22)`、`gmc_v12_0` 初始化失败。该问题与 P2P 补丁无关，详见 §9.4。
- **后续只读复核（journal boot 0，RTC 显示 2026-09-29）**：主机 `192.168.0.236` 当前仅枚举到 1 张 R9700 `000f:03:00.0`，KFD 为 node 2（`gfx1201`、`simd_count 128`），`p2p_links_count=0`；当前 boot 无法重新执行三卡矩阵。`journalctl -b -1` 仍保留 2026-12-25 的三卡初始化记录（`000f:06:00.0`/`09`/`0c`）及第 4 卡 `000f:0f:00.0` 的 BAR0 失败，因此上面的三卡 P2P 结果明确属于 2026-12-25 的 boot -1，不代表当前 boot 状态。

### 9.7 Fedora P2P 内核 patch 清单与完整构建记录（2026-12-25 补记）

> 本节依据 `/opt/kernel-p2p/` 下的 `kernel.spec`、`stage1_extract_builddep.sh`、`stage2_prep.sh`、`stage3_build.sh`、`set_buildid.py`、`install_p2p1.sh`、`fix_grub_default.sh` 及 `logs/` 中实际日志核对。§9.5 是 2026-12-24 的暂停记录；最终构建于 2026-12-25 完成。

#### 9.7.1 实际使用的 patch（按 `%prep` 应用顺序）

| 顺序 | spec 声明 | 实际文件 | 来源/性质 | `%prep` 应用命令 |
| --- | --- | --- | --- | --- |
| 1 | `Patch1: patch-%{patchversion}-redhat.patch` | `/opt/kernel-p2p/src/patch-7.2-redhat.patch` | Fedora 7.2 SRPM 自带的 `redhat` 基础补丁；不是本项目新增的 P2P 补丁 | `ApplyOptionalPatch patch-7.2-redhat.patch` |
| 2 | `Patch999999: linux-kernel-test.patch` | `/opt/kernel-p2p/src/linux-kernel-test.patch` | 由 `stage2_prep.sh` 用 `7001...patch` 覆盖（`install -m 644`，`cmp` 返回 `0`）；唯一自定义 P2P 功能补丁 | `ApplyOptionalPatch linux-kernel-test.patch` |

- 随文档归档：`docs/kernel-p2p-patches/`（压缩包 `docs/kernel-p2p-patches.tar.gz`）包含上述三个补丁文件、`README.md` 和 `MANIFEST.sha256`；`linux-kernel-test.patch` 与 `7001...patch` 字节一致，可用 `sha256sum -c MANIFEST.sha256` 校验。
- `kernel.spec` 默认 `nopatches=0`；`Patch1` 位于 `%if !%{nopatches}` 内，`Patch999999` 是 spec 注释为 `empty final patch to facilitate testing of kernel patches` 的测试用 hook，本次在 `%prep` 前被覆盖为 `7001`。
- **没有发现其他自定义 patch**：`kernel.spec` 的 patch 声明区只见上述两项，`stage2_prep2.log`、`stage2_prep3.log` 与 `stage3_build.log` 也只出现这两次 `ApplyOptionalPatch`。
- `7001` 补丁完整改动（`/opt/kernel-p2p/7001-drm-amdkfd-dont-abort-topology-on-indirect-link.patch`）：

```diff
 drivers/gpu/drm/amd/amdkfd/kfd_topology.c | 6 ++++--
@@ -1576,8 +1576,10 @@ static int kfd_topology_add_device(struct kfd_dev *gpu)
 	/* create in-direct links */
 	ret = kfd_create_indirect_link_prop(new_dev, k);
-	if (ret < 0)
-		goto out;
+	if (ret < 0) {
+		pr_warn("kfd: indirect link creation failed (%d), continue with direct p2p\n", ret);
+		ret = 0;
+	}
```

- 补丁原因：非 x86 平台 `kfd_crat.c` 不产生 CPU↔CPU 的 IO-Link CRAT 条目，`kfd_create_indirect_link_prop()` 返回 `-ENOMEM`；原始代码 `goto out` 会跳过后面的 direct P2P 建链，使 `p2p_links_count` 保持 0。补丁将 indirect link 失败降级为 warning，并继续创建 direct P2P link。
- 注意：patch 头部自带的 “Verified on riscv64, 5x R9700 (gfx1201) ...” 是补丁原说明，**不是**本机当前验证结果；本机实际为 4 张物理 R9700、3 张完成初始化，实测见 §9.6。
- 非 patch 的构建输入：
  - `kernel.spec`：由 `set_buildid.py` 将 `%define buildid .rv64` 改为 `%define buildid .p2p1`，生成 `7.2.11-300.p2p1.fc45.riscv64`。
  - `/opt/kernel-p2p/src/kernel-local`：`CONFIG_MEMORY_HOTPLUG=y`、`CONFIG_MEMORY_HOTREMOVE=y`。
  - 4 个 RISC-V 源配置（`kernel-riscv64-fedora.config`、`kernel-riscv64-debug-fedora.config`、`kernel-riscv64-rt-fedora.config`、`kernel-riscv64-rt-debug-fedora.config`）：删除旧定义并追加规范未设置行 `# CONFIG_ACPI_HOTPLUG_MEMORY is not set`，以满足 Fedora `process_configs.sh -n` 的严格校验；未放入 arch-neutral 的 `kernel-local`，避免影响其他架构。

#### 9.7.2 构建过程（实际命令与日志）

1. **SRPM 与 stage1**：
   - 源包：`/opt/kernel-p2p/kernel-7.2.11-300.rv64.fc45.src.rpm`；来源 `https://koji.hox.org.cn/kojifiles/packages/kernel/7.2.11/300.rv64.fc45/src/kernel-7.2.11-300.rv64.fc45.src.rpm`，SHA256 `6138F49570BD457B70381B96315B076E28741FCAD2FF710A7A34F9434353BB52`。
   - `stage1_extract_builddep.sh` 执行 `rpm2cpio ... | cpio -idmv` 解包到 `/opt/kernel-p2p/src`，然后执行：
     ```bash
     dnf builddep -y --spec \
       --with baseonly --without debuginfo --without doc --without kmap \
       kernel.spec
     ```
   - `stage1.log` 记录 `SRPM_EXTRACTED` 和 `Complete!`；安装 16 个依赖包（约 92 MiB），实测耗时约 12 分钟。注意 stage1 会清空并重新解包 `/opt/kernel-p2p/src`，源码修改完成后不要再次运行。
2. **stage2 `%prep` 校验**：
   - `stage2_prep.sh` 的关键动作：`install -m 644 "$PATCH" "$SRC/linux-kernel-test.patch"`；写入 `kernel-local`；修改 4 个 RISC-V 配置；执行 `rpmbuild -bp`（`_smp_mflags -j32` / `_smp_ncpus_max 32`，`--with baseonly --without debuginfo --without doc --without kmap`）。
   - `stage2_prep3.log` 关键证据：
     ```text
     kernel.spec:2190: Start of patch applications
     + ApplyOptionalPatch patch-7.2-redhat.patch
     + ApplyOptionalPatch linux-kernel-test.patch
     Patch999999: linux-kernel-test.patch
     kernel.spec:2198: End of patch applications
     + exit 0
     == prep complete ==
     ```
   - 后续 `BUILDROOT_DIR=` 为空是脚本汇总用的 `find -maxdepth 2` 过浅；它导致 `ls /configs/kernel-7.2.11-riscv64.config` 报错并中止脚本汇总，但不改变 `%prep` 内部已 `exit 0`；最终配置和补丁生效由安装后的运行时证据确认（见下）。
   - 历史失败与修正见 §9.5（`CONFIG_ACPI_HOTPLUG_MEMORY` 先被 `process_configs.sh` 报未设置，随后因写成 `=n` 被报字面不匹配，最终改为 `# CONFIG_ACPI_HOTPLUG_MEMORY is not set`）。
3. **stage3 编译 RPM**：
   - 启动命令：`setsid -f bash /opt/kernel-p2p/stage3_build.sh >/dev/null 2>&1 </dev/null`；日志 `/opt/kernel-p2p/logs/stage3_build.log`，PID 文件 `/opt/kernel-p2p/logs/stage3_build.pid`。
   - 日志首行：`== stage3 kernel build start 2026-12-25T09:13:47+08:00 ==`；`RPM_BUILD_NCPUS=64`；启动时 `Mem: total 503 used 3 free 501`、`Swap: 407G`、`/` 可用 `1.3T`；实际使用 `_smp_mflags -j64` / `_smp_ncpus_max 64`。
   - 命令本质：
     ```bash
     rpmbuild -bb \
       --define "_topdir /opt/kernel-p2p/work/rpmbuild" \
       --define "_sourcedir /opt/kernel-p2p/src" \
       --define "_specdir /opt/kernel-p2p/src" \
       --define "_builddir /opt/kernel-p2p/work/rpmbuild/BUILD" \
       --define "_buildrootdir /opt/kernel-p2p/work/rpmbuild/BUILDROOT" \
       --define "_rpmdir /opt/kernel-p2p/rpms" \
       --define "_srcrpmdir /opt/kernel-p2p/work/rpmbuild/SRPMS" \
       --define "_tmppath /opt/kernel-p2p/work/tmp" \
       --define "_smp_mflags -j64" \
       --define "_smp_ncpus_max 64" \
       --with baseonly --without debuginfo --without doc --without kmap \
       kernel.spec
     ```
   - 日志确认 `kernel.spec` 第 195 行为 `%define buildid .p2p1`；结束时间 `2026-12-25T10:19:13+08:00`，耗时约 1 小时 05 分 26 秒；最后 `Executing(rmbuild)` 删除 `BUILD/kernel-7.2.11-build`，所以构建树不保留，补丁生效改由 module 字符串与 `dmesg` 验证。
   - 产出 9 个 RPM 到 `/opt/kernel-p2p/rpms/riscv64/`：`kernel`、`kernel-core`、`kernel-modules`、`kernel-modules-core`、`kernel-modules-extra`、`kernel-modules-internal`、`kernel-devel`、`kernel-devel-matched`、`kernel-modules-extra-matched`（版本均为 `7.2.11-300.p2p1.fc45.riscv64`）。
4. **安装 RPM 与引导配置**：
   - `/opt/kernel-p2p/install_p2p1.sh` 使用 `dnf install -y --nogpgcheck --disablerepo='*'` 安装 `kernel`、`kernel-core`、`kernel-modules`、`kernel-modules-core` 4 个本地 RPM；安装日志开始于 `2026-12-25T10:25:34+08:00`，完成于 `2026-12-25T10:29:41+08:00`。
   - 安装后 stock 与 `p2p1` 包并存；`p2p1` 生成 `/boot/vmlinuz-7.2.11-300.p2p1.fc45.riscv64`、`/boot/initramfs-7.2.11-300.p2p1.fc45.riscv64.img`、`/boot/config-7.2.11-300.p2p1.fc45.riscv64`，默认内核指向 `p2p1`，GRUB 仍有 stock 入口。
   - `/opt/kernel-p2p/fix_grub_default.sh` 将 `/etc/default/grub` 的 `GRUB_DEFAULT` 设为 `saved`，运行 `grub2-mkconfig -o /boot/grub2/grub.cfg`，执行 `grubby --set-default=/boot/vmlinuz-7.2.11-300.p2p1.fc45.riscv64`；备份位于 `/opt/kernel-p2p/logs/grub.default.bak.*`、`grub.cfg.bak.*` 和 `/mnt/fedora-root/root/bls-backup-20261225`。
   - 修复新 BLS entry 缺失的启动参数后，最终 `/proc/cmdline` 为 `BOOT_IMAGE=/vmlinuz-7.2.11-300.p2p1.fc45.riscv64 ... console=ttyS0,115200 console=tty0 earlycon=sbi amdgpu.runpm=0 pcie_aspm=off cma=1024M`；`grubenv` 的 `saved_entry` 指向 `.p2p1`，通过 `grub2-reboot`/`next_entry` 切换并成功启动。
5. **启动后验收证据**：
   - `uname -a`：`Linux fedora 7.2.11-300.p2p1.fc45.riscv64 #1 SMP PREEMPT_DYNAMIC Fri Dec 25 09:19:27 CST 2026 riscv64 GNU/Linux`。
   - `modinfo amdgpu`：路径 `/lib/modules/7.2.11-300.p2p1.fc45.riscv64/kernel/drivers/gpu/drm/amd/amdgpu/amdgpu.ko.xz`，`vermagic: 7.2.11-300.p2p1.fc45.riscv64 SMP preempt mod_unload riscv`。
   - `amdgpu.ko.xz` 中字符串存在 `amdgpu: kfd: indirect link creation failed (%d), continue with direct p2p`，且 `dmesg` 出现 3 次 `amdgpu: kfd: indirect link creation failed (-12), continue with direct p2p`（对应 3 张完成初始化的 GPU；第 4 张在 BAR 分配阶段即失败，未进入 KFD）。
   - `/boot/config-7.2.11-300.p2p1.fc45.riscv64` 对比 stock `rv64`：`CONFIG_MEMORY_HOTPLUG=y`（stock 为 `# CONFIG_MEMORY_HOTPLUG is not set`）、`CONFIG_MEMORY_HOTREMOVE=y`、`CONFIG_ZONE_DEVICE=y`、`CONFIG_PCI_P2PDMA=y`、`CONFIG_DEVICE_PRIVATE=y`、`CONFIG_HSA_AMD=y`、`CONFIG_HSA_AMD_P2P=y`、`CONFIG_HSA_AMD_SVM=y`；`# CONFIG_ACPI_HOTPLUG_MEMORY is not set`。
   - 三卡 P2P 结果、KFD flags 矩阵、HIP 数据校验与第 4 卡 BAR 诊断见 §9.6 和 §9.4。

#### 9.7.3 复现要点

- 复现时只需确认两件事：`Patch1`（Fedora 官方 `patch-7.2-redhat.patch`）存在，以及 `Patch999999` 对应的 `linux-kernel-test.patch` 与 `7001` 内容一致；`stage2_prep.sh` 会在构建前覆盖该文件。
- `kernel.spec` 必须保留 `.p2p1` buildid 或使用其他不会覆盖 stock NVR 的后缀；不要运行 stage1 重新解包已修改的源码树。
- 构建结束后 RPM 在 `/opt/kernel-p2p/rpms/riscv64/`；安装必须保留 stock 内核入口；严禁 `modprobe -r amdgpu`。
- 第 4 张 GPU 的 BAR0/64-bit prefetchable window 问题与本补丁无关，详见 §9.4。

## 10. 2026-12-28：192.168.0.102 四卡 R9700 P2P 验证

> 状态：**PASS**。4 张 R9700 全部完成初始化，KFD 全 mesh `p2p_links_count=3`，HIP peer access 全部通过，12 个有向对的 SDMA / kernel pull / kernel push 逐字节正确性全部 PASS；稳态 SDMA payload 平均 **50.71 GB/s**（47.86–52.71），kernel push 平均 **52.77 GB/s**，并发双向每方向 52.21 GB/s payload（聚合 104.42 GB/s payload）。
> 范围：只验证 AMD R9700（gfx1201），不涉及 TensorTorrent GPU。

### 10.1 测试目的

1. 验证补齐 `pci=realloc,hpmmioprefsize=48G,hpbussize=8,pcie_scan_all` 后，之前仅有 3 卡可用/第 4 张 GPU 无法分配 BAR 的 4×R9700 服务器能否让 4 张 GPU 全部完成初始化并进入 KFD。
2. 验证 4 张 R9700 之间 KFD direct P2P link、HIP peer access 能力与数据正确性（覆盖全部 12 个有向对）。
3. 测量 SDMA、kernel pull/push 单向带宽和并发双向带宽，判断是否达到 50 GB/s 量级目标；明确区分 payload 与 R+W（R+W 约为 payload 的 2 倍）。

### 10.2 测试配置

| 项 | 值 |
| --- | --- |
| 主机 | `192.168.0.102`（`root/riscv`），Fedora Linux 45 Prerelease，riscv64 |
| CPU/内存 | 80 vCPU / 503 GiB RAM |
| 内核 | `7.2.11-300.p2p1.fc45.riscv64`（`#1 SMP PREEMPT_DYNAMIC Fri Dec 25 09:19:27 CST 2026`） |
| 模块 | `/lib/modules/7.2.11-300.p2p1.fc45.riscv64/kernel/drivers/gpu/drm/amd/amdgpu/amdgpu.ko.xz`，`vermagic` 匹配；`amdgpu` 被 4 个 GPU 实例引用 |
| GPU | 4× AMD Radeon AI PRO R9700（Navi 48，`gfx1201`，每卡可用显存 31.86 GiB；BAR0 32 GiB / BAR2 256 MiB，PCIe 32 GT/s x16） |
| ROCm/HIP | `/opt/rvocs-work/image-ctx/dist`；HIP `7.15.26333-0000000`；AMD clang `23.0.0git`，target `riscv64-unknown-linux-gnu` |
| 测试脚本 | 本地 `run_102_p2p_4gpu_matrix.sh`（内嵌 `p2p4_matrix.cpp`）、`run_102_p2p_3gpu.sh`、`probe_102_reboot_p2p.sh`、`probe_102_p2p_links_detail.sh` |
| 远端产物 | `/tmp/p2p4_matrix.cpp`、`/tmp/p2p4_matrix`、`/tmp/hip_p2p_3gpu.cpp`、`/tmp/hip_p2p_3gpu` |

### 10.3 系统 GRUB / BLS 启动参数

- 默认内核：`grubby --default-kernel` → `/boot/vmlinuz-7.2.11-300.p2p1.fc45.riscv64`；`grubby --default-index` → `2`。
- BLS 条目：`/boot/loader/entries/6117e5b9170840008cdd85b69875dbb6-7.2.11-300.p2p1.fc45.riscv64.conf`；stock `7.2.11-300.rv64.fc45.riscv64` 条目保留。
- 本次启动实际 `/proc/cmdline`：

```text
BOOT_IMAGE=/vmlinuz-7.2.11-300.p2p1.fc45.riscv64 root=UUID=fd84f167-328f-4358-8633-15d510832c6b rootwait splash plymouth.ignore-serial-consoles console=ttyS0,115200 console=tty0 earlycon=sbi pci=realloc,noio,hpmmioprefsize=48G,hpbussize=8,pcie_scan_all iommu=pt amdgpu.runpm=0 pcie_aspm=off cma=1024M
```

- 2026-12-28 13:51 已将 PCI 参数持久化到上述 BLS 条目（写入前备份为 `...conf.bak.20261228135131`），当前 `options` 行：

```text
options root=UUID=fd84f167-328f-4358-8633-15d510832c6b rootwait splash plymouth.ignore-serial-consoles console=ttyS0,115200 console=tty0 earlycon=sbi pci=realloc,hpmmioprefsize=48G,hpbussize=8,pcie_scan_all amdgpu.runpm=0 pcie_aspm=off cma=1024M
```

- 参数含义：`pci=realloc` 允许重新分配 BAR；`pci=hpmmioprefsize=48G` 为 64-bit prefetchable MMIO 窗口提供 48 GiB；`pci=hpbussize=8` 设置 hotplug bridge 窗口；`pci=pcie_scan_all` 扫描全部 PCIe 总线。正确拼写是 **`hpmmioprefsize`**，不是 `hpmmiorefsize`；**`noio` 不是有效内核参数**，本次启动日志有 `PCI: Unknown option 'noio'`，内核忽略，已不再写入 BLS。
- 注意差异：本次启动 `/proc/cmdline` 含 `iommu=pt`，但持久化 BLS 只写入了上述 4 个 PCI 参数，未写 `iommu=pt`；当前测试未重启，持久化条目的下次启动效果尚待一次重启验证。

### 10.4 P2P 内核配置

`/boot/config-7.2.11-300.p2p1.fc45.riscv64` 实测：

```text
CONFIG_MEMORY_HOTPLUG=y
CONFIG_MEMORY_HOTREMOVE=y
CONFIG_ZONE_DEVICE=y
CONFIG_PCI_P2PDMA=y
CONFIG_DEVICE_PRIVATE=y
CONFIG_HSA_AMD=y
CONFIG_HSA_AMD_P2P=y
CONFIG_HSA_AMD_SVM=y
# CONFIG_ACPI_HOTPLUG_MEMORY is not set
```

- 关键依赖链：`MEMORY_HOTPLUG → MEMORY_HOTREMOVE → ZONE_DEVICE → PCI_P2PDMA → HSA_AMD_P2P`；Fedora RISC-V 源配置默认关闭 `MEMORY_HOTPLUG`，`olddefconfig` 会连带裁剪 P2P 选项，因此通过 `kernel-local` 开启 `CONFIG_MEMORY_HOTPLUG=y`/`CONFIG_MEMORY_HOTREMOVE=y` 重建内核（详见 §9.1–§9.7）。
- 自定义功能补丁：`7001-drm-amdkfd-dont-abort-topology-on-indirect-link.patch`（`kfd_topology.c`：`kfd_create_indirect_link_prop()` 失败时继续建立 direct P2P link）；`amdgpu.ko.xz` 中包含 `kfd: indirect link creation failed (%d), continue with direct p2p`。
- 本次启动 `dmesg` 对 4 张 GPU 均出现 `amdgpu: kfd: indirect link creation failed (-12), continue with direct p2p`，随后 4 张 GPU 均进入 KFD 并建立 P2P 链接（历史 `.236` 仅出现 3 次且第 4 卡在 BAR 阶段失败，见 §9.4/§9.6）。

### 10.5 P2P GPU 配置

4 张 GPU 均位于 `000f` PCI 域、同一 `000f:02:00.0` Broadcom PEX890xx PCIe Switch 下（`lspci -tv`）：

| HIP GPU | BDF | KFD node | KFD links | PCIe 链路 | BAR0 / BAR2 |
| --- | --- | --- | --- | --- | --- |
| 0 | `000f:0d:00.0` | 2 | 3 | 32 GT/s x16 | 32 GiB / 256 MiB |
| 1 | `000f:15:00.0` | 3 | 3 | 32 GT/s x16 | 32 GiB / 256 MiB |
| 2 | `000f:1d:00.0` | 4 | 3 | 32 GT/s x16 | 32 GiB / 256 MiB |
| 3 | `000f:25:00.0` | 5 | 3 | 32 GT/s x16 | 32 GiB / 256 MiB |

- KFD GPU 节点：`2/3/4/5`（CPU 节点为 0/1），每节点 `simd_count=128`、`gfx_target_version=120001`、`domain=15`、`drm_render_minor=128..131`。
- 每条 P2P link properties 均为 `type=2`、`weight=40`、`max_bandwidth=64000`；`flags=3` 表示该方向支持 P2P；`flags=15` 的方向 `recommended_sdma_engine_id_mask=3`（node3/4/5 → node2 方向）。4 个 GPU 节点均 `p2p_links_count=3`，构成 4×4 full mesh。
- PCIe `ACSCtl` 显示 `SrcValid- TransBlk- ReqRedir- CmpltRedir- UpstreamFwd- EgressCtrl- DirectTrans-`；P2P 实际走 KFD direct link，不依赖 ACS redirect。

### 10.6 P2P 测试命令

本地（Windows/Git Bash 或 WSL）入口：

```bash
cd /mnt/c/Users/lenovo/AppData/Local/Temp/opencode
bash fedora_run.sh < run_102_p2p_4gpu_matrix.sh
```

脚本内远端执行等价于：

```bash
export ROCM_PATH=/opt/rvocs-work/image-ctx/dist
export PATH="$ROCM_PATH/bin:$PATH"
export LD_LIBRARY_PATH="$ROCM_PATH/lib:${LD_LIBRARY_PATH:-}"
hipcc -O2 -std=c++17 --offload-arch=gfx1201 -o /tmp/p2p4_matrix /tmp/p2p4_matrix.cpp
timeout 240 /tmp/p2p4_matrix 10
```

`p2p4_matrix` 测试内容：

1. `hipGetDeviceCount` 与每卡 BDF；
2. 4×4 `hipDeviceCanAccessPeer`（非自身 12 对）与 `hipDeviceEnablePeerAccess`；
3. 512 MiB local copy warmup（每卡 2 次）；
4. 512 MiB × 10：对 12 个有向对分别测 `hipMemcpyPeerAsync`（SDMA）、kernel pull（dst 读 src）、kernel push（src 写 dst），同时输出 R+W 与 payload GB/s；
5. `dev0↔dev1` 双 stream 并发 `hipMemcpyPeerAsync`；
6. 64 MiB 逐字节校验：12 个有向对 × SDMA / kernel pull / kernel push。

只做能力/正确性快测（无矩阵带宽）可使用 `run_102_p2p_3gpu.sh`：

```bash
export ROCM_PATH=/opt/rvocs-work/image-ctx/dist
export LD_LIBRARY_PATH=$ROCM_PATH/lib:${LD_LIBRARY_PATH:-}
g++ -O2 -std=c++17 -D__HIP_PLATFORM_AMD__ -I$ROCM_PATH/include -L$ROCM_PATH/lib -Wl,-rpath,$ROCM_PATH/lib \
  -o /tmp/hip_p2p_3gpu /tmp/hip_p2p_3gpu.cpp -lamdhip64
timeout 180 /tmp/hip_p2p_3gpu
```

探测命令（内核/启动/KFD/PCIe）：

```bash
uname -r; cat /proc/cmdline
grubby --default-kernel; grubby --info=ALL
for d in /sys/class/kfd/kfd/topology/nodes/*; do cat "$d/properties" 2>/dev/null; done
cat /sys/class/kfd/kfd/topology/nodes/2/p2p_links/*/properties
lspci -tv
dmesg | grep -E 'indirect link|amdgpu|kfd' | tail -80
```

### 10.7 P2P 测试结果

#### 能力、enable 与正确性

- `hipGetDeviceCount = 4`；GPU0–3 分别对应 `000f:0d/15/1d/25:00.0`，每卡 `ROCm` 报告 `31.86 GiB` 显存。
- `hipDeviceCanAccessPeer`：4×4 矩阵中除自身外 12 个方向全部为 `1`；`capability: FULL MESH (PASS)`。
- `hipDeviceEnablePeerAccess`：全部 12 个方向成功；`enable peer access: PASS`。
- 64 MiB 正确性：12 个有向对 × SDMA / kernel-pull / kernel-push = 36 项全部 `PASS`；`RESULT: PASS`。

#### 稳态带宽（512 MiB × 10，已 warmup）

| 方向 | SDMA payload (GB/s) | SDMA R+W (GB/s) | kernel pull payload (GB/s) | kernel push payload (GB/s) |
| --- | ---: | ---: | ---: | ---: |
| dev0→dev1 | 48.71 | 97.42 | 48.30 | 52.78 |
| dev0→dev2 | 52.71 | 105.41 | 48.30 | 52.77 |
| dev0→dev3 | 52.67 | 105.33 | 48.71 | 52.77 |
| dev1→dev0 | 49.39 | 98.77 | 48.34 | 52.78 |
| dev1→dev2 | 47.86 | 95.72 | 48.30 | 52.77 |
| dev1→dev3 | 52.71 | 105.41 | 48.71 | 52.77 |
| dev2→dev0 | 49.19 | 98.37 | 48.35 | 52.78 |
| dev2→dev1 | 48.78 | 97.55 | 48.57 | 52.76 |
| dev2→dev3 | 52.71 | 105.42 | 48.70 | 52.78 |
| dev3→dev0 | 48.39 | 96.78 | 48.36 | 52.77 |
| dev3→dev1 | 52.71 | 105.42 | 48.30 | 52.77 |
| dev3→dev2 | 52.71 | 105.41 | 48.30 | 52.77 |

- 汇总：SDMA payload 平均 **50.71 GB/s**（min `47.86` / max `52.71`）；kernel pull 平均 **48.44 GB/s**；kernel push 平均 **52.77 GB/s**。
- Local warmup（512 MiB × 2，每卡）：R+W `535.89–571.63 GB/s`（payload `267.95–285.81 GB/s`），作为 GPU 本地拷贝基线，非 P2P 结果。
- `dev0↔dev1` 并发双向：`0→1` `104.42 GB/s R+W`（`52.21 GB/s payload`），`1→0` 同为 `104.42 GB/s R+W`（`52.21 GB/s payload`）；聚合 **208.84 GB/s R+W / 104.42 GB/s payload**。
- 冷时钟注意：首次快速测试（`256 MiB × 8`，未充分 warmup）前几组只有 `27–29 GB/s payload`，随后升至 `47–48 GB/s`；稳态测试必须先做 warmup，不能把首次低值当作拓扑/链路故障。

### 10.8 结论与注意事项

- **功能**：4 张 R9700 全部初始化成功；KFD full mesh；HIP peer capability/enable 全部通过；全部有向对 SDMA/kernel pull/kernel push 数据正确性通过。
- **性能**：按 steady-state SDMA payload 平均（50.71 GB/s）、kernel push（52.77 GB/s）和并发双向（每方向 52.21 GB/s）看，达到 50 GB/s 量级目标；但并非每个单向 SDMA 都 ≥50 GB/s（6 个方向为 `47.86–49.39 GB/s`，另 6 个方向为 `52.67–52.71 GB/s`）。若验收标准要求“所有单向均 ≥50 GB/s”，需以该严格口径标注部分方向未达。
- **启动持久化**：4 个 PCI 参数已写入当前默认 p2p1 BLS 条目并备份；下次重启后需复核 4 卡初始化与 `p2p_links_count=3` 是否仍成立。当前启动包含的 `iommu=pt` 未持久化到 BLS，`noio` 已剔除；若重启后行为差异，优先核对这两项。
- **安全约束**：不要使用 `hpmmiorefsize`（错误拼写）或 `noio`；严禁 `modprobe -r amdgpu`；不要触碰非目标 GPU 或强制卸载/重载 GPU 驱动。
