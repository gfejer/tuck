#!/usr/bin/env python3
"""Screenshots of real public web pages for the training set (screenshots are ~18% of the expected files).

  python3 train/tools/shots.py urls [--seed 1]      → train/sources/shots-web.jsonl (URL list)
  python3 train/tools/shots.py render [--limit N]   → train/corpus/shots/files/<id>/<screenshot name>.png

Rendering goes through `tuck-datagen render` (WebKit viewport snapshot at 2× scale). Each shot gets a random
window-sized or selection-sized viewport, a random scroll position, and a file name in the default format of
macOS or Windows (Hungarian or English system language). macOS shots carry the screenshot xattrs like real ones
(kMDItemIsScreenCapture, kMDItemScreenCaptureType); Windows-style names (e.g. a shot received in a chat) have none,
so the model also learns to recognize a screenshot from its name and content.
"""
from __future__ import annotations

import argparse, hashlib, json, plistlib, random, subprocess, sys, urllib.parse, urllib.request
from datetime import datetime, timedelta
from pathlib import Path

TRAIN = Path(__file__).resolve().parents[1]
ROOT = TRAIN.parent
SOURCES = TRAIN / "sources" / "shots-web.jsonl"
OUT = TRAIN / "corpus" / "shots"
FILES = OUT / "files"
DATAGEN = ROOT / ".build" / "release" / "tuck-datagen"
UA = "tuck-datagen/0.1 (training data for an offline file-naming model)"

# Public pages people typically take screenshots of: news, shops, public services, school/university portals,
# developer docs and Q&A, maps, timetables, recipes, forums.
CURATED = [
    "https://telex.hu/", "https://index.hu/", "https://444.hu/", "https://hvg.hu/", "https://www.portfolio.hu/",
    "https://24.hu/", "https://www.origo.hu/", "https://www.bbc.com/news", "https://www.theguardian.com/international",
    "https://www.reuters.com/", "https://www.spiegel.de/",
    "https://www.emag.hu/", "https://www.alza.hu/", "https://www.arukereso.hu/", "https://www.mediamarkt.hu/",
    "https://www.ikea.com/hu/hu/", "https://www.decathlon.hu/", "https://www.libri.hu/", "https://www.jofogas.hu/",
    "https://www.amazon.com/", "https://www.ebay.com/",
    "https://magyarorszag.hu/", "https://nav.gov.hu/", "https://www.kormany.hu/", "https://www.posta.hu/",
    "https://www.mavcsoport.hu/", "https://bkk.hu/", "https://www.volanbusz.hu/", "https://www.idokep.hu/",
    "https://www.met.hu/", "https://www.otpbank.hu/portal/hu/Lakossagi", "https://www.mnb.hu/", "https://www.ksh.hu/",
    "https://www.bme.hu/", "https://www.elte.hu/", "https://u-szeged.hu/", "https://unideb.hu/",
    "https://www.felvi.hu/", "https://www.oktatas.hu/", "https://www.coursera.org/",
    "https://www.khanacademy.org/", "https://ocw.mit.edu/",
    "https://github.com/trending", "https://github.com/apple/swift/issues", "https://stackoverflow.com/questions",
    "https://news.ycombinator.com/", "https://docs.python.org/3/library/json.html",
    "https://developer.apple.com/documentation/swiftui", "https://developer.mozilla.org/en-US/docs/Web/CSS/grid",
    "https://pypi.org/project/numpy/", "https://www.npmjs.com/package/react", "https://huggingface.co/models",
    "https://www.openstreetmap.org/#map=13/47.4979/19.0402", "https://www.nosalty.hu/", "https://streetkitchen.hu/",
    "https://www.allrecipes.com/", "https://www.reddit.com/r/hungary/", "https://www.imdb.com/chart/top/",
    "https://port.hu/", "https://www.jegy.hu/", "https://www.booking.com/", "https://www.szallas.hu/",
    "https://www.wizzair.com/hu-hu", "https://www.ryanair.com/hu/hu", "https://www.weather.com/",
    "https://www.speedtest.net/", "https://www.w3schools.com/python/", "https://en.cppreference.com/w/cpp/container/vector",
    "https://www.wolframalpha.com/", "https://www.desmos.com/calculator", "https://www.geogebra.org/calculator",
    "https://translate.google.com/", "https://www.deepl.com/translator", "https://chess.com/", "https://lichess.org/",
]


def wiki_random(lang: str, n: int) -> list[str]:
    q = urllib.parse.urlencode({"action": "query", "list": "random", "rnnamespace": 0, "rnlimit": n, "format": "json"})
    req = urllib.request.Request(f"https://{lang}.wikipedia.org/w/api.php?{q}", headers={"User-Agent": UA})
    data = json.loads(urllib.request.urlopen(req, timeout=30).read())
    return [f"https://{lang}.wikipedia.org/wiki/" + urllib.parse.quote(p["title"].replace(" ", "_"))
            for p in data["query"]["random"]]


