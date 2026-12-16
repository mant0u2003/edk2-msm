#!/usr/bin/env bash
# =============================================================================
# woa_op8p — 本地 / CI 统一构建入口
#
# 定位
#   本脚本是"构建命令的唯一真源"：它把 device / profile / mode 翻译成**一行完整
#   的 BaseTools 命令**，并把上游封装调用一并打印出来。CI（ci/build_ci.sh）与
#   本地跑的是同一条命令，因此"CI 出的包"与"本地出的包"可逐字对照。
#
# 两种模式（互斥，同时给 → 退出码 2）
#   --no-push（默认语义，= dry-run）: 只打印将要执行的完整命令，退出 0。
#                                     不联网、不拉子模块、不构建、不产生副作用。
#   --exec                         : 真正构建（需要一份上游 edk2-msm 树）。
#
# 退出码
#   0  成功（--no-push 时表示"命令已打印"且无副作用）
#   2  参数或前置检查失败（含互斥参数冲突）
#   3  上游构建失败 / 未产出 *.img
#   4  FV 尺寸预算超限（FVMAIN_COMPACT 余量 <= 0 或日志缺失）
#   5  探测不到上游 edk2-msm 树
#   6  产物结构校验未通过（**硬门**；显式 --allow-invalid-img 才降级为告警）
#   7  诊断补丁应用失败（--exec 且 profile 指定了 OP8P_PATCHES 时）
#
# usage:begin
#   bash scripts/build.sh [--device instantnoodlep] [--profile L0..L4|diag]
#                         [--mode RELEASE|DEBUG] [--variant v1]
#                         [--define K=V ...] [--dsc <相对上游根的 dsc 路径>]
#                         [--upstream-dir <edk2-msm 根>] [--outputdir <目录>]
#                         [--log <build.log 路径>] [--no-push | --exec]
#                         [--allow-invalid-img] [--no-fv-check]
#                         [--check-fv <log>] [-h|--help]
#
#   解析规则（唯一确定，结果与参数顺序无关）
#     1) --variant 与 --profile / --mode **互斥**：同时出现即退出码 2（不静默覆盖）。
#        只给 --variant 时，profile/mode 完全取自 config/variants.yaml（v1 = L0/RELEASE）。
#     2) 不给 --variant 时，profile/mode 来自 --profile / --mode。缺省 profile = L0；
#        mode 的缺省值**来自 profile**：config/profiles/<profile>.inc 的 OP8P_MODE
#        （没有 .inc 时退回 RELEASE）。显式 --mode 永远赢过 profile 的默认值。
#     3) --no-push 与 --exec **互斥**：同时出现即退出码 2。
#     4) --no-push 是缺省行为：不传这两个开关 = dry-run。
#     5) profile 指定了 OP8P_PATCHES 时，--exec 会在构建前调用
#        ci/apply_patches.sh 把诊断补丁按序打到上游树上（幂等；--no-push 只打印不执行）。
# usage:end
# =============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# --- 默认值（全部显式给出，避免"忘了传就取到空串"）---------------------------
DEVICE="instantnoodlep"
PROFILE="L0"
MODE="RELEASE"
VARIANT=""
DSC=""
UPSTREAM_DIR="${EDK2_MSM_DIR:-}"
OUTPUTDIR=""
LOG_PATH=""
EXTRA_DEFINES=""
DO_EXEC=0
CHECK_FV_ONLY=""
CHECK_FV_AFTER_BUILD=1
ALLOW_INVALID_IMG=0
# 互斥参数的出现记录（用于"同时给出即报错"，而不是让顺序决定结果）
PROFILE_GIVEN=0
MODE_GIVEN=0
NO_PUSH_GIVEN=0
EXEC_GIVEN=0

# --- 已实测的基线参数（ARCHITECTURE F1，来自真实构建日志第 956 行）----------
# 说明：这些 -D 是**事实**，不是推测。改任何一个都必须有实验记录支撑。
BASE_DEFINES=(
  "-D" "FIRMWARE_VER=ca373d8"
  "-D" "USE_UART=0"
  "-D" "FIX_CLANG=0"
  "-D" "NO_EXCEPTION_DISPLAY=0"
  "-D" "FD_BASE=0xCE000000"
  "-D" "FD_SIZE=0x00700000"
  "-D" "ENABLE_LINUX_UTILS="
)

