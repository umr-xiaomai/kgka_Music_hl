"""Generate a Windows .ico from lib/assets/logo.png with the conventional layout.

Pillow's ICO writer is all-PNG-or-all-BMP; Windows' legacy icon loader (and
thus Explorer at 16/32/48) only reliably decodes BMP frames below 256px, so the
file is assembled by hand here:
  * 256x256  -> PNG-compressed (Windows Vista+ convention)
  * 128/64/48/32/24/16 -> 32bpp uncompressed DIB (BGRA, bottom-up) + AND mask

Usage: python make_ico.py <project_root>
Writes windows/runner/resources/app_icon.ico
"""
import struct
import sys
from pathlib import Path

from PIL import Image

BMP_SIZES = [16, 24, 32, 48, 64, 128]
PNG_SIZES = [256]


def dib_bytes(img: Image.Image) -> bytes:
    """Encode an RGBA image as a 32bpp ICO DIB: BITMAPINFOHEADER + BGRA rows
    (bottom-up) + 1bpp AND mask (all zeros = fully opaque)."""
    w, h = img.size
    rgba = img.tobytes()
    # BGRA, rows flipped (bottom-up)
    rows = []
    for y in range(h - 1, -1, -1):
        row = rgba[y * w * 4 : (y + 1) * w * 4]
        rows.append(bytes(b for px in range(w) for b in (row[px * 4 + 2], row[px * 4 + 1], row[px * 4], row[px * 4 + 3])))
    mask_row_bytes = ((w + 31) // 32) * 4
    mask = bytes(mask_row_bytes * h)
    header = struct.pack("<IiiHHIIiiII", 40, w, h * 2, 1, 32, 0, len(rgba) + len(mask), 0, 0, 0, 0)
    return header + b"".join(rows) + mask


def png_bytes(img: Image.Image) -> bytes:
    from io import BytesIO

    buf = BytesIO()
    img.save(buf, format="PNG", optimize=True)
    return buf.getvalue()


def main() -> int:
    root = Path(sys.argv[1]).resolve()
    src = root / "lib" / "assets" / "logo.png"
    dst = root / "windows" / "runner" / "resources" / "app_icon.ico"

    img = Image.open(src).convert("RGBA")
    entries = []  # (w, h, payload)
    for s in PNG_SIZES:
        entries.append((s, s, png_bytes(img.resize((s, s), Image.LANCZOS))))
    for s in BMP_SIZES:
        entries.append((s, s, dib_bytes(img.resize((s, s), Image.LANCZOS))))

    dst.parent.mkdir(parents=True, exist_ok=True)
    with dst.open("wb") as fp:
        fp.write(struct.pack("<HHH", 0, 1, len(entries)))
        offset = 6 + 16 * len(entries)
        for w, h, payload in entries:
            fp.write(struct.pack("<BBBBHHII", w % 256, h % 256, 0, 0, 1, 32, len(payload), offset))
            offset += len(payload)
        for _, _, payload in entries:
            fp.write(payload)
    print(f"wrote {dst} ({dst.stat().st_size} bytes, {len(entries)} frames)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
