cmiot-ax18 自用固件 —— honk 版

1. 固件源码基于 https://github.com/VIKINGYFY/immortalwrt

2. 固件特征：精简，no wifi，支持 nss，透明代理用 honk（eBPF）

3. 与 OpenClash 版的关系：<https://github.com/llf-cn/cmoti-ax18-openclash> 是
   OpenClash + Tailscale 版；本仓是 honk 版。两仓配置各自独立，互不影响。

## 透明代理：honk

| 项 | 内容 |
|---|---|
| 核心 | `honk-core`（daeuniverse/honk，aarch64 musl native-api 变体） |
| 界面 | `luci-app-daeuniverse`（LuCI「服务 → DAE Universe」，含 doona / zashboard 切换） |
| 配置 | `/etc/daeuniverse/honk/config.dae` + `config.d/{node,route,dns,api}.dae` |
| 内核要求 | eBPF + TCX + cgroup2 + cgroup BPF + BTF（已在 Config 中打开） |

### 刷机后首次配置

服务默认 **不启动**（`/etc/config/daeuniverse` 里 `enabled=0`），且上游默认路由是
`fallback: proxy`。**先填订阅再启用**，顺序反了会直接断网。

1. LuCI → 服务 → DAE Universe → 节点页，把 `node.dae` 里的订阅地址换成自己的
2. 全局页确认 `lan_interface` 是 `br-lan`
3. 面板默认用内置的 doona（`/etc/daeuniverse/doona/`，UCI `dashboard='doona'`）。
   若换 zashboard，需在面板页下载，那一个是运行时拉取的，固件里不含
4. 最后启用服务，回节点页选节点

### 空间账

honk-core 是 28 MB 的静态链接二进制，压缩进 squashfs 后占约 11 MB。rom 卷会因此变大，
rootfs_data（overlay）相应变小，属正常现象。刷机时用 `sysupgrade -n` 可连带清掉
overlay 里的旧 OpenClash / Tailscale 残留。

## honk-core 的编译方式

早期版本从 daeuniverse/honk 的 release 下载预编译二进制放进 `honk/files/`，让
`build_honk_core.sh` 的 `--if-needed` 直接 `exit 0`。这条路在 2026-12-08 断了：

```
08d2acc  fix(build): validate cached core artifacts and version metadata
```

之后脚本要求 `honk-core.bin.stamp` 里的 `source_url` / `revision` / `recipe` 哈希与
当前 Makefile 完全一致，否则判为 stale 并真的去编 Rust。而官方 release 最新只到
`v0.1.0-beta.7`（11-25），包集合已 pin 到 12-08 的 `75ce112`，不存在匹配的预编译
产物。故改为 CI 内源码编译，实测：

| 项 | 耗时 |
|---|---|
| 工具链准备（apt + zig + bpf-linker） | 约 2 分钟 |
| eBPF 对象（nightly + `-Zbuild-std`） | 约 50 秒 |
| honk-core（`cargo zigbuild` 交叉编译 aarch64 musl） | 约 9 分钟 |
| 产物 | 28 MB，aarch64 静态链接 stripped |
| 二次运行 | `--if-needed` 命中 stamp，输出 `honk is up to date` |

`.github/workflows/HONK-CORE.yml` 是这条链路的独立试验台：手工触发，只编
honk-core，不碰固件。工具链出问题时的迭代成本从两三小时降到十分钟以内。

## 构建说明

- `Config/IPQ60XX-AX18-HONK.txt`：目标配置，叠加 `Config/GENERAL.txt`
- `Scripts/Packages.sh`：拉取 honk + luci-app-daeuniverse 两个包，并修正
  `build_honk_core.sh` 的 arch 白名单（`aarch64_cortex-a53` → `aarch64`）
- `Scripts/Prepare-honk-toolchain.sh`：装 zig / bpf-linker / cmake / libclang，
  供 `build_honk_core.sh` 现场编译 honk-core（原因见下节）
- `Scripts/Handles.sh`：剔除 ath11k / wpad / 存储类默认包
- `Scripts/Verify-eBPF.sh`：编译后自检，见下节
- 触发：Actions → QCA-ALL → Run workflow，`TEST=true` 只出配置，`false` 出固件

## eBPF 能力自检

