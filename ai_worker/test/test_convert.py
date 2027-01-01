"""Conversions run in parallel, so output names must be claimed atomically."""

from concurrent.futures import ThreadPoolExecutor
from io import BytesIO

import pytest
from fastapi.testclient import TestClient
from PIL import Image, ImageCms, TiffImagePlugin

from fineshyt_ai.domain import convert, curate
from fineshyt_ai.imaging.convert import unique_output_path
from fineshyt_ai.imaging.exif import extract_captured_at
from fineshyt_ai.imaging.original import describe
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


def test_convert_endpoint_accepts_a_path(tmp_path, monkeypatch):
    monkeypatch.setattr(convert, "STATIC_UPLOADS_DIR", tmp_path / "out")
    source = tmp_path / "été 1.jpg"
    source.write_bytes(jpeg())

    def post(path):
        return TestClient(app).post("/api/v1/convert", data={"path": str(path)})

    res = post(source)
    assert res.status_code == 200
    assert Image.open(res.json()["jpeg_path"]).size == (64, 48)
    # What tells the orchestrator to upload instead.
    assert post(tmp_path / "missing.jpg").status_code == 404


def test_the_date_is_when_the_photo_was_taken():
    exif = Image.Exif()
    exif[306] = "2026:12:01 10:00:00"  # Edited
    exif.get_ifd(0x8769)[36867] = "2020:05:05 09:00:00"  # Taken
    buf = BytesIO()
    Image.new("RGB", (8, 8)).save(buf, "JPEG", exif=exif)
    assert extract_captured_at(buf, ".jpg") == "2020-05-05T09:00:00"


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


def test_sideways_photos_are_turned_upright(tmp_path, monkeypatch):
    monkeypatch.setattr(convert, "STATIC_UPLOADS_DIR", tmp_path)
    img = Image.new("RGB", (60, 40), "white")
    img.paste("black", (0, 0, 20, 40))  # Dark on the left.
    tag = Image.Exif()
    tag[274] = 6  # Needs a quarter turn clockwise.
    buf = BytesIO()
    img.save(buf, "JPEG", exif=tag)

    def post(**data):
        files = {"file": ("a.jpg", buf.getvalue())}
        res = TestClient(app).post("/api/v1/convert", files=files, data=data)
        return Image.open(res.json()["jpeg_path"]).convert("L")

    # Clockwise puts the left edge on top, whether the photo's tag says so or
    # the RAW did. An explicit value wins, so it's never turned twice.
    for out in (post(), post(rotate=270)):
        assert out.size == (40, 60)
        assert out.getpixel((20, 5)) < 60 < 200 < out.getpixel((20, 50))
    assert post(rotate=0).size == (60, 40)


def test_originals_are_described(tmp_path, monkeypatch):
    monkeypatch.setattr(convert, "STATIC_UPLOADS_DIR", tmp_path / "out")
    srgb = ImageCms.ImageCmsProfile(ImageCms.createProfile("sRGB")).tobytes()
    tag = Image.Exif()
    tag[274] = 6  # Taken sideways.
    path = tmp_path / "a.tif"
    Image.new("RGB", (60, 40)).save(path, exif=tag, icc_profile=srgb)
    client = TestClient(app)
    expected = {"width": 40, "height": 60, "format": "tiff", "bits": 8}

    exif = client.post("/api/v1/exif", json={"file_path": str(path)}).json()["original"]
    assert expected.items() <= exif.items()
    assert "sRGB" in exif["profile"]
    res = client.post("/api/v1/convert", data={"path": str(path)}).json()
    assert res["original"] == exif

    jpg = tmp_path / "a.jpg"
    Image.new("RGB", (60, 40)).save(jpg, exif=tag)
    expected |= {"format": "jpeg", "bytes": jpg.stat().st_size}
    assert describe(jpg, ".jpg").model_dump(exclude_none=True) == expected

    Image.new("I;16", (30, 20)).save(path)
    assert describe(path, ".tif").bits == 16
    path.write_bytes(b"not a photo")
    assert describe(path, ".tif") is None
    assert describe(path, ".nef") is None


def test_a_raw_is_described_as_seen(tmp_path):
    path = tmp_path / "a.dng"
    tags = TiffImagePlugin.ImageFileDirectory_v2()
    tags[262] = 32803  # Color filter array
    tags[271], tags[272], tags[50708] = "Make", "Model", "Make Model"
    tags[274] = 6  # Taken sideways
    for tag, kind, value in [
        (33421, 3, (2, 2)),
        (33422, 1, b"\x00\x01\x01\x02"),
        (50706, 1, b"\x01\x04\x00\x00"),
        (50717, 4, 16383),
    ]:
        tags.tagtype[tag] = kind
        tags[tag] = value
    Image.new("I;16", (640, 480), 900).save(path, "TIFF", tiffinfo=tags)

    original = describe(path, ".dng")
    assert (original.width, original.height) == (480, 640)
    assert (original.format, original.bits) == ("raw", 14)
    assert original.bytes == path.stat().st_size
