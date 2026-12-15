# config/profiles/L1.inc
#
# L1 = 诊断变体：**RELEASE + 诊断补丁 0001/0002**，不启用 DEBUG。
#
# 为什么不是 DEBUG（这一条是被实测数据逼出来的，不是偏好）
#   FVMAIN_COMPACT 总量 7,340,032 B，已用 6,043,904 B，余量只有 1,296,128 B。
#   DEBUG 构建会打开 DEBUG()/ASSERT 的格式化字符串、关掉编译期裁剪，FV 很容易溢出
#   （1.24 MiB 的余量撑不住）。所以诊断变体先走 RELEASE + 补丁。
#
#   注意：**不要用"崩溃屏上有 DEBUG 输出"来论证当初是 DEBUG 构建。**
#   （2026-12-14 更正）崩溃照片里的路径是
#     .../RELEASE_CLANG38/.../BdsDxe/DEBUG/BdsDxe.dll
#   其中 RELEASE_CLANG38 是构建目标，末尾的 DEBUG 是 $(DEBUG_DIR)（"调试一个模块用的
#   中间产物目录"，见上游 tools/build_rule.txt:55），与构建目标无关 —— 那份固件就是
#   RELEASE 构建（与 build.log 的 -b RELEASE 一致）。详见 docs/DEBUG.md §5.4。
#
#   于是"打印必须绕开 DEBUG()"这条设计选择的环境前提不再是"当初是 DEBUG"，
#   而是"RELEASE 下 DEBUG() 会被 MDEPKG_NDEBUG 整体编译掉" —— 两种前提下都成立。
#
# 补丁内容
#   0001-stage-markers  阶段编号行 [OP8P:nnn] + PcdOp8pHaltStage 停机门
#   0002-dump-enhance   BDS 入口打印已加载模块 ImageBase/ImageSize（让 ELR 可反查）
#
# 判读方法：docs/DEBUG.md（拍照规则：屏上连续 2 秒无新增行才可拍）
OP8P_MODE="RELEASE"
OP8P_DEFINES="-D OP8P_PROFILE=L1"
OP8P_PATCHES="0001-stage-markers 0002-dump-enhance"
OP8P_NOTE="RELEASE + 诊断补丁 0001/0002（不启用 DEBUG：FV 余量仅 1,296,128 B）"
