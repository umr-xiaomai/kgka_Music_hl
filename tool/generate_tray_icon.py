#!/usr/bin/env python3
"""从 lib/assets/logo.png 生成 Windows 托盘图标 windows/runner/resources/tray_icon.ico。

为什么需要单独一枚图标
======================

应用图标 `windows/runner/resources/app_icon.ico` 是给窗口/任务栏/安装包用的，
它的四角**完全不透明**（实测 16px 四角 alpha 全为 255）。把它直接塞进通知
区域会显示成一块实心蓝色方块，和系统其它托盘图标的风格明显冲突。

这个脚本生成一枚专门给托盘用的图标：

* 只打包托盘实际会用到的尺寸（16/20/24/32/40/48）。16 对应 100% 缩放，
  20 对应 125%，24 对应 150% —— 本机 150% 缩放下通知区域取的就是 24px。
  不再塞 256px：Windows 永远不会从托盘图标里取那么大的尺寸。
* 外形裁成圆角矩形并把圆角外区域置为全透明，这样在浅色/深色任务栏上
  都能看出是个独立的圆角图形，而不是一块方砖。

编码方式与 tool/make_ico.py 保持一致
====================================

小尺寸一律用 32bpp 未压缩 DIB（BGRA 自下而上）+ AND 掩膜，不用 PNG 压缩帧。
原因见 make_ico.py 的说明：Explorer 与传统图标加载器在 256px 以下对 PNG 帧
并不总能正确解码。托盘图标走的是 `LoadImage(..., LR_LOADFROMFILE)`，
任何解码失败都会导致图标空白 —— 这里不能冒险。

用法
====

    python tool/generate_tray_icon.py

脚本是幂等的：同样的输入永远得到同样的字节。产物需要提交进仓库，
构建机不需要装 Python。
"""

from __future__ import annotations

import os
import struct

from PIL import Image, ImageDraw

# 托盘实际会取用的尺寸。Windows 从 .ico 里挑最接近请求尺寸的那张。
SIZES = (16, 20, 24, 32, 40, 48)

# 圆角半径占边长的比例。22% 接近 Windows 11 图标的视觉比例，
# 在 16px 下还能留出可辨认的圆角（约 3.5px）。
CORNER_RADIUS_RATIO = 0.22

# 四周留白占边长的比例。0 会让图形紧贴托盘图标边界，看起来比邻居大一圈。
PADDING_RATIO = 0.02

HERE = os.path.dirname(os.path.abspath(__file__))
PROJECT_ROOT = os.path.dirname(HERE)
LOGO_PATH = os.path.join(PROJECT_ROOT, "lib", "assets", "logo.png")
OUTPUT_PATH = os.path.join(
    PROJECT_ROOT, "windows", "runner", "resources", "tray_icon.ico"
)


def rounded_mask(size: int) -> Image.Image:
    """生成一张 size×size 的圆角矩形 alpha 掩膜。

    内部用 4 倍超采样再缩小，让圆角边缘有半透明过渡像素 —— 直接画会得到
    锯齿边，在托盘这种小尺寸下非常明显。
    """
    scale = 4
    big = size * scale
    mask = Image.new("L", (big, big), 0)
    draw = ImageDraw.Draw(mask)

    pad = int(round(big * PADDING_RATIO))
    radius = int(round((size * CORNER_RADIUS_RATIO) * scale))
    # 半径不能超过可用区域的一半，否则 Pillow 画出来会变形。
    radius = max(1, min(radius, (big - 2 * pad) // 2))

    draw.rounded_rectangle(
        [pad, pad, big - pad - 1, big - pad - 1],
        radius=radius,
        fill=255,
    )
    return mask.resize((size, size), Image.LANCZOS)


def render(logo: Image.Image, size: int) -> Image.Image:
    """把 logo 缩放到 size 并套上圆角透明掩膜。"""
    # LANCZOS 在缩小图上比 BILINEAR 锐利，内嵌的音符在 16px 下更容易分辨。
    scaled = logo.resize((size, size), Image.LANCZOS).convert("RGBA")
    scaled.putalpha(rounded_mask(size))
    return scaled


def dib_bytes(img: Image.Image) -> bytes:
    """把 RGBA 图编码成 32bpp ICO DIB：BITMAPINFOHEADER + BGRA 自下而上 + AND 掩膜。

    与 tool/make_ico.py 的 dib_bytes 完全相同（那里的小尺寸帧也走这条路径）。
    AND 掩膜全 0；透明度由 BGRA 的 alpha 通道表达，这是 32bpp 图标的惯例。
    """
    width, height = img.size
    rgba = img.tobytes()

    rows = []
    for y in range(height - 1, -1, -1):
        row = rgba[y * width * 4 : (y + 1) * width * 4]
        rows.append(
            bytes(
                byte
                for x in range(width)
                for byte in (
                    row[x * 4 + 2],
                    row[x * 4 + 1],
                    row[x * 4],
                    row[x * 4 + 3],
                )
            )
        )

    mask_row_bytes = ((width + 31) // 32) * 4
    mask = bytes(mask_row_bytes * height)
    header = struct.pack(
        "<IiiHHIIiiII",
        40,          # biSize
        width,
        height * 2,  # XOR + AND 两幅图的高度
        1,           # biPlanes
        32,          # biBitCount
        0,           # biCompression = BI_RGB
        len(rgba) + len(mask),
        0, 0, 0, 0,
    )
    return header + b"".join(rows) + mask


def main() -> None:
    if not os.path.exists(LOGO_PATH):
        raise SystemExit(f"logo not found: {LOGO_PATH}")

    logo = Image.open(LOGO_PATH).convert("RGB")
    entries = [(size, size, dib_bytes(render(logo, size))) for size in SIZES]

    with open(OUTPUT_PATH, "wb") as handle:
        handle.write(struct.pack("<HHH", 0, 1, len(entries)))
        offset = 6 + 16 * len(entries)
        for width, height, payload in entries:
            handle.write(
                struct.pack(
                    "<BBBBHHII",
                    width % 256,   # 0 代表 256；本图标都小于 256
                    height % 256,
                    0,             # 调色板色数
                    0,             # 保留
                    1,             # 颜色平面
                    32,            # 位深
                    len(payload),
                    offset,
                )
            )
            offset += len(payload)
        for _, _, payload in entries:
            handle.write(payload)

    print(f"wrote {OUTPUT_PATH}")
    print(f"  sizes: {', '.join(f'{w}x{h}' for w, h, _ in entries)}")
    print(f"  bytes: {os.path.getsize(OUTPUT_PATH)}")


if __name__ == "__main__":
    main()
