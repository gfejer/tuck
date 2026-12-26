#!/usr/bin/env python3
"""Real-world PDFs for the training set from the CC-MAIN-2021-31-PDF-UNTRUNCATED corpus (Digital Corpora / DARPA
SafeDocs: ~7.9 M PDFs crawled by Common Crawl in 2021, packaged in 7,933 zips of ~1,000 PDFs each).

  python3 train/tools/cc_pdf.py meta                     – download the metadata tables (~2 GB) into train/corpus/cc/meta/
  python3 train/tools/cc_pdf.py select [--seed 1] [--scale 1.0]
                                                         – stratified sample → train/sources/cc-pdf.jsonl
  python3 train/tools/cc_pdf.py fetch [--workers 8] [--limit N]
                                                         – fetch the selected PDFs → train/corpus/cc/files/<id>/<name>
  python3 train/tools/cc_pdf.py stats                    – what the selection contains

Only the selected members are downloaded: each zip's central directory is read once with HTTP range requests,
then every member is one more range request. Files are verified against the corpus sha256.
The repo keeps only the selection (corpus file name, URL, sha256, strata); the PDFs are copyrighted by their
owners and stay in train/corpus/ (gitignored). The source URL is written into the kMDItemWhereFroms xattr like a
browser does, and the file name is what a browser would save (last URL path segment), so `tuck extract` sees the
same kind of input as in the app.

Sampling: by document language (Apache Tika's tika_eval_lang) and page count, plus PDFs without a text layer
(scanned) by top-level domain, plus course material from school/university hosts; deterministic (hash of seed + file
name); at most --per-host files per host.
"""
from __future__ import annotations

import argparse, csv, gzip, hashlib, heapq, io, json, plistlib, re, subprocess, sys, threading, time, unicodedata, urllib.parse
import urllib.request, zipfile, zlib
from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path

TRAIN = Path(__file__).resolve().parents[1]
CC = TRAIN / "corpus" / "cc"
META = CC / "meta"
FILES = CC / "files"
SELECTION = TRAIN / "sources" / "cc-pdf.jsonl"
BASE = "https://digitalcorpora.s3.amazonaws.com/corpora/files/CC-MAIN-2021-31-PDF-UNTRUNCATED"
TABLES = {"tika": "tika-20230714.csv.gz", "hosts": "cc-hosts-20230303.csv.gz", "prov": "cc-provenance-20230303.csv.gz"}

csv.field_size_limit(1 << 24)

# Target counts per language (ISO 639-3 as reported by tika_eval). The app's users are expected to be mostly
# Hungarian and English; other European languages keep the model from assuming those two.
LANG_TARGETS = {
    "hun": 1300, "eng": 900,
    "deu": 120, "fra": 60, "ita": 40, "spa": 40, "nld": 30, "pol": 30, "ces": 25, "slk": 25, "ron": 20, "por": 15,
    "swe": 15,
}
# PDFs without a usable text layer (scanned) – the language is unknown, so stratify by top-level domain.
SCANNED_TARGETS = {"hu": 150, "*": 80}
# Extra stratum from school/university hosts: course material (lectures, problem sets, exams) is a large part of
# the expected downloads and rare in a uniform web sample. (stratum, required language, host pattern)
EDU_TARGETS = {"hu": 300, "en": 200}
EDU_HOSTS = [
    ("hu", "hun", re.compile(r"(^|\.)(bme|elte|u-szeged|unideb|pte|sze|uni-obuda|uni-miskolc|uni-nke|uni-mate|unipannon|"
                             r"uni-corvinus|semmelweis|ppke|kre|nye|ektf|uni-eszterhazy|nyme|uni-sopron|szie|kodolanyi|"
                             r"gdf|bgf|uni-bge|oktatas|sulinet|ofi|tankonyvtar|mozaik)\.hu$|"
                             r"(egyetem|iskola|gimn|suli|tanulmany|oktat|szakkepz|kollegium)[a-z0-9-]*\.hu$")),
    ("en", "eng", re.compile(r"\.(edu|ac\.uk|edu\.au|ac\.nz)$")),
]
# Share of each page-count bucket: downloads are mostly short documents.
PAGE_BUCKETS = [(1, 1, 0.25), (2, 3, 0.25), (4, 10, 0.25), (11, 40, 0.15), (41, 10**9, 0.10)]
MIN_ALPHA_PER_PAGE = 15      # below this many alphabetic tokens per page → treated as scanned
MAX_BYTES = 25_000_000
OVERSAMPLE = 3               # candidates kept per stratum before the host cap / size filter


