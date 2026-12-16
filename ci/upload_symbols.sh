#!/usr/bin/env bash
# =============================================================================
# woa_op8p — 符号包收集与打包（T02：没有符号包，"地址→函数"永远做不到）
#
# 为什么存在
#   现有 CI 只上传 `build.log` 与 `./*.img`（ARCHITECTURE F6）。没有
#   `Build/**/*.map` + `*.dll`，`scripts/symbolize.py` 就没有输入，M1 的
#   "崩在哪个函数"永远只能靠猜。
#
# 它收集什么（四类，缺一不可）
#   1) `Build/**/AARCH64/**/*.dll`  —— PE/COFF 镜像（llvm-symbolizer 的 --obj）
#   2) `Build/**/*.map`             —— 符号表（module + offset → 符号）
#   3) `FV/*.fd`                    —— 固件卷（核对镜像与 FV 的对应关系）
#   4) `Guid.xref`                  —— GUID ↔ 模块名对照（读转储里的模块路径用）
#
# 体积纪律（ARCHITECTURE U3："符号包体积待测"）
#   - 默认**不在 CI 上传**（workflow 输入 `upload_symbols` 默认 false）；
#   - 本脚本无论何时都打印压缩前/后体积；
#   - 超过 100 MB 打印**醒目告警**（不失败）：告警的用途是让维护者决定
#     走 artifact 还是 Release，而不是让 CI 红掉。
#
# usage:begin
#   bash ci/upload_symbols.sh [--build-dir Build] [--log build.log]
#                             [--out symbols.zip] [--device instantnoodlep]
#                             [--variant v1] [--mode RELEASE]
#                             [--max-mb 100] [--allow-empty] [-h|--help]
#
#   --allow-empty   收集到 0 个文件也返回 0（默认返回 4，让"配置不对"立刻可见）
# usage:end
#
# 退出码
#   0  成功（可能带体积告警）
#   2  参数错误
#   4  没有收集到任何符号文件（且未给 --allow-empty）
#   5  打包失败（python/zipfile 不可用）
# =============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLI_VERSION="upload_symbols.sh 1.0"

BUILD_DIR="Build"
LOG_PATH="build.log"
OUT_PATH="symbols.zip"
DEVICE="instantnoodlep"
VARIANT="v1"
MODE="RELEASE"
MAX_MB=100
ALLOW_EMPTY=0

usage() {
  sed -n '/^# usage:begin$/,/^# usage:end$/p' "${BASH_SOURCE[0]}" \
    | sed '1d;$d' | sed 's/^# \{0,1\}//'
}

die() {
  local code="$1"
  shift
  echo "[symbols] [FAIL] $*" >&2
  exit "$code"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --build-dir)  [ $# -ge 2 ] || die 2 "--build-dir 缺少取值"; BUILD_DIR="$2"; shift 2 ;;
    --build-dir=*) BUILD_DIR="${1#*=}"; shift ;;
    --log)        [ $# -ge 2 ] || die 2 "--log 缺少取值"; LOG_PATH="$2"; shift 2 ;;
    --log=*)      LOG_PATH="${1#*=}"; shift ;;
    --out)        [ $# -ge 2 ] || die 2 "--out 缺少取值"; OUT_PATH="$2"; shift 2 ;;
    --out=*)      OUT_PATH="${1#*=}"; shift ;;
    --device)     [ $# -ge 2 ] || die 2 "--device 缺少取值"; DEVICE="$2"; shift 2 ;;
    --device=*)   DEVICE="${1#*=}"; shift ;;
    --variant)    [ $# -ge 2 ] || die 2 "--variant 缺少取值"; VARIANT="$2"; shift 2 ;;
    --variant=*)  VARIANT="${1#*=}"; shift ;;
    --mode)       [ $# -ge 2 ] || die 2 "--mode 缺少取值"; MODE="$2"; shift 2 ;;
    --mode=*)     MODE="${1#*=}"; shift ;;
    --max-mb)     [ $# -ge 2 ] || die 2 "--max-mb 缺少取值"; MAX_MB="$2"; shift 2 ;;
    --max-mb=*)   MAX_MB="${1#*=}"; shift ;;
    --allow-empty) ALLOW_EMPTY=1; shift ;;
    -h|--help)    usage; exit 0 ;;
    *)            die 2 "未知参数：$1（-h 看用法）" ;;
  esac
done

case "$MAX_MB" in
  ''|*[!0-9]*) die 2 "--max-mb 必须是整数：$MAX_MB" ;;