def cmd_urls(a):
    rng = random.Random(a.seed)
    rows = [{"url": u, "category": "curated"} for u in CURATED]
    for lang, n in (("hu", 70), ("en", 50), ("de", 10)):
        rows += [{"url": u, "category": f"wikipedia-{lang}"} for u in wiki_random(lang, n)]
    cc = [json.loads(l) for l in (TRAIN / "sources" / "cc-pdf.jsonl").open()]
    hosts = sorted({urllib.parse.urlsplit(r["url"]).netloc for r in cc if r.get("tld") == "hu"})
    other = sorted({urllib.parse.urlsplit(r["url"]).netloc for r in cc if r.get("tld") != "hu"})
    rows += [{"url": f"https://{h}/", "category": "site-hu"} for h in rng.sample(hosts, min(110, len(hosts)))]
    rows += [{"url": f"https://{h}/", "category": "site-other"} for h in rng.sample(other, min(40, len(other)))]
    for r in rows:
        r["id"] = "shot-" + hashlib.sha256(r["url"].encode()).hexdigest()[:10]
    SOURCES.parent.mkdir(parents=True, exist_ok=True)
    with SOURCES.open("w") as f:
        for r in rows:
            f.write(json.dumps(r, ensure_ascii=False) + "\n")
    print(f"{len(rows)} URLs → {SOURCES}", file=sys.stderr)


WINDOWS = [(1280, 800), (1440, 900), (1512, 982), (1728, 1117), (1920, 1080), (1366, 768)]
SELECTIONS = [(640, 420), (820, 560), (1000, 680), (1180, 760), (560, 760)]


def screenshot_name(rng: random.Random) -> tuple[str, bool]:
    """(file name, has macOS screenshot xattrs)"""
    t = datetime(2025, 1, 1) + timedelta(seconds=rng.randrange(0, 700 * 86400))
    style = rng.choices(["mac-hu", "mac-en", "mac-en-12h", "win-hu", "win-en", "plain"], [40, 25, 5, 12, 10, 8])[0]
    d = t.strftime("%Y-%m-%d")
    if style == "mac-hu":
        return f"Képernyőfotó {d} - {t.hour}.{t:%M.%S}.png", True
    if style == "mac-en":
        return f"Screenshot {d} at {t.hour}.{t:%M.%S}.png", True
    if style == "mac-en-12h":
        return f"Screenshot {d} at {t.hour % 12 or 12}.{t:%M.%S} {'AM' if t.hour < 12 else 'PM'}.png", True
    if style == "win-hu":
        return f"Képernyőkép {d} {t:%H%M%S}.png", False
    if style == "win-en":
        return f"Screenshot {d} {t:%H%M%S}.png", False
    return rng.choice([f"image{rng.randint(1, 30)}.png", f"kép{rng.randint(1, 9)}.png", "Untitled.png",
                       f"IMG_{rng.randint(1000, 9999)}.PNG"]), rng.random() < 0.5


def set_xattr_plist(path: Path, name: str, value):
    blob = plistlib.dumps(value, fmt=plistlib.FMT_BINARY)
    subprocess.run(["xattr", "-wx", f"com.apple.metadata:{name}", blob.hex(), str(path)], check=True)


def cmd_render(a):
    rows = [json.loads(l) for l in SOURCES.open()]
    todo = [r for r in rows if not (FILES / r["id"]).exists()]
    if a.limit:
        todo = todo[: a.limit]
    jobs, meta = [], {}
    tmp = OUT / "tmp"
    tmp.mkdir(parents=True, exist_ok=True)
    for r in todo:
        rng = random.Random(r["id"])
        w, h = rng.choice(WINDOWS) if rng.random() < 0.65 else rng.choice(SELECTIONS)
        scroll = 0.0 if rng.random() < 0.45 else round(rng.uniform(0.05, 0.6), 2)
        name, xattrs = screenshot_name(rng)
        out = tmp / f"{r['id']}.png"
        jobs.append({"kind": "screenshot", "url": r["url"], "out": str(out), "width": w, "height": h, "scale": 2,
                     "scroll": scroll})
        meta[str(out)] = (r, name, xattrs, w, h)
    jobs_path = tmp / "jobs.jsonl"
    jobs_path.write_text("".join(json.dumps(j) + "\n" for j in jobs))
    print(f"rendering {len(jobs)} screenshots…", file=sys.stderr)
    proc = subprocess.Popen([str(DATAGEN), "render", str(jobs_path)], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                            text=True)
    ok = bad = 0
    for line in proc.stdout:
        res = json.loads(line)
        r, name, xattrs, w, h = meta[res["out"]]
        if not res["ok"]:
            bad += 1
            print(f"FAIL {r['url']}: {res.get('error', '')[:120]}", file=sys.stderr)
            continue
        dst = FILES / r["id"] / name
        dst.parent.mkdir(parents=True, exist_ok=True)
        Path(res["out"]).rename(dst)
        if xattrs:
            set_xattr_plist(dst, "kMDItemIsScreenCapture", True)
            set_xattr_plist(dst, "kMDItemScreenCaptureType", "window" if (w, h) in WINDOWS else "selection")
        ok += 1
        print(f"\r{ok + bad}/{len(jobs)}", end="", file=sys.stderr, flush=True)
    proc.wait()
    print(f"\ndone: {ok} ok, {bad} failed", file=sys.stderr)


def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("urls")
    s.add_argument("--seed", type=int, default=1)
    s.set_defaults(f=cmd_urls)
    s = sub.add_parser("render")
    s.add_argument("--limit", type=int)
    s.set_defaults(f=cmd_render)
    a = p.parse_args()
    a.f(a)


if __name__ == "__main__":
    main()
