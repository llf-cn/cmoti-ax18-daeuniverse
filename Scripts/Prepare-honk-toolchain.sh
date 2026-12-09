#!/usr/bin/env bash
# 为源码编译 honk-core 准备工具链。
#
# 上游 honk/build_honk_core.sh 自 2026-12 起不再接受"只要文件存在就当预编译"，
# 改为校验 $OUT_FILE.stamp 里的 source_url / revision / recipe 哈希，不一致就
# 真的去编 Rust。而它只检查 cargo / zig / bpf-linker 是否在 PATH，缺了直接
# 报错退出，不会自己装。所以这一步必须在 Compile 之前完成。
#
# 用法：Scripts/Prepare-honk-toolchain.sh [honk包目录]
#
# 装什么：
#   cargo / rustup    runner 自带，脚本自己会 rustup target add 与装 eBPF 用的 nightly
#   zig               从 ziglang.org 取稳定版（cargo zigbuild 交叉编译 aarch64 musl 需要）
#   bpf-linker        版本与 sha256 由 honk-src/.github/ci/pins.env 给出，逐字节校验
#   cmake / libclang  bindgen 生成 Rust FFI 绑定需要
#   zstd              bpf-linker 官方产物是 .tar.zst
#
# 幂等：已装且版本正确则跳过，可安全重复执行。

set -euo pipefail

HONK_DIR="${1:-./honk}"

log() { printf '[toolchain] %s\n' "$*"; }
fail() { printf '[toolchain] ERROR: %s\n' "$*" >&2; exit 1; }

command -v curl  >/dev/null 2>&1 || fail "缺少 curl"
command -v cargo >/dev/null 2>&1 || fail "缺少 cargo（runner 应预装 rustup）"
command -v rustup >/dev/null 2>&1 || fail "缺少 rustup"
log "cargo: $(cargo --version)"
log "rustup: $(rustup --version 2>/dev/null | head -n 1)"

# ------------------------------------------------------------------
# 1. apt 依赖
# ------------------------------------------------------------------
NEED_APT=""
command -v cmake  >/dev/null 2>&1 || NEED_APT="$NEED_APT cmake"
command -v zstd   >/dev/null 2>&1 || NEED_APT="$NEED_APT zstd"
command -v file   >/dev/null 2>&1 || NEED_APT="$NEED_APT file"
# libclang-dev 没有可靠的 command 探测，用 dpkg 查
dpkg -s libclang-dev >/dev/null 2>&1 || NEED_APT="$NEED_APT libclang-dev"
command -v clang  >/dev/null 2>&1 || NEED_APT="$NEED_APT clang"

if [ -n "$NEED_APT" ]; then
	log "apt 安装:$NEED_APT"
	sudo apt-get -o Acquire::Retries=5 update -qq
	# shellcheck disable=SC2086
	sudo apt-get -o Acquire::Retries=5 install -y -qq $NEED_APT
else
	log "apt 依赖齐备"
fi

# ------------------------------------------------------------------
# 2. zig（装到 /usr/local/bin，便于脚本第 26 行重置 PATH 后仍可见）
# ------------------------------------------------------------------
if command -v zig >/dev/null 2>&1; then
	log "zig 已存在：$(zig version)"
