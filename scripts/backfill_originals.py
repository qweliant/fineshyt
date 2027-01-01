"""Link photos imported before 0.3.0 to their originals, and save the originals'
size, file type, bit depth and color profile, which decide the print quality.

Usage, from the repo root:
  ai_worker/.venv/bin/python scripts/backfill_originals.py /Volumes/Photos          # only looks
  ai_worker/.venv/bin/python scripts/backfill_originals.py /Volumes/Photos --write  # saves
  DATABASE_PATH=/path/to/fineshyt.db ...                                            # another db

Only reads from the photo folder. Matches by name, and by date when the photo
has one. Photos it can't be sure of are left alone and listed. --write copies
the database to ~/.fineshyt-backups first. Running it again is safe.
"""
import argparse, collections, json, os, re, sqlite3, sys, unicodedata
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
from io import BytesIO
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO / "ai_worker/src"))

from PIL import Image
from fineshyt_ai.imaging.exif import extract_captured_at
from fineshyt_ai.imaging.io import RAW_EXTS
from fineshyt_ai.imaging.original import describe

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
    return len({os.path.dirname(p) for p in ps}) == 1 or len({os.path.getsize(p) for p in ps}) == 1


files = collections.defaultdict(list)
for folder, folders, names in os.walk(args.folder):
    folders[:] = [f for f in folders if f[0] not in ".$"]
    for name in names:
        path = os.path.join(folder, name)
        if name[0] not in ".$" and ext(name) in RANK and os.path.getsize(path) > 0:
            files[stem(name)].append(path)


def match(photo):
    _, file_path, source, captured = photo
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
        return "unsure" if renamed or not same_photo(paths) else best(paths)
    when = datetime.fromisoformat(captured).replace(tzinfo=None)
    dates = {p: taken(p) for p in paths}
    agree = [p for p, d in dates.items() if d and abs((d - when).total_seconds()) <= 1]
    undated = [p for p, d in dates.items() if d is None]
    if agree:
        return best(agree)
    if undated:
        return "unsure" if renamed or not same_photo(undated) else best(undated)
    return "other date"


def work(photo):
    try:
        path = match(photo)
        original = describe(Path(path), ext(path)) if path.startswith("/") else None
        if path.startswith("/") and not original:
            path = "unreadable"
    except Exception as e:
        path, original = f"error: {type(e).__name__}", None
    return photo, path, original


db = sqlite3.connect(DB if args.write else f"file:{DB}?mode=ro", uri=not args.write, timeout=30)
photos = db.execute(
    "select id, file_path, source_path, captured_at from photos "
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
