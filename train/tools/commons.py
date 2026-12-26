#!/usr/bin/env python3
"""Real images (photos, diagrams, maps, scans) from Wikimedia Commons for the training set: images without text
must come out as photo/image with no title, and stray OCR text on photos (signs, labels) must not mislead the model.

  python3 train/tools/commons.py fetch [--n 200] [--seed 1]  → train/sources/commons.jsonl,
                                                               train/corpus/commons/files/<id>/<name>

Random files from the File: namespace (JPEG/PNG), downloaded as 1280 px thumbnails (thumb.wikimedia.org – only
the standard thumbnail sizes are served from cache; originals and other sizes answer with 429). The selection is
random, so it is written once; a rerun only downloads what is missing (--resample draws a new one). Most get a camera
or messenger style file name (IMG_1234.JPG, WhatsApp Image …), some keep their descriptive Commons name, as people's
own files do.
"""
from __future__ import annotations

import argparse, hashlib, json, random, re, sys, time, urllib.parse, urllib.request
from datetime import datetime, timedelta
from pathlib import Path

TRAIN = Path(__file__).resolve().parents[1]
SOURCES = TRAIN / "sources" / "commons.jsonl"
FILES = TRAIN / "corpus" / "commons" / "files"
UA = "tuck-datagen/0.1 (training data for an offline file-naming model)"
API = "https://commons.wikimedia.org/w/api.php"


def api(params: dict) -> dict:
    q = urllib.parse.urlencode({**params, "format": "json"})
    req = urllib.request.Request(f"{API}?{q}", headers={"User-Agent": UA})
    return json.loads(urllib.request.urlopen(req, timeout=30).read())


def file_name(rng: random.Random, title: str, mime: str) -> str:
    ext = ".png" if mime == "image/png" else rng.choice([".jpg", ".JPG", ".jpeg"])
    t = datetime(2024, 1, 1) + timedelta(seconds=rng.randrange(0, 1000 * 86400))
    style = rng.choices(["iphone", "pixel", "samsung", "camera", "whatsapp", "telegram", "messenger", "title"],
                        [25, 8, 10, 8, 12, 4, 5, 28])[0]
    if style == "iphone":
        return f"IMG_{rng.randint(1000, 9999)}{'.JPG' if ext != '.png' else '.PNG'}"
    if style == "pixel":
        return f"PXL_{t:%Y%m%d_%H%M%S}{rng.randint(100, 999)}.jpg"
    if style == "samsung":
        return f"{t:%Y%m%d_%H%M%S}.jpg"
    if style == "camera":
        return f"DSC{rng.randint(1000, 99999):05d}.JPG"
    if style == "whatsapp":
        return f"WhatsApp Image {t:%Y-%m-%d} at {t:%H.%M.%S}.jpeg"
    if style == "telegram":
        return f"photo_{t:%Y-%m-%d_%H-%M-%S}.jpg"
    if style == "messenger":
        return f"received_{rng.randint(10**14, 10**15)}.jpeg"
    stem = title.removeprefix("File:").rsplit(".", 1)[0].replace(" ", "_")[:80]
    return stem + ext


def cmd_fetch(a):
    rng = random.Random(a.seed)
    if SOURCES.exists() and not a.resample:
        rows = [json.loads(l) for l in SOURCES.open()]
        for r in rows:
            r["url"] = re.sub(r"/\d+px-", "/1280px-", r["url"])
        download(rows)
        return
    rows, seen = [], set()
    cont: dict = {}
    while len(rows) < a.n:
        # the same URL is served from cache with the same "random" pages → follow the continuation token
        data = api({"action": "query", "generator": "random", "grnnamespace": 6, "grnlimit": 50,
                    "prop": "imageinfo", "iiprop": "url|mime|size", "iiurlwidth": 1280, **cont})
        cont = data.get("continue") or {"grncontinue": f"0.{rng.randrange(10**9)}|0.{rng.randrange(10**9)}|0|0"}
        for p in data.get("query", {}).get("pages", {}).values():
            ii = (p.get("imageinfo") or [{}])[0]
            if ii.get("mime") not in ("image/jpeg", "image/png") or p["title"] in seen or not ii.get("thumburl"):
                continue
            if min(ii.get("width", 0), ii.get("height", 0)) < 400:
                continue
            seen.add(p["title"])
            rows.append({"id": "img-" + hashlib.sha256(p["title"].encode()).hexdigest()[:10], "title": p["title"],
                         "page": ii.get("descriptionurl"), "url": ii["thumburl"], "mime": ii["mime"],
                         "fileName": file_name(rng, p["title"], ii["mime"])})
        time.sleep(1)
    rows = rows[: a.n]
    SOURCES.parent.mkdir(parents=True, exist_ok=True)
    with SOURCES.open("w") as f:
        for r in rows:
            f.write(json.dumps(r, ensure_ascii=False) + "\n")
    download(rows)


def download(rows: list[dict]):
    ok = 0
    for r in rows:
        dst = FILES / r["id"] / r["fileName"]
        if dst.exists():
            ok += 1
            continue
        err = None
        for attempt in range(4):
            try:
                req = urllib.request.Request(r["url"], headers={"User-Agent": UA})
                data = urllib.request.urlopen(req, timeout=60).read()
                dst.parent.mkdir(parents=True, exist_ok=True)
                dst.write_bytes(data)
                ok += 1
                break
            except Exception as e:
                time.sleep(2 ** attempt * 2)
                err = e
        else:
            print(f"FAIL {r['title']}: {err}", file=sys.stderr)
        print(f"\r{ok}/{len(rows)}", end="", file=sys.stderr, flush=True)
        time.sleep(1.0)
    print(f"\n{ok} images → {FILES}", file=sys.stderr)


def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("fetch")
    s.add_argument("--n", type=int, default=200)
    s.add_argument("--seed", type=int, default=1)
    s.add_argument("--resample", action="store_true")
    s.set_defaults(f=cmd_fetch)
    a = p.parse_args()
    a.f(a)


if __name__ == "__main__":
    main()