def page_bucket(pages: int) -> int:
    for i, (lo, hi, _) in enumerate(PAGE_BUCKETS):
        if lo <= pages <= hi:
            return i
    return len(PAGE_BUCKETS) - 1


def rank(seed: int, name: str) -> int:
    return int.from_bytes(hashlib.sha256(f"{seed}:{name}".encode()).digest()[:8], "big")


def rows(table: str):
    with gzip.open(META / TABLES[table], "rt", encoding="utf-8", newline="") as f:
        yield from csv.DictReader(f)


def progress(i: int, what: str):
    if i % 500_000 == 0:
        print(f"\r{what}: {i:,}", end="", file=sys.stderr, flush=True)


# ---------------------------------------------------------------------------------------------------------- meta

def cmd_meta(a):
    """Parallel range download: a single S3 connection is sometimes throttled to a few hundred kB/s."""
    META.mkdir(parents=True, exist_ok=True)
    for t in TABLES.values():
        dst = META / t
        url = f"{BASE}/metadata/{t}"
        with urllib.request.urlopen(urllib.request.Request(url, method="HEAD"), timeout=60) as r:
            size = int(r.headers["Content-Length"])
        if dst.exists() and dst.stat().st_size == size:
            print(f"{t}: already here", file=sys.stderr)
            continue
        part = dst.with_suffix(dst.suffix + ".part")
        with part.open("wb") as f:
            f.truncate(size)
        chunk = 16 << 20
        lock, done = threading.Lock(), [0]

        def piece(start):
            data = get_range(url, start, min(size, start + chunk) - 1, tries=6)
            with lock, part.open("r+b") as f:
                f.seek(start)
                f.write(data)
                done[0] += len(data)
                print(f"\r{t}: {done[0] / 1e6:,.0f} / {size / 1e6:,.0f} MB", end="", file=sys.stderr, flush=True)

        with ThreadPoolExecutor(a.workers) as ex:
            for fut in as_completed([ex.submit(piece, s) for s in range(0, size, chunk)]):
                fut.result()
        part.rename(dst)
        print(file=sys.stderr)


# -------------------------------------------------------------------------------------------------------- select