usage() {
  # 用标记块取用法，不用硬编码行号（注释增删不会让 -h 输出错乱）
  sed -n '/^# usage:begin$/,/^# usage:end$/p' "${BASH_SOURCE[0]}" \
    | sed '1d;$d' | sed 's/^# \{0,1\}//'
}

die() {
  local code="$1"
  shift
  echo "[build.sh] [FAIL] $*" >&2
  exit "$code"
}

resolve_python() {
  if [ -n "${PYTHON:-}" ]; then
    echo "$PYTHON"
    return 0
  fi
  if command -v python3 >/dev/null 2>&1; then
    echo "python3"
    return 0
  fi
  if command -v python >/dev/null 2>&1; then
    echo "python"
    return 0
  fi
  echo ""
  return 0
}

# ---------------------------------------------------------------------------
# profile → config/profiles/<profile>.inc（唯一真源，只读不执行）
#
#   为什么用 sed 读而不是 source：.inc 是**数据**不是脚本。source 一个数据文件会
#   让它的赋值覆盖本脚本的 PROFILE/MODE 等变量，构建命令就由文件内容而不是参数
#   决定了（正是 QA-04 那类"顺序/外部状态决定结果"的坑）。
#
#   约定（只允许这 4 个键，值必须用双引号包住，不做变量展开）：
#     OP8P_MODE="RELEASE"       未显式给 --mode 时的默认 mode
#     OP8P_DEFINES="-D K=V ..." 追加给 build 的 -D（可为空串）
#     OP8P_PATCHES="0001-a ..." 需要 ci/apply_patches.sh 应用的补丁名（不含 .patch）
#     OP8P_NOTE="..."           打印给人看的一句说明
#
#   L0..L4 允许没有 .inc（用下面的内置映射），diag 必须有 diag.inc。
# ---------------------------------------------------------------------------
profile_inc_path() {
  local inc="$REPO_ROOT/config/profiles/$PROFILE.inc"
  if [ -f "$inc" ]; then
    echo "$inc"
    return 0
  fi
  echo ""
}

profile_inc_value() {
  local key="$1"
  local inc
  inc="$(profile_inc_path)"
  if [ -z "$inc" ]; then
    echo ""
    return 0
  fi
  sed -n "s/^$key=\"\\(.*\\)\"\$/\\1/p" "$inc" | head -n 1
}

# ---------------------------------------------------------------------------
# profile → 追加 -D 参数
#   L0 = 现状全量（198 个 inf，无裁剪）—— 这是已实测基线，不追加任何宏。
#   有 .inc 的 profile（L1/diag）以 .inc 的 OP8P_DEFINES 为准。
#   L2..L4 的裁剪清单由后续轮次（ci/profiles.sh + dsc 门）提供，这里仍传
#   `OP8P_PROFILE` 宏：未启用 dsc 门时它对构建无副作用（未使用的 -D 宏被
#   BaseTools 忽略），启用后即成为裁剪开关。
# ---------------------------------------------------------------------------
profile_defines() {
  local from_inc
  from_inc="$(profile_inc_value OP8P_DEFINES)"
  if [ -n "$(profile_inc_path)" ]; then
    # .inc 存在就以它为唯一真源（空串 = 真的不加 -D，是明确的声明）
    echo "$from_inc"
    return 0
  fi
  case "$PROFILE" in
    L0) echo "" ;;
    L1|L2|L3|L4) echo "-D OP8P_PROFILE=$PROFILE" ;;
    *) die 2 "未知 profile：$PROFILE（允许 L0/L1/L2/L3/L4/diag，或自备 config/profiles/$PROFILE.inc）" ;;
  esac
}

