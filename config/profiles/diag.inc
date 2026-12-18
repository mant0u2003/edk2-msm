# config/profiles/diag.inc
#
# diag = L1 的**命名别名**，给 CI 的 workflow_dispatch 用：
#   inputs.profile 选 diag → 语义 = RELEASE + 补丁 0001/0002，
#   **另加 0003（实验性：去掉 XhciPciEmulation 的 DXE_DEPEX，仅 diag 有）**。
#   L1 / p1 仍只有 0001+0002（"只 0001 即不崩"的基线必须保持干净）。
#   ⚠ 前提：workflow 的 inputs.profile.choice 必须含 diag
#     （见 ci/workflow_snippet_profiles.yml；.github/workflows/build.yml 合并时同步补上）。
#     若 choice 只有 L0–L4，CI 上选不到 diag（T05 QA D6）。
#
# 为什么要别名而不是直接让 CI 选 L1
#   L1..L4 在 T03 的后续轮次里会变成**裁剪**变体（去 GPLDrivers/UI/触摸…），
#   那时 L1 的语义会变，而"诊断 = 现状 + 补丁"必须保持稳定。用独立的 diag 名字
#   把两种意图分开：L* 管裁剪程度，diag 管观测手段（停机门 + 模块表）。
#
# 与 L1.inc 的差别：① OP8P_DEFINES 的宏值（区分变体）；② **多一个 0003 实验补丁**。
# 0003 是反证实验（diag4 的 TPOLL 30 秒 15 轮恒 USB=? PCI=? DB=20 ⇒ AfterConsole 之后
# DXE 不再派发；XhciPciEmulation 的 DEPEX 含 gEfiBdsArchProtocolGuid）。
# 只做实验，**不进 L1/p1/任何常规 profile**。
OP8P_MODE="RELEASE"
OP8P_DEFINES="-D OP8P_PROFILE=diag"
OP8P_PATCHES="0001-stage-markers 0002-dump-enhance 0003-strip-xhci-depex"
OP8P_NOTE="诊断变体：RELEASE + 补丁 0001/0002/0003（0003 = 去 XhciPciEmulation depex，实验）"
