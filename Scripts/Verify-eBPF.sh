#!/bin/bash
#
# Verify-eBPF.sh —— 编译后 eBPF / honk 运行能力自检
#
# 用法：cd ./wrt/ && bash "$GITHUB_WORKSPACE/Scripts/Verify-eBPF.sh"
#
# 必须在 Package Firmware 之前执行：那一步的 make clean 会清掉 build_dir。
# 退出码：0 = 无阻断项；1 = 存在阻断项（固件刷入后 honk 起不来）
#
# 判定分三级：
#   [ OK ] 已验证具备
#   [WARN] 缺失但非阻断（honk 可能走其它路径，或该特性可选）
#   [FAIL] 缺失则 honk 必然无法启动
#

set -uo pipefail

BOARD="${WRT_CONFIG:-unknown}"
OUT_DIR="./upload"
mkdir -p "$OUT_DIR"
REPORT="$OUT_DIR/eBPF-Report-${BOARD}.txt"
: > "$REPORT"

PASS=0
WARN=0
FAIL=0

log() { printf '%s\n' "$*" | tee -a "$REPORT"; }
ok()  { log "[ OK ] $1"; PASS=$((PASS + 1)); }
wr()  { log "[WARN] $1"; WARN=$((WARN + 1)); }
ng()  { log "[FAIL] $1"; FAIL=$((FAIL + 1)); }

log "=============================================================="
log " eBPF / honk 运行能力自检"
log " 时间：$(date -u '+%Y-%m-%d %H:%M:%SZ')"
log " 目标：$BOARD"
log "=============================================================="
log ""

# ------------------------------------------------------------------
# 0. 定位内核产物
#
# 注意：build_dir/target-*/linux-<board>/ 下也有一个 vmlinux，但那是
# strip 后用于打包的副本 —— 无 .BTF、无 .config、无符号表。真正的内核
# 构建树在同级的 linux-<version>/ 里。必须用 .config 来定位，不能靠
# 文件名 find，否则会误判。
# ------------------------------------------------------------------
KCONF=$(find build_dir -maxdepth 6 -type f -path '*/linux-[0-9]*/.config' 2>/dev/null | head -n 1)

if [ -n "$KCONF" ]; then
	KDIR=$(dirname "$KCONF")
else
	# 兜底：内核树被清理时，退回 strip 后的副本（此时只能验部分项）
	VMLINUX=$(find build_dir -type f -name vmlinux -size +5M 2>/dev/null | head -n 1)
	if [ -z "$VMLINUX" ]; then
		log "!! build_dir 中找不到内核产物，无法验证（可能被缓存清理或未编译）"
		log ""
		log "结论：SKIPPED（不阻断）"
		exit 0
	fi
	KDIR=$(dirname "$VMLINUX")
	KCONF="$KDIR/.config"
fi

KVER=$(basename "$KDIR")
VMLINUX="$KDIR/vmlinux"
VMLINUX_STRIPPED="$(dirname "$KDIR")/vmlinux"

if [ ! -f "$VMLINUX" ]; then
	wr "内核树中无 vmlinux：${VMLINUX}（改用 strip 副本，BTF 项不可信）"
	VMLINUX="$VMLINUX_STRIPPED"
fi

log "内核版本：$KVER"
log "vmlinux ：${VMLINUX}（$(du -h "$VMLINUX" 2>/dev/null | cut -f1)）"
log ""

# ------------------------------------------------------------------
# 1. 内核配置（vmlinux 对应的 .config，权威来源）
# ------------------------------------------------------------------
log "---- 1. 内核配置 ----"

if [ ! -f "$KCONF" ]; then
	ng "内核 .config 不存在：$KCONF"
