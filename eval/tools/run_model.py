#!/usr/bin/env python3
"""Run a local MLX model over the eval set(s) and write predictions.

  .venv/bin/python eval/tools/run_model.py --model mlx-community/Qwen3-1.7B-4bit [--set all|private|public|holdout]
      [--limit N] [--chars 2000] [--lang hu] [--name SLUG] [--adapter DIR] [--logprobs] [--think]

Input:  <set>/extracted.jsonl (from `tuck extract`).
Output: <set>/runs/<name>.jsonl  – one line per file: id, raw output, parsed prediction, timings
        <set>/runs/<name>.meta.json – model, prompt version, settings, aggregate speed/memory
Runs on the private set stay in eval/private/ (gitignored); everything is local, nothing leaves the machine.
"""
import argparse, json, platform, sys, time
from datetime import datetime, timezone
from pathlib import Path

import mlx.core as mx
from mlx_lm import load, stream_generate
from mlx_lm.sample_utils import make_sampler

sys.path.insert(0, str(Path(__file__).parent))
import naming  # noqa: E402

EVAL = Path(__file__).resolve().parents[1]


def slug(model: str) -> str:
    return model.rstrip("/").split("/")[-1]


def chat_prompt(tok, msgs, generation=True, think=False):
    kw = dict(tokenize=False, add_generation_prompt=generation)
    try:
        return tok.apply_chat_template(msgs, enable_thinking=think, **kw)
    except Exception:
        pass
    try:
        return tok.apply_chat_template(msgs, **kw)
    except Exception:
        # templates without a system role (some Gemma versions): fold it into the user turn
        merged = [{"role": "user", "content": msgs[0]["content"] + "\n\n" + msgs[1]["content"]}] + msgs[2:]
        return tok.apply_chat_template(merged, **kw)


