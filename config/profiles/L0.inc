# config/profiles/L0.inc
#
# profile 定义（唯一真源）。读法见 scripts/build.sh 的 profile_inc_value()：
# 只用 sed 读 `KEY="值"` 这一种形式，**不 source**，因此这里不允许写逻辑/变量展开。
#
# 四个键：OP8P_MODE / OP8P_DEFINES / OP8P_PATCHES / OP8P_NOTE
#
# L0 = 现状全量：198 个 INF、无裁剪、无补丁。这是**已实测基线**
# （真机跑过、崩溃照片就来自这条路径），必须保持字节级可复现：
# 不要往这里加 -D、不要往 OP8P_PATCHES 里塞东西。
OP8P_MODE="RELEASE"
OP8P_DEFINES=""
OP8P_PATCHES=""
OP8P_NOTE="现状全量，无裁剪、无补丁（已实测基线）"