else
	cget() { grep -E "^$1=" "$KCONF" 2>/dev/null | head -n 1 | cut -d= -f2- ; }
	cset() { case "$(cget "$1")" in y|m) return 0 ;; *) return 1 ;; esac ; }

	# 阻断项：缺任何一项 honk 都起不来
	for s in CONFIG_BPF_SYSCALL CONFIG_CGROUP_BPF CONFIG_DEBUG_INFO_BTF CONFIG_NET_XGRESS; do
		if cset "$s"; then ok "$s=$(cget "$s")"; else ng "$s 未开启（honk 必需）"; fi
	done

	# BTF 被 REDUCED 会静默抑制生成，是一条隐蔽的坑
	if [ "$(cget CONFIG_DEBUG_INFO_REDUCED)" = "y" ]; then
		ng "CONFIG_DEBUG_INFO_REDUCED=y —— 会抑制 BTF 生成"
	else
		ok "CONFIG_DEBUG_INFO_REDUCED 未设置（BTF 不会被抑制）"
	fi

	# dae0 的 link pair：上次 os error 95 的根因
	if cset CONFIG_VETH || cset CONFIG_NETKIT; then
		ok "CONFIG_VETH=$(cget CONFIG_VETH)  CONFIG_NETKIT=$(cget CONFIG_NETKIT)"
	else
		ng "CONFIG_VETH 与 CONFIG_NETKIT 均未开启 → dae0 link pair 报 os error 95"
	fi

	# 非阻断项
	for s in CONFIG_NET_CLS_BPF CONFIG_NET_ACT_BPF CONFIG_NFT_QUEUE \
	          CONFIG_BPF_JIT CONFIG_BPF_EVENTS CONFIG_NET_SCH_INGRESS; do
		if cset "$s"; then ok "$s=$(cget "$s")"; else wr "$s 未开启"; fi
	done

	# 安全提示
	if [ "$(cget CONFIG_BPF_UNPRIV_DEFAULT_OFF)" = "y" ]; then
		ok "CONFIG_BPF_UNPRIV_DEFAULT_OFF=y（非特权 BPF 已禁）"
	else
		wr "CONFIG_BPF_UNPRIV_DEFAULT_OFF 未开启 —— 非 root 可加载 BPF，建议收紧"
	fi
fi

log ""

# ------------------------------------------------------------------
# 2. vmlinux 的 .BTF 段（决定 /sys/kernel/btf/vmlinux 是否存在）
# ------------------------------------------------------------------
log "---- 2. vmlinux BTF 段 ----"

if ! command -v objdump >/dev/null 2>&1; then
	wr "objdump 不可用，跳过 BTF 段检查"
else
	BTF_HEX=$(objdump -h "$VMLINUX" 2>/dev/null | awk '$2==".BTF"{print $3; exit}')
	BTF_OFF=$(objdump -h "$VMLINUX" 2>/dev/null | awk '$2==".BTF"{print $6; exit}')
	if [ -n "$BTF_HEX" ]; then
		BTF_SIZE=$((16#$BTF_HEX))
		if [ "$BTF_SIZE" -gt 1048576 ]; then
			ok ".BTF 段存在，$BTF_SIZE 字节 → 刷机后 /sys/kernel/btf/vmlinux 可用"
		else
			wr ".BTF 段存在但仅 $BTF_SIZE 字节，疑似不完整"
		fi
		# 校验 magic：按 section offset 直读 4 字节。
		# 不要用 readelf -x / objdump -s —— 它们会 dump 整个 section（数 MB），
		# 管道提前关闭时 SIGPIPE 会导致读不到内容而误报。
		if [ -n "$BTF_OFF" ] && command -v python3 >/dev/null 2>&1; then
			MAGIC=$(python3 -c "
import sys
off = int(sys.argv[1], 16)
with open(sys.argv[2], 'rb') as f:
    f.seek(off)
    print(f.read(4).hex())
" "$BTF_OFF" "$VMLINUX" 2>/dev/null)
			case "$MAGIC" in
				9feb0100) ok ".BTF magic 校验通过（${MAGIC}）" ;;
				'')       wr ".BTF magic 读取失败" ;;
				*)        ng ".BTF magic 异常（${MAGIC}），BTF 数据可能损坏" ;;
			esac
		fi
	else
		ng "vmlinux 无 .BTF 段 → 刷机后 /sys/kernel/btf/vmlinux 不存在，honk 无法启动"
	fi
fi

# 最终打进固件的是 arch/arm64/boot/Image（raw binary，无 section header），
# 直接搜 BTF 头 magic 0xeb9f，确认 BTF 真的被 link 进了镜像
KIMAGE="$KDIR/arch/arm64/boot/Image"
if [ -f "$KIMAGE" ] && command -v python3 >/dev/null 2>&1; then
	BTF_HIT=$(python3 - "$KIMAGE" <<'PY'
import sys
try:
    d = open(sys.argv[1], 'rb').read()
except Exception as e:
    print("error:%s" % e); raise SystemExit
idx = d.find(b'\x9f\xeb\x01\x00')
if idx < 0:
    print("none")
else:
    # struct btf_header: u16 magic; u8 version; u8 flags; u32 hdr_len; ...
    hdr = d[idx:idx + 24]
    ver = hdr[2]
    hlen = int.from_bytes(hdr[4:8], 'little')
    print("found@%d ver=%d hdr_len=%d" % (idx, ver, hlen))
PY
)
	case "$BTF_HIT" in
		none)     ng "内核 Image 中搜不到 BTF magic —— 最终镜像不含 BTF" ;;
		found@*)  ok "内核 Image 含 BTF（${BTF_HIT}）" ;;
		*)        wr "内核 Image BTF 检测异常：$BTF_HIT" ;;
	esac
else
	log "（未找到 arch/arm64/boot/Image 或 python3，跳过镜像级检查）"
fi

