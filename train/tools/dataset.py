#!/usr/bin/env python3
"""Build the student's training set from teacher-labeled corpora.

  python3 train/tools/dataset.py build [--out train/data/v1] [--cap 350] [--host-cap 0] [--prompt v1] [--valid 0.05] [--seed 1]
      [--max-title 0]
  python3 train/tools/dataset.py stats [--out train/data/v1]

Sources: every train/corpus/<source>/ with extracted.jsonl (`tuck extract`) and labels.jsonl (teacher.py).
Output: <out>/train.jsonl, valid.jsonl – mlx-lm chat format {"messages": [system, user, assistant]} with the
exact prompt of eval/tools/naming.py (the student is evaluated with the same prompt) – and <out>/meta.json.

Steps:
- drop unusable teacher labels (parse failure, low confidence except for text-less images);
- drop labels with a title longer than --max-title (optional), except for types whose real titles are long
  (LONG_TITLE_TYPES: papers, books) – a small student copies the teacher's occasional sentence-like titles;
- drop near-duplicates within the training data and anything that overlaps the eval sets (word 5-gram Jaccard of
  the first 3000 characters, computed locally – the eval texts never leave the machine);
- cap the files per source host (optional) and per docType (balance), split train/valid stratified by docType;
- augment the input like real use: the source URL is dropped for half of the files that have one (most real files
  have none), the user language in the prompt is hu for 80% and en for 20%, and a
  share of the files get a meaningless name (generic, a code, or another file's name) unless the title draws on the
  name – synthetic names always fit the content, real ones often don't;
- pass the target through the app's output rules (`naming.apply_rules`): retired docType keys, slides are
  presentations, and an issuer that the student's input does not mention is dropped (the app would drop it anyway,
  and such labels teach the student to make issuers up).
"""
from __future__ import annotations

import argparse, json, random, re, sys, unicodedata
from collections import Counter, defaultdict
from pathlib import Path
from urllib.parse import urlsplit

TRAIN = Path(__file__).resolve().parents[1]
ROOT = TRAIN.parent
sys.path.insert(0, str(ROOT / "eval" / "tools"))
import naming  # noqa: E402

CORPUS = TRAIN / "corpus"
EVAL_EXTRACTED = [ROOT / "eval" / s / "extracted.jsonl" for s in ("private", "public", "holdout")]
DUP_JACCARD = 0.5
LONG_TITLE_TYPES = {"article", "book", "whitepaper"}


def shingles(text: str, n: int = 5) -> set[int]:
    t = unicodedata.normalize("NFKD", text[:3000].lower())
    words = re.findall(r"\w+", "".join(c for c in t if not unicodedata.combining(c)))
    return {hash(" ".join(words[i: i + n])) for i in range(max(0, len(words) - n + 1))}


def jaccard(a: set, b: set) -> float:
    return len(a & b) / len(a | b) if a and b else 0.0


class NearDup:
    """Near-duplicate lookup through an inverted index of shingles (only candidates sharing shingles are compared)."""

    def __init__(self):
        self.sets: list[set[int]] = []
        self.index: dict[int, list[int]] = defaultdict(list)

    def add(self, s: set[int]):
        i = len(self.sets)
        self.sets.append(s)
        for h in s:
            self.index[h].append(i)

    def match(self, s: set[int], threshold: float) -> bool:
        if not s:
            return False
        counts = Counter(j for h in s for j in self.index.get(h, ()))
        return any(jaccard(s, self.sets[j]) >= threshold for j, c in counts.most_common(20) if c >= len(s) * threshold / 2)


def load_sources():
    for d in sorted(p for p in CORPUS.iterdir() if p.is_dir()):
        ex, lab = d / "extracted.jsonl", d / "labels.jsonl"
        if not (ex.exists() and lab.exists()):
            continue
        recs = {Path(r["path"]).parent.name: r for r in map(json.loads, ex.open())}
        labels = {l["id"]: l for l in map(json.loads, lab.open())}  # append-only: a relabel's newer row wins
        for l in labels.values():
            r = recs.get(l["id"])
            if r is not None:
                yield d.name, l, r


def origin_hosts() -> dict[str, str]:
    """File id → host of the web page a screenshot was rendered from (screenshots carry no whereFroms). Commons
    images all come from one CDN host but are independent random files, so they are not looked up here."""
    hosts = {}
    for p in [TRAIN / "sources" / "shots-web.jsonl"]:
        for line in p.open():
            r = json.loads(line)
            if isinstance(r.get("id"), str) and isinstance(r.get("url"), str):
                hosts[r["id"]] = urlsplit(r["url"]).netloc
    return hosts


