#!/usr/bin/env python3
"""Check that the Swift port of the naming contract (TuckCore Naming.swift, via `tuck naming`) matches naming.py.

  python3.12 eval/tools/contract_parity.py [--tuck .build/debug/tuck] [--quick]

Compares, on every eval set and training corpus that exists locally:
  - the system prompts and the JSON schema;
  - render_input for every extracted record (2000 and 6000 characters);
  - parse_output + apply_rules on the raw answers of every stored run and teacher label file (--quick: eval runs only).
Everything stays local. Prints mismatching ids (no document text) and exits non-zero on any mismatch.
"""
import argparse, json, subprocess, sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import naming  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]


def tuck(binary: str, *args: str) -> list[dict]:
    out = subprocess.run([binary, "naming", *args], check=True, capture_output=True, text=True).stdout
    return [json.loads(l) for l in out.splitlines() if l]


def records(path: Path) -> list[dict]:
    return [json.loads(l) for l in path.open()]


def rid(rec: dict) -> str:
    return Path(rec["path"]).parent.name


class Report:
    def __init__(self):
        self.failed = 0

    def check(self, what: str, n: int, bad: list[str]):
        status = "ok" if not bad else f"{len(bad)} MISMATCH: {', '.join(bad[:8])}{' …' if len(bad) > 8 else ''}"
        print(f"{what}: {n} checked, {status}")
        self.failed += len(bad)


def run_chars(run: Path, rows: list[dict]) -> int:
    meta = run.with_suffix(".meta.json")
    if meta.exists():
        return json.loads(meta.read_text()).get("chars") or 2000
    return next((r["chars"] for r in rows if r.get("chars")), 2000)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--tuck", default=str(ROOT / ".build" / "debug" / "tuck"))
    ap.add_argument("--quick", action="store_true", help="eval runs only, no training label files")
    a = ap.parse_args()
    rep = Report()

    c = tuck(a.tuck, "--contract")[0]
    want = {f"{v}/{l}": naming.system_prompt(l, v) for v in naming.PROMPTS for l in ("hu", "en", "de", "fr")}
    rep.check("system prompts", len(want), [k for k in want if c["prompts"].get(k) != want[k]])
    rep.check("json schema", 1, [] if c["schema"]["json"] == json.dumps(naming.json_schema()) else ["schema"])

    sets = [ROOT / "eval" / s for s in ("private", "public", "holdout")]
    corpora = sorted((ROOT / "train" / "corpus").glob("*/extracted.jsonl"))
    for ex in [s / "extracted.jsonl" for s in sets] + corpora:
        if not ex.exists():
            continue
        recs = records(ex)
        name = ex.parent.relative_to(ROOT)
        for chars in (2000, 6000) if ex.parent in sets else (2000,):
            got = {r["id"]: r["input"] for r in tuck(a.tuck, "--chars", str(chars), str(ex))}
            bad = [rid(r) for r in recs if got.get(rid(r)) != naming.render_input(r, chars)]
            rep.check(f"{name} render_input@{chars}", len(recs), bad)

        by_id = {rid(r): r for r in recs}
        if ex.parent in sets:
            runs = sorted((ex.parent / "runs").glob("*.jsonl"))
        else:
            runs = [] if a.quick else sorted(ex.parent.glob("labels*.jsonl"))
        n_ans, bad_ans = 0, []
        for run in runs:
            rows = [r for r in records(run) if r.get("id") in by_id and isinstance(r.get("raw"), str)]
            if not rows:
                continue
            chars = run_chars(run, rows)
            got = tuck(a.tuck, "--chars", str(chars), str(ex), str(run))
            for row, g in zip(rows, got, strict=True):
                assert g["id"] == row["id"]
                parsed, ok = naming.parse_output(row["raw"])
                pred = naming.apply_rules(parsed, by_id[row["id"]], chars)
                n_ans += 1
                if (g["modelPred"], g["parseOk"], g["pred"]) != (parsed, ok, pred):
                    bad_ans.append(f"{run.stem}:{row['id']}")
        if runs:
            rep.check(f"{name} parse_output+apply_rules ({len(runs)} runs)", n_ans, bad_ans)

    print("PARITY OK" if not rep.failed else f"PARITY FAILED: {rep.failed} mismatches")
    sys.exit(1 if rep.failed else 0)


if __name__ == "__main__":
    main()
