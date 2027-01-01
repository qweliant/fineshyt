"""Files that aren't what they seem, and the script that links old photos."""

import json
import os
import sqlite3
import subprocess
import sys
from io import BytesIO
from pathlib import Path

import numpy as np
import pytest
from PIL import Image, ImageFilter, ImageOps

from fineshyt_ai.imaging.io import open_as_pil
from fineshyt_ai.imaging.original import describe

SCRIPT = Path(__file__).resolve().parents[2] / "scripts/backfill_originals.py"


def scene(seed, size=(300, 200)):
    """A made-up photo. Another seed gives an unrelated one."""
    noise = np.random.default_rng(seed).integers(0, 255, (9, 13, 3), dtype="uint8")
    return Image.fromarray(noise).resize(size, Image.BICUBIC).filter(ImageFilter.GaussianBlur(2))


def test_files_that_are_not_what_they_seem(tmp_path):
    img = scene(1)
    jpg = tmp_path / "really.jpg"
    img.save(jpg, quality=90)
    data = jpg.read_bytes()

    # Cut short: the size is known, though it can't be opened in full.
    cut = tmp_path / "cut.jpg"
    cut.write_bytes(data[: len(data) // 2])
    assert describe(cut, ".jpg").bytes == len(data) // 2
    # Named for another format, or as a RAW.
    wrong = tmp_path / "wrong.tif"
    wrong.write_bytes(data)
    assert describe(wrong, ".tif").format == "jpeg"
    assert describe(wrong, ".nef") is None
    assert describe(tmp_path, ".tif") is None
    assert describe(tmp_path / "gone.tif", ".tif") is None

    for mode in ("1", "L", "CMYK", "RGBA"):
        path = tmp_path / f"{mode}.tif"
        img.convert(mode).save(path)
        got = describe(path, ".tif")
        assert (got.width, got.height, got.bits) == (300, 200, 1 if mode == "1" else 8), mode


@pytest.mark.parametrize("orientation", range(1, 9))
def test_every_way_of_holding_a_camera(tmp_path, orientation):
    tag = Image.Exif()
    tag[274] = orientation
    for kind in ("jpg", "tif", "png", "webp"):
        path = tmp_path / f"a.{kind}"
        scene(1).save(path, exif=tag)
        seen = open_as_pil(BytesIO(path.read_bytes()), path.suffix).size
        got = describe(path, path.suffix)
        assert (got.width, got.height) == seen, kind


def test_very_large_scans_can_be_opened():
    # 200 megapixels: a stitched panorama, which Pillow refuses by default.
    fp = BytesIO()
    Image.new("1", (20000, 10000)).save(fp, "PNG")
    fp.seek(0)
    assert describe(fp, ".png").width == 20000


# ── the script ───────────────────────────────────────────────────────────────


@pytest.fixture
def library(tmp_path):
    """A library database, its small copies, a drive, and a way to run the script."""

    class Library:
        drive = tmp_path / "drive"
        copies = tmp_path / "copies"
        db = tmp_path / "library.db"

        def photo(self, name, img, taken=None, status="complete", source=None, original=None):
            path = self.copies / f"{name}.jpg"
            if img:
                small = img.copy()
                small.thumbnail((144, 144))
                small.convert("RGB").save(path)
            with sqlite3.connect(self.db) as db:
                return db.execute(
                    "insert into photos (file_path, source_path, captured_at, original,"
                    " curation_status, user_rating) values (?, ?, ?, ?, ?, 5)",
                    (str(path), source and str(source), taken, original, status),
                ).lastrowid

        def file(self, name, img, taken=None):
            path = self.drive / name
            path.parent.mkdir(parents=True, exist_ok=True)
            tag = Image.Exif()
            if taken:
                tag[306] = taken
            img.save(path, exif=tag)
            return path

        def run(self, *args, ok=True):
            done = subprocess.run(
                [sys.executable, str(SCRIPT), str(self.drive), *args],
                env=os.environ | {"DATABASE_PATH": str(self.db), "HOME": str(tmp_path / "home")},
                capture_output=True,
                text=True,
            )
            assert (done.returncode == 0) == ok, done.stderr
            return done.stdout + done.stderr

        def found(self, id):
            query = "select source_path, original from photos where id = ?"
            with sqlite3.connect(self.db) as db:
                path, original = db.execute(query, (id,)).fetchone()
            return path and Path(path).name, original and json.loads(original)

    lib = Library()
    for folder in (lib.drive, lib.copies, tmp_path / "home"):
        folder.mkdir()
    with sqlite3.connect(lib.db) as db:
        db.execute(
            "create table photos (id integer primary key, file_path text, source_path text,"
            " captured_at text, original text, curation_status text, user_rating integer)"
        )
    return lib


def test_script_tells_photos_apart(library):
    lib, a, b = library, scene(1), scene(2)
    may, june = "2025:05:01 10:00:00", "2025:06:01 10:00:00"

    # Camera numbers started over, and the dates tell which.
    lib.file("2024/DSC_1.jpg", b, june)
    lib.file("2025/DSC_1.jpg", a, may)
    dated = lib.photo("DSC_1", a, "2025-05-01T10:00:00")
    # Same name in one folder, but different shots. Only the picture tells.
    lib.file("x/DSC_2.tif", b)
    lib.file("x/DSC_2.jpg", a)
    pair = lib.photo("DSC_2", a)
    # The only file with the name is a different photo.
    lib.file("DSC_3.jpg", b)
    other = lib.photo("DSC_3", a)
    # Imported second, edited brighter and turned, with a date from the edit.
    lib.file("DSC_4.tif", ImageOps.autocontrast(a.rotate(90, expand=True), cutoff=10), june)
    edited = lib.photo("DSC_4_1", a, "2025-05-01T10:00:00")
    # An empty file, and one with an accent spelled the way Macs do.
    (lib.drive / "DSC_5.tif").write_bytes(b"")
    lib.file("DSC_5.jpg", a)
    empty = lib.photo("DSC_5", a)
    lib.file("E\u0301te\u0301.jpg", a)
    accent = lib.photo("\u00c9t\u00e9", a)
    # A file that only looks like a photo.
    (lib.drive / "DSC_6.tif").write_bytes(b"not a photo")
    broken = lib.photo("DSC_6", a)
    nowhere = lib.photo("DSC_7", a)
    rejected = lib.photo("DSC_1", a, status="rejected")

    out = lib.run("--write")
    got = lib.found(dated)
    assert got[0] == "DSC_1.jpg" and got[1]["bytes"] == (lib.drive / "2025/DSC_1.jpg").stat().st_size
    assert lib.found(pair)[0] == "DSC_2.jpg"
    assert lib.found(edited)[0] == "DSC_4.tif"
    assert lib.found(empty)[0] == "DSC_5.jpg"
    assert lib.found(accent)[1]["width"] == 300
    for id in (other, broken, nowhere, rejected):
        assert lib.found(id) == (None, None), id
    assert "Left alone" in out


def test_script_only_writes_when_told_and_can_be_run_again(library):
    lib, a = library, scene(1)
    path = lib.file("A.jpg", a)
    id = lib.photo("A", a)
    before = {p: p.stat().st_mtime_ns for p in lib.drive.rglob("*")}

    assert "Nothing saved" in lib.run()
    assert lib.found(id) == (None, None)
    lib.run("--write")
    first = lib.found(id)
    assert first[0] == "A.jpg"
    backups = list((lib.db.parent / "home/.fineshyt-backups").iterdir())
    assert len(backups) == 1
    with sqlite3.connect(backups[0]) as db:
        assert db.execute("select original, user_rating from photos").fetchone() == (None, 5)

    assert "0 photos to do" in lib.run("--write")
    assert lib.found(id) == first
    assert {p: p.stat().st_mtime_ns for p in lib.drive.rglob("*")} == before

    # Details from before file sizes were kept, whose original has since moved.
    old = '{"width": 300, "height": 200, "format": "jpeg"}'
    kept = lib.photo("B", a, source=path, original=old)
    moved = lib.photo("C", a, source=lib.drive / "was/C.jpg", original=old)
    lib.file("now/C.jpg", a)
    lib.run("--write")
    assert lib.found(kept)[1]["bytes"] == path.stat().st_size
    assert lib.found(moved)[1]["bytes"] == (lib.drive / "now/C.jpg").stat().st_size


def test_script_says_what_is_missing(library):
    lib, a = library, scene(1)
    # No copy to compare with, and two files to choose from.
    lib.file("x/A.jpg", a)
    lib.file("y/A.jpg", scene(2))
    gone = lib.photo("A", None)
    with sqlite3.connect(lib.db) as db:
        none = db.execute("insert into photos (curation_status) values ('pending')").lastrowid
    lib.run("--write")
    assert lib.found(gone) == lib.found(none) == (None, None)

    lib.drive.rename(lib.drive.with_name("unplugged"))
    assert "plugged in" in lib.run(ok=False)
