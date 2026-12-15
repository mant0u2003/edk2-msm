#!/usr/bin/env bash
# =============================================================================
# ci/apply_patches.sh — 把 patches/*.patch 按序打到上游 edk2-msm 树上
#
# 定位
#   补丁是**有序序列**（0001 → 0002 …）：后面的补丁可能依赖前面引入的目录/宏。
#   所以本脚本永远是"按文件名排序、逐个应用"，不做并行、不做挑拣。
#
# 为什么要有 --dry-run 而不是只做 git apply --check
#   `git apply --check 0002` 在**干净的**上游树上可能通过、也可能不通过，取决于
#   0002 的上下文是否被 0001 改过。只对干净树做 check 会漏掉"顺序应用时才失败"的情况。
#   因此 --dry-run 的语义是：**在临时副本里真的按序应用一遍**，然后报告结果，
#   对真实工作树没有任何副作用（行数、文件、index 都不动）。
#
# 幂等
#   每个补丁先用 `git apply --reverse --check` 判定"是否已经打过"：
#     - 已打过 → 跳过（打印 SKIP，不算失败）
#     - 未打过 → `git apply --check` 后应用
#   因此 CI 重跑、本地连跑两次都不会把补丁打成两遍。
#
# 退出码
#   0  全部补丁已就位（含"本来就已就位"）
#   2  参数错误（互斥参数、未知取值、缺少取值）
#   5  上游树不存在 / 不是 git 仓库 / 缺少 patches 目录
#   7  某个补丁 `git apply --check` 失败，或应用失败（**立即停止**，不继续打后面的）
#
# usage:begin
#   bash ci/apply_patches.sh [--repo <edk2-msm 根>] [--patches-dir <目录>]
#                            [--profile <名字>] [--list | --dry-run | --apply]
#                            [-h|--help]
#
#   --repo        上游树根（默认取 $EDK2_MSM_DIR，否则 <仓库根>/.upstream/edk2-msm）
#   --patches-dir 补丁目录（默认 <仓库根>/patches）
#   --profile     只应用 config/profiles/<名字>.inc 里 OP8P_PATCHES 指定的子集；
#                 不给则应用目录下全部 *.patch
#   --list        只列补丁（名字 + 针对的上游 commit + 首行目的），退出 0
#   --dry-run     在临时副本里按序试打一遍，报告"会应用/会跳过"，退出 0/7
#   --apply       真正写入 --repo（默认行为）
#   --list 与 --dry-run 互斥；三者都给时退出码 2。
# usage:end
# =============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

UPSTREAM_DIR="${EDK2_MSM_DIR:-}"
PATCHES_DIR="$REPO_ROOT/patches"
PROFILE=""
MODE="apply"          # apply | dry-run | list
MODE_GIVEN=""
RC_PATCH_FAIL=7

usage() {
  sed -n '/^# usage:begin$/,/^# usage:end$/p' "${BASH_SOURCE[0]}" \
    | sed '1d;$d' | sed 's/^# \{0,1\}//'
}

die() {
  local code="$1"
  shift
  echo "[apply_patches] [FAIL] $*" >&2
  exit "$code"
}

set_mode() {
  local wanted="$1"
  if [ -n "$MODE_GIVEN" ] && [ "$MODE_GIVEN" != "$wanted" ]; then
    die 2 "--list / --dry-run / --apply 互斥（已给 $MODE_GIVEN，又给 $wanted）"
  fi
  MODE="$wanted"
  MODE_GIVEN="$wanted"
}

# 补丁头里的 meta 字段（缺失时如实返回"未知"并在括号里说明，不猜、不留空白）
patch_meta() {
  local file="$1"
  local key="$2"
  local value
  value="$(sed -n "s/^# *$key *: *//p" "$file" | head -n 1)"
  if [ -z "$value" ]; then
    echo "未知（补丁头缺 $key）"
    return 0
  fi
  echo "$value"
}

