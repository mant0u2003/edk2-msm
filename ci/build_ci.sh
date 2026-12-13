#!/bin/bash
# CI 构建逻辑（由 workflow 调用）。改这里不需要 workflows 权限。
set -euo pipefail
DEVICE="${1:-instantnoodlep}"

echo "=== 1. 安装依赖 ==="
sudo apt-get update -qq
sudo apt-get install -y -qq \
  build-essential uuid-dev iasl git nasm \
  gcc-aarch64-linux-gnu abootimg \
  python3 python3-pil python3-git python-is-python3 \
  gettext p7zip-full device-tree-compiler clang llvm lld \
  bc cpio gcc-12 g++-12

echo "=== 2. 同步子模块 ==="
git submodule sync --recursive
git submodule update --init --recursive
git submodule status | head -10

echo "=== 3. BaseTools 用 gcc-12（规避 C23 空参数语义）==="
sudo ln -sf /usr/bin/gcc-12 /usr/local/bin/gcc
sudo ln -sf /usr/bin/g++-12 /usr/local/bin/g++
sudo ln -sf /usr/bin/gcc-12 /usr/local/bin/cc
gcc --version | head -1

echo "=== 4. 放宽 simple-init 的 -Werror ==="
S=GPLDrivers/Library/SimpleInit/scripts/gen-rootfs-source.sh
[ -f "$S" ] && sed -i 's/-Werror//g' "$S" || true

echo "=== 5. 工具链 ==="
aarch64-linux-gnu-gcc --version | head -1
iasl -v 2>&1 | head -3
nasm -v

echo "=== 6. 编译 $DEVICE ==="
chmod +x ./build.sh
set -o pipefail
./build.sh --device "$DEVICE" 2>&1 | tee build.log | tail -150

echo "=== 7. 产物 ==="
ls -la ./*.img
