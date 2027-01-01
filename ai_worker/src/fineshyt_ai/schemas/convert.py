"""Ingestion I/O — conversion, EXIF extraction, quality scoring."""

from pydantic import BaseModel


class Original(BaseModel):
    """Width and height are as the photo is seen, after any rotation."""

    width: int
    height: int
    format: str
    bits: int | None = None
    profile: str | None = None
    # Size of the file, which shows how hard a JPEG was compressed.
    bytes: int | None = None


class ConvertResponse(BaseModel):
    jpeg_path: str
    technical_score: int
    sharpness_score: int
    exposure_score: int
    captured_at: str | None = None
    original: Original | None = None


class ExifRequest(BaseModel):
    file_path: str


class ExifResponse(BaseModel):
    captured_at: str | None = None
    original: Original | None = None


class QualityScoresRequest(BaseModel):
    file_path: str


class QualityScoresResponse(BaseModel):
    technical_score: int
    sharpness_score: int
    exposure_score: int