log ""

# ------------------------------------------------------------------
# 3. 关键内核符号（eBPF 子系统与 TCX 的落地证据）
# ------------------------------------------------------------------
log "---- 3. eBPF 关键符号 ----"

if ! command -v nm >/dev/null 2>&1; then
	wr "nm 不可用，跳过符号检查"
else
	SYMS=$(mktemp)
	nm "$VMLINUX" 2>/dev/null | awk 'NF>=3{print $NF}' | sort -u > "$SYMS"
	log "符号总数：$(wc -l < "$SYMS")"
	# 只列全局符号。bpf_link_create / tcx_link / netkit_create 这类是
	# static 或不存在同名函数，查不到属正常，故不放进来制造噪音。
	# __bpf_prog_run 同样排除：内核里实际是 ___bpf_prog_run（三下划线）且为
	# static，而 bpf_prog_select_runtime 已足以证明 eBPF 运行时存在。
	for s in bpf_prog_select_runtime bpf_trampoline_link_prog \
	         cgroup_bpf_prog_attach bpf_get_socket_cookie; do
		if grep -qE "^${s}(@@?[A-Za-z_0-9.]+)?$" "$SYMS"; then
			ok "$s"
		else
			wr "$s 未见（可能被内联或改名，非阻断）"
		fi
	done
	rm -f "$SYMS"
fi

log ""

# ------------------------------------------------------------------
# 4. 内核模块 BTF（CONFIG_DEBUG_INFO_BTF_MODULES 的落地证据）
# ------------------------------------------------------------------
log "---- 4. 内核模块 BTF ----"

KO_TOTAL=$(find build_dir -name '*.ko' 2>/dev/null | wc -l)
if [ "$KO_TOTAL" -eq 0 ]; then
	wr "build_dir 中未找到 .ko，跳过模块 BTF 检查"
else
	KO_BTF=0
	KO_CHK=0
	while IFS= read -r ko; do
		[ -n "$ko" ] || continue
		KO_CHK=$((KO_CHK + 1))
		objdump -h "$ko" 2>/dev/null | awk '$2==".BTF"{found=1} END{exit !found}' && KO_BTF=$((KO_BTF + 1))
	done < <(find build_dir -name '*.ko' 2>/dev/null | shuf -n 10 2>/dev/null || find build_dir -name '*.ko' 2>/dev/null | head -n 10)
	log "抽样 $KO_CHK 个模块，含 .BTF 的 $KO_BTF 个（共 $KO_TOTAL 个 .ko）"
	if [ "$KO_CHK" -gt 0 ] && [ "$KO_BTF" -eq "$KO_CHK" ]; then
		ok "模块 BTF 完整"
	elif [ "$KO_BTF" -gt 0 ]; then
		wr "部分模块缺 .BTF（$KO_BTF/${KO_CHK}）"
	else
		wr "模块均无 .BTF（honk 若只用 vmlinux BTF 则不影响）"
	fi
fi

log ""

# ------------------------------------------------------------------
# 5. honk-core 二进制（架构与动态依赖）
# ------------------------------------------------------------------
log "---- 5. honk-core 二进制 ----"

HC=$(find . -path '*/honk/files/honk-core.bin' -type f 2>/dev/null | head -n 1)
if [ -z "$HC" ]; then
	HC=$(find . -type f -name 'honk-core*' -size +5M 2>/dev/null | head -n 1)
fi

if [ -z "$HC" ]; then
	wr "未找到 honk-core.bin（若走源码编译路径则属正常）"
else
	log "路径：${HC}（$(du -h "$HC" | cut -f1)）"
	FTYPE=$(file -b "$HC" 2>/dev/null)
	log "类型：$FTYPE"
	case "$FTYPE" in
		*aarch64*) ok "架构 aarch64 匹配目标平台" ;;
		*)         ng "架构不是 aarch64：$FTYPE" ;;
	esac

	NEEDED=$(readelf -d "$HC" 2>/dev/null | awk -F'[][]' '/NEEDED/{print $2}' | tr '\n' ' ')
	if [ -n "$NEEDED" ]; then
		log "动态依赖：$NEEDED"
		[ -f "$HC" ] && ok "动态依赖已列出，需确认固件 rootfs 中存在对应 so"
	else
		ok "静态链接，无外部依赖"
	fi
fi

log ""

# ------------------------------------------------------------------
# 6. OpenWrt 层交叉印证
# ------------------------------------------------------------------
log "---- 6. OpenWrt 层配置 ----"