def usable(l: dict) -> str | None:
    """Reason to drop the label, or None."""
    t = l.get("teacher")
    if not l.get("parseOk") or not isinstance(t, dict):
        return "parse"
    if t.get("confidence") == "low" and t.get("docType") not in ("photo", "image"):
        return "low-confidence"
    return None


def target(t: dict) -> dict:
    return {"docType": t["docType"], "title": t.get("title"), "issuer": t.get("issuer")}


def augment(r: dict, rng: random.Random) -> dict:
    r = json.loads(json.dumps(r))
    md = r.get("metadata") or {}
    if md.get("whereFroms") and rng.random() < 0.5:
        md["whereFroms"] = None
    return r


GENERIC_STEMS = ["download", "document", "file", "Untitled", "scan", "doc", "print", "export", "attachment", "new",
                 "letoltes", "dokumentum", "nevtelen", "fajl", "uj", "proba", "temp", "asd", "kesz", "vegleges",
                 "final", "misc", "stuff", "cucc", "valami"]


def meaningless_name(ext: str, stems: list[str], rng: random.Random) -> str:
    k = rng.random()
    if k < 0.35:  # what browsers and apps call things
        stem = rng.choice(GENERIC_STEMS) + rng.choice(["", f" ({rng.randint(1, 9)})", f"_{rng.randint(1, 999)}",
                                                       f"-{rng.randint(2019, 2026)}"])
    elif k < 0.65:  # codes
        stem = rng.choice([f"{rng.getrandbits(32):08x}", f"{rng.randint(10 ** 5, 10 ** 9)}", f"scan{rng.randint(1, 999):04d}",
                           f"doc{rng.randint(1, 99999)}", f"IMG_{rng.randint(1000, 9999)}"])
    else:  # a real-looking name that has nothing to do with the content
        stem = rng.choice(stems)
    return stem + ext


def title_uses_file_name(t: dict, rec: dict, chars: int) -> bool:
    """Does the label draw words from the file name that the rest of the input lacks?"""
    first, _, rest = naming.render_input(rec, chars).partition("\n")
    name, rest = naming.fold(first), naming.fold(rest)
    words = set(re.findall(r"[a-z0-9]{3,}", naming.fold(t.get("title") or "")))
    return any(w in name and w not in rest for w in words)


