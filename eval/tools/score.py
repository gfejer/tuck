#!/usr/bin/env python3
"""Score naming-model runs against the gold labels.

  python3 eval/tools/score.py RUN [RUN …] [--set all|private|public|holdout] [--by lang|docType|set|skip] [--errors]

RUN is a run name (eval/<set>/runs/<RUN>.jsonl). Several runs → one comparison table.
--errors prints the mismatches (private-set content: local terminal only, do not paste anywhere).

Metrics (see eval/README.md "Scoring"):
  docType   exact match
  title=    normalized exact match with title or any altTitles (both null also counts)
  title~    lenient: title= or token-F1 ≥ 0.6 or character similarity ≥ 0.85 (approximate, for ranking only)
  F1        mean best token-F1 of the title
  issuer    normalized match with issuer or any altIssuers, legal suffixes ignored, token-subset accepted, an
            acronym matches the initials of the full name (AWS = Amazon Web Services); null = null
  accept=   docType + title= + issuer   → the proposed name needs no edit
  accept~   docType + title~ + issuer
Files the app leaves alone (naming.SKIP: screenshot, photo, image): correct when the prediction is any of these too;
title and issuer are not scored (counted as correct). A document predicted as one of these is wrong (it would be skipped).
"""
from __future__ import annotations

import argparse, json, re, statistics, unicodedata
from difflib import SequenceMatcher
from pathlib import Path

import naming  # noqa: E402  (same folder)

EVAL = Path(__file__).resolve().parents[1]
LEGAL = {"zrt", "nyrt", "kft", "bt", "rt", "kht", "nonprofit", "inc", "ltd", "llc", "plc", "gmbh", "ag", "sa", "corp",
         "corporation", "co", "company", "limited", "srl", "spa", "bv", "nv", "sro", "as"}


def norm(s: str | None) -> str:
    if not s:
        return ""
    s = unicodedata.normalize("NFKD", s.lower())
    s = "".join(c for c in s if not unicodedata.combining(c))
    return " ".join(re.sub(r"[^\w]+", " ", s).split())


def tokens(s):
    return norm(s).split()


def f1(a, b) -> float:
    ta, tb = tokens(a), tokens(b)
    if not ta and not tb:
        return 1.0
    if not ta or not tb:
        return 0.0
    common = sum(min(ta.count(t), tb.count(t)) for t in set(ta))
    if not common:
        return 0.0
    p, r = common / len(ta), common / len(tb)
    return 2 * p * r / (p + r)


def title_scores(pred, gold):
    golds = [gold.get("title")] + list(gold.get("altTitles") or [])
    if pred is None or gold.get("title") is None:
        same = pred is None and gold.get("title") is None
        return same, same, 1.0 if same else 0.0
    exact = any(g and norm(pred) == norm(g) for g in golds)
    best_f1 = max(f1(pred, g) for g in golds if g)
    sim = max(SequenceMatcher(None, norm(pred).replace(" ", ""), norm(g).replace(" ", "")).ratio() for g in golds if g)
    return exact, exact or best_f1 >= 0.6 or sim >= 0.85, best_f1


FILLER = {"of", "and", "the", "for", "es", "a", "az", "und", "der", "die", "das", "de", "la", "le", "des"}


def issuer_ok(pred, gold, alts=()) -> bool:
    """`gold` is the gold issuer, `alts` its accepted alternatives (gold `altIssuers`)."""
    a = [t for t in tokens(pred) if t not in LEGAL]
    if gold is None:
        return not a
    for g in [gold, *alts]:
        b = [t for t in tokens(g) if t not in LEGAL]
        if not a or not b:
            if not a and not b:
                return True
            continue
        if a == b or set(a) <= set(b) or set(b) <= set(a):
            return True
        for short, full in ((a, b), (b, a)):  # acronym vs full name
            words = [t for t in full if t not in FILLER]
            if len(short) == 1 and len(words) >= 2 and short[0] == "".join(w[0] for w in words):
                return True
    return False


def load_jsonl(p):
    return [json.loads(l) for l in p.open()] if p.exists() else []


