#!/usr/bin/env python3
"""Real-world Office documents (docx, pptx, xlsx, doc, odt, rtf) for the training set from a recent Common Crawl.
The PDF corpus (cc_pdf.py) has no Office files, but course material (slides, problem sheets) and forms are often
docx/pptx.

  .venv/bin/python train/tools/cc_office.py index [--crawl CC-MAIN-2026-43] [--prefix hu, --prefix edu,] [--pdf]
      [--out-dir DIR]   (--pdf: PDFs too; eval/tools/holdout.py uses this for a held-out eval set from another crawl)
      – scan the columnar URL index (parquet, read with HTTP range requests: footers of all files, then only the
        row groups whose SURT range overlaps a prefix) → train/corpus/ccoffice/candidates-<crawl>.jsonl;
        run it for several crawls to get more (select merges them, deduplicated by content digest)
  .venv/bin/python train/tools/cc_office.py select [--seed 1]   → train/sources/cc-office.jsonl
  .venv/bin/python train/tools/cc_office.py fetch [--workers 16] → train/corpus/ccoffice/files/<id>/<name>
  .venv/bin/python train/tools/cc_office.py stats

A record is fetched from its WARC file with one range request (each record is a separate gzip member). Truncated
captures are skipped. As with cc_pdf.py, the repo keeps only the selection (URL, WARC location, digest), the file
name is what a browser would save, and the URL goes into the kMDItemWhereFroms xattr.
"""
from __future__ import annotations

import argparse, base64, gzip, hashlib, json, random, sys, threading, urllib.parse, urllib.request, zlib
from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from cc_pdf import RangeFile, clean_name, get_range, set_where_froms  # noqa: E402

TRAIN = Path(__file__).resolve().parents[1]
OUT = TRAIN / "corpus" / "ccoffice"
FILES = OUT / "files"
SELECTION = TRAIN / "sources" / "cc-office.jsonl"
DATA = "https://data.commoncrawl.org/"

MIMES = {
    "application/vnd.openxmlformats-officedocument.wordprocessingml.document": "docx",
    "application/vnd.openxmlformats-officedocument.presentationml.presentation": "pptx",
    "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet": "xlsx",
    "application/msword": "doc",
    "application/vnd.oasis.opendocument.text": "odt",
    "application/rtf": "rtf",
    "text/rtf": "rtf",
}
# Targets per (SURT prefix, extension). Hungarian sites: all kinds (forms, price lists, course material);
# .edu: English course material.
TARGETS = {
    ("hu,", "docx"): 350, ("hu,", "pptx"): 200, ("hu,", "xlsx"): 80, ("hu,", "doc"): 80, ("hu,", "odt"): 15,
    ("hu,", "rtf"): 10,
    ("edu,", "docx"): 120, ("edu,", "pptx"): 120, ("edu,", "xlsx"): 30, ("edu,", "doc"): 20,
}
MAX_BYTES = 20_000_000


def index_paths(crawl: str) -> list[str]:
    raw = urllib.request.urlopen(f"{DATA}crawl-data/{crawl}/cc-index-table.paths.gz", timeout=60).read()
    return [p for p in gzip.decompress(raw).decode().split() if "/subset=warc/" in p]


def overlaps(lo: str, hi: str, prefix: str) -> bool:
    """Does the key range [lo, hi] contain keys starting with prefix?"""
    return lo <= prefix + "￿" and hi >= prefix