profile_note() {
  local note
  note="$(profile_inc_value OP8P_NOTE)"
  if [ -n "$note" ]; then
    echo "$note"
    return 0
  fi
  case "$PROFILE" in
    L0) echo "现状全量，无裁剪（已实测基线）" ;;
    L1) echo "RELEASE + 诊断补丁（见 config/profiles/L1.inc）" ;;
    L2) echo "L1 再退 UI 栈，仅留 Shell（后续轮次）" ;;
    L3) echo "L2 再去触摸/打印/Esrt/看门狗（后续轮次）" ;;
    L4) echo "最简 DXE 集合（后续轮次；进不了 Shell 命令级，仅用于定位谁引爆）" ;;
    *) echo "未知" ;;
  esac
}

# profile 需要应用的诊断补丁（空 = 不应用）
profile_patches() {
  profile_inc_value OP8P_PATCHES
}

# profile 的默认 mode（空 = 保持 RELEASE）
profile_default_mode() {
  profile_inc_value OP8P_MODE
}

# ---------------------------------------------------------------------------
# 变体表（T01 只有 v1）
#   唯一真源是 config/variants.yaml；本表是它的 bash 镜像（T03 换成
#   ci/profiles.sh 统一解析，届时删除本表）。
#   注意：apply_variant 只**记录**，不立即覆盖 profile/mode —— 否则同一组参数
#   换个顺序就会产出不同命令（QA-04）。真正解析在参数循环之后统一做。
# ---------------------------------------------------------------------------
apply_variant() {
  case "$1" in
    v1) : ;;
    *) die 2 "未知 variant：$1（T01 仅提供 v1；v2–v5 由 T03 加入 config/variants.yaml）" ;;
  esac
  [ -z "$VARIANT" ] || die 2 "重复的 --variant：$VARIANT 与 $1"
  VARIANT="$1"
}

variant_profile() {
  case "$VARIANT" in
    v1) echo "L0" ;;
    *) die 2 "变体表缺少 profile 定义：$VARIANT" ;;
  esac
}

variant_mode() {
  case "$VARIANT" in
    v1) echo "RELEASE" ;;
    *) die 2 "变体表缺少 mode 定义：$VARIANT" ;;
  esac
}

resolve_upstream() {
  if [ -n "$UPSTREAM_DIR" ]; then
    [ -f "$UPSTREAM_DIR/build.sh" ] || die 5 "指定的上游目录里没有 build.sh：$UPSTREAM_DIR"
    UPSTREAM_DIR="$(cd "$UPSTREAM_DIR" && pwd)"
    return 0
  fi
  local candidate
  for candidate in "$REPO_ROOT" "$REPO_ROOT/vendor/edk2-msm" "$REPO_ROOT/../edk2-msm"; do
    if [ -f "$candidate/build.sh" ] && [ -d "$candidate/Platform" ]; then
      UPSTREAM_DIR="$(cd "$candidate" && pwd)"
      return 0
    fi
  done
  UPSTREAM_DIR=""
  return 0
}

# ---------------------------------------------------------------------------
# 完整 BaseTools 命令行（一行）—— 与真实日志 F1 逐字对照，只改 -b 与追加的 -D
# ---------------------------------------------------------------------------
build_args() {
  local pdef
  pdef="$(profile_defines)"
  BUILD_ARGS=(
    "-s" "-n" "0"
    "-a" "AARCH64"
    "-t" "CLANG38"
    "-p" "$DSC"
    "-b" "$MODE"
    "${BASE_DEFINES[@]}"
  )
  if [ -n "$pdef" ]; then
    # shellcheck disable=SC2206  # 这里刻意做词分割：-D 与宏名必须是两个 argv
    BUILD_ARGS+=($pdef)
  fi
  if [ -n "$EXTRA_DEFINES" ]; then
    # shellcheck disable=SC2206
    BUILD_ARGS+=($EXTRA_DEFINES)
  fi
}