def answer_prefix(tok, msgs) -> str:
    """Text the chat template puts in front of an assistant answer but not into the generation prompt.

    Qwen3-4B-Instruct-2507 wraps every answer in an empty <think> block. Fine-tuning targets contain it, so a student
    learns to produce it itself – and after a fused adapter is re-quantized to 4 bits those first tokens break
    (immediate end of turn, endless </think>). Putting the prefix into the prompt avoids that and saves the tokens.
    """
    marker = "⁣ANSWER⁣"
    try:
        gen = chat_prompt(tok, msgs)
        full = chat_prompt(tok, msgs + [{"role": "assistant", "content": marker}], generation=False)
    except Exception:
        return ""
    if not full.startswith(gen) or marker not in full:
        return ""
    return full[len(gen): full.index(marker)]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", required=True)
    ap.add_argument("--set", default="all", choices=["all", "private", "public", "holdout"])
    ap.add_argument("--limit", type=int)
    ap.add_argument("--chars", type=int, default=2000, help="max characters of extracted text in the prompt")
    ap.add_argument("--lang", default="hu", help="user language (screenshot descriptions)")
    ap.add_argument("--max-tokens", type=int, default=160)
    ap.add_argument("--name", help="run name (default: model slug)")
    ap.add_argument("--adapter", help="LoRA adapter directory (mlx_lm.lora --adapter-path)")
    ap.add_argument("--prompt", default=naming.PROMPT_VERSION, choices=naming.PROMPTS,
                    help="system prompt version (v2: short, for fine-tuned students)")
    ap.add_argument("--logprobs", action="store_true", help="store each generated token's log-probability (confidence)")
    ap.add_argument("--think", action="store_true",
                    help="let a hybrid model (Qwen3) reason first: thinking template, sampling as Qwen recommends "
                         "(greedy decoding loops while thinking), --max-tokens defaults to 2048")
    a = ap.parse_args()
    if a.think and a.max_tokens == 160:
        a.max_tokens = 2048
    name = a.name or slug(a.model) + (f"+{Path(a.adapter).name}" if a.adapter else "")

    t0 = time.perf_counter()
    model, tok = load(a.model, adapter_path=a.adapter)
    load_s = time.perf_counter() - t0
    mx.eval(model.parameters())
    weights_gb = mx.get_active_memory() / 1e9
    sampler = make_sampler(temp=0.6, top_p=0.95, top_k=20) if a.think else make_sampler(temp=0.0)
    prefix = None  # answer_prefix(), from the first file's messages

    sets = ["private", "public"] if a.set == "all" else [a.set]
    for s in sets:
        src = EVAL / s / "extracted.jsonl"
        recs = [json.loads(l) for l in src.open()]
        if a.limit:
            recs = recs[: a.limit]
        out_dir = EVAL / s / "runs"
        out_dir.mkdir(exist_ok=True)
        out_path = out_dir / f"{name}.jsonl"
        mx.reset_peak_memory()
        rows, t_set = [], time.perf_counter()
        with out_path.open("w") as f:
            for i, r in enumerate(recs, 1):
                rid = Path(r["path"]).parent.name
                msgs = naming.messages(r, a.lang, a.chars, a.prompt)
                if prefix is None:
                    prefix = "" if a.think else answer_prefix(tok, msgs)  # the prefix would be an empty <think> block
                prompt = chat_prompt(tok, msgs, think=a.think) + prefix
                t = time.perf_counter()
                text, last, toks = "", None, []
                for resp in stream_generate(model, tok, prompt, max_tokens=a.max_tokens, sampler=sampler):
                    text += resp.text
                    last = resp
                    if a.logprobs:
                        toks.append([resp.text, round(resp.logprobs[resp.token].item(), 4)])
                    if "}" in resp.text and ("<think>" not in text[:20] or "</think>" in text):
                        # stop at the end of the first JSON object after any reasoning
                        body = text.split("</think>")[-1]
                        try:
                            json.loads(body[body.index("{"): body.rindex("}") + 1])
                            break
                        except (ValueError, json.JSONDecodeError):
                            pass
                ms = (time.perf_counter() - t) * 1000
                raw_pred, ok = naming.parse_output(text)
                pred = naming.apply_rules(raw_pred, r, a.chars)
                row = {"id": rid, "pred": pred, "modelPred": raw_pred, "parseOk": ok, "raw": text, "ms": round(ms, 1),
                       "promptTokens": last.prompt_tokens if last else None,
                       "genTokens": last.generation_tokens if last else None,
                       "promptTps": round(last.prompt_tps, 1) if last else None}
                if a.logprobs:
                    row["tokens"] = toks
                f.write(json.dumps(row, ensure_ascii=False) + "\n")
                f.flush()
                rows.append(row)
                print(f"\r{s} {i}/{len(recs)}  {ms:6.0f} ms", end="", file=sys.stderr, flush=True)
        print(file=sys.stderr)
        lat = sorted(r["ms"] for r in rows)
        meta = {
            "model": a.model, "adapter": a.adapter, "name": name, "promptVersion": a.prompt, "chars": a.chars, "lang": a.lang,
            "maxTokens": a.max_tokens, "think": a.think, "answerPrefix": prefix, "set": s, "n": len(rows), "date": datetime.now(timezone.utc).isoformat(timespec="seconds"),
            "machine": platform.machine(), "mlx": mx.__version__,
            "loadSec": round(load_s, 2), "weightsGB": round(weights_gb, 3), "peakMemGB": round(mx.get_peak_memory() / 1e9, 3),
            "msP50": lat[len(lat) // 2] if lat else None, "msP95": lat[int(len(lat) * 0.95) - 1] if lat else None,
            "totalSec": round(time.perf_counter() - t_set, 1),
        }
        (out_dir / f"{name}.meta.json").write_text(json.dumps(meta, indent=2) + "\n")
        print(f"{s}: {out_path}  p50 {meta['msP50']} ms, peak {meta['peakMemGB']} GB", file=sys.stderr)


if __name__ == "__main__":
    main()
