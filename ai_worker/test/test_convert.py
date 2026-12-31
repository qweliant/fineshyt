"""Conversions run in parallel, so output names must be claimed atomically."""

from concurrent.futures import ThreadPoolExecutor
from io import BytesIO

import pytest
from fastapi.testclient import TestClient
from PIL import Image

from fineshyt_ai.domain import convert, curate
from fineshyt_ai.imaging.convert import unique_output_path
from fineshyt_ai.transports.http.app import app


def jpeg() -> bytes:
    buf = BytesIO()
    Image.new("RGB", (64, 48), "pink").save(buf, "JPEG")
    return buf.getvalue()


def test_same_name_in_parallel_never_collides(tmp_path):
    with ThreadPoolExecutor(16) as pool:
        paths = list(pool.map(lambda _: unique_output_path(tmp_path, "a"), range(64)))
    assert len(set(paths)) == 64


def test_convert_endpoint_accepts_an_upload(tmp_path, monkeypatch):
    monkeypatch.setattr(convert, "STATIC_UPLOADS_DIR", tmp_path)
    res = TestClient(app).post("/api/v1/convert", files={"file": ("a.jpg", jpeg())})
    assert res.status_code == 200
    assert Image.open(res.json()["jpeg_path"]).size == (64, 48)


def test_failed_save_leaves_no_empty_file(tmp_path, monkeypatch):
    monkeypatch.setattr(convert, "STATIC_UPLOADS_DIR", tmp_path)

    def fail(*args, **kwargs):
        raise OSError("disk full")

    data = jpeg()
    monkeypatch.setattr(Image.Image, "save", fail)
    with pytest.raises(OSError):
        convert.convert(data, "a.jpg")
    assert list(tmp_path.iterdir()) == []


def test_the_llm_gets_a_small_image():
    buf = BytesIO()
    Image.new("RGB", (1440, 960), "pink").save(buf, "JPEG")
    assert Image.open(BytesIO(curate.shrink(buf.getvalue()))).size == (768, 512)