# 上游封装调用（`build.sh --device <device>` 是线上 CI 已跑通的路径）
#
# 2026-12-15 修（首次真 CI 跑 diag 时暴露）：
#   上游 build.sh 的 getopt 里：-D == --distclean（git clean -xdf 后 exit 0）、
#   -b == --boot（构建完去 fastboot boot）；构建模式是 -r|--release MODE。
#   因此 profile 的 "-D OP8P_PROFILE=xx" 只能出现在 BaseTools 命令行（BUILD_ARGS，
#   记录用），**绝不能**塞进上游封装命令：否则 diag 一构建，上游先 distclean
#   把树（连同刚打的补丁）清掉并 10ms 内返回 0，表现为"构建返回 0 但没有产出 img"。
upstream_args() {
  UPSTREAM_ARGS=("--device" "$DEVICE")
  if [ "$MODE" != "RELEASE" ]; then
    UPSTREAM_ARGS+=("-r" "$MODE")
  fi
}

print_plan() {
  echo "[build.sh] 设备         : $DEVICE"
  echo "[build.sh] profile      : $PROFILE — $(profile_note)"
  echo "[build.sh] mode         : $MODE"
  if [ -n "$VARIANT" ]; then
    echo "[build.sh] variant      : $VARIANT"
  fi
  local patches
  patches="$(profile_patches)"
  if [ -n "$patches" ]; then
    echo "[build.sh] 补丁         : 应用补丁 $patches（--exec 时执行 bash ci/apply_patches.sh --profile $PROFILE）"
  else
    echo "[build.sh] 补丁         : 不应用补丁（profile $PROFILE 未声明 OP8P_PATCHES）"
  fi
  echo "[build.sh] 上游 edk2-msm: ${UPSTREAM_DIR:-未探测到（用 --upstream-dir 或 EDK2_MSM_DIR 指定）}"
  echo "[build.sh] dsc          : $DSC"
  echo "[build.sh] 输出目录     : ${OUTPUTDIR}"
  echo "[build.sh] 日志         : ${LOG_PATH}"
  echo "[build.sh] ① 上游封装   : bash ./build.sh ${UPSTREAM_ARGS[*]}"
  echo "[build.sh] ② BaseTools  : 下面这一行在 <上游 edk2-msm 根> 下执行"
  echo ""
  echo "build ${BUILD_ARGS[*]}"
  echo ""
  echo "[build.sh] 注：RELEASE + L0 与线上已跑通路径完全一致；L1/diag 的 -b/-D 与补丁"
  echo "[build.sh]     来自 config/profiles/<profile>.inc（唯一定义处，见该文件注释）。"
}

