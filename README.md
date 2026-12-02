cmiot-ax18 自用固件 —— honk 版

1. 固件源码基于 https://github.com/VIKINGYFY/immortalwrt

2. 固件特征：精简，no wifi，支持 nss，透明代理用 honk（eBPF）

3. 与 OpenClash 版的关系：<https://github.com/llf-cn/cmoti-ax18-immortalwrt> 是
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
3. 面板页下载 doona 或 zashboard（面板静态文件是运行时下载的，固件里不含）
4. 最后启用服务，回节点页选节点

### 空间账

honk-core 解压后约 24 MB，压缩进 squashfs 后约 11 MB。rom 卷会因此变大，
rootfs_data（overlay）相应变小，属正常现象。刷机时用 `sysupgrade -n` 可连带清掉
overlay 里的旧 OpenClash / Tailscale 残留。

## 构建说明

- `Config/IPQ60XX-AX18-HONK.txt`：目标配置，叠加 `Config/GENERAL.txt`
- `Scripts/Packages.sh`：拉取 honk + luci-app-daeuniverse 两个包。上游配方会调
  cargo/zig 从源码编 Rust，CI 上没有这套工具链，故这里预置官方 release 的
  aarch64 二进制（`honk/files/honk-core.bin`），让 `--if-needed` 走 prebuilt 分支
- `Scripts/Handles.sh`：剔除 ath11k / wpad / 存储类默认包
- 触发：Actions → QCA-ALL → Run workflow，`TEST=true` 只出配置，`false` 出固件

## 构建记录

| 项 | 值 |
|---|---|
| 首次成功构建 | run `46898771356`，耗时 2h38m51s |
| 产物 | `sysupgrade.bin` 31.76 MiB / `factory.ubi` 33.12 MiB |
| 包数量 | 237 |
| honk | `2026.12.01~8b0687b-r1` |
| luci-app-daeuniverse | `2.0.0-r4` |
| 内核 | 6.18.55-r1（`kmod-veth` / `kmod-nft-queue` / `kmod-sched-bpf` 同版本对齐） |

构建期有两条告警，均为预期内：

- `Makefile 'package/honk/Makefile' has a dependency on 'vmlinux-btf', which does not exist`
  —— feeds 解析阶段 `.config` 尚未合并，`vmlinux-btf` 虚拟包还未由 kernel 声明。
  最终 manifest 中无 `vmlinux-btf` 包，说明走的是 `CONFIG_HONK_USE_KERNEL_BTF=y`
  路径（运行时读 `/sys/kernel/btf/vmlinux`），符合预期
- `Node.js 20 is deprecated` —— 上游 action 版本问题，不影响产物

## 已知限制

- honk 上游处于 0.1.0-beta 阶段，不建议作为生产环境的关键依赖
- 没有 FakeIP；分流依赖 honk 的域名嗅探（`dial_mode: domain`）
- 与 OpenClash / dae 不能共存（争抢 TC hook、NFQUEUE 320、根 cgroup sock_ops）
