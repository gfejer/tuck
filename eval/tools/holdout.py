#!/usr/bin/env python3
"""Held-out eval set: real downloadable documents from a Common Crawl that no training source used, labeled like the
public set and never used for tuning prompts or rules – the honest measure after the eval sets have been looked at.

  .venv/bin/python train/tools/cc_office.py index --crawl CC-MAIN-2026-30 --pdf --out-dir eval/holdout
  .venv/bin/python eval/tools/holdout.py pick [--n-hu-uni 120] [--n-edu 40] [--n-hu-other 140] [--seed 1]
                                                                                  → eval/holdout/picked.jsonl
  .venv/bin/python eval/tools/holdout.py fetch                                        → eval/holdout/files/<id>/<name>
  .build/release/tuck extract eval/holdout/files > eval/holdout/extracted.jsonl
  .venv/bin/python eval/tools/holdout.py keep IDS.txt   → manifest.jsonl with the chosen files, the others deleted
  python3 eval/tools/review.py --set holdout

Three groups: Hungarian university and school hosts, English course material from .edu hosts, and other Hungarian hosts
(offices, utilities, companies); at most one file per host. Files already in a training source or in the public set (by
URL or content digest) are left out. Files are fetched from the WARC record, so the content cannot drift. Everything
stays in eval/holdout/ (gitignored), so that the set stays unseen.
"""
from __future__ import annotations

import argparse, base64, hashlib, json, random, shutil, sys, urllib.parse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "train" / "tools"))
from cc_office import DATA, browser_name, warc_payload  # noqa: E402
from cc_pdf import get_range, set_where_froms  # noqa: E402

DIR = ROOT / "eval" / "holdout"
FILES = DIR / "files"
PICKED = DIR / "picked.jsonl"
MANIFEST = DIR / "manifest.jsonl"
UNI = ("bme.hu", "elte.hu", "u-szeged.hu", "unideb.hu", "pte.hu", "uni-corvinus.hu", "uni-obuda.hu", "sze.hu",
       "uni-miskolc.hu", "semmelweis.hu", "ppke.hu", "kre.hu", "uni-mate.hu", "uni-nke.hu", "uni-eszterhazy.hu",
       "nye.hu", "uni-neumann.hu", "mome.hu", "lfze.hu", "tf.hu", "edu.hu", "sulinet.hu", "oktatas.hu")
# share of the extensions inside each half
EXT = {"pdf": 0.6, "docx": 0.2, "pptx": 0.1, "xlsx": 0.05, "doc": 0.05}
MAX_BYTES = 15_000_000


def host(url: str) -> str:
    return urllib.parse.urlsplit(url).netloc.lower().split(":")[0]


def group(url: str, prefix: str) -> str:
    h = host(url)
    if prefix == "edu,":
        return "edu"
    return "hu-uni" if any(h == d or h.endswith("." + d) for d in UNI) else "hu-other"


def known() -> tuple[set, set]:
    """URLs and content digests already used by training sources or the public eval set."""
    urls, digests = set(), set()
    for p in list((ROOT / "train" / "sources").glob("cc-*.jsonl")) + [ROOT / "eval" / "public" / "manifest.jsonl"]:
        for l in p.open():
            r = json.loads(l)
            urls.add(r.get("url"))
            for k in ("digest", "sha256"):
                if r.get(k):
                    digests.add(r[k])
    return urls, digests


def cmd_pick(a):
    urls, digests = known()
    cands = [json.loads(l) for p in sorted(DIR.glob("candidates-*.jsonl")) for l in p.open()]
    rng = random.Random(a.seed)
    rng.shuffle(cands)
    sizes = {"hu-uni": a.n_hu_uni, "edu": a.n_edu, "hu-other": a.n_hu_other}
    need = {(g, e): round(n * s) for g, n in sizes.items() for e, s in EXT.items()}
    got, hosts, picked = Counter(), set(), []
    for c in cands:
        key = (group(c["url"], c["prefix"]), c["ext"])
        h = host(c["url"])
        if got[key] >= need.get(key, 0) or h in hosts or c["url"] in urls or c["digest"] in digests \
                or c["length"] > MAX_BYTES:
            continue
        hosts.add(h)
        got[key] += 1
        sha1 = c["digest"].removeprefix("sha1:")
        picked.append({"id": "hld-" + base64.b32decode(sha1).hex()[:10], "url": c["url"],
                       "fileName": browser_name(c["url"], c["ext"]), "ext": c["ext"], "group": key[0],
                       "langs": c["langs"], "warc": c["warc"], "offset": c["offset"], "length": c["length"],
                       "digest": c["digest"], "crawl": c["crawl"]})
    with PICKED.open("w") as f:
        for r in picked:
            f.write(json.dumps(r, ensure_ascii=False) + "\n")
    print(f"{len(picked)} picked → {PICKED}\n{dict(got)}", file=sys.stderr)


def cmd_fetch(a):
    rows = [json.loads(l) for l in (MANIFEST if a.manifest else PICKED).open()]
    todo = [r for r in rows if not (FILES / r["id"] / r["fileName"]).exists()]
    stat = Counter()

    def one(r):
        body = warc_payload(get_range(DATA + r["warc"], r["offset"], r["offset"] + r["length"] - 1))
        if base64.b32encode(hashlib.sha1(body).digest()).decode() != r["digest"].removeprefix("sha1:"):
            raise IOError("digest mismatch")
        dst = FILES / r["id"] / r["fileName"]
        dst.parent.mkdir(parents=True, exist_ok=True)
        dst.write_bytes(body)
        set_where_froms(dst, r["url"])

    with ThreadPoolExecutor(a.workers) as ex:
        futs = {ex.submit(one, r): r for r in todo}
        for fut in as_completed(futs):
            try:
                fut.result()
                stat["ok"] += 1
            except Exception as e:
                stat["fail"] += 1
                print(f"FAIL {futs[fut]['id']}: {e}", file=sys.stderr)
    print(f"done: {dict(stat)}", file=sys.stderr)


def cmd_keep(a):
    keep = {l.split()[0] for l in Path(a.ids).open() if l.strip() and not l.startswith("#")}
    rows = [json.loads(l) for l in PICKED.open()]
    with MANIFEST.open("w") as f:
        for r in rows:
            if r["id"] in keep:
                r["file"] = f"files/{r['id']}/{r['fileName']}"  # review.py opens the original from here
                f.write(json.dumps(r, ensure_ascii=False) + "\n")
    for d in FILES.iterdir():
        if d.name not in keep:
            shutil.rmtree(d)
    print(f"kept {len(keep & {r['id'] for r in rows})} of {len(rows)}", file=sys.stderr)


def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("pick")
    s.add_argument("--n-hu-uni", type=int, default=120)
    s.add_argument("--n-edu", type=int, default=40)
    s.add_argument("--n-hu-other", type=int, default=140)
    s.add_argument("--seed", type=int, default=1)
    s.set_defaults(f=cmd_pick)
    s = sub.add_parser("fetch")
    s.add_argument("--workers", type=int, default=4)  # data.commoncrawl.org answers 403 to many parallel requests
    s.add_argument("--manifest", action="store_true", help="refetch the kept files from manifest.jsonl")
    s.set_defaults(f=cmd_fetch)
    s = sub.add_parser("keep")
    s.add_argument("ids", help="text file, one id per line (anything after the id is ignored)")
    s.set_defaults(f=cmd_keep)
    a = p.parse_args()
    a.f(a)


if __name__ == "__main__":
    main()