def score_run(run: str, sets):
    rows = []
    for s in sets:
        gold = {g["id"]: g for g in load_jsonl(EVAL / s / "gold.jsonl")}
        for r in load_jsonl(EVAL / s / "runs" / f"{run}.jsonl"):
            g = gold.get(r["id"])
            if not g:
                continue
            p = r["pred"]
            if g["docType"] in naming.SKIP:
                dt, (t_ex, t_ok, t_f1), iss = p.get("docType") in naming.SKIP, (True, True, 1.0), True
            else:
                t_ex, t_ok, t_f1 = title_scores(p.get("title"), g)
                dt = p.get("docType") == g["docType"]
                iss = issuer_ok(p.get("issuer"), g.get("issuer"), g.get("altIssuers") or ())
            rows.append({"set": s, "id": r["id"], "gold": g, "pred": p, "ms": r.get("ms"), "parseOk": r.get("parseOk", True),
                         "docType": dt, "titleEx": t_ex, "titleOk": t_ok, "f1": t_f1, "issuer": iss,
                         "acceptEx": dt and t_ex and iss, "acceptOk": dt and t_ok and iss})
    return rows


def summarize(rows):
    n = len(rows)
    if not n:
        return None
    pct = lambda k: 100 * sum(r[k] for r in rows) / n  # noqa: E731
    lat = sorted(r["ms"] for r in rows if r["ms"] is not None)
    return {"n": n, "docType": pct("docType"), "title=": pct("titleEx"), "title~": pct("titleOk"),
            "F1": 100 * statistics.mean(r["f1"] for r in rows), "issuer": pct("issuer"),
            "accept=": pct("acceptEx"), "accept~": pct("acceptOk"),
            "parse": pct("parseOk"), "p50 ms": lat[len(lat) // 2] if lat else 0}


COLS = ["n", "docType", "title=", "title~", "F1", "issuer", "accept=", "accept~", "parse", "p50 ms"]


def table(header, lines):
    w = max([len(header)] + [len(k) for k, _ in lines])
    out = [f"{header:<{w}}  " + "  ".join(f"{c:>7}" for c in COLS)]
    for k, s in lines:
        out.append(f"{k:<{w}}  " + "  ".join(f"{s[c]:>7.0f}" if isinstance(s[c], (int, float)) else f"{s[c]:>7}" for c in COLS))
    return "\n".join(out)


def group_key(r, by):
    g = r["gold"]
    if by == "skip":
        return "skip" if g["docType"] in naming.SKIP else "document"
    if by == "lang":
        l = g.get("lang")
        return l if l in ("hu", "en") else ("none" if l is None else "other")
    return g["docType"]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("runs", nargs="+")
    ap.add_argument("--set", default="all", choices=["all", "private", "public", "holdout"])
    ap.add_argument("--by", choices=["lang", "docType", "set", "skip"])
    ap.add_argument("--errors", action="store_true")
    a = ap.parse_args()
    sets = ["private", "public"] if a.set == "all" else [a.set]

    lines = []
    for run in a.runs:
        rows = score_run(run, sets)
        if not rows:
            print(f"{run}: no predictions found")
            continue
        lines.append((run, summarize(rows)))
        if a.by:
            groups = {}
            for r in rows:
                groups.setdefault(r["set"] if a.by == "set" else group_key(r, a.by), []).append(r)
            for k in sorted(groups, key=lambda k: -len(groups[k])):
                lines.append((f"  {k}", summarize(groups[k])))
        if a.errors:
            for r in rows:
                if r["acceptOk"]:
                    continue
                g, p = r["gold"], r["pred"]
                marks = "".join(c for c, ok in (("D", r["docType"]), ("T", r["titleOk"]), ("I", r["issuer"])) if not ok)
                print(f"[{marks:<3}] {r['id']}  {g['docType']}/{p['docType']}")
                print(f"       gold: {g.get('title')!r} | {g.get('issuer')!r}")
                print(f"       pred: {p.get('title')!r} | {p.get('issuer')!r}")
            print()
    if lines:
        print(table("run", lines))


if __name__ == "__main__":
    main()
