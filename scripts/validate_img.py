#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""boot image（`ANDROID!` 头）结构校验器 —— 零第三方依赖。

为什么存在
----------
本项目在真机上只能做 `fastboot boot`（只读引导）。一旦产物封装出错，屏幕上
得到的信息与"固件内部崩溃"几乎无法区分，而单轮实验成本 15–18 分钟。因此在
**任何引导之前**先用本脚本把"封装层是否合法"变成一次毫秒级的本地判定。

校验的是**本项目已实测的封装契约**（PRD §1.3 / ARCHITECTURE F2）：

    boot image（page size 2048，header_version 1）
    ├─ 页 0        : ANDROID! 头（v1 有效字段 644 B，头区长 1648 B）
    ├─ kernel 段   : gzip( UEFI 固件 ) + 附加 DTB（magic d00dfeed，含 qcom 节点）
    └─ ramdisk 段  : 1 B 占位（本项目契约，默认按 1 B 校验）

能力边界（**必须知道**）
------------------------
本工具校验的是**封装层**：头字段、段长度、gzip 流、DTB 头与关键字。
它**不校验固件语义，也不校验 DTB 内容**：FDT 没有校验和，因此"DTB 内容被破坏
但长度与头部字段自洽"原理上无法被发现（该情形实测为 PASS）。同理，固件内部
逻辑是否正常只能靠真机屏幕。别把本工具的 PASS 当成"固件没问题"。

设计约束（供后续维护者）
------------------------
1. 每个校验项都写成 `<name>_ok = <单一布尔表达式>` 形式，并有独立命名的检查项
   常量（`CHECK_*`）。`tests/test_validate_img.py` 为**每一个**检查项准备了负向
   样例，`tests/mutation_matrix.py` 会把每个 `<name>_ok` 强制改成 `True` 并验证
   测试变红。**新增检查项必须同时补一条能把它打红的负向用例。**
2. **禁止写恒真判定。** 由同一个头字段同时推导出两边的比较永远不会失败，例如
   "`header.kernel_size == gzip 流长度 + DTB 长度`"——`gzip 流长度`本来就是
   `kernel_size - len(tail)` 算出来的，该项已因此**删除**（历史上它被变异测试
   证明"注掉后测试仍全绿"，因为它根本不可能为假）。凡需要"与契约比对"的判定，
   一律走外部期望值（`--expect-*`），由调用方给出独立来源的数值。

用法
----
    python scripts/validate_img.py <img> [--expect-firmware-size N]
                                     [--expect-dtb-size N] [--expect-img-size N]
                                     [--expect-kernel-size N]
                                     [--expect-ramdisk-size 1]
                                     [--expect-page-size 2048]
                                     [--allow-missing-dtb] [--json]

退出码
------
    0  通过（PASS）
    2  结构不符（FAIL）
    5  文件读不了（不存在 / 无权限 / 是目录）
    64 命令行用法错误
