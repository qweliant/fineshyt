"""Link photos imported before 0.3.0 to their originals, and save the originals'
size, file type, bit depth and color profile, which decide the print quality.

Usage, from the repo root:
  ai_worker/.venv/bin/python scripts/backfill_originals.py /Volumes/Photos          # only looks
  ai_worker/.venv/bin/python scripts/backfill_originals.py /Volumes/Photos --write  # saves
  DATABASE_PATH=/path/to/fineshyt.db ...                                            # another db

Only reads from the photo folder. Matches by name, and by date when the photo
has one. If that doesn't settle it, compares the pictures. Photos it still can't
be sure of are left alone and listed. --write copies
the database to ~/.fineshyt-backups first. Running it again is safe.
"""
import argparse, collections, json, os, re, sqlite3, sys, unicodedata
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
from io import BytesIO
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO / "ai_worker/src"))

import numpy as np
import rawpy
from PIL import Image, ImageOps
from scipy.stats import rankdata
from fineshyt_ai.imaging.exif import extract_captured_at
from fineshyt_ai.imaging.io import RAW_EXTS
from fineshyt_ai.imaging.original import describe
from fineshyt_ai.schemas.convert import Original

Image.MAX_IMAGE_PIXELS = None
DB = os.environ.get("DATABASE_PATH") or str(REPO / "orchestrator/priv/fineshyt.db")
# Most like the original first.
ORDER = [".tif", ".tiff", ".psd", *sorted(RAW_EXTS), ".png", ".webp", ".bmp", ".tga", ".jpg", ".jpeg"]
RANK = {e: i for i, e in enumerate(ORDER)}

a = argparse.ArgumentParser()
a.add_argument("folder")
a.add_argument("--write", action="store_true")
args = a.parse_args()
if not os.path.isdir(args.folder):
    sys.exit(f"Can't find {args.folder}. Is the drive plugged in?")


def ext(p): return os.path.splitext(p)[1].lower()
def stem(p): return unicodedata.normalize("NFC", os.path.splitext(os.path.basename(p))[0]).lower()
def best(ps): return min(ps, key=lambda p: (RANK[ext(p)], p.count("/"), p))


def taken(path):
    """When the shot was taken, or None."""
    with open(path, "rb") as fp:
        if ext(path) not in RAW_EXTS:
            found = extract_captured_at(fp, ext(path))
        elif fp.read(8) == b"FUJIFILM":
            # A RAF starts with where its JPEG preview is, and that has the date.
            fp.seek(84)
            at, size = int.from_bytes(fp.read(4), "big"), int.from_bytes(fp.read(4), "big")
            fp.seek(at)
            found = extract_captured_at(BytesIO(fp.read(size)), ".jpg")
        else:
            # NEF and DNG are laid out like a TIFF.
            fp.seek(0)
            found = extract_captured_at(fp, ".tif")
    return datetime.fromisoformat(found) if found else None


def same_photo(ps):
    """One file or exact copies. A RAW and JPEG of one name can be different shots."""
    return len(ps) == 1 or len({os.path.getsize(p) for p in ps}) == 1


SIDE = 48
# In tests the same photo scored over 0.88, and others of the same name under 0.82.
ALIKE = 0.88
by_sight = []


def picture(path):
    """A small gray version, upright, without decoding more than needed."""
    if ext(path) in RAW_EXTS:
        with rawpy.imread(path) as raw:
            thumb = raw.extract_thumb()
            flip = raw.sizes.flip
        if thumb.format != rawpy.ThumbFormat.JPEG:
            return ImageOps.grayscale(Image.fromarray(thumb.data))
        img = Image.open(BytesIO(thumb.data))
        # Nikon previews don't say they're sideways. The RAW does.
        turn = {3: 180, 5: 90, 6: 270}.get(flip, 0) if img.getexif().get(274, 1) == 1 else 0
    else:
        img, turn = Image.open(path), 0
    img.draft("L", (400, 400))
    img = ImageOps.exif_transpose(img)
    if img.mode.startswith("I") or img.mode == "F":
        a = np.asarray(img, dtype=float)
        img = Image.fromarray((255 * a / max(a.max(), 1)).astype("uint8"))
    img = ImageOps.grayscale(img).rotate(turn, expand=True)
    img.thumbnail((400, 400))
    return img


def likeness(ours, other):
    """How alike two pictures are, up to 1, whatever their tones, crop or turn."""
    top = -1.0
    for turn in (0, 90, 180, 270):
        o = other.rotate(turn, expand=True)
        if (o.width > o.height) != (ours.width > ours.height) and ours.width != ours.height:
            continue
        o = ImageOps.fit(o, ours.size)
        a, b = (np.asarray(i.resize((SIDE, SIDE)), dtype=float).ravel() for i in (ours, o))
        if a.std() <= 1 and b.std() <= 1:
            return 1.0  # Both blank, like a shot with the lens cap on.
        if a.std() > 1 and b.std() > 1:
            top = max(top, float(np.corrcoef(a, b)[0, 1]))
            # By which parts are brighter, as a RAW can be developed any way.
            top = max(top, float(np.corrcoef(rankdata(a), rankdata(b))[0, 1]))
    return top


