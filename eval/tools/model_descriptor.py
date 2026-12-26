#!/usr/bin/env python3
"""Write tuck-model.json next to a model: how to prompt it exactly as the eval (run_model.py) did.

  .venv/bin/python eval/tools/model_descriptor.py MODEL_DIR --prompt v3 [--chars 2000] [--tokens OUT.jsonl]

The chat template and the answer prefix (Qwen3 4B-2507: an empty think block) are rendered here once, with the
tokenizer the eval used, so the app needs no Jinja:
  prompt = beforeSystem + system prompt + beforeUser + rendered input + afterUser
The split is checked against the full template on every eval record.

--tokens: also write the prompt token ids of every eval record ({"set", "id", "tokens"}), for
`tuck-name --check-tokens`. The ids encode the document text: keep the file local (scratchpad or eval/private/).
"""
import argparse, json, sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import naming  # noqa: E402
from mlx_lm.tokenizer_utils import load as load_tokenizer  # noqa: E402
from run_model import answer_prefix, chat_prompt  # noqa: E402

EVAL = Path(__file__).resolve().parents[1]
FORMAT = 1


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("model")
    ap.add_argument("--prompt", required=True, choices=naming.PROMPTS)
    ap.add_argument("--chars", type=int, default=2000)
    ap.add_argument("--lang", default="hu", help="user language (only v1/v2 prompts use it)")
    ap.add_argument("--max-tokens", type=int, default=160)
    ap.add_argument("--tokens", help="also write every eval prompt's token ids here (local only)")
    a = ap.parse_args()
    model = Path(a.model)
    tok = load_tokenizer(model)

    sys_mark, user_mark = "⁣SYSTEM⁣", "⁣USER⁣"
    marks = [{"role": "system", "content": sys_mark}, {"role": "user", "content": user_mark}]
    prefix = answer_prefix(tok, marks)
    full = chat_prompt(tok, marks) + prefix
    before_system, rest = full.split(sys_mark)
    before_user, after_user = rest.split(user_mark)

    n, tokens_out = 0, open(a.tokens, "w") if a.tokens else None
    for s in ("private", "public", "holdout"):
        src = EVAL / s / "extracted.jsonl"
        if not src.exists():
            continue
        for line in src.open():
            r = json.loads(line)
            msgs = naming.messages(r, a.lang, a.chars, a.prompt)
            want = chat_prompt(tok, msgs) + answer_prefix(tok, msgs)
            got = before_system + msgs[0]["content"] + before_user + msgs[1]["content"] + after_user
            if got != want:
                sys.exit(f"{s}/{Path(r['path']).parent.name}: the template does not split into fixed parts")
            if tokens_out:
                # as mlx_lm.generate tokenizes a string prompt
                add = tok.bos_token is None or not want.startswith(tok.bos_token)
                ids = tok.encode(want, add_special_tokens=add)
                tokens_out.write(json.dumps({"set": s, "id": Path(r["path"]).parent.name, "tokens": ids}) + "\n")
            n += 1
    if tokens_out:
        tokens_out.close()

    desc = {
        "format": FORMAT,
        "name": model.name,
        "promptVersion": a.prompt,
        "maxChars": a.chars,
        "maxTokens": a.max_tokens,
        "userLanguage": a.lang,
        "chat": {"beforeSystem": before_system, "beforeUser": before_user, "afterUser": after_user},
        "answerPrefix": prefix,
    }
    (model / "tuck-model.json").write_text(json.dumps(desc, ensure_ascii=False, indent=2) + "\n")
    print(f"{model / 'tuck-model.json'}: template checked on {n} eval records", file=sys.stderr)


if __name__ == "__main__":
    main()