if [ -f ./.config ]; then
	for s in CONFIG_KERNEL_DEBUG_INFO_BTF CONFIG_HONK_USE_KERNEL_BTF CONFIG_PACKAGE_kmod-veth CONFIG_PACKAGE_honk; do
		if grep -qE "^${s}=y" ./.config; then
			ok "$s=y"
		else
			wr "$s 未设为 y"
		fi
	done
	if grep -qE '^CONFIG_KERNEL_DEBUG_INFO_REDUCED=y' ./.config; then
		ng "CONFIG_KERNEL_DEBUG_INFO_REDUCED=y 与 BTF 互斥"
	else
		ok "CONFIG_KERNEL_DEBUG_INFO_REDUCED 未设置"
	fi
else
	wr "./.config 不存在，跳过"
fi

log ""

# ------------------------------------------------------------------
# 7. 编译期 BPF 工具链（可选，非阻断）
#
# 本固件的 honk-core 用官方预编译二进制，不编译 eBPF 对象，所以这一项与
# 出货固件无关。它回答的是另一个问题：若将来改为从源码编译 honk-core
# （cargo + bpf-linker），这台构建机有没有能力产出 BPF 目标文件。
#
# 冒烟流程照搬 OpenWrt CI 的做法：clang 出 LLVM IR → opt 优化 → llvm-dis
# 回读 → llc 出 bpfel 目标码 → llvm-strip 去调试信息。任一步失败即说明
# 工具链不完整，比等到真正编译 honk 时才发现要省事得多。
# ------------------------------------------------------------------
log "---- 7. 编译期 BPF 工具链（可选） ----"

LLVM_PREFIX=""
command -v llvm-config >/dev/null 2>&1 && LLVM_PREFIX=$(llvm-config --prefix 2>/dev/null)

# 优先 PATH，其次 llvm-config 给出的前缀
resolve_tool() {
	if command -v "$1" >/dev/null 2>&1; then
		command -v "$1"
	elif [ -n "$LLVM_PREFIX" ] && [ -x "$LLVM_PREFIX/bin/$1" ]; then
		printf '%s/bin/%s\n' "$LLVM_PREFIX" "$1"
	fi
}

MISSING=""
for t in clang opt llc llvm-dis llvm-strip; do
	[ -n "$(resolve_tool "$t")" ] || MISSING="$MISSING $t"
done

if [ -n "$MISSING" ]; then
	wr "编译机缺少 BPF 工具链：${MISSING# }（不影响本固件，honk-core 用预编译二进制）"
else
	CLANG=$(resolve_tool clang)
	OPT=$(resolve_tool opt)
	LLC=$(resolve_tool llc)
	LLVM_DIS=$(resolve_tool llvm-dis)
	LLVM_STRIP=$(resolve_tool llvm-strip)

	BPF_TMP=$(mktemp -d)
	printf 'int wrt_bpf_smoke(void) { return 0; }\n' >"$BPF_TMP/smoke.c"
	if "$CLANG" --target=bpfel -O2 -emit-llvm -c "$BPF_TMP/smoke.c" \
			-o "$BPF_TMP/smoke.bc" 2>"$BPF_TMP/err" &&
		"$OPT" -O2 -mtriple=bpfel <"$BPF_TMP/smoke.bc" >"$BPF_TMP/smoke.opt" 2>>"$BPF_TMP/err" &&
		"$LLVM_DIS" <"$BPF_TMP/smoke.opt" >"$BPF_TMP/smoke.S" 2>>"$BPF_TMP/err" &&
		"$LLC" -march=bpfel -mcpu=v3 -filetype=obj -o "$BPF_TMP/smoke.o" \
			<"$BPF_TMP/smoke.S" 2>>"$BPF_TMP/err" &&
		"$LLVM_STRIP" --strip-debug "$BPF_TMP/smoke.o" 2>>"$BPF_TMP/err"; then
		BPF_SIZE=$(stat -c%s "$BPF_TMP/smoke.o" 2>/dev/null ||
			stat -f%z "$BPF_TMP/smoke.o" 2>/dev/null || echo "?")
		CLANG_VER=$("$CLANG" --version 2>/dev/null | head -n 1)
		ok "BPF 工具链可用，冒烟产出 smoke.o ${BPF_SIZE} 字节（${CLANG_VER}）"
	else
		wr "BPF 冒烟编译失败：$(head -n 2 "$BPF_TMP/err" 2>/dev/null | tr '\n' ' ')"
	fi
	rm -rf "$BPF_TMP"
fi

log ""

# ------------------------------------------------------------------
# 摘要
# ------------------------------------------------------------------
log "=============================================================="
log " 通过 $PASS   告警 $WARN   阻断 $FAIL"
if [ "$FAIL" -eq 0 ]; then
	log " 结论：具备 honk 运行所需的内核 eBPF 能力"
else
	log " 结论：存在 $FAIL 项阻断，刷入后 honk 大概率无法启动"
fi
log " 报告已写入：$REPORT"
log "=============================================================="

[ "$FAIL" -eq 0 ] || exit 1