def cmd_select(a):
    targets: dict[tuple, int] = {}
    for lang, n in LANG_TARGETS.items():
        for b, (_, _, share) in enumerate(PAGE_BUCKETS):
            targets[("text", lang, b)] = max(1, round(n * share * a.scale))
    for tld, n in SCANNED_TARGETS.items():
        for b, (_, _, share) in enumerate(PAGE_BUCKETS):
            targets[("scan", tld, b)] = max(1, round(n * share * a.scale))
    for name, n in EDU_TARGETS.items():
        for b, (_, _, share) in enumerate(PAGE_BUCKETS):
            targets[("edu", name, b)] = max(1, round(n * share * a.scale))

    # pass 1: hosts – .hu files (to stratify scanned PDFs by domain) and school/university files
    tld_of: dict[str, str] = {}
    edu_of: dict[str, tuple[str, str]] = {}
    for i, r in enumerate(rows("hosts")):
        progress(i, "hosts")
        fn, host = r["file_name"], r["host"].lower()
        if r["tld"] in SCANNED_TARGETS:
            tld_of.setdefault(fn, r["tld"])
        for name, lang, pat in EDU_HOSTS:
            if pat.search(host):
                edu_of.setdefault(fn, (name, lang))
    print(f"\rhosts: {len(tld_of):,} files on {', '.join(t for t in SCANNED_TARGETS if t != '*')}, "
          f"{len(edu_of):,} on school/university hosts", file=sys.stderr)

    # pass 2: tika → bottom-k by hash per stratum (= uniform random sample, deterministic)
    heaps: dict[tuple, list] = defaultdict(list)
    seen: set[str] = set()
    for i, r in enumerate(rows("tika")):
        progress(i, "tika")
        fn = r["file_name"]
        if fn in seen or r["parse_status"] != "OK" or r["encrypted"] == "t" or r["has_xfa"] == "t":
            continue
        seen.add(fn)
        try:
            pages = int(r["num_pages"] or 0)
            alpha = int(r["tika_eval_num_alpha_tokens"] or 0)
        except ValueError:
            continue
        if pages < 1:
            continue
        b = page_bucket(pages)
        edu = edu_of.get(fn)
        if alpha >= MIN_ALPHA_PER_PAGE * min(pages, 3):
            key = ("edu", edu[0], b) if edu and edu[1] == r["tika_eval_lang"] else ("text", r["tika_eval_lang"], b)
        else:
            key = ("scan", tld_of.get(fn, "*"), b)
        if key not in targets:
            continue
        item = (-rank(a.seed, fn), fn, {"pages": pages, "alphaTokens": alpha, "lang": r["tika_eval_lang"] or None,
                                        "oov": round(float(r["tika_eval_oov"]), 3) if r["tika_eval_oov"] else None,
                                        "acroform": r["pdf_has_acroform_fields"] == "t",
                                        "producer": r["pdf_producer"][:80] or None})
        h = heaps[key]
        cap = targets[key] * OVERSAMPLE
        if len(h) < cap:
            heapq.heappush(h, item)
        elif item[0] > h[0][0]:
            heapq.heapreplace(h, item)
    del seen
    cand = {fn: {"stratum": list(k), "rank": -neg, **info} for k, h in heaps.items() for neg, fn, info in h}
    print(f"\rtika: {len(cand):,} candidates in {len(heaps)} strata", file=sys.stderr)

    # pass 3: host + tld of the candidates
    for i, r in enumerate(rows("hosts")):
        progress(i, "hosts")
        c = cand.get(r["file_name"])
        if c is not None and "host" not in c:
            c["host"], c["tld"] = r["host"], r["tld"]
    # pass 4: URL, sha256, size
    for i, r in enumerate(rows("prov")):
        progress(i, "provenance")
        c = cand.get(r["file_name"])
        if c is not None and "url" not in c and r["fetched_status"] == "ADDED_TO_REPOSITORY":
            c["url"], c["sha256"] = r["url"], r["fetched_digest"]
            c["bytes"] = int(r["fetched_length"] or 0)
    print(file=sys.stderr)

    # fill each stratum in rank order, respecting the per-host cap and the size limit
    per_host: Counter = Counter()
    picked: list[dict] = []
    by_stratum: dict[tuple, list] = defaultdict(list)
    for fn, c in cand.items():
        by_stratum[tuple(c["stratum"])].append((c["rank"], fn, c))
    for key in sorted(by_stratum, key=str):
        need = targets[key]
        for _, fn, c in sorted(by_stratum[key]):
            if need == 0:
                break
            if "url" not in c or not c.get("sha256") or not (0 < c["bytes"] <= MAX_BYTES):
                continue
            host = (c.get("host") or urllib.parse.urlsplit(c["url"]).netloc).lower()
            if per_host[host] >= a.per_host:
                continue
            per_host[host] += 1
            need -= 1
            picked.append({"id": "cc-" + c["sha256"][:10], "ccFile": fn, "url": c["url"], "fileName": browser_name(c["url"]),
                           "sha256": c["sha256"], "bytes": c["bytes"], "pages": c["pages"], "alphaTokens": c["alphaTokens"],
                           "lang": c["lang"], "tld": c.get("tld"), "kind": key[0], "stratum": f"{key[0]}/{key[1]}/{key[2]}",
                           "acroform": c["acroform"], "producer": c["producer"], "oov": c["oov"]})
        if need:
            print(f"short: {key} missing {need}", file=sys.stderr)

    picked.sort(key=lambda r: r["ccFile"])
    SELECTION.parent.mkdir(parents=True, exist_ok=True)
    with SELECTION.open("w") as f:
        for r in picked:
            f.write(json.dumps(r, ensure_ascii=False) + "\n")
    print(f"{len(picked)} PDFs, {sum(r['bytes'] for r in picked) / 1e9:.2f} GB → {SELECTION}", file=sys.stderr)


SCRIPT_EXT = re.compile(r"\.(php\d?|aspx?|jsp|cgi|ashx|do|action|cfm|pl|py)$", re.I)


