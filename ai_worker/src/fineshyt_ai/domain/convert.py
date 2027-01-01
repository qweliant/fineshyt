"""Conversion pipeline — source file → resized JPEG + quality scores + EXIF.

Also exposes the narrower `quality_scores` and `exif` operations used by
backfill tasks.
"""

from io import BytesIO
from pathlib import Path

from fineshyt_ai.config import STATIC_UPLOADS_DIR
from fineshyt_ai.imaging.convert import resize_to_long_edge, unique_output_path
from fineshyt_ai.imaging.exif import extract_captured_at
from fineshyt_ai.imaging.io import open_as_pil
from fineshyt_ai.imaging.original import describe
from fineshyt_ai.imaging.quality import compute_quality_scores
from fineshyt_ai.schemas.convert import ConvertResponse, ExifResponse, QualityScoresResponse


def convert(data: bytes, filename: str, rotate: int | None = None) -> ConvertResponse:
    """Open → score → resize → write JPEG → return the new path + scores.

    Takes bytes because the source may be a RAW's embedded preview, or live on
    a drive Docker can't bind-mount. The filename's extension drives
    RAW-vs-PIL backend selection.

    Quality scoring runs on the full-resolution source before downsize —
    the 1440 JPEG has already lost the high-frequency detail that
    sharpness relies on. EXIF is read from the source too, before
    conversion strips it.

    `rotate` (degrees counter-clockwise) replaces the image's own orientation
    tag, for RAW previews whose orientation is only known from the RAW.
    """
    ext = Path(filename).suffix.lower()
    captured_at = extract_captured_at(BytesIO(data), ext)
    img = open_as_pil(BytesIO(data), ext, rotate)
    scores = compute_quality_scores(img)
    img = resize_to_long_edge(img, 1440)

    STATIC_UPLOADS_DIR.mkdir(parents=True, exist_ok=True)
    out = unique_output_path(STATIC_UPLOADS_DIR, Path(filename).stem)
    try:
        img.save(out, "JPEG", quality=82, optimize=True)
    except Exception:
        out.unlink(missing_ok=True)
        raise

    return ConvertResponse(
        jpeg_path=str(out),
        technical_score=scores["overall"],
        sharpness_score=scores["sharpness"],
        exposure_score=scores["exposure"],
        captured_at=captured_at,
        original=describe(BytesIO(data), ext),
    )


def exif(path: Path) -> ExifResponse:
    """What `path` says about itself: when it was taken, its size and format."""
    ext = path.suffix.lower()
    with open(path, "rb") as fp:
        captured_at = extract_captured_at(fp, ext)
    return ExifResponse(captured_at=captured_at, original=describe(path, ext))


def quality_scores(path: Path) -> QualityScoresResponse:
    """Compute technical scores from `path` — used by the backfill task."""
    with open(path, "rb") as fp:
        img = open_as_pil(fp, path.suffix.lower())
    scores = compute_quality_scores(img)
    return QualityScoresResponse(
        technical_score=scores["overall"],
        sharpness_score=scores["sharpness"],
        exposure_score=scores["exposure"],
    )