# ---------------------------------------------------------------------------
# FV 尺寸预算（ARCHITECTURE F5）
#   事实：FVMAIN_COMPACT 总量 7,340,032 B，已用 6,043,904 B，余量 1,296,128 B。
#   规则：余量 < 64 KiB → WARN（DEBUG 构建必读）；余量 <= 0 或日志出现
#         "does not fit"/"No space left" → FAIL（退出码 4）。
# ---------------------------------------------------------------------------
fv_budget_check() {
  local log="$1"
  local append="${2:-no-append}"   # 只有"本轮自己创建的日志"才允许追加
  if [ ! -f "$log" ]; then
    # fail-closed：拿不到日志就无法核验尺寸纪律，不能当"通过"
    echo "[build.sh] [FAIL] 日志不存在，无法核验 FV 余量：$log" >&2
    exit 4
  fi
  local py
  py="$(resolve_python)"
  if [ -z "$py" ]; then
    echo "[build.sh] [FAIL] 找不到 python，无法核验 FV 余量（尺寸纪律不能跳过）" >&2
    exit 4
  fi
  local out rc=0
  set +e
  out="$("$py" - "$log" <<'PYEOF'
# -*- coding: utf-8 -*-
"""从 EDK2 构建日志里解析 FV 空间占用，打印余量表；超预算时退出码 4。

只读日志，不做推测：日志里出现什么就报什么，缺 FVMAIN_COMPACT 视为"无法核验"
（fail-closed，因为尺寸纪律是本项目 DEBUG 构建的硬约束）。
"""
import re
import sys

WARN_FREE_BYTES = 64 * 1024          # 余量低于此值告警
OVERFLOW_PATTERNS = (
    "does not fit",
    "No space left",
    "FVMAIN_COMPACT is too small",
)

def main(log_path):
    with open(log_path, "r", encoding="utf-8", errors="replace") as handle:
        text = handle.read()

    rows = re.findall(
        r"^(FV\S+) \[(\d+)%Full\] (\d+) \(0x[0-9a-fA-F]+\) total, "
        r"(\d+) \(0x[0-9a-fA-F]+\) used, (\d+) \(0x[0-9a-fA-F]+\) free",
        text,
        flags=re.MULTILINE,
    )
    overflow = [pat for pat in OVERFLOW_PATTERNS if pat in text]

    print("[FV] FV 空间占用（来源：%s）" % log_path)
    print("[FV] %-18s %12s %12s %12s %8s %8s" % ("FV", "总量(B)", "已用(B)", "余量(B)", "占用", "结论"))
    free_by_name = {}
    failed = False
    for name, pct, total, used, free in rows:
        total_i, used_i, free_i = int(total), int(used), int(free)
        if free_i != total_i - used_i or free_i <= 0:
            verdict = "FAIL"
            failed = True
        elif free_i < WARN_FREE_BYTES:
            verdict = "WARN"
        else:
            verdict = "OK"
        free_by_name[name] = free_i
        print("[FV] %-18s %12d %12d %12d %7s%% %8s" % (name, total_i, used_i, free_i, pct, verdict))

    compact_free = free_by_name.get("FVMAIN_COMPACT")
    if compact_free is None:
        print("[FV] [FAIL] 日志里没有 FVMAIN_COMPACT 的占用行：无法核验尺寸预算（fail-closed）")
        failed = True
    elif compact_free < WARN_FREE_BYTES:
        print("[FV] [WARN] FVMAIN_COMPACT 余量 %d B < 64 KiB：再打日志/加断言就可能溢出，"
              "DEBUG 变体必须绑定更小的 profile" % compact_free)
    if overflow:
        print("[FV] [FAIL] 日志出现溢出迹象：%s" % ", ".join(overflow))
        failed = True

    if failed:
        print("[FV] 结论：超出尺寸预算 —— 请改用更小的 profile（L1/L2/L3/L4）后重试")
        return 4
    print("[FV] 结论：尺寸预算通过")
    return 0

if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))
PYEOF
)"
  rc=$?
  set -e
  printf '%s\n' "$out"
  if [ "$append" = "append" ] && [ -n "${LOG_PATH:-}" ] && [ -f "$LOG_PATH" ]; then
    # 只在 --exec 构建后追加：此时 $LOG_PATH 是**本轮自己 tee 出来的日志**。
    # `--check-fv <log>` 模式永远只读（不再改写被检查的日志，见 QA-03）。
    printf '%s\n' "$out" >>"$LOG_PATH"
  fi
  if [ "$rc" -ne 0 ]; then
    die 4 "FV 尺寸预算超限（见上方 [FV] 表）"
  fi
  return 0
}

