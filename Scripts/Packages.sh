#!/bin/bash
# Packages.sh - 自定义软件包拉取脚本

# 严格模式：任何命令失败或使用未定义变量时立即退出
set -euo pipefail

# 安装和更新软件包
UPDATE_PACKAGE() {
	local PKG_NAME=$1
	local PKG_REPO=$2
	local PKG_BRANCH=$3
	local PKG_SPECIAL=${4:-}
	local PKG_LIST=("$PKG_NAME" ${5:-})  # 第5个参数为自定义名称列表
	local REPO_NAME=${PKG_REPO#*/}

	echo ""

	# 删除本地可能存在的不同名称的软件包
	for NAME in "${PKG_LIST[@]}"; do
		echo "Search directory: $NAME"
		local FOUND_DIRS=()
		mapfile -t FOUND_DIRS < <(find ../feeds/luci/ ../feeds/packages/ -maxdepth 3 -type d -iname "*$NAME*" 2>/dev/null)

		if [ ${#FOUND_DIRS[@]} -gt 0 ]; then
			for DIR in "${FOUND_DIRS[@]}"; do
				rm -rf "$DIR"
				echo "Delete directory: $DIR"
			done
		else
			echo "Not found directory: $NAME"
		fi
	done

	# git clone 失败时跳过该包，不中断整个编译流程（如仓库变私有或被删除）
	echo "Cloning: https://github.com/$PKG_REPO.git (branch: $PKG_BRANCH)"
	git clone --depth=1 --single-branch --branch "$PKG_BRANCH" "https://github.com/$PKG_REPO.git" || {
		echo "WARNING: Failed to clone $PKG_REPO, skipping."
		return
	}

	# 处理克隆的仓库
	if [[ "$PKG_SPECIAL" == "pkg" ]]; then
		find "./$REPO_NAME/"*/ -maxdepth 3 -type d -iname "*$PKG_NAME*" -prune -exec cp -rf {} ./ \;
		rm -rf "./$REPO_NAME/"
	elif [[ "$PKG_SPECIAL" == "name" ]]; then
		mv -f "$REPO_NAME" "$PKG_NAME"
	fi
}

# OpenClash 与 Tailscale 均已移除：honk 接管透明代理，且在 TC hook / NFQUEUE 320 /
# 根 cgroup 的 sock_ops 槽位上互斥，不能与 OpenClash 共存。
#
# UPDATE_PACKAGE "openclash" "vernesong/OpenClash" "dev" "pkg"
#
# UPDATE_PACKAGE "luci-app-tailscale" "asvow/luci-app-tailscale"    "main"
# rm -f ./luci-app-tailscale/root/etc/config/tailscale
# rm -f ./luci-app-tailscale/root/etc/init.d/tailscale

# honk + luci-app-daeuniverse
#
# 上游 daeuniverse/honk 只发预编译二进制，没有 OpenWrt 配方；这里用 QiuSimons 维护的
# 包集合（honk 核心 + luci-app-daeuniverse 界面），跟随 master 最新版。
#
# honk-core 由 CI 现场从源码编译，不再塞预编译二进制。上游 build_honk_core.sh 自
# 2026-12-08（08d2acc "validate cached core artifacts and version metadata"）起，要求
# files/honk-core.bin.stamp 内的 source_url / revision / recipe 哈希与当前 Makefile
# 完全一致，否则判为 stale 并真的去编 Rust；脚本只检查 cargo / zig / bpf-linker 在
# 不在 PATH，缺了直接退出，不会自己装。而官方 release 最新只到 v0.1.0-beta.7
# （11-25），包集合已 pin 到 12-08 的 revision，不存在匹配的预编译产物。
# 工具链由 Scripts/Prepare-honk-toolchain.sh 在 Compile Firmware 之前装好。
#
# 仍需处理一点：build_honk_core.sh 的 case 只认 x86_64 / aarch64 / aarch64_generic /
# aarch64-unknown-linux-musl，而本 target 的 $(ARCH) 是 aarch64_cortex-a53，会直接报
# "unsupported arch" 退出。故把 Makefile 里的 $(ARCH) 改成 aarch64。
#
# 变体在 build_honk_core.sh 里固定为 native-api（--features ebpf,rprx,clash-api,
# native-api,jemalloc）：LuCI 的 doona / zashboard 两个面板都走 native_api
# （见 /etc/daeuniverse/honk/config.d/api.dae），无需额外开 clash-api。

echo ""
echo "Cloning: https://github.com/QiuSimons/luci-app-honk.git (branch: master)"
# 这个仓库是构建的关键依赖，拉不到就必须让流水线失败。不要用 "|| echo WARNING" 兜底：
# 那会产出一个"编译成功但没有 honk"的固件，刷完才发现。
git clone --depth=1 --single-branch --branch master \
	https://github.com/QiuSimons/luci-app-honk.git honk-src
echo "Upstream commit: $(git -C ./honk-src log -1 --format='%h %ci %s')"

# 1. 拷包目录。新版是 honk/ + luci-app-daeuniverse/，旧版是 honk/ + luci-app-honk/
rm -rf ./honk ./luci-app-daeuniverse ./luci-app-honk
cp -rf ./honk-src/honk ./honk
if [ -d ./honk-src/luci-app-daeuniverse ]; then
	cp -rf ./honk-src/luci-app-daeuniverse ./luci-app-daeuniverse
	LUCI_PKG=luci-app-daeuniverse
elif [ -d ./honk-src/luci-app-honk ]; then
	cp -rf ./honk-src/luci-app-honk ./luci-app-honk
	LUCI_PKG=luci-app-honk
else
	echo "ERROR: 上游既没有 luci-app-daeuniverse 也没有 luci-app-honk，仓库结构可能又变了"
	exit 1
fi
rm -rf ./honk-src
echo "Copied packages: honk, $LUCI_PKG"

# 2. honk-core 由 honk/Makefile 的 Build/Compile 调 build_honk_core.sh 现场编译。
#    这里不再预置 files/honk-core.bin —— 上游会校验 .stamp 里的 revision 与工具链
#    哈希，塞入的预编译二进制只会被判为 stale 后白编一次 Rust。
ls -1 ./honk/Makefile ./honk/build_honk_core.sh ./honk/honk_toolchain.sh >/dev/null || {
	echo "ERROR: honk 包目录缺少编译脚本，上游结构可能又变了"
	exit 1
}
echo "honk-core will be built from source by build_honk_core.sh"

# 3. $(ARCH)=aarch64_cortex-a53 不在 build_honk_core.sh 的白名单里，改成 aarch64。
#    上游一旦改写法，这里会明确失败而不是静默降级。
grep -q 'build_honk_core.sh" --if-needed "$(ARCH)"' ./honk/Makefile || {
	echo "ERROR: honk/Makefile 的 Build/Compile 结构已变，请人工核对"
	exit 1
}
sed -i 's|--if-needed "$(ARCH)"|--if-needed aarch64|' ./honk/Makefile
grep -q -- '--if-needed aarch64' ./honk/Makefile || {
	echo "ERROR: sed 未生效，honk/Makefile 未做替换"
	exit 1
}
echo "Patched honk/Makefile: --if-needed aarch64"

# 以下插件当前配置均未启用（CONFIG_PACKAGE_*=n），克隆它们只是白费构建时间，
# 其中 vnt 的仓库已删除，每次构建还会刷一条 "Failed to clone" 警告。故整段移除。
# 需要时重新加回来并同时在 Config/*.txt 里打开对应 CONFIG_PACKAGE_* 即可。
#
# UPDATE_PACKAGE "momo"        "nikkinikki-org/OpenWrt-momo"        "main"
# UPDATE_PACKAGE "nikki"       "nikkinikki-org/OpenWrt-nikki"       "main"
# UPDATE_PACKAGE "homeproxy"   "immortalwrt/homeproxy"              "master"
# UPDATE_PACKAGE "passwall"    "Openwrt-Passwall/openwrt-passwall"  "main" "pkg"
# UPDATE_PACKAGE "passwall2"   "Openwrt-Passwall/openwrt-passwall2" "main" "pkg"
# UPDATE_PACKAGE "ddns-go"     "sirpdboy/luci-app-ddns-go"          "main"
# UPDATE_PACKAGE "diskman"     "lisaac/luci-app-diskman"            "master"
# UPDATE_PACKAGE "easytier"    "EasyTier/luci-app-easytier"         "main"
# UPDATE_PACKAGE "mosdns"      "sbwml/luci-app-mosdns"              "v5"   "" "v2dat"
# UPDATE_PACKAGE "openlist2"   "sbwml/luci-app-openlist2"           "main"
# UPDATE_PACKAGE "partexp"     "sirpdboy/luci-app-partexp"          "main"
# UPDATE_PACKAGE "qbittorrent" "sbwml/luci-app-qbittorrent"         "master" "" "qt6base qt6tools rblibtorrent"
# UPDATE_PACKAGE "quickfile"   "sbwml/luci-app-quickfile"           "main"
# UPDATE_PACKAGE "vnt"         "lmq8267/luci-app-vnt"               "main"