esac

echo "==================================================================="
echo "[symbols] 设备 / 变体 / 模式 : $DEVICE / $VARIANT / $MODE"
echo "[symbols] build 目录          : $BUILD_DIR"
echo "[symbols] 构建日志            : $LOG_PATH"
echo "[symbols] 输出                : $OUT_PATH"
echo "[symbols] 体积告警阈值        : ${MAX_MB} MB（只告警，不失败）"
echo "==================================================================="

# --- 1. 真实目录树（诊断用）--------------------------------------------------
# 构建目录结构在不同 EDK2 分支/工具链下差别很大；先把它打出来，比事后猜快得多。
echo "=== 1. Build 目录树（maxdepth 4，最多 40 行）==="
if [ -d "$BUILD_DIR" ]; then
  find "$BUILD_DIR" -maxdepth 4 -type d | sort | head -40
  total_dirs="$(find "$BUILD_DIR" -maxdepth 4 -type d | wc -l | tr -d ' ')"
  echo "[symbols] 目录数（maxdepth 4）：$total_dirs"
else
  echo "[symbols] [WARN] 没有构建目录：$BUILD_DIR（在仓库根之外？用 --build-dir 指定）"
fi

# --- 2. 收集 ----------------------------------------------------------------
echo "=== 2. 收集符号文件 ==="
LIST_FILE="$(mktemp -t op8p-symbols-list-XXXXXX)"
# 清理失败**不得**改写脚本的退出码：EXIT trap 的最后一条命令若返回非 0，
# bash 会把整个脚本的退出码改成它（曾在 Windows 的 rm 包装器下踩到，rc=4 变成 1）。
trap 'rm -f "$LIST_FILE" >/dev/null 2>&1 || true' EXIT

collect() {
  local label="$1"
  shift
  local before after found
  before="$(wc -l <"$LIST_FILE" | tr -d ' ')"
  # shellcheck disable=SC2068  # 这里刻意让 find 的参数原样展开
  find "$@" 2>/dev/null >>"$LIST_FILE" || true
  after="$(wc -l <"$LIST_FILE" | tr -d ' ')"
  found=$((after - before))
  printf '[symbols] %-28s %6d 个\n' "$label" "$found"
}

if [ -d "$BUILD_DIR" ]; then
  # *.dll 按"全 Build 树"收，不写死 `Build/**/AARCH64/**` 路径：EDK2 的镜像只出现在
  # <ARCH>/<MODULE>/<TARGET>/ 下，但 ARCH 目录名随工具链/平台变化（AARCH64/AARCH64_*），
  # 写死路径会静默漏收 —— 漏收的后果是"符号永远查不到"，且当下看不出来。
  collect "*.dll（AARCH64 镜像）" "$BUILD_DIR" -type f -name '*.dll'
  collect "*.map（符号表）"        "$BUILD_DIR" -type f -name '*.map'
  # EDK2 实际产出的卷名是 `FVMAIN.Fv` / `FVMAIN_COMPACT.Fv`（大写 F、小写 v），
  # 而 ARCHITECTURE 的清单写的是 `FV/*.fd`（GenFds 也确会出 .fd）。两者都收，
  # 且用 -iname 忽略大小写：漏收 .Fv 会让"FV 与镜像的对应关系"永久缺失。
  collect "*.fd / *.Fv（固件卷）"   "$BUILD_DIR" -type f \( -iname '*.fd' -o -iname '*.fv' \)
  collect "*.efi（可选）"           "$BUILD_DIR" -type f -name '*.efi'
  collect "Guid.xref（GUID 对照）"   "$BUILD_DIR" -type f -name 'Guid.xref'
fi

# 去重（find 若被多次覆盖会重复列同一文件）+ 丢掉空行与不存在的路径
sort -u "$LIST_FILE" -o "$LIST_FILE"
if [ -s "$LIST_FILE" ]; then
  : >"${LIST_FILE}.tmp"
  while IFS= read -r path; do
    [ -f "$path" ] && printf '%s\n' "$path" >>"${LIST_FILE}.tmp"
  done <"$LIST_FILE"
  mv "${LIST_FILE}.tmp" "$LIST_FILE"
fi