def browser_name(url: str) -> str:
    """What a browser would save without a Content-Disposition header: last path segment, decoded; a script name
    gets the extension of the content type (Chrome/Safari do the same)."""
    p = urllib.parse.urlsplit(url)
    q = urllib.parse.parse_qs(p.query)
    for k in ("filename", "file", "name", "fn"):  # common download endpoints: …/download.php?file=x.pdf
        for v in q.get(k, []):
            if v.lower().endswith(".pdf"):
                return clean_name(v.rsplit("/", 1)[-1])
    name = urllib.parse.unquote(p.path.rstrip("/").rsplit("/", 1)[-1])
    name = SCRIPT_EXT.sub("", name)
    if not name:
        name = "download"
    if not name.lower().endswith(".pdf"):
        name += ".pdf"
    return clean_name(name)


def clean_name(name: str) -> str:
    name = unicodedata.normalize("NFC", re.sub(r'[/:\x00-\x1f]', "_", name)).strip()
    if len(name.encode()) > 200:  # APFS limit is 255 bytes; browsers truncate too
        stem = name[:-4]
        while len((stem + ".pdf").encode()) > 200:
            stem = stem[:-1]
        name = stem + ".pdf"
    return name or "download.pdf"


# --------------------------------------------------------------------------------------------------------- fetch

class RangeFile(io.RawIOBase):
    """Read-only, seekable view of a remote file through HTTP range requests (enough for zipfile's central
    directory parsing, which reads a few small pieces near the end)."""

    def __init__(self, url: str, block: int = 1 << 20):
        self.url, self.block, self.pos = url, block, 0
        for attempt in range(6):
            try:
                with urllib.request.urlopen(urllib.request.Request(url, method="HEAD"), timeout=60) as r:
                    self.size = int(r.headers["Content-Length"])
                break
            except Exception:
                if attempt == 5:
                    raise
                time.sleep(min(60, 2 ** attempt))
        self.cache: dict[int, bytes] = {}

    def readable(self):
        return True

    def seekable(self):
        return True

    def tell(self):
        return self.pos

    def seek(self, off, whence=0):
        self.pos = off if whence == 0 else self.pos + off if whence == 1 else self.size + off
        return self.pos

    def _block(self, i: int) -> bytes:
        if i not in self.cache:
            self.cache[i] = get_range(self.url, i * self.block, min(self.size, (i + 1) * self.block) - 1)
        return self.cache[i]

    def read(self, n=-1):
        if n is None or n < 0:
            n = self.size - self.pos
        out = bytearray()
        while n > 0 and self.pos < self.size:
            i, off = divmod(self.pos, self.block)
            chunk = self._block(i)[off: off + n]
            out += chunk
            self.pos += len(chunk)
            n -= len(chunk)
        return bytes(out)


def get_range(url: str, start: int, end: int, tries: int = 6) -> bytes:
    """Range GET with backoff; data.commoncrawl.org answers bursts with 403/503 (rate limiting)."""
    for attempt in range(tries):
        try:
            req = urllib.request.Request(url, headers={"Range": f"bytes={start}-{end}"})
            with urllib.request.urlopen(req, timeout=120) as r:
                data = r.read()
            if len(data) == end - start + 1:
                return data
        except Exception:
            if attempt == tries - 1:
                raise
        time.sleep(min(60, 2 ** attempt))
    raise IOError(f"short read {url} {start}-{end}")


def zip_url(cc_file: str) -> str:
    n = int(cc_file[:4])
    lo = n // 1000 * 1000
    return f"{BASE}/zipfiles/{lo:04d}-{lo + 999:04d}/{n:04d}.zip"


