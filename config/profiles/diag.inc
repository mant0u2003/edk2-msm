# config/profiles/diag.inc
#
# diag = L1 的**命名别名**，给 CI 的 workflow_dispatch 用：
#   inputs.profile 选 diag → 语义与 L1 完全相同（RELEASE + 补丁 0001/0002）。
#   ⚠ 前提：workflow 的 inputs.profile.choice 必须含 diag
#     （见 ci/workflow_snippet_profiles.yml；.github/workflows/build.yml 合并时同步补上）。
#     若 choice 只有 L0–L4，CI 上选不到 diag（T05 QA D6）。
#
# 为什么要别名而不是直接让 CI 选 L1
#   L1..L4 在 T03 的后续轮次里会变成**裁剪**变体（去 GPLDrivers/UI/触摸…），
#   那时 L1 的语义会变，而"诊断 = 现状 + 补丁"必须保持稳定。用独立的 diag 名字
#   把两种意图分开：L* 管裁剪程度，diag 管观测手段（停机门 + 模块表）。
#
# 与 L1.inc 的差别只有 OP8P_DEFINES 里的宏值（用于在固件日志/符号包里区分变体）。
OP8P_MODE="RELEASE"
OP8P_DEFINES="-D OP8P_PROFILE=diag"
OP8P_PATCHES="0001-stage-markers 0002-dump-enhance"
OP8P_NOTE="诊断变体：RELEASE + 补丁 0001/0002（= L1 语义，命名面向 CI）"