FILE_COUNT="$(wc -l <"$LIST_FILE" | tr -d ' ')"
echo "[symbols] 去重后共 $FILE_COUNT 个文件"
if [ "$FILE_COUNT" -eq 0 ]; then
  if [ "$ALLOW_EMPTY" -eq 1 ]; then
    echo "[symbols] [WARN] 没有可打包的符号文件（--allow-empty：按成功处理）"
    echo "[symbols] 提示：EDK2 的 map 是否被清理？确认 Build/ 未被 CI 缓存策略删掉。"
    exit 0
  fi
  die 4 "没有收集到任何符号文件：检查 --build-dir / 构建是否真的成功（用 --allow-empty 可降级为告警）"
fi

# --- 3. 打包 + meta.json ----------------------------------------------------
echo "=== 3. 打包（含 meta.json）==="
export OP8P_REPO_ROOT="$REPO_ROOT"
export OP8P_LIST_FILE="$LIST_FILE"
export OP8P_OUT_PATH="$OUT_PATH"
export OP8P_LOG_PATH="$LOG_PATH"
export OP8P_DEVICE="$DEVICE"
export OP8P_VARIANT="$VARIANT"
export OP8P_MODE="$MODE"
export OP8P_CLI_VERSION="$CLI_VERSION"
export OP8P_MAX_MB="$MAX_MB"

python3 - <<'PYEOF' || die 5 "打包失败（python3 / zipfile 不可用？）"
import hashlib
import json
import os
import re
import subprocess
import sys
import zipfile
from datetime import datetime, timezone
from pathlib import Path

repo = Path(os.environ["OP8P_REPO_ROOT"])
list_file = Path(os.environ["OP8P_LIST_FILE"])
out_path = Path(os.environ["OP8P_OUT_PATH"])
log_path = Path(os.environ["OP8P_LOG_PATH"])
device = os.environ["OP8P_DEVICE"]
variant = os.environ["OP8P_VARIANT"]
mode = os.environ["OP8P_MODE"]
cli_version = os.environ["OP8P_CLI_VERSION"]
max_mb = int(os.environ["OP8P_MAX_MB"])

files = [Path(line.strip()) for line in list_file.read_text(encoding="utf-8").splitlines() if line.strip()]


def sha256_of(path: Path, chunk: int = 1 << 20) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        while True:
            block = handle.read(chunk)
            if not block:
                break
            digest.update(block)
    return digest.hexdigest()


def git_rev(cwd: Path) -> str:
    try:
        result = subprocess.run(
            ["git", "-C", str(cwd), "rev-parse", "--short", "HEAD"],
            capture_output=True, text=True, check=False, timeout=20,
        )
        return result.stdout.strip() or "unknown"
    except (OSError, subprocess.SubprocessError):
        return "unknown"


def extract_build_defines(text: str) -> str:
    """从 build.log 里抓 BaseTools 的 `-D` 参数串（唯一真源，不要凭记忆写）。"""
    # scripts/build.sh 会打一行 "[build.sh] ② BaseTools 命令: build -s -n 0 ..."
    for line in text.splitlines():
        if "BaseTools 命令" in line and "build " in line:
            return line.split("build ", 1)[1].strip()
    # 退路：抓任意含 FIRMWARE_VER 的行，从 "build" 或 "-s" 起截
    for line in text.splitlines():
        if "-D FIRMWARE_VER=" in line:
            match = re.search(r"(?:^|\s)build\s+(.*)$", line)
            if match:
                return match.group(1).strip()
            match = re.search(r"(-s\s+-n.*)$", line)
            if match:
                return match.group(1).strip()
            return line.strip()
    return "unknown"


build_defines = "unknown"
log_sha = "unknown"
if log_path.is_file():
    log_text = log_path.read_text(encoding="utf-8", errors="replace")
    build_defines = extract_build_defines(log_text)
    log_sha = hashlib.sha256(log_text.encode("utf-8", errors="replace")).hexdigest()

# 固件 sha256：优先取最大的 *.fd（FV），其次仓库根的 *.img
fd_files = [path for path in files if path.suffix.lower() in (".fd", ".fv")]
firmware_path = max(fd_files, key=lambda path: path.stat().st_size) if fd_files else None
images = sorted(repo.glob("*.img"))
firmware_sha256 = sha256_of(firmware_path) if firmware_path else "unknown"
image_sha256 = sha256_of(images[0]) if images else "unknown"

# EDK2 子模块 commit：不同分支路径不同，逐个探测（不猜）
edk2_candidates = ("edk2", "Common/edk2", "edk2-platforms", "Common/edk2-platforms")
edk2_commit = "unknown"
edk2_path = "unknown"
for candidate in edk2_candidates:
    target = repo / candidate
    if (target / ".git").exists() or (target / "MdePkg").is_dir():
        edk2_commit = git_rev(target)
        edk2_path = candidate
        break

