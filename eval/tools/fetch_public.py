#!/usr/bin/env python3
"""Public eval files: the repo keeps only URL + sha256 (eval/public/manifest.jsonl) and gold labels
(eval/public/gold.jsonl); the files themselves are downloaded locally into eval/public/files/ (gitignored,
since most of them are copyrighted).

  python3 eval/tools/fetch_public.py fetch                  – download missing files, verify sha256
  python3 eval/tools/fetch_public.py add <url> [--name N] [--category C] [--note T] [--allow-html]
                                                            – download a new file and append it to the manifest
  python3 eval/tools/fetch_public.py rm <id>...             – drop entries (and their local files)
  python3 eval/tools/fetch_public.py check                  – which URLs are still reachable with the same content

The file name is what a browser would save: Content-Disposition, else the last URL path segment (decoded),
plus an extension from the Content-Type if there is none. The source URL is written into the
`com.apple.metadata:kMDItemWhereFroms` xattr, the same way browsers do, so `tuck extract` sees it.
"""
import argparse, email.message, hashlib, json, plistlib, re, shutil, subprocess, sys, unicodedata, urllib.parse
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1] / "public"
MANIFEST = ROOT / "manifest.jsonl"
FILES = ROOT / "files"
UA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
EXT = {"application/pdf": ".pdf", "image/png": ".png", "image/jpeg": ".jpg", "text/html": ".html",
       "application/vnd.openxmlformats-officedocument.wordprocessingml.document": ".docx",
       "application/msword": ".doc"}


def load() -> list[dict]:
    return [json.loads(l) for l in MANIFEST.open()] if MANIFEST.exists() else []


def save(rows: list[dict]):
    ROOT.mkdir(parents=True, exist_ok=True)
    with MANIFEST.open("w") as f:
        for r in rows:
            f.write(json.dumps(r, ensure_ascii=False) + "\n")


def open_url(url: str):
    """Browser user agent first; some sites (bot challenges) only answer a plain client."""
    try:
        return urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": UA}), timeout=60)
    except urllib.error.HTTPError as e:
        if e.code not in (403, 429, 501, 503):
            raise
        return urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": "tuck-eval/0.1 (eval set fetcher)"}), timeout=60)


def download(url: str) -> tuple[bytes, str]:
    """Returns (content, suggested file name)."""
    with open_url(url) as r:
        data = r.read()
        disp = r.headers.get("Content-Disposition", "")
        ctype = r.headers.get_content_type()
        final = r.geturl()
    name = ""
    if disp:
        m = email.message.Message()
        m["Content-Disposition"] = disp
        name = m.get_filename() or ""  # handles RFC 2231 filename*=UTF-8''...
        try:  # http.client decodes raw header bytes as Latin-1; most servers send UTF-8
            name = name.encode("latin-1").decode("utf-8")
        except (UnicodeEncodeError, UnicodeDecodeError):
            pass
        if re.search(r"%[0-9A-Fa-f]{2}", name):
            name = urllib.parse.unquote(name)
    if not name:
        name = urllib.parse.unquote(urllib.parse.urlparse(final).path.rstrip("/").rsplit("/", 1)[-1]) or "download"
    name = unicodedata.normalize("NFC", re.sub(r'[/:\x00-\x1f]', "_", name)).strip() or "download"
    if not Path(name).suffix and ctype in EXT:
        name += EXT[ctype]
    return data, name


def set_where_froms(path: Path, url: str):
    blob = plistlib.dumps([url], fmt=plistlib.FMT_BINARY)
    subprocess.run(["xattr", "-wx", "com.apple.metadata:kMDItemWhereFroms", blob.hex(), str(path)], check=True)


def place(row: dict, data: bytes):
    dst = FILES / row["id"] / row["fileName"]
    dst.parent.mkdir(parents=True, exist_ok=True)
    dst.write_bytes(data)
    set_where_froms(dst, row["url"])
    return dst


def cmd_add(a):
    rows = load()
    if any(r["url"] == a.url for r in rows):
        sys.exit(f"already in the manifest: {a.url}")
    try:
        data, name = download(a.url)
    except Exception as e:
        sys.exit(f"download failed: {a.url} ({e})")
    if name.lower().endswith((".html", ".htm")) and not a.allow_html:
        sys.exit(f"got an HTML page, not a document (error page?): {a.url}  – use --allow-html if intended")
    h = hashlib.sha256(data).hexdigest()
    rid = "pub-" + h[:10]
    if any(r["id"] == rid for r in rows):
        sys.exit(f"same content already in the manifest as {rid}")
    fname = a.name or name
    row = {"id": rid, "source": "public", "file": f"files/{rid}/{fname}", "url": a.url, "fileName": fname, "sha256": h,
           "bytes": len(data), "category": a.category or "", "note": a.note or ""}
    dst = place(row, data)
    rows.append(row)
    save(rows)
    print(f"{rid}  {len(data):>9}  {dst.relative_to(ROOT)}")


def cmd_fetch(_):
    bad = 0
    for r in load():
        dst = FILES / r["id"] / r["fileName"]
        if dst.exists() and hashlib.sha256(dst.read_bytes()).hexdigest() == r["sha256"]:
            continue
        try:
            data, _ = download(r["url"])
        except Exception as e:
            print(f"FAIL     {r['id']}  {r['url']}  ({e})")
            bad += 1
            continue
        if hashlib.sha256(data).hexdigest() != r["sha256"]:
            print(f"CHANGED  {r['id']}  {r['url']}  (content differs from the manifest; not saved)")
            bad += 1
            continue
        place(r, data)
        print(f"ok       {r['id']}  {r['fileName']}")
    print(f"done, problems: {bad}")
    sys.exit(1 if bad else 0)


def cmd_check(_):
    for r in load():
        try:
            data, _ = download(r["url"])
            st = "ok" if hashlib.sha256(data).hexdigest() == r["sha256"] else "CHANGED"
        except Exception as e:
            st = f"FAIL ({e})"
        print(f"{st:8} {r['id']}  {r['url']}")


def cmd_rm(a):
    rows = load()
    keep = [r for r in rows if r["id"] not in a.ids]
    for rid in set(a.ids) - {r["id"] for r in rows}:
        print(f"not found: {rid}")
    for rid in a.ids:
        shutil.rmtree(FILES / rid, ignore_errors=True)
    save(keep)
    print(f"removed {len(rows) - len(keep)}")


def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("add"); s.add_argument("url"); s.add_argument("--name"); s.add_argument("--category")
    s.add_argument("--note"); s.add_argument("--allow-html", action="store_true"); s.set_defaults(f=cmd_add)
    sub.add_parser("fetch").set_defaults(f=cmd_fetch)
    sub.add_parser("check").set_defaults(f=cmd_check)
    s = sub.add_parser("rm"); s.add_argument("ids", nargs="+"); s.set_defaults(f=cmd_rm)
    a = p.parse_args()
    a.f(a)


if __name__ == "__main__":
    main()
