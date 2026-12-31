"""Ingestion endpoints — conversion, EXIF, and quality-score backfill ops."""

from pathlib import Path

from fastapi import APIRouter, File, Form, HTTPException, UploadFile

from fineshyt_ai.domain import convert as convert_domain
from fineshyt_ai.errors import error_detail
from fineshyt_ai.schemas.convert import (
    ConvertResponse,
    ExifRequest,
    ExifResponse,
    QualityScoresRequest,
    QualityScoresResponse,
)

router = APIRouter(prefix="/api/v1", tags=["Ingestion"])


@router.post("/convert", response_model=ConvertResponse)
def convert_file(
    file: UploadFile | None = File(default=None),
    path: str | None = Form(default=None),
    rotate: int | None = Form(default=None),
):
    """Convert a source image to a resized JPEG + scores.

    Takes either `path`, or the bytes as a multipart upload. The path is much
    quicker for large TIFFs, but under Docker the photo may be on a drive this
    container can't see. That's a 404, and the orchestrator uploads instead.
    The file name's extension picks the RAW vs PIL decode path.
    """
    # Sync on purpose: decoding is CPU-bound, so it belongs in a thread.
    if path is not None:
        source = Path(path)
        if not source.is_file():
            raise HTTPException(status_code=404, detail="File not found")
        name = source.name
    elif file is not None:
        name = file.filename or ""
    else:
        raise HTTPException(status_code=422, detail="Send a path or a file")

    try:
        data = source.read_bytes() if path is not None else file.file.read()
        return convert_domain.convert(data, name, rotate)
    except Exception as e:
        raise HTTPException(
            status_code=500,
            detail=error_detail("convert", e, filename=name),
        )


@router.post("/exif", response_model=ExifResponse)
def read_exif(request: ExifRequest):
    path = Path(request.file_path)
    if not path.is_file():
        raise HTTPException(status_code=404, detail=f"File not found: {request.file_path}")
    return convert_domain.exif(path)


@router.post("/quality_scores", response_model=QualityScoresResponse)
def quality_scores(request: QualityScoresRequest):
    path = Path(request.file_path)
    if not path.is_file():
        raise HTTPException(status_code=404, detail=f"File not found: {request.file_path}")
    try:
        return convert_domain.quality_scores(path)
    except Exception as e:
        raise HTTPException(
            status_code=500,
            detail=error_detail("quality_scores", e, file_path=request.file_path),
        )