else
	log "下载 zig 稳定版"
	ZIG_JSON=$(curl -fsSL --retry 3 --retry-delay 3 https://ziglang.org/download/index.json)
	# index.json 的键是版本号，另有 "master"。默认取版本号最大的稳定版；
	# 可用环境变量 ZIG_VERSION 指定具体版本（例如 zig 新版与 cargo-zigbuild
	# 不兼容时回退到已验证版本）。
	if [ -n "${ZIG_VERSION:-}" ] && [ "$ZIG_VERSION" != "latest" ]; then
		ZIG_VER="$ZIG_VERSION"
	else
		ZIG_VER=$(printf '%s' "$ZIG_JSON" | python3 -c '
import json, sys
d = json.load(sys.stdin)
def key(v):
    try:
        return tuple(int(x) for x in v.split("."))
    except ValueError:
        return (-1,)
vers = [k for k in d if k != "master" and all(p.isdigit() for p in k.split("."))]
if not vers:
    sys.exit("index.json 里没有稳定版本")
print(max(vers, key=key))
')
	fi
	ZIG_META=$(printf '%s' "$ZIG_JSON" | ZV="$ZIG_VER" python3 -c '
import json, os, sys
d = json.load(sys.stdin)
try:
    e = d[os.environ["ZV"]]["x86_64-linux"]
except KeyError:
    sys.exit("index.json 中不存在版本 %s 的 x86_64-linux 产物" % os.environ["ZV"])
print(e["tarball"])
print(e["shasum"])
')
	ZIG_URL=$(printf '%s\n' "$ZIG_META" | sed -n '1p')
	ZIG_SHA=$(printf '%s\n' "$ZIG_META" | sed -n '2p')
	[ -n "$ZIG_URL" ] || fail "解析 zig $ZIG_VER 下载地址失败"
	log "zig $ZIG_VER  ←  $ZIG_URL"
	# 解压到专用临时目录再找可执行文件。不要在图 /tmp 全局 find：runner 的
	# /tmp 里有 systemd-private-* 等不可读目录，find 会因权限报错、配合
	# set -e 直接把整个步骤打断。
	ZIG_TMP=$(mktemp -d)
	curl -fsSL --retry 3 --retry-delay 3 -o "$ZIG_TMP/zig.tar.xz" "$ZIG_URL"
	echo "$ZIG_SHA  $ZIG_TMP/zig.tar.xz" | sha256sum -c - || fail "zig 压缩包 sha256 校验失败"
	tar -xJf "$ZIG_TMP/zig.tar.xz" -C "$ZIG_TMP"
	ZIG_BIN=$(find "$ZIG_TMP" -type f -name zig | head -n 1)
	[ -n "$ZIG_BIN" ] || fail "解压后找不到 zig 可执行文件"
	# zig 不能单独拷一个二进制出去：它靠自身路径定位同目录的 lib/（std、libc、
	# compiler_rt 等）。只拷 zig 会让 `zig cc` 报
	# "unable to find zig installation directory from executable path"。
	# 故整目录装到 /opt，再用软链暴露到 PATH。
	ZIG_DIR=$(dirname "$ZIG_BIN")
	[ -d "$ZIG_DIR/lib" ] || fail "zig 解压目录缺少 lib/，产物结构异常"
	sudo rm -rf /opt/zig
	sudo mv "$ZIG_DIR" /opt/zig
	sudo ln -sf /opt/zig/zig /usr/local/bin/zig
	rm -rf "$ZIG_TMP"
	log "zig 已安装：$(zig version)"
fi

# ------------------------------------------------------------------
# 3. bpf-linker（版本与哈希来自上游 pin，必须逐字节校验）
# ------------------------------------------------------------------
[ -f "$HONK_DIR/Makefile" ] || fail "找不到 $HONK_DIR/Makefile，参数应为包目录"
[ -f "$HONK_DIR/honk_toolchain.sh" ] || fail "找不到 $HONK_DIR/honk_toolchain.sh"

# 工具链 pin 直接交给上游自己解析：它按 Makefile 里的 HONK_SRC_VERSION 去拉
# 对应 revision 的 .github/ci/pins.env，比自己拼路径稳，上游改结构也不会失效。
TOOLCHAIN_ENV=$(bash "$HONK_DIR/honk_toolchain.sh" "$HONK_DIR/Makefile") || \
	fail "honk_toolchain.sh 解析失败（需要网络访问 raw.githubusercontent.com）"
BL_VER=$(printf '%s\n' "$TOOLCHAIN_ENV" | sed -n 's/^BPF_LINKER_VERSION=//p' | head -n 1)
BL_SHA=$(printf '%s\n' "$TOOLCHAIN_ENV" | sed -n 's/^BPF_LINKER_SHA256=//p' | head -n 1)
HONK_SRC_REV=$(printf '%s\n' "$TOOLCHAIN_ENV" | sed -n 's/^HONK_SRC_VERSION=//p' | head -n 1)
[ -n "$BL_VER" ] && [ -n "$BL_SHA" ] || fail "honk_toolchain.sh 未给出 BPF_LINKER_VERSION / SHA256"
log "honk 源码 revision：$HONK_SRC_REV"
log "bpf-linker 目标版本：$BL_VER"

# bpf-linker 0.11.0 的 --version 输出 0.0.0，无法用版本号判断，用文件存在性 + 重装兜底
if command -v bpf-linker >/dev/null 2>&1; then
	log "bpf-linker 已存在，跳过（如需强制重装请删除后重跑）"
else
	CARGO_BIN="${CARGO_HOME:-$HOME/.cargo}/bin"
	mkdir -p "$CARGO_BIN"
	curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 \
		-o /tmp/bpf-linker.tar.zst \
		"https://github.com/aya-rs/bpf-linker/releases/download/v${BL_VER}/bpf-linker-x86_64-unknown-linux-musl.tar.zst"
	echo "$BL_SHA  /tmp/bpf-linker.tar.zst" | sha256sum -c - || fail "bpf-linker 压缩包 sha256 校验失败"
	zstd -dc /tmp/bpf-linker.tar.zst | tar -xf - -C "$CARGO_BIN"
	rm -f /tmp/bpf-linker.tar.zst
	chmod +x "$CARGO_BIN/bpf-linker"
	command -v bpf-linker >/dev/null 2>&1 || export PATH="$CARGO_BIN:$PATH"
	log "bpf-linker 已安装"
fi

# ------------------------------------------------------------------
# 4. 收尾检查：四个必需命令是否都在 PATH
# ------------------------------------------------------------------
MISSING=""
for t in cargo rustup zig bpf-linker; do
	command -v "$t" >/dev/null 2>&1 || MISSING="$MISSING $t"
done
[ -z "$MISSING" ] || fail "工具链仍缺:$MISSING"

# cargo-zigbuild 会调 `zig cc -v` 收集编译参数，zig 装不完整时会在那里才报错
# （报错信息很绕）。这里提前验证一次，失败直接指向真正的原因。
if ! zig cc -target x86_64-linux-musl -E -x c /dev/null -v >/dev/null 2>&1; then
	fail "zig cc 无法正常工作（cargo-zigbuild 依赖它）—— 多半是 zig 安装目录不完整"
fi

log "全部就绪：cargo / rustup / zig $(zig version) / bpf-linker"
log "（cargo-zigbuild 由 build_honk_core.sh 按需自行安装）"