collect_patches() {
  local -a found=()
  local file
  shopt -s nullglob
  local all=("$PATCHES_DIR"/*.patch)
  shopt -u nullglob
  if [ "${#all[@]}" -eq 0 ]; then
    die 5 "补丁目录里没有 *.patch：$PATCHES_DIR"
  fi

  if [ -z "$PROFILE" ]; then
    PATCHES=("${all[@]}")
    return 0
  fi

  local inc="$REPO_ROOT/config/profiles/$PROFILE.inc"
  [ -f "$inc" ] || die 5 "profile 定义不存在：$inc（允许 config/profiles/*.inc）"
  # 只取 OP8P_PATCHES，不执行整个 .inc（避免把构建变量带进本脚本）
  local wanted
  wanted="$(sed -n 's/^OP8P_PATCHES="\(.*\)"$/\1/p' "$inc" | head -n 1)"
  if [ -z "$wanted" ]; then
    PATCHES=("${all[@]}")
    return 0
  fi
  local name
  for name in $wanted; do
    file="$PATCHES_DIR/$name.patch"
    if [ ! -f "$file" ]; then
      # 允许 OP8P_PATCHES 里写不存在的名字但不静默：这是"配置与交付脱节"
      die 5 "profile $PROFILE 指定的补丁不存在：$file"
    fi
    found+=("$file")
  done
  PATCHES=("${found[@]}")
}

list_patches() {
  local file
  echo "[apply_patches] 补丁目录：$PATCHES_DIR"
  for file in "${PATCHES[@]}"; do
    echo "[apply_patches] ---"
    echo "[apply_patches] 文件    : $(basename "$file")"
    echo "[apply_patches] 上游提交: $(patch_meta "$file" "upstream_commit")"
    echo "[apply_patches] 目的    : $(sed -n 's/^# 目的：//p' "$file" | head -n 1)"
  done
  echo "[apply_patches] 合计 ${#PATCHES[@]} 个补丁"
}

# 判定一个补丁在 $1 指定的仓库里的状态
#   输出：applied / pending / broken:<消息>
patch_state() {
  local repo="$1"
  local file="$2"
  local out
  if git -C "$repo" apply --reverse --check "$file" >/dev/null 2>&1; then
    echo "applied"
    return 0
  fi
  if out="$(git -C "$repo" apply --check "$file" 2>&1)"; then
    echo "pending"
    return 0
  fi
  printf 'broken:%s\n' "$out"
  return 0
}

apply_all() {
  local repo="$1"
  local verb="$2"        # "应用" 或 "试应用"
  local file state
  for file in "${PATCHES[@]}"; do
    state="$(patch_state "$repo" "$file")"
    case "$state" in
      applied)
        echo "[apply_patches] SKIP  $(basename "$file") —— 已应用（--reverse --check 通过）"
        ;;
      pending)
        echo "[apply_patches] ${verb}  $(basename "$file")"
        if ! git -C "$repo" apply "$file"; then
          echo "[apply_patches] [FAIL] 应用失败：$(basename "$file")" >&2
          exit "$RC_PATCH_FAIL"
        fi
        ;;
      *)
        # broken 分支：把 --check 的原始输出原样打出来，别只给一句"失败"
        echo "[apply_patches] [FAIL] --check 未通过：$(basename "$file")" >&2
        echo "[apply_patches] [FAIL] 上游提交：$(patch_meta "$file" "upstream_commit")" >&2
        printf '%s\n' "${state#broken:}" >&2
        exit "$RC_PATCH_FAIL"
        ;;
    esac
  done
}

dry_run_all() {
  local scratch
  scratch="$(mktemp -d "${TMPDIR:-/tmp}/op8p-patchcheck-XXXXXX")"
  # 清理必须"尽力而为"：CI 里有 rm 包装器（safe-delete）会拒绝某些路径形态，
  # 那不该把一次成功的 dry-run 变成一个失败的退出码。
  # shellcheck disable=SC2064  # 这里就是要立刻展开 scratch
  trap "rm -rf '$scratch' >/dev/null 2>&1 || true" EXIT

  # 只复制 git 元数据需要的部分：补丁只读文件内容，不需要历史
  git -C "$UPSTREAM_DIR" archive --format=tar HEAD 2>/dev/null | tar -x -C "$scratch" \
    || die 5 "无法导出上游树快照（需要是 git 仓库且 HEAD 可读）：$UPSTREAM_DIR"
  git -C "$scratch" init -q
  git -C "$scratch" add -A >/dev/null 2>&1 || true

  echo "[apply_patches] dry-run：在临时快照里按序试打（真实工作树不动）"
  echo "[apply_patches] 快照    ：$scratch"
  apply_all "$scratch" "会应用"
  echo "[apply_patches] dry-run 结论：${#PATCHES[@]} 个补丁可全部就位"
}

# ===========================================================================
# 参数解析
# ===========================================================================
while [ $# -gt 0 ]; do
  case "$1" in
    --repo)        [ $# -ge 2 ] || die 2 "--repo 缺少取值"; UPSTREAM_DIR="$2"; shift 2 ;;
    --repo=*)      UPSTREAM_DIR="${1#*=}"; shift ;;
    --patches-dir) [ $# -ge 2 ] || die 2 "--patches-dir 缺少取值"; PATCHES_DIR="$2"; shift 2 ;;
    --patches-dir=*) PATCHES_DIR="${1#*=}"; shift ;;
    --profile)     [ $# -ge 2 ] || die 2 "--profile 缺少取值"; PROFILE="$2"; shift 2 ;;
    --profile=*)   PROFILE="${1#*=}"; shift ;;
    --list)        set_mode list; shift ;;
    --dry-run)     set_mode dry-run; shift ;;
    --apply)       set_mode apply; shift ;;
    -h|--help)     usage; exit 0 ;;
    *)             die 2 "未知参数：$1（-h 看用法）" ;;
  esac
done

[ -d "$PATCHES_DIR" ] || die 5 "补丁目录不存在：$PATCHES_DIR"

collect_patches

if [ "$MODE" = "list" ]; then
  list_patches
  exit 0
fi

# 默认上游树：$EDK2_MSM_DIR > <仓库根>/.upstream/edk2-msm
if [ -z "$UPSTREAM_DIR" ]; then
  if [ -d "$REPO_ROOT/.upstream/edk2-msm" ]; then
    UPSTREAM_DIR="$REPO_ROOT/.upstream/edk2-msm"
  else
    die 5 "找不到上游树：用 --repo 或 EDK2_MSM_DIR 指定（默认尝试 .upstream/edk2-msm）"
  fi
fi
[ -d "$UPSTREAM_DIR" ] || die 5 "上游树不存在：$UPSTREAM_DIR"
UPSTREAM_DIR="$(cd "$UPSTREAM_DIR" && pwd)"
git -C "$UPSTREAM_DIR" rev-parse --git-dir >/dev/null 2>&1 \
  || die 5 "上游树不是 git 仓库（git apply 需要 index 才能判定幂等）：$UPSTREAM_DIR"

if [ "$MODE" = "dry-run" ]; then
  dry_run_all
  exit 0
fi

apply_all "$UPSTREAM_DIR" "应用"
echo "[apply_patches] 结论：${#PATCHES[@]} 个补丁已就位（重复执行会全部 SKIP）"
exit 0
