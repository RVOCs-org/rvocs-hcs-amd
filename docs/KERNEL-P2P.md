# 宿主内核层：AMD R9700 P2P 使能（rvocs-kfd-p2p）

本仓库只交付**用户态**镜像：ROCm/HIP、torch/triton/vLLM 全在镜像里，`/dev/kfd`、
`/dev/dri` 由宿主提供。宿主 `amdgpu` 模块的 **PCIe P2P 使能**属于内核层，由独立仓库
[`RVOCs-org/rvocs-kernel`](https://github.com/RVOCs-org/rvocs-kernel) 交付，本仓库通过
`config/stack.lock` 锁定其 commit。

## 1. 为什么不在镜像里

| 维度 | 用户态（本仓库） | 内核层（rvocs-kfd-p2p） |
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

- **已验证**：编译（`-j80`，2.5 min）、`vermagic` 匹配、DKMS install/restore 往返、备份策略（md5 边车 + 轮转）。
- **未验证**：运行时 P2P 计数与带宽——验证机当前只识别到 1 张 R9700（`p2p_links_count` 恒为 0，与补丁无关）。
- 在拿到 ≥2 卡环境前，本仓库不宣称"P2P 可用"。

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