# ===========================================================================
# 参数解析
# ===========================================================================
while [ $# -gt 0 ]; do
  case "$1" in
    --device)      [ $# -ge 2 ] || die 2 "--device 缺少取值"; DEVICE="$2"; shift 2 ;;
    --device=*)    DEVICE="${1#*=}"; shift ;;
    --profile)     [ $# -ge 2 ] || die 2 "--profile 缺少取值"; PROFILE="$2"; PROFILE_GIVEN=1; shift 2 ;;
    --profile=*)   PROFILE="${1#*=}"; PROFILE_GIVEN=1; shift ;;
    --mode)        [ $# -ge 2 ] || die 2 "--mode 缺少取值"; MODE="$2"; MODE_GIVEN=1; shift 2 ;;
    --mode=*)      MODE="${1#*=}"; MODE_GIVEN=1; shift ;;
    --variant)     [ $# -ge 2 ] || die 2 "--variant 缺少取值"; apply_variant "$2"; shift 2 ;;
    --variant=*)   apply_variant "${1#*=}"; shift ;;
    --define)      [ $# -ge 2 ] || die 2 "--define 缺少取值"; EXTRA_DEFINES="${EXTRA_DEFINES} -D $2"; shift 2 ;;
    --define=*)    EXTRA_DEFINES="${EXTRA_DEFINES} -D ${1#*=}"; shift ;;
    --dsc)         [ $# -ge 2 ] || die 2 "--dsc 缺少取值"; DSC="$2"; shift 2 ;;
    --dsc=*)       DSC="${1#*=}"; shift ;;
    --upstream-dir) [ $# -ge 2 ] || die 2 "--upstream-dir 缺少取值"; UPSTREAM_DIR="$2"; shift 2 ;;
    --upstream-dir=*) UPSTREAM_DIR="${1#*=}"; shift ;;
    --outputdir|--out) [ $# -ge 2 ] || die 2 "$1 缺少取值"; OUTPUTDIR="$2"; shift 2 ;;
    --outputdir=*|--out=*) OUTPUTDIR="${1#*=}"; shift ;;
    --log)         [ $# -ge 2 ] || die 2 "--log 缺少取值"; LOG_PATH="$2"; shift 2 ;;
    --log=*)       LOG_PATH="${1#*=}"; shift ;;
    --no-push)     DO_EXEC=0; NO_PUSH_GIVEN=1; shift ;;
    --exec)        DO_EXEC=1; EXEC_GIVEN=1; shift ;;
    --allow-invalid-img) ALLOW_INVALID_IMG=1; shift ;;
    --no-fv-check) CHECK_FV_AFTER_BUILD=0; shift ;;
    --check-fv)    [ $# -ge 2 ] || die 2 "--check-fv 缺少取值"; CHECK_FV_ONLY="$2"; shift 2 ;;
    --check-fv=*)  CHECK_FV_ONLY="${1#*=}"; shift ;;
    -h|--help)     usage; exit 0 ;;
    *)             die 2 "未知参数：$1（-h 看用法）" ;;
  esac
done

# 只做 FV 预算核验（ci/build_ci.sh 复用同一实现，避免两处阈值漂移）
if [ -n "$CHECK_FV_ONLY" ]; then
  LOG_PATH="$CHECK_FV_ONLY"
  fv_budget_check "$CHECK_FV_ONLY"
  exit 0
fi

# 互斥参数：同时给出直接失败，绝不让"参数顺序"决定结果（QA-04）
if [ "$NO_PUSH_GIVEN" -eq 1 ] && [ "$EXEC_GIVEN" -eq 1 ]; then
  die 2 "--no-push 与 --exec 互斥（--no-push 已是缺省行为，不要同时给）"
fi
if [ -n "$VARIANT" ]; then
  [ "$PROFILE_GIVEN" -eq 0 ] || die 2 "--variant $VARIANT 自带 profile，不能再给 --profile（互斥）"
  [ "$MODE_GIVEN" -eq 0 ] || die 2 "--variant $VARIANT 自带 mode，不能再给 --mode（互斥）"
  PROFILE="$(variant_profile)"
  MODE="$(variant_mode)"
fi

# profile 的默认 mode：只在"没显式 --mode、也没走 --variant"时生效。
# 显式 --mode 永远赢（否则 `--profile L1 --mode DEBUG` 会被 .inc 悄悄改成 RELEASE）。
if [ "$MODE_GIVEN" -eq 0 ] && [ -z "$VARIANT" ]; then
  INC_MODE="$(profile_default_mode)"
  if [ -n "$INC_MODE" ]; then
    MODE="$INC_MODE"
  fi
fi

# --- 参数校验（显式失败，不猜）--------------------------------------------
case "$MODE" in
  RELEASE|DEBUG) : ;;
  *) die 2 "未知 mode：$MODE（允许 RELEASE / DEBUG）" ;;
esac
case "$PROFILE" in
  L0|L1|L2|L3|L4|diag) : ;;
  *) if [ ! -f "$REPO_ROOT/config/profiles/$PROFILE.inc" ]; then
       die 2 "未知 profile：$PROFILE（允许 L0/L1/L2/L3/L4/diag；或自备 config/profiles/$PROFILE.inc）"
     fi ;;
esac