def cmd_index(a):
    import pyarrow.parquet as pq

    paths = index_paths(a.crawl)
    print(f"{len(paths)} index files", file=sys.stderr)

    def footer(p):
        f = pq.ParquetFile(RangeFile(DATA + p, block=1 << 20))
        md = f.metadata
        col = md.schema.to_arrow_schema().get_field_index("url_surtkey")
        rgs = []
        for i in range(md.num_row_groups):
            st = md.row_group(i).column(col).statistics
            if any(overlaps(st.min, st.max, pre) for pre in a.prefix):
                rgs.append(i)
        return p, rgs

    hits = []
    with ThreadPoolExecutor(32) as ex:
        for fut in as_completed([ex.submit(footer, p) for p in paths]):
            p, rgs = fut.result()
            if rgs:
                hits.append((p, rgs))
    print(f"row groups to scan: {sum(len(r) for _, r in hits)} in {len(hits)} files", file=sys.stderr)

    out_dir = Path(a.out_dir) if a.out_dir else OUT
    out_dir.mkdir(parents=True, exist_ok=True)
    mime_ext = MIMES | ({"application/pdf": "pdf"} if a.pdf else {})
    lock = threading.Lock()
    n = [0]

    def scan(p, rg):
        f = pq.ParquetFile(RangeFile(DATA + p, block=8 << 20))
        t = f.read_row_group(rg, columns=["url_surtkey", "content_mime_detected", "fetch_status", "content_truncated"])
        keys = t.column("url_surtkey").to_pylist()
        mimes = t.column("content_mime_detected").to_pylist()
        status = t.column("fetch_status").to_pylist()
        trunc = t.column("content_truncated").to_pylist()
        idx = [i for i in range(len(keys)) if mimes[i] in mime_ext and status[i] == 200 and not trunc[i]
               and any(keys[i].startswith(pre) for pre in a.prefix)]
        if not idx:
            return []
        t2 = f.read_row_group(rg, columns=["url", "warc_filename", "warc_record_offset", "warc_record_length",
                                           "content_digest", "content_languages"]).take(idx)
        rows = []
        for j, i in enumerate(idx):
            rows.append({"url": t2.column("url")[j].as_py(), "ext": mime_ext[mimes[i]],
                         "prefix": next(pre for pre in a.prefix if keys[i].startswith(pre)),
                         "warc": t2.column("warc_filename")[j].as_py(), "offset": t2.column("warc_record_offset")[j].as_py(),
                         "length": t2.column("warc_record_length")[j].as_py(), "digest": t2.column("content_digest")[j].as_py(),
                         "langs": t2.column("content_languages")[j].as_py(), "crawl": a.crawl})
        return rows

    with (out_dir / f"candidates-{a.crawl}.jsonl").open("w") as out, ThreadPoolExecutor(a.workers) as ex:
        futs = [ex.submit(scan, p, rg) for p, rgs in hits for rg in rgs]
        for k, fut in enumerate(as_completed(futs), 1):
            rows = fut.result()
            with lock:
                for r in rows:
                    out.write(json.dumps(r, ensure_ascii=False) + "\n")
                n[0] += len(rows)
                print(f"\r{k}/{len(futs)} row groups, {n[0]} candidates", end="", file=sys.stderr, flush=True)
    print(file=sys.stderr)


def browser_name(url: str, ext: str) -> str:
    p = urllib.parse.urlsplit(url)
    name = urllib.parse.unquote(p.path.rstrip("/").rsplit("/", 1)[-1]) or "download"
    if not name.lower().endswith("." + ext):
        stem = name.rsplit(".", 1)[0] if "." in name[-6:] else name
        name = f"{stem}.{ext}"
    return clean_name(name)


def cmd_select(a):
    cands = [json.loads(l) for p in sorted(OUT.glob("candidates-*.jsonl")) for l in p.open()]
    seen_digest = set()
    by_key = defaultdict(list)
    for c in cands:
        if c["digest"] in seen_digest or c["length"] > MAX_BYTES:
            continue
        seen_digest.add(c["digest"])
        by_key[(c["prefix"], c["ext"])].append(c)
    rng = random.Random(a.seed)
    per_host = Counter()
    picked = []
    for key, need in TARGETS.items():
        pool = by_key.get(key, [])
        rng.shuffle(pool)
        got = 0
        for c in pool:
            if got == need:
                break
            host = urllib.parse.urlsplit(c["url"]).netloc.lower()
            if per_host[host] >= a.per_host:
                continue
            per_host[host] += 1
            got += 1
            sha1 = c["digest"].removeprefix("sha1:")
            picked.append({"id": "cco-" + base64.b32decode(sha1).hex()[:10], "url": c["url"],
                           "fileName": browser_name(c["url"], c["ext"]), "ext": c["ext"], "prefix": c["prefix"],
                           "langs": c["langs"], "warc": c["warc"], "offset": c["offset"], "length": c["length"],
                           "digest": c["digest"], "crawl": c["crawl"]})
        if got < need:
            print(f"short: {key} {got}/{need} (pool {len(pool)})", file=sys.stderr)
    SELECTION.parent.mkdir(parents=True, exist_ok=True)
    with SELECTION.open("w") as f:
        for r in sorted(picked, key=lambda r: r["id"]):
            f.write(json.dumps(r, ensure_ascii=False) + "\n")
    print(f"{len(picked)} files → {SELECTION}", file=sys.stderr)