def fetch_member(url: str, info: zipfile.ZipInfo) -> bytes:
    # local header (30 bytes) + name + extra; the local extra field can differ from the central one → read a margin
    margin = 30 + len(info.filename.encode()) + 1024
    buf = get_range(url, info.header_offset, info.header_offset + margin + info.compress_size - 1)
    if buf[:4] != b"PK\x03\x04":
        raise IOError("bad local header")
    n, m = int.from_bytes(buf[26:28], "little"), int.from_bytes(buf[28:30], "little")
    start = 30 + n + m
    if start + info.compress_size > len(buf):
        buf += get_range(url, info.header_offset + len(buf), info.header_offset + start + info.compress_size - 1)
    raw = buf[start: start + info.compress_size]
    if info.compress_type == zipfile.ZIP_STORED:
        data = raw
    elif info.compress_type == zipfile.ZIP_DEFLATED:
        data = zlib.decompressobj(-15).decompress(raw)
    else:
        raise IOError(f"compression {info.compress_type}")
    if zlib.crc32(data) != info.CRC:
        raise IOError("crc mismatch")
    return data


def set_where_froms(path: Path, url: str):
    blob = plistlib.dumps([url], fmt=plistlib.FMT_BINARY)
    subprocess.run(["xattr", "-wx", "com.apple.metadata:kMDItemWhereFroms", blob.hex(), str(path)], check=True)


def cmd_fetch(a):
    sel = [json.loads(l) for l in SELECTION.open()]
    todo = [r for r in sel if not (FILES / r["id"] / r["fileName"]).exists()]
    if a.limit:
        todo = todo[: a.limit]
    by_zip: dict[str, list] = defaultdict(list)
    for r in todo:
        by_zip[zip_url(r["ccFile"])].append(r)
    print(f"{len(todo)} files from {len(by_zip)} zips ({len(sel) - len(todo) if not a.limit else '…'} already here)",
          file=sys.stderr)
    lock = threading.Lock()
    done = bad = 0

    def one_zip(url, rs):
        nonlocal done, bad
        try:
            zf = zipfile.ZipFile(RangeFile(url, block=256 << 10))
            infos = {Path(i.filename).name: i for i in zf.infolist()}
        except Exception as e:
            with lock:
                bad += len(rs)
                print(f"\nFAIL zip {url}: {e}", file=sys.stderr)
            return
        for r in rs:
            try:
                data = fetch_member(url, infos[r["ccFile"]])
                if hashlib.sha256(data).hexdigest() != r["sha256"]:
                    raise IOError("sha256 mismatch")
                dst = FILES / r["id"] / r["fileName"]
                dst.parent.mkdir(parents=True, exist_ok=True)
                dst.write_bytes(data)
                set_where_froms(dst, r["url"])
                with lock:
                    done += 1
            except Exception as e:
                with lock:
                    bad += 1
                    print(f"\nFAIL {r['id']} {r['ccFile']}: {e}", file=sys.stderr)
            with lock:
                print(f"\r{done + bad}/{len(todo)}  failed {bad}", end="", file=sys.stderr, flush=True)

    with ThreadPoolExecutor(a.workers) as ex:
        for fut in as_completed([ex.submit(one_zip, u, rs) for u, rs in by_zip.items()]):
            fut.result()
    print(f"\ndone: {done}, failed: {bad}", file=sys.stderr)


def cmd_stats(_):
    sel = [json.loads(l) for l in SELECTION.open()]
    print(f"{len(sel)} PDFs, {sum(r['bytes'] for r in sel) / 1e9:.2f} GB, {len({r['ccFile'][:4] for r in sel})} zips")
    for k in ("kind", "lang", "tld"):
        print(k, Counter(r[k] for r in sel).most_common(15))
    print("pages", Counter(page_bucket(r["pages"]) for r in sel).most_common())
    print("acroform", sum(r["acroform"] for r in sel))
    hosts = Counter(urllib.parse.urlsplit(r["url"]).netloc for r in sel)
    print("hosts", len(hosts), hosts.most_common(5))


def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("meta")
    s.add_argument("--workers", type=int, default=12)
    s.set_defaults(f=cmd_meta)
    s = sub.add_parser("select")
    s.add_argument("--seed", type=int, default=1)
    s.add_argument("--scale", type=float, default=1.0, help="multiply all target counts")
    s.add_argument("--per-host", type=int, default=3)
    s.set_defaults(f=cmd_select)
    s = sub.add_parser("fetch")
    s.add_argument("--workers", type=int, default=8)
    s.add_argument("--limit", type=int)
    s.set_defaults(f=cmd_fetch)
    sub.add_parser("stats").set_defaults(f=cmd_stats)
    a = p.parse_args()
    a.f(a)


if __name__ == "__main__":
    main()