"""

from __future__ import annotations

import argparse
import hashlib
import json
import struct
import sys
import unicodedata
import zlib
from dataclasses import dataclass, field
from typing import Any, Dict, List, Optional

# ---------------------------------------------------------------------------
# 常量：数值全部来自实测产物（本仓库不记录任何本机绝对路径）
# ---------------------------------------------------------------------------

ANDROID_MAGIC = b"ANDROID!"
GZIP_MAGIC = b"\x1f\x8b"
DTB_MAGIC = b"\xd0\x0d\xfe\xed"
DEVICE_TREE_KEYWORD = b"qcom"
KONA_NODE_KEYWORD = b"qcom,kona-mtp"

# boot image header 的字段偏移（小端）
HEADER_LEN_V0 = 1632
HEADER_LEN_V1 = 1648
HEADER_LEN_V2 = 1660
OFF_KERNEL_SIZE = 8
OFF_RAMDISK_SIZE = 16
OFF_SECOND_SIZE = 24
OFF_PAGE_SIZE = 36
OFF_HEADER_VERSION = 40
OFF_OS_VERSION = 44
OFF_NAME = 48
OFF_CMDLINE = 64
OFF_EXTRA_CMDLINE = 584
OFF_RECOVERY_DTBO_SIZE = 616
OFF_DTB_SIZE = 632

DEFAULT_PAGE_SIZE = 2048
DEFAULT_RAMDISK_SIZE = 1          # 本项目封装契约：ramdisk 为 1 B 占位
MIN_FIRMWARE_SIZE = 64 * 1024     # 解压后固件小于 64 KiB 只可能是打包事故

# 检查项名称常量：测试与变异矩阵按名字断言，改名即需同步改测试
CHECK_HEADER = "boot image 头可解析"
CHECK_HEADER_VERSION = "header_version"
CHECK_PAGE_SIZE = "page_size"
CHECK_FILE_LENGTH = "文件长度与段声明一致"
CHECK_GZIP_MAGIC = "kernel 段 gzip 头"
CHECK_GZIP_INFLATE = "kernel 段 gzip 可完整解压"
CHECK_FIRMWARE_SIZE = "解压后固件长度"
CHECK_DTB_PRESENT = "附加 DTB 是否存在"
CHECK_DTB_MAGIC = "附加 DTB magic"
CHECK_DTB_TOTALSIZE = "附加 DTB 头部 totalsize 与段内长度一致"
CHECK_DTB_QCOM = "附加 DTB 含 qcom 关键字"
CHECK_DTB_SIZE = "附加 DTB 长度"
CHECK_KERNEL_SIZE = "kernel 段长度（与期望值比对）"
CHECK_RAMDISK = "ramdisk 段长度"

EXIT_OK = 0
EXIT_STRUCTURE = 2
EXIT_IO = 5
EXIT_USAGE = 64


class ImageStructureError(Exception):
    """结构不符到无法继续解析（调用方返回退出码 2）。"""


class ImageReadError(Exception):
    """文件读不了（调用方返回退出码 5）。"""


# ---------------------------------------------------------------------------
# 数据模型
# ---------------------------------------------------------------------------


@dataclass
class BootHeader:
    """`ANDROID!` boot image 头的已解析视图（只保留校验需要的字段）。"""

    header_version: int
    kernel_size: int
    kernel_addr: int
    ramdisk_size: int
    ramdisk_addr: int
    second_size: int
    second_addr: int
    tags_addr: int
    page_size: int
    os_version: int
    name: str
    cmdline: str
    extra_cmdline: str
    recovery_dtbo_size: int
    header_size: int
    dtb_size: int
    dtb_addr: int

    @property
    def header_len(self) -> int:
        """当前 header_version 对应的头区长（页内有效长度）。"""
        return {
            0: HEADER_LEN_V0,
            1: HEADER_LEN_V1,
            2: HEADER_LEN_V2,
        }.get(self.header_version, HEADER_LEN_V1)

    def payload_size(self) -> int:
        """按 page 对齐计算的"文件应有长度"。"""
        page = self.page_size if self.page_size > 0 else DEFAULT_PAGE_SIZE
        total = page
        total += _round_up(self.kernel_size, page)
        total += _round_up(self.ramdisk_size, page)
        total += _round_up(self.second_size, page)
        # header_version >= 1 时 dtb 可能作为独立段存在（实测该字段为 0：
        # DTB 是附加在 kernel 段尾部的，不是 v1 头的 dtb 段）
        if self.header_version >= 1 and self.dtb_size > 0:
            total += _round_up(self.dtb_size, page)
        if self.recovery_dtbo_size > 0:
            total += _round_up(self.recovery_dtbo_size, page)
        return total


@dataclass
class Check:
    """一条可判定检查项。"""

    name: str
    expected: str
    actual: str
    ok: bool


@dataclass
class Report:
    """校验结果：checks 为人类可读表格，meta 为机器可读摘要。"""

    path: str
    checks: List[Check] = field(default_factory=list)
    meta: Dict[str, Any] = field(default_factory=dict)

    def add(self, name: str, expected: str, actual: str, ok: bool) -> bool:
        passed = bool(ok)
        self.checks.append(Check(name=name, expected=expected, actual=actual, ok=passed))
        return passed

    @property
    def ok(self) -> bool:
        return bool(self.checks) and all(item.ok for item in self.checks)

    def failed_names(self) -> List[str]:
        return [item.name for item in self.checks if not item.ok]

    def to_dict(self) -> Dict[str, Any]:
        return {
            "verdict": "PASS" if self.ok else "FAIL",
            "path": self.path,
            "meta": self.meta,
            "checks": [
                {
                    "name": item.name,
                    "expected": item.expected,
                    "actual": item.actual,
                    "ok": item.ok,
                }
                for item in self.checks
            ],
        }


# ---------------------------------------------------------------------------
# 工具
# ---------------------------------------------------------------------------


def _round_up(value: int, page: int) -> int:
    """向上取整到 page 的整数倍（page <= 0 时原样返回）。"""
    if page <= 0:
        return max(value, 0)
    return ((max(value, 0) + page - 1) // page) * page


def _display_width(text: str) -> int:
    """终端显示宽度：CJK 全角字符按 2 列计。"""
    return sum(2 if unicodedata.east_asian_width(char) in ("W", "F") else 1 for char in text)


def _pad(text: str, width: int) -> str:
    """按显示宽度左对齐补空格。"""
    return text + " " * max(0, width - _display_width(text))


def _cstr(raw: bytes) -> str:
    """解出以 NUL 结尾的 C 字符串（忽略非法字节）。"""
    return raw.split(b"\x00", 1)[0].decode("utf-8", errors="replace")


def _num(value: int) -> str:
    """千分位数字（表格可读性）。"""
    return "{0:,}".format(value)


# ---------------------------------------------------------------------------
# 解析（只做长度校验；ANDROID! magic 由 CHECK_HEADER 显式判定）
# ---------------------------------------------------------------------------


def parse_boot_header(data: bytes) -> BootHeader:
    """解析 boot image 头；长度不足抛 :class:`ImageStructureError`。

    注意：本函数**不判断** `ANDROID!` magic（那是 :data:`CHECK_HEADER` 的职责），
    以免"magic 判定被注掉"时整条解析路径一起消失、连失败都看不出来。
    """
    if len(data) < HEADER_LEN_V1:
        raise ImageStructureError(
            "文件只有 {0} B，不足 header v1 头区长 {1} B".format(len(data), HEADER_LEN_V1)
        )

    (kernel_size, kernel_addr, ramdisk_size, ramdisk_addr, second_size, second_addr,
     tags_addr, page_size, header_version, os_version) = struct.unpack_from(
        "<10I", data, OFF_KERNEL_SIZE
    )

    return BootHeader(
        header_version=header_version,
        kernel_size=kernel_size,
        kernel_addr=kernel_addr,
        ramdisk_size=ramdisk_size,
        ramdisk_addr=ramdisk_addr,
        second_size=second_size,
        second_addr=second_addr,
        tags_addr=tags_addr,
        page_size=page_size,
        os_version=os_version,
        name=_cstr(data[OFF_NAME:OFF_CMDLINE]),
        cmdline=_cstr(data[OFF_CMDLINE:OFF_EXTRA_CMDLINE]),
        extra_cmdline=_cstr(data[OFF_EXTRA_CMDLINE:OFF_RECOVERY_DTBO_SIZE]),
        recovery_dtbo_size=struct.unpack_from("<I", data, OFF_RECOVERY_DTBO_SIZE)[0],
        header_size=struct.unpack_from("<I", data, OFF_RECOVERY_DTBO_SIZE + 12)[0],
        dtb_size=struct.unpack_from("<I", data, OFF_DTB_SIZE)[0],
        dtb_addr=struct.unpack_from("<Q", data, OFF_DTB_SIZE + 4)[0],
    )


# ---------------------------------------------------------------------------
# 校验主流程
# ---------------------------------------------------------------------------


def validate_bytes(
    data: bytes,
    *,
    path: str = "<bytes>",
    expect_firmware_size: Optional[int] = None,
    expect_dtb_size: Optional[int] = None,
    expect_img_size: Optional[int] = None,
    expect_kernel_size: Optional[int] = None,
    expect_ramdisk_size: Optional[int] = DEFAULT_RAMDISK_SIZE,
    expect_page_size: int = DEFAULT_PAGE_SIZE,
    require_dtb: bool = True,
) -> Report:
    """对内存中的 boot image 字节做全量结构校验，返回 :class:`Report`。

    Args:
      data: 完整的 boot image 字节。
      path: 报告里显示的来源（文件路径或 `<bytes>`）。
      expect_firmware_size: 若给出，要求 gzip 解压后的固件长度**精确等于**该值。
      expect_dtb_size: 若给出，要求附加 DTB 长度精确等于该值。
      expect_img_size: 若给出，要求文件长度精确等于该值。
      expect_kernel_size: 若给出，要求 kernel 段长度精确等于该值（回归用）。
      expect_ramdisk_size: ramdisk 段期望长度，默认 1 B（本项目封装契约）；
        传 `None` 表示不校验契约值，只报告声明与可用字节。
      expect_page_size: 期望 page size（实测 2048）。
      require_dtb: 是否要求 kernel 段尾部必须带 DTB（本项目契约要求带）。
    """
    report = Report(path=path)
    report.meta.update(
        {
            "size_bytes": len(data),
            "sha256": hashlib.sha256(data).hexdigest(),
        }
    )

    # ---- 1. 头可解析（ANDROID! magic）------------------------------------
    if len(data) < HEADER_LEN_V1:
        report.add(
            CHECK_HEADER,
            "ANDROID! + 完整头字段",
            "只有 {0} B（需 >= {1} B）".format(len(data), HEADER_LEN_V1),
            False,
        )
        return report

    magic_ok = data[:8] == ANDROID_MAGIC
    report.add(
        CHECK_HEADER,
        "ANDROID! + 完整头字段",
        "magic={0}（{1}）".format(data[:8].hex(" "), "正确" if magic_ok else "不是 ANDROID!"),
        magic_ok,
    )
    if not magic_ok:
        return report

    header = parse_boot_header(data)

    # ---- 2. header_version ----------------------------------------------
    header_version_ok = header.header_version in (0, 1, 2)
    report.add(
        CHECK_HEADER_VERSION,
        "0 / 1 / 2（实测 1）",
        str(header.header_version),
        header_version_ok,
    )

    # ---- 3. page_size ----------------------------------------------------
    page_ok = header.page_size == expect_page_size
    report.add(CHECK_PAGE_SIZE, str(expect_page_size), str(header.page_size), page_ok)

    # ---- 4. 文件长度与段声明自洽（截断副本在此失败）----------------------
    expected_total = header.payload_size()
    length_ok = len(data) == expected_total
    if expect_img_size is not None:
        length_ok = length_ok and (len(data) == expect_img_size)
        expected_text = "{0} B（= 头页 + 各段按 {1} 对齐；--expect-img-size {2}）".format(
            _num(expected_total), header.page_size, expect_img_size
        )
    else:
        expected_text = "{0} B（= 头页 + 各段按 {1} 对齐）".format(
            _num(expected_total), header.page_size
        )
    report.add(CHECK_FILE_LENGTH, expected_text, "{0} B".format(_num(len(data))), length_ok)
    if not length_ok:
        return report

    # ---- 5. kernel 段 gzip 头 --------------------------------------------
    page = header.page_size if header.page_size > 0 else DEFAULT_PAGE_SIZE
    kernel_off = page
    kernel_seg = data[kernel_off:kernel_off + header.kernel_size]
    gzip_magic_ok = len(kernel_seg) >= 2 and kernel_seg[:2] == GZIP_MAGIC
    report.add(
        CHECK_GZIP_MAGIC,
        "1f 8b",
        kernel_seg[:2].hex(" ") if len(kernel_seg) >= 2 else "<长度不足>",
        gzip_magic_ok,
    )
    if not gzip_magic_ok:
        return report

    # ---- 6. gzip 可完整解压（含 eof）-------------------------------------
    # 两个失败原因要能分辨：①流本身坏（zlib.error，记 gzip_error）
    #                      ②流没结束（eof=False，例如被截断但 CRC 还没读到）。
    decompressor = zlib.decompressobj(16 + zlib.MAX_WBITS)
    inflate_error = ""
    try:
        firmware = decompressor.decompress(kernel_seg) + decompressor.flush()
    except zlib.error as exc:
        inflate_error = str(exc)
        firmware = b""

    tail = decompressor.unused_data           # gzip 流结束后的剩余字节 = 附加 DTB
    gzip_size = len(kernel_seg) - len(tail)
    eof_ok = bool(decompressor.eof)
    inflate_ok = eof_ok and not inflate_error
    report.add(
        CHECK_GZIP_INFLATE,
        "可完整解压且流正常结束（eof=真）",
        "解压失败：{0}".format(inflate_error)
        if inflate_error
        else "eof={0}，gzip 流 {1} B，解压后 {2} B".format(
            eof_ok, _num(gzip_size), _num(len(firmware))
        ),
        inflate_ok,
    )
    report.meta["gzip_error"] = inflate_error
    if inflate_error:
        return report

    # ---- 7. 固件长度 -----------------------------------------------------
    if expect_firmware_size is None:
        firmware_ok = len(firmware) >= MIN_FIRMWARE_SIZE
        firmware_expected = ">= {0} B".format(_num(MIN_FIRMWARE_SIZE))
    else:
        firmware_ok = len(firmware) == expect_firmware_size
        firmware_expected = "{0} B".format(_num(expect_firmware_size))
    report.add(
        CHECK_FIRMWARE_SIZE, firmware_expected, "{0} B".format(_num(len(firmware))), firmware_ok
    )

    # ---- 8. 附加 DTB（存在 / magic / totalsize / qcom）-------------------
    dtb_len = len(tail)
    dtb_present_ok = dtb_len > 0
    if require_dtb:
        report.add(
            CHECK_DTB_PRESENT,
            "kernel 段尾部带 DTB（>0 B）",
            "{0} B".format(_num(dtb_len)),
            dtb_present_ok,
        )
    elif dtb_len > 0:
        report.add(
            CHECK_DTB_PRESENT,
            "可选（--allow-missing-dtb 已豁免）",
            "{0} B".format(_num(dtb_len)),
            True,
        )

    dtb_magic_ok = dtb_len >= 4 and tail[:4] == DTB_MAGIC
    dtb_totalsize = struct.unpack_from(">I", tail, 4)[0] if dtb_len >= 8 else 0
    dtb_total_ok = dtb_len >= 8 and dtb_totalsize == dtb_len
    qcom_ok = DEVICE_TREE_KEYWORD in tail
    if require_dtb or dtb_len > 0:
        report.add(
            CHECK_DTB_MAGIC,
            "d0 0d fe ed",
            tail[:4].hex(" ") if dtb_len >= 4 else "<无尾随数据>",
            dtb_magic_ok,
        )
        report.add(
            CHECK_DTB_TOTALSIZE,
            "{0} B（= 段内实际长度）".format(_num(dtb_len)),
            "{0} B（DTB 头大端字段）".format(_num(dtb_totalsize)) if dtb_len >= 8 else "<不足 8 B>",
            dtb_total_ok,
        )
        report.add(
            CHECK_DTB_QCOM,
            "存在 'qcom'",
            "存在" if qcom_ok else "未找到",
            qcom_ok,
        )

    if expect_dtb_size is not None:
        dtb_size_ok = dtb_len == expect_dtb_size
        report.add(
            CHECK_DTB_SIZE,
            "{0} B".format(_num(expect_dtb_size)),
            "{0} B".format(_num(dtb_len)),
            dtb_size_ok,
        )

    # ---- 9. kernel 段长度（与外部期望值比对）----------------------------
    # 注意：不要写 `kernel_size == gzip_size + dtb_len` —— 这三者互相推导，恒真。
    # 真实的自洽性由前序三项共同保证：文件长度（段越界）、gzip eof（流被截断）、
    # DTB totalsize（段尾有多余字节）。这里只做"与契约值比对"这一件有信息量的事。
    if expect_kernel_size is not None:
        kernel_size_ok = header.kernel_size == expect_kernel_size
        report.add(
            CHECK_KERNEL_SIZE,
            "{0} B".format(_num(expect_kernel_size)),
            "{0} B（header.kernel_size）".format(_num(header.kernel_size)),
            kernel_size_ok,
        )

    # ---- 10. ramdisk 段长度（契约值，默认 1 B）--------------------------
    # 段是否"落在文件内"已由第 4 项（文件长度 = 头页 + 各段页对齐）保证；
    # 这里判定的是**契约值**：本项目 ramdisk 段必须是 1 B 占位。因此把头部
    # ramdisk_size 改成 2 会被本项打红（页对齐后文件总长度不变，前序项看不出来）。
    ramdisk_off = kernel_off + _round_up(header.kernel_size, page)
    ramdisk_available = max(0, len(data) - ramdisk_off)
    if expect_ramdisk_size is None:
        ramdisk_ok = ramdisk_available >= header.ramdisk_size
        ramdisk_expected = ">= 声明值（未指定契约值）"
    else:
        ramdisk_ok = header.ramdisk_size == expect_ramdisk_size
        ramdisk_expected = "{0} B（封装契约）".format(_num(expect_ramdisk_size))
    report.add(
        CHECK_RAMDISK,
        ramdisk_expected,
        "{0} B（header 声明；段内可用 {1} B）".format(
            _num(header.ramdisk_size), _num(ramdisk_available)
        ),
        ramdisk_ok,
    )

    # ---- 元数据（供下游脚本与测试断言）----------------------------------
    report.meta.update(
        {
            "expected_size_bytes": expected_total,
            "page_size": header.page_size,
            "header_version": header.header_version,
            "os_version": "0x{0:08x}".format(header.os_version),
            "kernel_size": header.kernel_size,
            "gzip_size": gzip_size,
            "firmware_size": len(firmware),
            "dtb_size": dtb_len,
            "dtb_totalsize": dtb_totalsize,
            "dtb_has_qcom_keyword": qcom_ok,
            "dtb_has_kona_mtp_node": KONA_NODE_KEYWORD in tail,
            "ramdisk_size": header.ramdisk_size,
            "ramdisk_declared": header.ramdisk_size,
            "ramdisk_available": ramdisk_available,
            "second_size": header.second_size,
            "v1_header_dtb_size_field": header.dtb_size,
            "name": header.name,
            "cmdline": header.cmdline,
        }
    )
    return report


def validate_file(
    img_path: str,
    *,
    expect_firmware_size: Optional[int] = None,
    expect_dtb_size: Optional[int] = None,
    expect_img_size: Optional[int] = None,
    expect_kernel_size: Optional[int] = None,
    expect_ramdisk_size: Optional[int] = DEFAULT_RAMDISK_SIZE,
    expect_page_size: int = DEFAULT_PAGE_SIZE,
    require_dtb: bool = True,
) -> Report:
    """读文件并校验；读不了抛 :class:`ImageReadError`。"""
    try:
        with open(img_path, "rb") as handle:
            data = handle.read()
    except OSError as exc:
        raise ImageReadError("{0}: {1}".format(img_path, exc.strerror or exc))
    return validate_bytes(
        data,
        path=img_path,
        expect_firmware_size=expect_firmware_size,
        expect_dtb_size=expect_dtb_size,
        expect_img_size=expect_img_size,
        expect_kernel_size=expect_kernel_size,
        expect_ramdisk_size=expect_ramdisk_size,
        expect_page_size=expect_page_size,
        require_dtb=require_dtb,
    )


# ---------------------------------------------------------------------------
# 人类可读输出
# ---------------------------------------------------------------------------

_HEADERS = ("项目", "期望", "实际", "结论")
_WIDTHS = (34, 42, 46, 6)


def render(report: Report) -> str:
    """渲染为纯文本表格（手机/无网环境可直接读）。"""
    lines: List[str] = [
        "校验对象 : {0}".format(report.path),
        "判定     : {0}".format("PASS" if report.ok else "FAIL"),
    ]
    separator = "-" * (sum(_WIDTHS) + 6)
    lines.append(separator)
    lines.append("  ".join(_pad(title, width) for title, width in zip(_HEADERS, _WIDTHS)))
    lines.append(separator)
    for item in report.checks:
        lines.append(
            "  ".join(
                _pad(text, width)
                for text, width in zip(
                    (item.name, item.expected, item.actual, "[OK]" if item.ok else "[NG]"),
                    _WIDTHS,
                )
            )
        )
    lines.append(separator)
    meta = report.meta
    if meta.get("firmware_size") is not None:
        lines.append(
            "摘要     : 大小 {0} B / sha256 {1}".format(meta.get("size_bytes"), meta.get("sha256"))
        )
        lines.append(
            "           kernel {0} B = gzip {1} B + DTB {2} B；固件 {3} B；ramdisk 声明 {4} B".format(
                meta.get("kernel_size"),
                meta.get("gzip_size"),
                meta.get("dtb_size"),
                meta.get("firmware_size"),
                meta.get("ramdisk_declared"),
            )
        )
    if not report.ok:
        lines.append("失败项   : {0}".format(" / ".join(report.failed_names())))
        lines.append(
            "提示     : 结构不符的产物不要拿去 `fastboot boot`，先查打包链（kernel 段 = gzip(固件) + DTB）。"
        )
    lines.append("边界     : 只校验封装层；不校验固件语义与 DTB 内容（FDT 无校验和）。")
    return "\n".join(lines)


class _ArgumentParser(argparse.ArgumentParser):
    """用法错误统一返回 64，避免与"结构不符(2)"混淆。"""

    def error(self, message: str) -> None:  # type: ignore[override]
        self.print_usage(sys.stderr)
        sys.stderr.write("[USAGE] {0}\n".format(message))
        raise SystemExit(EXIT_USAGE)


def _build_parser() -> argparse.ArgumentParser:
    parser = _ArgumentParser(
        prog="validate_img.py",
        description="校验 Android boot image（ANDROID!）封装结构：头 / gzip / 附加 DTB / 各段长度",
    )
    parser.add_argument("img", help="boot image 路径（例如 boot-instantnoodlep.img）")
    parser.add_argument(
        "--expect-firmware-size", type=int, default=None,
        help="gzip 解压后固件的期望长度（实测 7340176）",
    )
    parser.add_argument(
        "--expect-dtb-size", type=int, default=None,
        help="kernel 段尾部附加 DTB 的期望长度（实测 872219）",
    )
    parser.add_argument(
        "--expect-img-size", type=int, default=None,
        help="整个 img 文件的期望长度（实测 6903808 / 6905856）",
    )
    parser.add_argument(
        "--expect-kernel-size", type=int, default=None,
        help="kernel 段的期望长度（实测 6899461 / 6900580；用于产物回归）",
    )
    parser.add_argument(
        "--expect-ramdisk-size", type=int, default=DEFAULT_RAMDISK_SIZE,
        help="ramdisk 段期望长度，默认 1（本项目封装契约）；传 -1 表示不校验契约值",
    )
    parser.add_argument(
        "--expect-page-size", type=int, default=DEFAULT_PAGE_SIZE,
        help="期望 page size，默认 2048",
    )
    parser.add_argument(
        "--allow-missing-dtb", action="store_true",
        help="允许 kernel 段尾部没有 DTB（默认不允许，本项目契约要求带）",
    )
    parser.add_argument("--json", action="store_true", help="以 JSON 输出（便于脚本/测试断言）")
    return parser


def main(argv: Optional[List[str]] = None) -> int:
    args = _build_parser().parse_args(argv)
    expect_ramdisk: Optional[int] = args.expect_ramdisk_size
    if expect_ramdisk is not None and expect_ramdisk < 0:
        expect_ramdisk = None
    try:
        report = validate_file(
            args.img,
            expect_firmware_size=args.expect_firmware_size,
            expect_dtb_size=args.expect_dtb_size,
            expect_img_size=args.expect_img_size,
            expect_kernel_size=args.expect_kernel_size,
            expect_ramdisk_size=expect_ramdisk,
            expect_page_size=args.expect_page_size,
            require_dtb=not args.allow_missing_dtb,
        )
    except ImageReadError as exc:
        sys.stderr.write("[ERROR] 读不了文件：{0}\n".format(exc))
        return EXIT_IO

    if args.json:
        sys.stdout.write(json.dumps(report.to_dict(), ensure_ascii=False, indent=2))
        sys.stdout.write("\n")
    else:
        sys.stdout.write(render(report))
        sys.stdout.write("\n")
    return EXIT_OK if report.ok else EXIT_STRUCTURE


if __name__ == "__main__":
    try:  # Windows 控制台可能不是 UTF-8；中文输出不应因编码而崩
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
        sys.stderr.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    sys.exit(main())