def warc_payload(rec: bytes) -> bytes:
    """One gzip member = one WARC response record: WARC headers, HTTP headers, body."""
    data = zlib.decompressobj(16 + zlib.MAX_WBITS).decompress(rec)
    warc_head, _, rest = data.partition(b"\r\n\r\n")
    length = next(int(l.split(b":", 1)[1]) for l in warc_head.split(b"\r\n") if l.lower().startswith(b"content-length:"))
    http_head, _, body = rest[:length].partition(b"\r\n\r\n")  # the record ends with \r\n\r\n after the block
    if b"WARC-Truncated" in warc_head:
        raise IOError("truncated capture")
    # Common Crawl stores the body de-chunked (header renamed to X-Crawler-Transfer-Encoding); the payload digest
    # check in the caller catches anything else.
    return body


def cmd_fetch(a):
    sel = [json.loads(l) for l in SELECTION.open()]
    todo = [r for r in sel if not (FILES / r["id"] / r["fileName"]).exists()]
    print(f"{len(todo)} to fetch", file=sys.stderr)
    lock = threading.Lock()
    stat = Counter()

    def one(r):
        rec = get_range(DATA + r["warc"], r["offset"], r["offset"] + r["length"] - 1)
        body = warc_payload(rec)
        sha1 = base64.b32encode(hashlib.sha1(body).digest()).decode()
        if sha1 != r["digest"].removeprefix("sha1:"):
            raise IOError("digest mismatch")
        dst = FILES / r["id"] / r["fileName"]
        dst.parent.mkdir(parents=True, exist_ok=True)
        dst.write_bytes(body)
        set_where_froms(dst, r["url"])

    with ThreadPoolExecutor(a.workers) as ex:
        futs = {ex.submit(one, r): r for r in todo}
        for fut in as_completed(futs):
            with lock:
                try:
                    fut.result()
                    stat["ok"] += 1
                except Exception as e:
                    stat["fail"] += 1
                    print(f"\nFAIL {futs[fut]['id']}: {e}", file=sys.stderr)
                print(f"\r{stat['ok'] + stat['fail']}/{len(todo)} failed {stat['fail']}", end="", file=sys.stderr, flush=True)
    print(f"\ndone: {dict(stat)}", file=sys.stderr)


def cmd_stats(_):
    c = [json.loads(l) for p in sorted(OUT.glob("candidates-*.jsonl")) for l in p.open()]
    if c:
        print("candidates", len(c), len({x["digest"] for x in c}), "unique",
              Counter((x["prefix"], x["ext"]) for x in c).most_common())
    if SELECTION.exists():
        s = [json.loads(l) for l in SELECTION.open()]
        print("selected", len(s), Counter((x["prefix"], x["ext"]) for x in s).most_common())


def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("index")
    s.add_argument("--crawl", default="CC-MAIN-2026-43")
    s.add_argument("--prefix", action="append", help="SURT host prefix, e.g. 'hu,' (default: hu, and edu,)")
    s.add_argument("--workers", type=int, default=16)
    s.add_argument("--pdf", action="store_true", help="also PDFs (application/pdf)")
    s.add_argument("--out-dir", help="where candidates-<crawl>.jsonl goes (default: train/corpus/ccoffice)")
    s.set_defaults(f=cmd_index)
    s = sub.add_parser("select")
    s.add_argument("--seed", type=int, default=1)
    s.add_argument("--per-host", type=int, default=4)
    s.set_defaults(f=cmd_select)
    s = sub.add_parser("fetch")
    s.add_argument("--workers", type=int, default=16)
    s.set_defaults(f=cmd_fetch)
    sub.add_parser("stats").set_defaults(f=cmd_stats)
    a = p.parse_args()
    if getattr(a, "prefix", None) is None and a.cmd == "index":
        a.prefix = ["hu,", "edu,"]
    a.f(a)


if __name__ == "__main__":
    main()