# ---------------------------------------------------------------------------
# 诊断变体 + DEBUG：**只告警，不拦**（决策记录，别改成 die）
#   为什么告警：FVMAIN_COMPACT 余量约 1,296,128 B（L0 形态），DEBUG 很容易撑爆。
#   为什么不拦：将来 L2/L3 裁剪掉 UI 栈之后，DEBUG 也许真装得下；硬拦会把一条
#   可行路径封死，而真正该守的是"产物尺寸"这件事本身 —— 那由 FV 预算门兜底
#   （--exec 构建后必过 fv_budget_check，超限 exit 4）。
# ---------------------------------------------------------------------------
if [ "$MODE" = "DEBUG" ] && [ -n "$(profile_patches)" ]; then
  echo "[build.sh] [WARN] profile $PROFILE 的默认目标不是 DEBUG，但显式给了 --mode DEBUG。" >&2
  echo "[build.sh] [WARN] 现状 FVMAIN_COMPACT 余量只有 1,296,128 B，DEBUG 极可能溢出；" >&2
  echo "[build.sh] [WARN] 构建后仍会过 FV 尺寸预算门（超限 exit 4），不会静默出包。" >&2
fi
[ -n "$DEVICE" ] || die 2 "--device 不能为空"
[ -n "$DSC" ] || DSC="Platform/Oneplus/sm8250/${DEVICE}.dsc"

# 时间戳（UTC，ISO-8601 基本型，避免 Windows 文件名非法字符）
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
[ -n "$OUTPUTDIR" ] || OUTPUTDIR="$REPO_ROOT/artifacts/$STAMP"
[ -n "$LOG_PATH" ] || LOG_PATH="$REPO_ROOT/build.log"

resolve_upstream
build_args
upstream_args

if [ "$DO_EXEC" -eq 0 ]; then
  print_plan
  echo "[build.sh] --no-push：只打印命令，不联网、不拉子模块、不构建、不产生副作用。"
  exit 0
fi

# ===========================================================================
# 真正构建（--exec）
# ===========================================================================
[ -n "$UPSTREAM_DIR" ] || die 5 "探测不到上游 edk2-msm 树：用 --upstream-dir 或 EDK2_MSM_DIR 指定（需含 build.sh 与 Platform/）"
[ -f "$UPSTREAM_DIR/build.sh" ] || die 5 "上游目录缺少 build.sh：$UPSTREAM_DIR"

# ---------------------------------------------------------------------------
# 诊断补丁（profile 声明了 OP8P_PATCHES 才做）
#   放在构建之前、且**先于一切产物操作**：补丁没打上就构建，出来的固件与
#   "诊断变体"这个名字不符，等于白烧一轮真机时间（15–18 分钟）。
#   ci/apply_patches.sh 自己幂等（已应用的补丁 SKIP），所以重复构建安全。
# ---------------------------------------------------------------------------
PROFILE_PATCHES="$(profile_patches)"
if [ -n "$PROFILE_PATCHES" ]; then
  echo "[build.sh] === 应用诊断补丁：$PROFILE_PATCHES ==="
  bash "$REPO_ROOT/ci/apply_patches.sh" --repo "$UPSTREAM_DIR" --profile "$PROFILE" \
    || die 7 "诊断补丁应用失败（profile $PROFILE；见上方 ci/apply_patches.sh 输出）"
fi

mkdir -p "$(dirname "$LOG_PATH")" "$OUTPUTDIR"

{
  echo "==================================================================="
  echo "[build.sh] 时间(UTC)      : $STAMP"
  echo "[build.sh] 设备           : $DEVICE"
  echo "[build.sh] profile/mode   : $PROFILE / $MODE"
  echo "[build.sh] 上游 edk2-msm  : $UPSTREAM_DIR"
  echo "[build.sh] ① 上游封装命令 : bash ./build.sh ${UPSTREAM_ARGS[*]}"
  echo "[build.sh] ② BaseTools 命令: build ${BUILD_ARGS[*]}"
  echo "==================================================================="
} | tee "$LOG_PATH"

