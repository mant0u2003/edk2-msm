#!/usr/bin/env bash
# =============================================================================
# woa_op8p — CI 构建逻辑（由 .github/workflows/build.yml 调用）
#
# 为什么逻辑放在这里而不是 workflow 里：
#   改 CI 行为不需要 workflows 权限；fork 者也能在本地原样跑一遍。
#
# 四件已解决的真实障碍（PRD §1.3，`事实`）在这里固化，不允许回退：
#   ① 去掉 WineHQ 依赖（Ubuntu 24.04 上 WineHQ 源不可用；平台已 USE_IASL=true）
#   ② 必须拉子模块（否则找不到 edk2 / edk2-platforms / SimpleInit）
#   ③ 移除 simple-init gen-rootfs-source.sh 的 -Werror
#   ④ BaseTools 用 gcc-12 编译（Pccts/dlg/main.c 的 C23 空参数语义问题）
#
# 用法
# usage:begin
#   bash ci/build_ci.sh [device] [--device <d>] [--profile L0..L4|diag]
#                       [--mode RELEASE|DEBUG] [--upstream-dir <dir>]
#                       [--skip-deps] [--no-fv-check]
# usage:end
#
# 退出码
#   0  成功
#   2  参数错误
#   3  构建失败 / 未产出 *.img
#   4  FV 尺寸预算超限（尺寸纪律）
#   6  产物结构校验未通过（构建硬门，来自 scripts/build.sh）
# =============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

DEVICE="instantnoodlep"
PROFILE="L0"
MODE="RELEASE"
UPSTREAM_DIR="${EDK2_MSM_DIR:-}"
SKIP_DEPS=0
FV_CHECK=1

usage() {
  sed -n '/^# usage:begin$/,/^# usage:end$/p' "${BASH_SOURCE[0]}" \
    | sed '1d;$d' | sed 's/^# \{0,1\}//'
}

die() {
  local code="$1"
  shift
  echo "[ci] [FAIL] $*" >&2
  exit "$code"
}

# 位置参数兼容旧调用：`bash ci/build_ci.sh instantnoodlep`
if [ $# -gt 0 ] && [ "${1#-}" = "$1" ]; then
  DEVICE="$1"
  shift
fi

while [ $# -gt 0 ]; do
  case "$1" in
    --device)       [ $# -ge 2 ] || die 2 "--device 缺少取值"; DEVICE="$2"; shift 2 ;;
    --device=*)     DEVICE="${1#*=}"; shift ;;
    --profile)      [ $# -ge 2 ] || die 2 "--profile 缺少取值"; PROFILE="$2"; shift 2 ;;
    --profile=*)    PROFILE="${1#*=}"; shift ;;
    --mode)         [ $# -ge 2 ] || die 2 "--mode 缺少取值"; MODE="$2"; shift 2 ;;
    --mode=*)       MODE="${1#*=}"; shift ;;
    --upstream-dir) [ $# -ge 2 ] || die 2 "--upstream-dir 缺少取值"; UPSTREAM_DIR="$2"; shift 2 ;;
    --upstream-dir=*) UPSTREAM_DIR="${1#*=}"; shift ;;
    --skip-deps)    SKIP_DEPS=1; shift ;;
    --no-fv-check)  FV_CHECK=0; shift ;;
    -h|--help)      usage; exit 0 ;;
    *)              die 2 "未知参数：$1（-h 看用法）" ;;
  esac
done

case "$MODE" in
  RELEASE|DEBUG) : ;;
  *) die 2 "未知 --mode：$MODE（允许 RELEASE / DEBUG）" ;;
esac
case "$PROFILE" in
  # diag = 诊断变体（RELEASE + 补丁 0001/0002），定义见 config/profiles/diag.inc。
  # 补丁由 scripts/build.sh 在构建前调用 ci/apply_patches.sh 应用（幂等），
  # 本脚本只负责把 profile 原样透传，不自己解析 .inc（避免两处真源）。
  L0|L1|L2|L3|L4|diag) : ;;
  *) [ -f "$REPO_ROOT/config/profiles/$PROFILE.inc" ] || die 2 "未知 --profile：$PROFILE（允许 L0/L1/L2/L3/L4/diag；或自备 config/profiles/$PROFILE.inc）" ;;
esac

# 上游 edk2-msm 树：默认仓库根（线上 CI 的形态就是把 build.sh 放在仓库根），
# 也允许 vendor/edk2-msm 子目录或 --upstream-dir 显式指定。
if [ -z "$UPSTREAM_DIR" ]; then
  for candidate in "$REPO_ROOT" "$REPO_ROOT/vendor/edk2-msm"; do
    if [ -f "$candidate/build.sh" ] && [ -d "$candidate/Platform" ]; then
      UPSTREAM_DIR="$candidate"
      break
    fi
  done