def cmd_build(a):
    rng = random.Random(a.seed)
    out = Path(a.out)
    out.mkdir(parents=True, exist_ok=True)

    evals = NearDup()
    for p in EVAL_EXTRACTED:
        if p.exists():
            for line in p.open():
                evals.add(shingles((json.loads(line).get("extracted") or {}).get("text") or ""))
    print(f"eval texts indexed: {len(evals.sets)}", file=sys.stderr)

    dropped = Counter()
    seen = NearDup()
    items = []
    for src, l, r in load_sources():
        why = usable(l)
        if why:
            dropped[why] += 1
            continue
        t = l["teacher"]  # the app's docType rules (retired keys, slides, screenshots) decide caps and split too
        t["docType"] = naming.apply_rules({"docType": t.get("docType"), "title": None, "issuer": None}, r)["docType"]
        if a.max_title and len(t.get("title") or "") > a.max_title and t["docType"] not in LONG_TITLE_TYPES:
            dropped["long-title"] += 1
            continue
        text = (r.get("extracted") or {}).get("text") or ""
        sh = shingles(text)
        if len(sh) >= 20 and evals.match(sh, DUP_JACCARD):
            dropped["eval-overlap"] += 1
            continue
        if len(sh) >= 20 and seen.match(sh, DUP_JACCARD):
            dropped["near-duplicate"] += 1
            continue
        if len(sh) >= 20:
            seen.add(sh)
        items.append((src, l, r))

    if a.host_cap:  # e.g. random Wikipedia articles would otherwise dominate the web screenshots
        rng.shuffle(items)
        per_host, capped, origin = Counter(), [], origin_hosts()
        for it in items:
            host = (naming.source_for_prompt((it[2].get("metadata") or {}).get("whereFroms")) or "").split("/")[0] \
                or origin.get(it[1]["id"], "")
            per_host[host] += 1
            if host and per_host[host] > a.host_cap:
                dropped["host-cap"] += 1
                continue
            capped.append(it)
        items = capped

    by_type = defaultdict(list)
    for it in items:
        by_type[it[1]["teacher"]["docType"]].append(it)
    kept = []
    for dt, its in by_type.items():
        rng.shuffle(its)
        cap = a.cap_type.get(dt, a.cap_other if dt == "other" else a.cap)
        if len(its) > cap:
            dropped["cap"] += len(its) - cap
        kept += its[:cap]

    train, valid = [], []
    for dt in sorted({it[1]["teacher"]["docType"] for it in kept}):
        its = [it for it in kept if it[1]["teacher"]["docType"] == dt]
        k = max(1, round(len(its) * a.valid)) if len(its) >= 10 else 0
        valid += its[:k]
        train += its[k:]
    rng.shuffle(train)

    stems = sorted({Path((it[2].get("metadata") or {}).get("fileName") or it[2]["path"]).stem for it in kept})
    stats = Counter()

    def example(it):
        src, l, r = it
        user_lang = "en" if rng.random() < a.en_share else "hu"
        rec = augment(r, rng)
        md = rec.setdefault("metadata", {})
        if rng.random() < a.rename_share and not naming.is_screenshot(md):
            if title_uses_file_name(l["teacher"], rec, a.chars):
                stats["rename-skipped"] += 1
            else:
                ext = Path(md.get("fileName") or rec["path"]).suffix
                md["fileName"] = meaningless_name(ext, stems, rng)
                stats["renamed"] += 1
        tgt = naming.apply_rules(target(l["teacher"]), rec, a.chars)
        if l["teacher"].get("issuer") and not tgt["issuer"] and l["teacher"]["docType"] != "screenshot":
            stats["issuer-ungrounded"] += 1
        msgs = naming.messages(rec, user_lang, a.chars, a.prompt)
        msgs.append({"role": "assistant", "content": json.dumps(tgt, ensure_ascii=False)})
        return {"messages": msgs, "id": l["id"], "source": src}

    for name, part in (("train", train), ("valid", valid)):
        with (out / f"{name}.jsonl").open("w") as f:
            for it in part:
                f.write(json.dumps(example(it), ensure_ascii=False) + "\n")
    meta = {"promptVersion": a.prompt, "chars": a.chars, "maxTitle": a.max_title, "cap": a.cap, "capOther": a.cap_other, "capType": a.cap_type,
            "enShare": a.en_share, "renameShare": a.rename_share, "seed": a.seed, "train": len(train),
            "valid": len(valid), "dropped": dict(dropped), "targets": dict(stats),
            "docTypes": dict(Counter(it[1]["teacher"]["docType"] for it in kept)),
            "sources": dict(Counter(it[0] for it in kept)),
            "langs": dict(Counter(it[1]["teacher"].get("lang") for it in kept))}
    (out / "meta.json").write_text(json.dumps(meta, indent=2, ensure_ascii=False) + "\n")
    print(json.dumps(meta, indent=1, ensure_ascii=False), file=sys.stderr)


def cmd_stats(a):
    print((Path(a.out) / "meta.json").read_text())


def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("build")
    s.add_argument("--out", default=str(TRAIN / "data" / "v1"))
    s.add_argument("--cap", type=int, default=350)
    s.add_argument("--cap-other", type=int, default=200)
    s.add_argument("--cap-type", nargs="*", default=[], metavar="TYPE=N", help="per-docType cap, e.g. screenshot=150")
    s.add_argument("--valid", type=float, default=0.05)
    s.add_argument("--en-share", type=float, default=0.2)
    s.add_argument("--chars", type=int, default=2000)
    s.add_argument("--prompt", default=naming.PROMPT_VERSION, choices=naming.PROMPTS)
    s.add_argument("--host-cap", type=int, default=0, help="max files per source host (0: no cap)")
    s.add_argument("--rename-share", type=float, default=0.0, help="share of files given a meaningless file name")
    s.add_argument("--seed", type=int, default=1)
    s.add_argument("--max-title", type=int, default=0,
                   help="drop labels with a longer title, except papers and books (0: keep all)")
    s.set_defaults(f=cmd_build)
    s = sub.add_parser("stats")
    s.add_argument("--out", default=str(TRAIN / "data" / "v1"))
    s.set_defaults(f=cmd_stats)
    a = p.parse_args()
    if a.cmd == "build":
        a.cap_type = {k: int(v) for k, v in (x.split("=") for x in a.cap_type)}
    a.f(a)


if __name__ == "__main__":
    main()