def arcname_of(path: Path) -> str:
    """归档内一律用相对路径：绝对路径会把本机目录结构带进交付物。"""
    try:
        return path.resolve().relative_to(repo.resolve()).as_posix()
    except ValueError:
        return path.name


entries = []
for path in files:
    entries.append({
        "path": arcname_of(path),
        "size": path.stat().st_size,
        "sha256": sha256_of(path),
    })

meta = {
    "schema": "op8p-symbols/1",
    "generated_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "device": device,
    "variant": variant,
    "mode": mode,
    "cli_version": cli_version,
    "python": sys.version.split()[0],
    "build_defines": build_defines,
    "build_log": {"path": log_path.name, "sha256": log_sha},
    "firmware": {
        "file": arcname_of(firmware_path) if firmware_path else "unknown",
        "sha256": firmware_sha256,
    },
    "image": {"file": images[0].name if images else "unknown", "sha256": image_sha256},
    "git_commit": git_rev(repo),
    "edk2_submodule": {"path": edk2_path, "commit": edk2_commit},
    "file_count": len(entries),
    "total_bytes": sum(item["size"] for item in entries),
    "files": entries,
}

out_path.parent.mkdir(parents=True, exist_ok=True)
with zipfile.ZipFile(out_path, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as archive:
    archive.writestr("meta.json", json.dumps(meta, ensure_ascii=False, indent=2) + "\n")
    for path in files:
        archive.write(path, arcname_of(path))

raw_bytes = meta["total_bytes"]
zip_bytes = out_path.stat().st_size
print("[symbols] meta.json 关键字段：")
print("[symbols]   build_defines  : {0}".format(build_defines))
print("[symbols]   firmware sha256: {0}".format(firmware_sha256))
print("[symbols]   git commit     : {0}".format(meta["git_commit"]))
print("[symbols]   edk2 submodule : {0} @ {1}".format(edk2_path, edk2_commit))
print("[symbols]   python         : {0}".format(meta["python"]))
print("[symbols] 体积：压缩前 {0:,} B（{1:.1f} MiB）→ 压缩后 {2:,} B（{3:.1f} MiB），"
      "压缩率 {4:.1f}%".format(
          raw_bytes, raw_bytes / 1048576.0, zip_bytes, zip_bytes / 1048576.0,
          (100.0 * zip_bytes / raw_bytes) if raw_bytes else 0.0))
print("[symbols] 文件数：{0}（dll {1} / map {2} / fd {3}）".format(
    len(files),
    sum(1 for p in files if p.suffix.lower() == ".dll"),
    sum(1 for p in files if p.suffix.lower() == ".map"),
    sum(1 for p in files if p.suffix.lower() in (".fd", ".fv")),
))

alert = zip_bytes > max_mb * 1024 * 1024
if alert:
    print("")
    print("[symbols] " + "!" * 68)
    print("[symbols] !!! [警告] 符号包 {0:.1f} MiB 超过 {1} MB 阈值".format(
        zip_bytes / 1048576.0, max_mb))
    print("[symbols] !!! 不失败，但请决定：Actions artifact（30 天保留）还是 Release 附件。")
    print("[symbols] !!! 见 ARCHITECTURE U3（\"符号包体积待测\"）与 STATUS.md §6。")
    print("[symbols] " + "!" * 68)
    print("")
sys.exit(0)
PYEOF

# --- 4. 结果 -----------------------------------------------------------------
if [ -f "$OUT_PATH" ]; then
  size="$(wc -c <"$OUT_PATH" | tr -d ' ')"
  echo "[symbols] 已生成：$OUT_PATH（$size B）"
  echo "[symbols] 摘要 sha256：$(sha256sum "$OUT_PATH" | cut -d' ' -f1)"
  echo "[symbols] 解压后应包含 meta.json + dll/map/fd/Guid.xref，"
  echo "[symbols]   用 scripts/symbolize.py --map <zip>/...DxeCore.map 反查符号。"
else
  die 5 "打包后没有产出文件：$OUT_PATH"
fi

echo "[symbols] 下一步（本地）："
echo "[symbols]   unzip -o $OUT_PATH -d symbols/ && python scripts/symbolize.py \\"
echo "[symbols]     --map symbols/Build/**/DxeCore.map --module DxeCore --base 0x... --offset 0x..."
exit 0