def by_picture(photo):
    """The candidates that show the same picture, with how alike each is."""
    name = stem(photo[2] or photo[1])
    shorter = re.fullmatch(r"(.+)_\d{1,2}", name)
    paths = files.get(name, []) + (files.get(shorter[1], []) if shorter else [])
    ours, found = picture(photo[1]), []
    for p in paths:
        try:
            found.append((likeness(ours, picture(p)), p))
        except Exception:
            pass
    return sorted(found, reverse=True)


files = collections.defaultdict(list)
for folder, folders, names in os.walk(args.folder):
    folders[:] = [f for f in folders if f[0] not in ".$"]
    for name in names:
        path = os.path.join(folder, name)
        if name[0] not in ".$" and ext(name) in RANK and os.path.getsize(path) > 0:
            files[stem(name)].append(path)


def by_name(photo, paths):
    """The best of them, unless it clearly shows something else."""
    path = best(paths)
    try:
        # A RAW developed very differently can score low, but not this low.
        # -1 is when one of them is blank, which says nothing.
        if -1 < likeness(picture(photo[1]), picture(path)) < 0.5:
            return "different picture"
    except Exception:
        pass
    return path


def match(photo):
    _, file_path, source, captured, _ = photo
    if source and os.path.isfile(source):
        return source
    name = stem(source or file_path)
    paths, renamed = files.get(name), False
    if not paths:
        # The second DSC_0001 imported is called DSC_0001_1.
        shorter = re.fullmatch(r"(.+)_\d{1,2}", name)
        paths, renamed = files.get(shorter[1]) if shorter else None, True
    if not paths:
        return "not found"
    if not captured:
        return "unsure" if renamed or not same_photo(paths) else by_name(photo, paths)
    when = datetime.fromisoformat(captured).replace(tzinfo=None)
    dates = {p: taken(p) for p in paths}
    agree = [p for p, d in dates.items() if d and abs((d - when).total_seconds()) <= 1]
    undated = [p for p, d in dates.items() if d is None]
    if agree:
        return best(agree)
    if undated:
        return "unsure" if renamed or not same_photo(undated) else by_name(photo, undated)
    return "other date"


def work(photo):
    try:
        path = match(photo)
        if photo[4] and path == photo[2]:
            # Only the file's size is missing.
            known = Original(**json.loads(photo[4]))
            return photo, path, known.model_copy(update={"bytes": os.path.getsize(path)})
        if not path.startswith("/"):
            alike = by_picture(photo)
            same = [p for score, p in alike if score >= ALIKE]
            if same:
                path = best(same)
                by_sight.append(photo[0])
        original = describe(Path(path), ext(path)) if path.startswith("/") else None
        if path.startswith("/") and not original:
            path = "unreadable"
    except Exception as e:
        path, original = f"error: {type(e).__name__}", None
    return photo, path, original


db = sqlite3.connect(DB if args.write else f"file:{DB}?mode=ro", uri=not args.write, timeout=30)
photos = db.execute(
    "select id, file_path, source_path, captured_at, original from photos "
    "where (original is null or json_extract(original, '$.bytes') is null) and curation_status in ('pending','complete','failed') order by id").fetchall()
print(f"{len(photos)} photos to do, {sum(map(len, files.values()))} files in {args.folder}", flush=True)

rows, left, kinds = [], collections.defaultdict(list), collections.Counter()
with ThreadPoolExecutor(6) as pool:
    for n, (photo, path, original) in enumerate(pool.map(work, photos), 1):
        if original:
            rows.append((path, original.model_dump_json(), photo[0]))
            kinds[original.format] += 1
        else:
            left[path].append(os.path.basename(photo[1] or ""))
        if n % 500 == 0:
            print(f"  {n} of {len(photos)}", flush=True)

print(f"\nMatched {len(rows)}:", ", ".join(f"{n} {k}" for k, n in kinds.most_common()))
print(f"Of those, {len(by_sight)} by comparing pictures")
for why, names in left.items():
    print(f"Left alone, {why}: {len(names)}, such as {', '.join(names[:5])}")

if not args.write:
    print("\nNothing saved. Add --write to save this.")
elif rows:
    backups = Path.home() / ".fineshyt-backups"
    backups.mkdir(exist_ok=True)
    backup = backups / f"before-originals-{datetime.now():%Y%m%d-%H%M%S}.db"
    with sqlite3.connect(backup) as copy:
        db.backup(copy)
    with db:
        db.executemany("update photos set source_path = ?, original = ? where id = ?", rows)
    print(f"\nSaved. The database from before is at {backup}")