fi
[ -n "$UPSTREAM_DIR" ] || die 2 "探测不到上游 edk2-msm 树（需含 build.sh 与 Platform/）：用 --upstream-dir 或 EDK2_MSM_DIR 指定"
UPSTREAM_DIR="$(cd "$UPSTREAM_DIR" && pwd)"
[ -f "$UPSTREAM_DIR/build.sh" ] || die 2 "上游目录缺少 build.sh：$UPSTREAM_DIR"

LOG_PATH="$REPO_ROOT/build.log"
OUTPUTDIR="$REPO_ROOT/artifacts/$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$OUTPUTDIR"

echo "==================================================================="
echo "[ci] 设备 / profile / mode : $DEVICE / $PROFILE / $MODE"
echo "[ci] 上游 edk2-msm         : $UPSTREAM_DIR"
echo "[ci] 日志                  : $LOG_PATH"
echo "[ci] 产物目录              : $OUTPUTDIR"
echo "==================================================================="

# --- 1. 依赖（刻意不含 WineHQ；工具链版本与已跑通记录一致）------------------
if [ "$SKIP_DEPS" -eq 0 ]; then
  echo "=== 1. 安装依赖（无 WineHQ）==="
  if command -v sudo >/dev/null 2>&1; then
    # 2026-12-16: GitHub runner 镜像自带的 packages.microsoft.com 源会偶发 403/"no longer signed"
    # （实测 run #33：E: Failed to fetch .../packages.microsoft.com/ubuntu/24.04/prod/... 403 Forbidden），
    # 使 apt-get update 直接 rc=100。这里做两级容错：先移除 microsoft/azure 源再重试；仍失败则告警继续
    # （install 若真缺包会失败并打印明确的缺包名，不会被这里掩盖）。
    if ! sudo apt-get update -qq; then
      echo "[ci] [WARN] apt-get update 失败（坏源），移除 microsoft/azure 源后重试" >&2
      sudo rm -f /etc/apt/sources.list.d/*microsoft* /etc/apt/sources.list.d/*azure* 2>/dev/null || true
      sudo apt-get update -qq || echo "[ci] [WARN] apt-get update 仍失败：继续尝试用已有包列表安装" >&2
    fi
    sudo apt-get install -y -qq \
      build-essential uuid-dev iasl git nasm \
      gcc-aarch64-linux-gnu abootimg \
      python3 python3-pil python3-git python-is-python3 \
      gettext p7zip-full device-tree-compiler clang llvm lld \
      bc cpio gcc-12 g++-12
  else
    echo "[ci] [WARN] 没有 sudo，跳过 apt 安装（--skip-deps 等价行为）"
  fi
else
  echo "=== 1. 跳过依赖安装（--skip-deps）==="
fi

# --- 2. 子模块（障碍②：不拉子模块会找不到 EDK2/edk2-platforms/SimpleInit）---
echo "=== 2. 同步子模块 ==="
if [ -d "$UPSTREAM_DIR/.git" ] || git -C "$UPSTREAM_DIR" rev-parse --git-dir >/dev/null 2>&1; then
  git -C "$UPSTREAM_DIR" submodule sync --recursive
  git -C "$UPSTREAM_DIR" submodule update --init --recursive
  git -C "$UPSTREAM_DIR" submodule status | head -10 || true
  git -C "$UPSTREAM_DIR" rev-parse --short HEAD || true
else
  echo "[ci] [WARN] 上游目录不是 git 仓库，跳过子模块同步（本地快照模式）"
fi

# --- 3. BaseTools 用 gcc-12（障碍④：C23 空参数列表语义）--------------------
echo "=== 3. BaseTools 用 gcc-12 ==="
if command -v gcc-12 >/dev/null 2>&1; then
  if command -v sudo >/dev/null 2>&1; then
    sudo ln -sf /usr/bin/gcc-12 /usr/local/bin/gcc
    sudo ln -sf /usr/bin/g++-12 /usr/local/bin/g++
    sudo ln -sf /usr/bin/gcc-12 /usr/local/bin/cc
  else
    echo "[ci] [WARN] 没有 sudo，无法切换 /usr/local/bin/gcc；若 BaseTools 编译失败请手动切换"
  fi
  gcc --version | head -1
else
  echo "[ci] [WARN] 未找到 gcc-12；BaseTools 可能因 C23 语义编译失败（障碍④）"
fi

# --- 4. 放宽 simple-init 的 -Werror（障碍③）--------------------------------
echo "=== 4. 移除 gen-rootfs-source.sh 的 -Werror ==="
SIMPLE_INIT_SCRIPT="$UPSTREAM_DIR/GPLDrivers/Library/SimpleInit/scripts/gen-rootfs-source.sh"
if [ -f "$SIMPLE_INIT_SCRIPT" ]; then
  sed -i 's/-Werror//g' "$SIMPLE_INIT_SCRIPT"
  echo "[ci] 已处理：$SIMPLE_INIT_SCRIPT"
else
  echo "[ci] 该文件不存在，跳过（可能已被上游修复或路径变更）：$SIMPLE_INIT_SCRIPT"
fi

# --- 5. 工具链版本（写进日志，便于复现对照）--------------------------------
echo "=== 5. 工具链 ==="
aarch64-linux-gnu-gcc --version 2>/dev/null | head -1 || echo "[ci] [WARN] 缺 aarch64-linux-gnu-gcc"
clang --version 2>/dev/null | head -1 || echo "[ci] [WARN] 缺 clang"
iasl -v 2>/dev/null | head -3 || echo "[ci] [WARN] 缺 iasl"
nasm -v 2>/dev/null || echo "[ci] [WARN] 缺 nasm"

# --- 6. 构建（命令真源 = scripts/build.sh）--------------------------------
echo "=== 6. 构建 $DEVICE（profile=$PROFILE, mode=$MODE）==="
set +e
bash "$REPO_ROOT/scripts/build.sh" \
  --device "$DEVICE" \
  --profile "$PROFILE" \
  --mode "$MODE" \
  --upstream-dir "$UPSTREAM_DIR" \
  --outputdir "$OUTPUTDIR" \
  --log "$LOG_PATH" \
  --exec
BUILD_RC=$?
set -e
if [ "$BUILD_RC" -ne 0 ]; then
  case "$BUILD_RC" in
    4)
      echo "[ci] [FAIL] FV 尺寸预算超限：DEBUG 变体必须改用更小的 profile（L1/L2/L3/L4）"
      exit 4
      ;;
    6)
      echo "[ci] [FAIL] 产物结构校验未通过（构建硬门）：这类 img 不接受，也不上传。"
      echo "[ci]        先查打包链（kernel 段 = gzip(固件) + DTB），不要占真机时间。"
      exit 6
      ;;
    *)
      echo "[ci] [FAIL] 构建失败（rc=$BUILD_RC），最后 80 行日志："
      tail -n 80 "$LOG_PATH" || true
      exit 3
      ;;
  esac
fi

# --- 7. 产物清单 -----------------------------------------------------------
echo "=== 7. 产物 ==="
shopt -s nullglob
IMAGES=("$OUTPUTDIR"/*.img)
shopt -u nullglob
if [ "${#IMAGES[@]}" -eq 0 ]; then
  echo "[ci] [FAIL] 没有产出任何 *.img"
  exit 3
fi
for img in "${IMAGES[@]}"; do
  echo "[ci] $(basename "$img")  $(wc -c <"$img" | tr -d ' ') B  sha256=$(sha256sum "$img" | cut -d' ' -f1)"
done

# --- 8. FV 余量（尺寸纪律，ARCHITECTURE F5）-------------------------------
#  阈值实现在 scripts/build.sh 的 --check-fv 模式里（单一实现，避免两处漂移）；
#  超预算时该模式退出码 4，本脚本原样上抛。
echo "=== 8. FV 余量（尺寸纪律）==="
if [ "$FV_CHECK" -eq 1 ]; then
  set +e
  bash "$REPO_ROOT/scripts/build.sh" --check-fv "$LOG_PATH"
  FV_RC=$?
  set -e
  if [ "$FV_RC" -eq 4 ]; then
    echo "[ci] [FAIL] FV 尺寸预算超限：DEBUG 变体必须改用更小的 profile（L1/L2/L3/L4）"
    exit 4
  elif [ "$FV_RC" -ne 0 ]; then
    echo "[ci] [FAIL] FV 余量核验异常（rc=$FV_RC）"
    exit 4
  fi
else
  echo "[ci] 已跳过（--no-fv-check）"
fi

echo "=== 完成：$DEVICE / $PROFILE / $MODE ==="
echo "[ci] 下一步（真机，只读引导）：fastboot boot <img>；卡死长按 电源+音量上 12 秒。"
exit 0
