"""Long-edge resize + unique-path allocation for the conversion pipeline."""

from pathlib import Path

from PIL import Image


def resize_to_long_edge(img: Image.Image, long_edge: int) -> Image.Image:
    """Resize so the longer edge equals `long_edge`, preserving aspect ratio."""
    w, h = img.size
    if max(w, h) <= long_edge:
        return img
    if w >= h:
        return img.resize((long_edge, round(h * long_edge / w)), Image.LANCZOS)
    return img.resize((round(w * long_edge / h), long_edge), Image.LANCZOS)


def unique_output_path(uploads_dir: Path, stem: str) -> Path:
    """Reserve a non-colliding `<stem>.jpg` path, suffixing `_N` on collision.

    Creates the empty file, because conversions run in parallel: two photos
    with the same name would otherwise both see it as free.
    """
    out = uploads_dir / f"{stem}.jpg"
    counter = 1
    while True:
        try:
            out.touch(exist_ok=False)
            return out
        except FileExistsError:
            out = uploads_dir / f"{stem}_{counter}.jpg"
            counter += 1