echo "[build.sh] === 构建开始：$DEVICE / $PROFILE / $MODE ==="
set +e
(
  cd "$UPSTREAM_DIR"
  bash ./build.sh "${UPSTREAM_ARGS[@]}"
) 2>&1 | tee -a "$LOG_PATH" | tail -n 150
BUILD_RC="${PIPESTATUS[0]}"
set -e
if [ "$BUILD_RC" -ne 0 ]; then
  die 3 "上游构建失败（rc=$BUILD_RC），完整日志见 $LOG_PATH"
fi

echo "[build.sh] === 产物 ==="
shopt -s nullglob
PRODUCED=("$UPSTREAM_DIR"/boot-*.img)
shopt -u nullglob
if [ "${#PRODUCED[@]}" -eq 0 ]; then
  die 3 "构建返回 0 但没有产出 boot-*.img（日志见 $LOG_PATH）"
fi
for img in "${PRODUCED[@]}"; do
  size="$(wc -c <"$img" | tr -d ' ')"
  echo "[build.sh]   $(basename "$img")  ${size} B"
done

# ---------------------------------------------------------------------------
# 结构校验 —— **硬门，且逐份校验**（QA-02 / Q2-02）
#   产物封装不合法就没有任何理由占一轮真机时间（15–18 分钟）。校验失败默认
#   `exit 6`；只有显式 `--allow-invalid-img` 才降级为告警（并打印醒目提示）。
#
#   两次踩过的坑，这里写死：
#     ① 只校验第一份产物（`PRODUCED[0]`）→ 一次产多份时坏包会漏检；
#     ② 先复制到输出目录再校验 → 坏包已经进了交付目录。
#   现在：**先逐份校验，全部通过才复制**。
#
#   刻意**不 pin 固件长度**（`--expect-firmware-size`）：DEBUG 变体与裁剪 profile
#   会让固件长度变化，那是合法的。固件长度 7,340,176 B 只作为"历史产物回归"
#   约束在 tests/ 里断言，不进入构建门。
# ---------------------------------------------------------------------------
VALIDATOR="$REPO_ROOT/scripts/validate_img.py"
[ -f "$VALIDATOR" ] || die 6 "缺少结构校验器：$VALIDATOR（没有它就无法保证产物可用）"
py="$(resolve_python)"
[ -n "$py" ] || die 6 "找不到 python，无法执行结构校验（尺寸/封装纪律不允许静默跳过）"

INVALID=()
for img in "${PRODUCED[@]}"; do
  echo "[build.sh] --- 结构校验：$(basename "$img") ---"
  if ! "$py" "$VALIDATOR" "$img" --expect-ramdisk-size 1; then
    INVALID+=("$(basename "$img")")
  fi
done

if [ "${#INVALID[@]}" -gt 0 ]; then
  if [ "$ALLOW_INVALID_IMG" -eq 1 ]; then
    echo ""
    echo "[build.sh] !!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
    echo "[build.sh] !!! [WARN] --allow-invalid-img：结构校验未通过，仍继续执行。"
    echo "[build.sh] !!!        未通过的产物：${INVALID[*]}"
    echo "[build.sh] !!!        这些产物**不可**用于真机 fastboot boot，只可用于排查打包链。"
    echo "[build.sh] !!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
    echo ""
  else
    die 6 "以下产物结构校验未通过：${INVALID[*]}。不符合已实测封装契约（gzip 固件 + 附加 DTB + 1 B ramdisk）；若确需继续，请显式加 --allow-invalid-img"
  fi
fi

echo "[build.sh] === 全部产物结构校验通过，复制到输出目录 ==="
for img in "${PRODUCED[@]}"; do
  if [ "$(cd "$(dirname "$img")" && pwd)" != "$OUTPUTDIR" ]; then
    cp -f "$img" "$OUTPUTDIR/"
    echo "[build.sh]   -> $OUTPUTDIR/$(basename "$img")"
  fi
done

if [ "$CHECK_FV_AFTER_BUILD" -eq 1 ]; then
  echo "[build.sh] === FV 尺寸预算 ==="
  fv_budget_check "$LOG_PATH" append
fi

echo "[build.sh] 完成。产物目录：$OUTPUTDIR"
echo "[build.sh] 下一步（真机，只读引导）：fastboot boot <img>；卡死长按 电源+音量上 12 秒。"
exit 0
