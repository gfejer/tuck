#!/usr/bin/env python3
"""Bridge between the eval sets and external runners (another runtime, e.g. llama.cpp).

  .venv/bin/python eval/tools/prompts.py dump --model mlx-community/Qwen3-1.7B-4bit --out-name qwen3 [--set all]
      → <set>/runs/prompts-<out-name>.jsonl: {"id", "prompt"} with the model's chat template already applied
        (thinking off), so every runtime sees byte-identical input.
  .venv/bin/python eval/tools/prompts.py grammar --dir DIR
      → DIR/schema.json and DIR/grammar.gbnf (constrained-decoding versions of the output contract)
  python3 eval/tools/prompts.py import RAW.jsonl --set public --name NAME [--meta key=value …]
      → <set>/runs/NAME.jsonl in run_model.py's format (parse_output + apply_rules applied here, single source of truth)

RAW lines: {"id", "raw", "ms", "promptTokens", "genTokens", …}. Prompt and run files of the private set stay in
eval/private/ (gitignored).
"""
from __future__ import annotations

import argparse, json, sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import naming  # noqa: E402

EVAL = Path(__file__).resolve().parents[1]


def sets_of(s):
    return ["private", "public"] if s == "all" else [s]


def dump(a):
    from mlx_lm import load  # only the tokenizer/template is needed, but load() is the simplest way to get it
    from run_model import chat_prompt

    _, tok = load(a.model)
    for s in sets_of(a.set):
        out = EVAL / s / "runs" / f"prompts-{a.out_name}.jsonl"
        out.parent.mkdir(exist_ok=True)
        n = 0
        with out.open("w") as f:
            for line in (EVAL / s / "extracted.jsonl").open():
                r = json.loads(line)
                rid = Path(r["path"]).parent.name
                f.write(json.dumps({"id": rid, "prompt": chat_prompt(tok, naming.messages(r, a.lang, a.chars, a.prompt))},
                                   ensure_ascii=False) + "\n")
                n += 1
        print(f"{s}: {n} prompts → {out}", file=sys.stderr)


def grammar(a):
    d = Path(a.dir)
    d.mkdir(parents=True, exist_ok=True)
    (d / "schema.json").write_text(json.dumps(naming.json_schema(), ensure_ascii=False) + "\n")
    (d / "grammar.gbnf").write_text(naming.gbnf())
    print(f"{d}/schema.json, {d}/grammar.gbnf", file=sys.stderr)


def import_raw(a):
    recs = {}
    for line in (EVAL / a.set / "extracted.jsonl").open():
        r = json.loads(line)
        recs[Path(r["path"]).parent.name] = r
    out_dir = EVAL / a.set / "runs"
    rows = []
    with (out_dir / f"{a.name}.jsonl").open("w") as f:
        for line in Path(a.raw).open():
            x = json.loads(line)
            raw_pred, ok = naming.parse_output(x["raw"])
            row = {"id": x["id"], "pred": naming.apply_rules(raw_pred, recs[x["id"]], a.chars), "modelPred": raw_pred,
                   "parseOk": ok, **{k: v for k, v in x.items() if k != "id"}}
            f.write(json.dumps(row, ensure_ascii=False) + "\n")
            rows.append(row)
    lat = sorted(r["ms"] for r in rows)
    meta = {"name": a.name, "set": a.set, "n": len(rows), "promptVersion": naming.PROMPT_VERSION,
            "msP50": lat[len(lat) // 2], "msP95": lat[int(len(lat) * 0.95) - 1]}
    meta.update(dict(kv.split("=", 1) for kv in a.meta or []))
    (out_dir / f"{a.name}.meta.json").write_text(json.dumps(meta, indent=2) + "\n")
    print(f"{a.set}: {len(rows)} rows → {out_dir / a.name}.jsonl", file=sys.stderr)


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    d = sub.add_parser("dump")
    d.add_argument("--model", required=True)
    d.add_argument("--out-name", required=True)
    d.add_argument("--set", default="all", choices=["all", "private", "public"])
    d.add_argument("--chars", type=int, default=2000)
    d.add_argument("--lang", default="hu")
    d.add_argument("--prompt", default=naming.PROMPT_VERSION, choices=naming.PROMPTS)
    g = sub.add_parser("grammar")
    g.add_argument("--dir", required=True)
    i = sub.add_parser("import")
    i.add_argument("raw")
    i.add_argument("--set", required=True, choices=["private", "public"])
    i.add_argument("--name", required=True)
    i.add_argument("--meta", nargs="*")
    i.add_argument("--chars", type=int, default=2000, help="as in the dump (the issuer is grounded in that input)")
    a = ap.parse_args()
    {"dump": dump, "grammar": grammar, "import": import_raw}[a.cmd](a)


if __name__ == "__main__":
    main()
