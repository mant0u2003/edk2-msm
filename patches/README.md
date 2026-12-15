# patches/ — 一加 8 Pro 诊断补丁

这些补丁**不是**手写 diff：它们由 `ci/gen_patches.py` 用"精确锚点插入 + `git diff`"
生成，可用 `python ci/gen_patches.py --check` 校验仓库里的补丁 == 脚本重生成的结果。

## 当前补丁

| 文件 | 针对的上游 commit | 作用 | 依赖 |
|---|---|---|---|
| `0001-stage-markers.patch` | `b06af08790daff0cd76ccadc46946511127ece81` | 阶段编号行 `[OP8P:nnn]` + `PcdOp8pHaltStage` 停机门（7 个落点，编号 001–007） | 无 |
| `0002-dump-enhance.patch` | 同上 | BDS 入口打印已加载模块的 `ImageBase`/`ImageSize`（编号 008），让 `ELR` 可反查成函数 | 无（借用 0001 引入的 Include 目录） |

上游：<https://github.com/mant0u2003/edk2-msm>（等价上游 <https://github.com/edk2-porting/edk2-msm>）。
上表 commit 就是 `git -C .upstream/edk2-msm rev-parse HEAD` 的值；补丁头里也写了一份（`meta` 段），
`tests/test_patches.py` 会断言"补丁头 == 本地上游 HEAD"。

## 应用

```bash
# 1) 取上游树（只浅克隆，不需要子模块——补丁不碰子模块里的文件）
git clone --depth 1 https://github.com/mant0u2003/edk2-msm.git .upstream/edk2-msm

# 2) 体检（在临时快照里按序试打，真实工作树一字不动）
bash ci/apply_patches.sh --dry-run --profile diag

# 3) 真打（幂等：已应用的会 SKIP）
bash ci/apply_patches.sh --repo .upstream/edk2-msm --profile diag

# 4) 单看清单（含每个补丁针对的上游 commit）
bash ci/apply_patches.sh --list
```

补丁是**有序序列**（按文件名排序），`ci/apply_patches.sh` 永远逐个按序应用；
任一补丁 `git apply --check` 失败就 **`exit 7`** 并打印补丁名 + `--check` 原文，不会继续打后面的。

## 重生成（上游更新后）

```bash
python ci/gen_patches.py           # 重新生成 patches/0001..0002（覆写）
python ci/gen_patches.py --check   # 只校验，不写文件
```

两个模式都**只在 `git archive HEAD` 出来的临时快照里**改文件、跑 `git diff`；
真实 `.upstream/edk2-msm` 只被只读地 archive 一次，跑完 `git status --porcelain` 必为空。
（第一版是原地改上游树，`--check` 会把状态留下来，出现"第一次绿、第二次红"——
已由 `tests/test_patches.py::test_gen_patches_check_can_run_twice_in_a_row` 与
`..._leaves_upstream_tree_untouched` 钉死。）

两个模式都**只在 `git archive HEAD` 出来的临时快照里**改文件、跑 `git diff`；
真实 `.upstream/edk2-msm` 只被只读地 archive 一次，跑完 `git status --porcelain` 必为空。
（第一版是原地改上游树，`--check` 会把状态留下来，出现"第一次绿、第二次红"——
已由 `tests/test_patches.py::test_gen_patches_check_can_run_twice_in_a_row` 与
`..._leaves_upstream_tree_untouched` 钉死。）

`gen_patches.py` 对每个改动用的是"唯一锚点"，锚点命中数不是 1 就立刻退出并报出文件与命中次数。
锚点失效时的排查顺序：

1. 看报错：`锚点在 <文件> 里命中 0 次` = 上游改动过；`命中 N 次` = 锚点不唯一；
2. 用 `git -C .upstream/edk2-msm log -1` 比对补丁头里的 `upstream_commit`；
3. 在新版上游找到同一个**语义**位置（例如"BDS 入口函数体第一行"），只改锚点字符串，不要改语义；
4. 重跑 `gen_patches.py` → 再跑 `ci/apply_patches.sh --dry-run` 确认能打上 → 跑 `pytest tests/test_patches.py`。

## 边界（没做的事，别当成已实现）

- **异常路径的 FAR/ELR/SP/ESR 打印没有补丁化**：那段代码在 submodule
  `Common/edk2`（branch `5801910013757bd626f67ed77eea6c16a176eebf`）的
  `ArmPkg/Library/DefaultExceptionHandlerLib/`，本轮未拉子模块。`Op8pDiag.h` 里的
  `Op8pDiagDumpRegs()` 已写好但用 `OP8P_DIAG_WANT_REGS` 关着，留给 `0003`。
- **009（SimpleInit 启动）没有落点**：SimpleInit 是 submodule `GPLDrivers/Library/SimpleInit`。
- 改的是 7 个模块的 `INF [FixedPcd]`、`QcomPkg.dec [Includes]/[PcdsFixedAtBuild.common]`、
  `instantnoodlep.dsc [PcdsFixedAtBuild.common]` —— 这些**没在真机上编译验证过**，
  三处"待核对"逐条写在补丁头与 `docs/DEBUG.md` §7。
- 判读方法与阶段表：`docs/DEBUG.md`。
