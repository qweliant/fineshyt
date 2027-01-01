"""What an original file holds, to work out how large it can be printed."""

from io import SEEK_END, BytesIO
from pathlib import Path
from typing import BinaryIO

from PIL import Image, ImageCms

from fineshyt_ai.imaging.io import RAW_EXTS
from fineshyt_ai.schemas.convert import Original

# Orientation tags for a quarter turn, which swap width and height.
_SIDEWAYS = {5, 6, 7, 8}


def describe(fp: BinaryIO | Path, ext: str) -> Original | None:
    """Read dimensions, file size, format, bit depth and color profile without decoding pixels.

    None if it can't be read: a photo is still worth importing without this.
    """
    try:
        size = fp.stat().st_size if isinstance(fp, Path) else fp.seek(0, SEEK_END)
        if not isinstance(fp, Path):
            fp.seek(0)
        original = _raw(fp) if ext in RAW_EXTS else _image(fp)
        return original.model_copy(update={"bytes": size})
    except Exception:
        return None


def _raw(fp: BinaryIO | Path) -> Original:
    import rawpy

    with rawpy.imread(str(fp) if isinstance(fp, Path) else fp) as raw:
        sizes = raw.sizes
        width, height = sizes.iwidth, sizes.iheight
        # libraw's flip: 5 and 6 are quarter turns.
        if sizes.flip in (5, 6):
            width, height = height, width
        # The profile is chosen when it's developed.
        return Original(
            width=width, height=height, format="raw", bits=int(raw.white_level).bit_length()
        )


def _image(fp: BinaryIO | Path) -> Original:
    with Image.open(fp) as img:
        kind = (img.format or "").lower()
        # Pillow turns a TIFF's size itself, so use what the file says.
        width, height = (img.tag_v2[256], img.tag_v2[257]) if kind == "tiff" else img.size
        if img.getexif().get(274) in _SIDEWAYS:
            width, height = height, width
        bits = None
        if kind == "tiff":
            bits = img.tag_v2.get(258, 1)
            bits = max(bits) if isinstance(bits, tuple) else bits
        elif kind in ("jpeg", "mpo", "webp"):
            bits = 8
        return Original(
            width=width,
            height=height,
            format="jpeg" if kind == "mpo" else kind,
            bits=bits,
            profile=_profile(img.info.get("icc_profile")),
        )


def _profile(icc: bytes | None) -> str | None:
    if not icc:
        return None
    try:
        name = ImageCms.getProfileDescription(ImageCms.ImageCmsProfile(BytesIO(icc)))
        return name.strip()[:100] or None
    except Exception:
        return None
