"""Re-apply the current output rules to an existing run, without running the model again.

  python3 eval/tools/reapply.py RUN [RUN ...] [--suffix +rules]
      → <set>/runs/RUN+rules.jsonl (+ .meta.json) for every set that has RUN

The model's own output (`raw`) is parsed again with `naming.parse_output` (so retired docType keys map to their
replacement) and passed through `naming.apply_rules` with the run's input length, as `run_model.py` would do today.
Use it to score old runs under new rules or a changed docType vocabulary.
"""
from __future__ import annotations

import argparse, json, sys
from pathlib import Path

import naming

EVAL = Path(__file__).resolve().parents[1]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("runs", nargs="+")
    ap.add_argument("--suffix", default="+rules")
    a = ap.parse_args()
    for run in a.runs:
        for s in ("private", "public"):
            src = EVAL / s / "runs" / f"{run}.jsonl"
            if not src.exists():
                continue
            meta_p = src.with_suffix(".meta.json")
            meta = json.loads(meta_p.read_text()) if meta_p.exists() else {}
            chars = int(meta.get("chars") or 2000)
            recs = {Path(r["path"]).parent.name: r for r in map(json.loads, (EVAL / s / "extracted.jsonl").open())}
            name = run + a.suffix
            changed = n = 0
            with (EVAL / s / "runs" / f"{name}.jsonl").open("w") as f:
                for row in map(json.loads, src.open()):
                    model_pred, ok = naming.parse_output(row["raw"]) if row.get("raw") is not None \
                        else (row["modelPred"], row.get("parseOk", True))
                    pred = naming.apply_rules(model_pred, recs[row["id"]], chars)
                    changed += pred != row["pred"]
                    n += 1
                    f.write(json.dumps({**row, "pred": pred, "modelPred": model_pred, "parseOk": ok}, ensure_ascii=False) + "\n")
            meta.update({"name": name, "reappliedFrom": run})
            (EVAL / s / "runs" / f"{name}.meta.json").write_text(json.dumps(meta, indent=2) + "\n")
            print(f"{s}: {name}  {changed}/{n} predictions changed", file=sys.stderr)


if __name__ == "__main__":
    main()