`Scripts/Verify-eBPF.sh` 必须排在 `Package Firmware` **之前**——那一步的 `make clean`
会清空 `build_dir`，错过就无法补做。它校验的是编译产物而非配置项，因为「配置里写了」
不等于「产物里有」：`DEBUG_INFO_REDUCED` 为 `y` 时会静默压制 BTF 生成。

最近一次结果（run `48328163317`，0 阻断 0 告警 29 通过）：

| 检查项 | 结果 |
|---|---|
| 内核配置 | `BPF_SYSCALL` / `CGROUP_BPF` / `NET_XGRESS` / `DEBUG_INFO_BTF` 均为 `y` |
| | `VETH=m` 且 `NETKIT=y`——`dae0` link pair 两条路都通 |
| | `DEBUG_INFO_REDUCED` 未设置 |
| `vmlinux` | `.BTF` 段 3,851,255 字节 |
| `arch/arm64/boot/Image` | 含 BTF magic，`ver=1 hdr_len=24`（offset 13,893,632） |
| 内核模块 | 914 个 `.ko` 抽样 10 个，全部带 `.BTF` |
| `honk-core.bin` | aarch64、**静态链接**、28M，无运行时 so 依赖 |

`Image` 那一行是最硬的证据：真正进固件的是这个 raw binary，`vmlinux` 有 `.BTF`
不代表 `Image` 里有，所以直接搜 BTF 头 magic `0xeb9f` 才算数。

脚本另有一项**编译期工具链冒烟**（第 7 节，非阻断）：用 clang 出 LLVM IR → `opt`
优化 → `llvm-dis` 回读 → `llc` 出 `bpfel` 目标码 → `llvm-strip` 去调试信息。它验证
的是构建机能否产出 BPF 目标文件；honk 的 eBPF 对象实际由 `build_honk_core.sh` 用
nightly 工具链编译，两者互补而非重复。

## 构建记录

| 项 | 值 |
|---|---|
| 首次成功构建 | run `46898771356`，冷缓存 2h38m51s |
| 缓存命中重建 | run `47604713057`，31m21s |
| 剔 wifi 固件后 | run `47611658372`，34m29s |
| honk-core 改源码编译 | run `48328163317`，1h10m18s（其中编译 59m06s） |
| 产物 | `sysupgrade.bin` 30.15 MiB / `factory.ubi` 31.50 MiB |
| 包数量 | 236 |
| honk | `2026.12.08~75ce112-r1`（与 pin 的源码版本一致） |
| luci-app-daeuniverse | `2.0.0-r7` |
| 内核 | 6.18.55-r1（`kmod-veth` / `kmod-nft-queue` / `kmod-sched-bpf` 同版本对齐） |

构建期有两条告警，均为预期内：

- `Makefile 'package/honk/Makefile' has a dependency on 'vmlinux-btf', which does not exist`
  —— feeds 解析阶段 `.config` 尚未合并，`vmlinux-btf` 虚拟包还未由 kernel 声明。
  最终 manifest 中无 `vmlinux-btf` 包，说明走的是 `CONFIG_HONK_USE_KERNEL_BTF=y`
  路径（运行时读 `/sys/kernel/btf/vmlinux`），符合预期
- `Node.js 20 is deprecated` —— 上游 action 版本问题，不影响产物

## 空间优化记录

从 `ipq60xx/target.mk` 的 `DEFAULT_PACKAGES` 里剔掉了
`ath11k-firmware-ipq6018-ddwrt`（DD-WRT 版 wifi 固件）。这是 subtarget 级
默认包，`Handles.sh` 原先只清 `qualcommax/Makefile`，覆盖不到；在 `Config` 里
写 `is not set` 也压不住，因为 subtarget 默认值与 `+pkg` 依赖会盖过用户配置。

| 项 | 剔除前 | 剔除后 |
|---|---|---|
| 包数量 | 237 | 236 |
| `sysupgrade.bin` | 31.76 MiB | 29.78 MiB |
| `factory.ubi` | 33.12 MiB | 31.12 MiB |

省下 1.98 MiB。固件包本身经 squashfs 压缩后增益有限，比预估的 4~6 MB 小，
但包列表干净了：`ath11k` / `wifi` 相关条目归零。

## 已知限制

- honk 上游处于 0.1.0-beta 阶段，不建议作为生产环境的关键依赖
- 没有 FakeIP；分流依赖 honk 的域名嗅探（`dial_mode: domain`）
- 与 OpenClash / dae 不能共存（争抢 TC hook、NFQUEUE 320、根 cgroup sock_ops）
