#!/usr/bin/env python3
"""`mlx_lm lora` with two training-only changes for large-vocabulary hybrid models (Qwen3.5):

1. A chunk-parallel Gated DeltaNet training path (gdn_chunked.py): mlx-lm 0.32 runs those layers token by token while
   training (slow, out of memory).
2. A loss that runs the output layer only on the scored positions (`answer_loss`). With `mask_prompt` only the answer
   tokens count (~50 of ~800), but mlx-lm's `default_loss` computes logits for every position: at Qwen3.5's 248k
   vocabulary that is ~17 GB of float32 logits for a batch of 8 x 2176 tokens, plus their gradient. Same value.

  .venv/bin/python train/tools/lora.py -c train/configs/qlora-qwen3.5-9b-v6.yaml   # same arguments as `mlx_lm lora`
"""
import sys
from functools import partial
from pathlib import Path

import mlx.core as mx
import mlx.nn as nn

sys.path.insert(0, str(Path(__file__).parent))
import gdn_chunked  # noqa: E402

gdn_chunked.patch()

from mlx_lm import lora  # noqa: E402
from mlx_lm.tuner import trainer  # noqa: E402


def _body_and_head(model):
    lm = getattr(model, "language_model", model)
    if getattr(lm.args, "tie_word_embeddings", False):
        return lm.model, lm.model.embed_tokens.as_linear
    return lm.model, lm.lm_head


ANSWER_WINDOW = 128  # scored positions per row; v6 answers: median 33, max 70 tokens (Qwen3.5 tokenizer)


def answer_loss(model, batch, lengths):
    """`trainer.default_loss`, but logits only where the mask is on (positions start-1 .. end-1 of each row).

    Inside mx.compile (the training step) shapes must not depend on data, so the window is ANSWER_WINDOW positions;
    outside it (validation) the exact width is used and a longer answer raises instead of being cut silently.
    """
    inputs, targets = batch[:, :-1], batch[:, 1:]
    T = targets.shape[1]
    body, head = _body_and_head(model)
    h = body(inputs)  # [B, T, D], final norm applied

    lo = mx.maximum(lengths[:, 0] - 1, 0)
    hi = mx.minimum(lengths[:, 1] - 1, T - 1)
    try:
        K = int((hi - lo).max().item()) + 1
    except ValueError:  # traced by mx.compile
        K = min(T, ANSWER_WINDOW)
    else:
        if K > ANSWER_WINDOW:
            raise ValueError(f"answer of {K} tokens exceeds ANSWER_WINDOW={ANSWER_WINDOW}")
    pos = lo[:, None] + mx.arange(K)[None, :]  # [B, K]
    valid = pos <= hi[:, None]
    pos = mx.minimum(pos, T - 1)
    hk = mx.take_along_axis(h, pos[..., None], axis=1)
    tk = mx.take_along_axis(targets, pos, axis=1)

    ce = nn.losses.cross_entropy(head(hk), tk) * valid
    ntoks = valid.sum()
    return ce.astype(mx.float32).sum() / ntoks, ntoks


lora.train = partial(trainer.train, loss=answer_loss)
lora.evaluate = partial(trainer.evaluate, loss=answer_loss)

if __name__ == "__main__":
    lora.main()
