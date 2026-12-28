# Fedora 7.2.11 P2P kernel patches

本目录归档构建 `7.2.11-300.p2p1.fc45.riscv64` 时实际使用的 Fedora 内核补丁，来源机器 `/opt/kernel-p2p`。完整构建、安装、启动和验证记录见上级目录的 `KERNEL-P2P.md` §9.7。

## Patch 清单（按 `%prep` 应用顺序）

| 顺序 | spec 声明 | 归档文件 | 实际用途 | SHA256 |
| --- | --- | --- | --- | --- |
| 1 | `Patch1: patch-%{patchversion}-redhat.patch` | `patch-7.2-redhat.patch` | Fedora 7.2 SRPM 自带的 `redhat` 基础补丁；不是本项目新增的 P2P 补丁 | `93966fcbdc0a588fe7d65021afaebc7f0436a5e7f7f63db209c89b90160a7d5e` |
| 2a | `Patch999999: linux-kernel-test.patch` | `7001-drm-amdkfd-dont-abort-topology-on-indirect-link.patch` | 自定义 KFD 间接链路失败继续建链补丁原件 | `a59a64ed5a60693779338ae84aceec3c2dce569b5c8ece2e564ffbebad8ccc00` |
| 2b | `Patch999999: linux-kernel-test.patch` | `linux-kernel-test.patch` | `stage2_prep.sh` 用 7001 覆盖后实际交给 `kernel.spec` 的文件；与 7001 字节一致 | `a59a64ed5a60693779338ae84aceec3c2dce569b5c8ece2e564ffbebad8ccc00` |

`%prep` 中的应用顺序：

```text
ApplyOptionalPatch patch-7.2-redhat.patch
ApplyOptionalPatch linux-kernel-test.patch
```

`kernel.spec` 中的 `linux-kernel-test.patch` 原本是空占位测试补丁；Fedora P2P 构建时被 `7001` 覆盖。除上述两个 patch 声明外，构建没有使用其他自定义内核 patch。

## 非 patch 的构建输入

- `kernel.spec`：`buildid` 由 `.rv64` 改为 `.p2p1`，版本变为 `7.2.11-300.p2p1.fc45.riscv64`。
- `kernel-local`：

```text
CONFIG_MEMORY_HOTPLUG=y
CONFIG_MEMORY_HOTREMOVE=y
```

- 4 个 RISC-V 源配置（`kernel-riscv64-fedora.config`、`kernel-riscv64-debug-fedora.config`、`kernel-riscv64-rt-fedora.config`、`kernel-riscv64-rt-debug-fedora.config`）尾部追加：

```text
# CONFIG_ACPI_HOTPLUG_MEMORY is not set
```

## 校验

```bash
sha256sum -c MANIFEST.sha256
```

压缩归档位于 `../kernel-p2p-patches.tar.gz`。
