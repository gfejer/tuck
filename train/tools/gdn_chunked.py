"""Chunk-parallel gated delta rule for training Qwen3.5 (Gated DeltaNet) with mlx-lm.

mlx-lm 0.32 runs the linear-attention layers token by token while training (`use_kernel=not self.training` →
`gated_delta_ops`): T sequential steps per layer, and autodiff keeps every step's [B, H, Dv, Dk] state – ~36 GB per
layer at T=2176, B=8 – so training is slow and runs out of memory. This module computes the same recurrence in chunks
of C tokens (the WY / UT form used by flash-linear-attention): within a chunk everything is a batched matmul, only the
chunk-boundary states are sequential, and the recurrence is plain MLX ops, so autodiff works unchanged.

Recurrence (per head; S: [Dv, Dk], scalar gate g_t in (0, 1], beta_t in [0, 1]):
    S_t = g_t S_{t-1} + beta_t (v_t - g_t S_{t-1} k_t) k_t^T,    y_t = S_t q_t
With H = S^T and, inside a chunk, gamma_t = prod_{s<=t} g_s:
    A_ts = beta_t (gamma_t / gamma_s) k_t.k_s  (s < t),   T = (I + A)^-1
    U = T diag(beta) V,   Wk = T diag(beta gamma) K,   W = U - Wk H_0
    O = diag(gamma) Q H_0 + (M o Q K^T) W,   M_ts = gamma_t / gamma_s (s <= t)
    H_C = gamma_C H_0 + (diag(gamma_C / gamma) K)^T W

Usage: `patch()` swaps the training path of Qwen3.5 / Qwen3-Next for this one (inference keeps mlx-lm's kernel).
"""
from __future__ import annotations

from typing import Optional

import mlx.core as mx
import mlx.nn as nn

CHUNK = 64


def _inv_unit_lower(a: mx.array) -> mx.array:
    """(I + a)^-1 for strictly lower-triangular a [..., C, C], C a power of two.

    Exact block inversion, bottom-up: [[X1, 0], [L21, X2]]^-1 = [[X1^-1, 0], [-X2^-1 L21 X1^-1, X2^-1]].
    Stable (no Neumann series) and only log2(C) levels of batched matmuls. The diagonal blocks are picked with a
    mask and a sum, not with one slice per block: in MLX every slice costs a full-size scatter in the backward pass.
    """
    c = a.shape[-1]
    lead = a.shape[:-2]
    x = mx.ones(lead + (c, 1, 1), dtype=a.dtype)  # inverses of the 1x1 diagonal blocks
    b = 1
    while b < c:
        s, n = 2 * b, c // (2 * b)
        eye = mx.eye(n, dtype=a.dtype)[:, None, :, None]
        blocks = (a.reshape(lead + (n, s, n, s)) * eye).sum(axis=-2)  # diagonal s x s blocks: [..., n, s, s]
        l21 = blocks[..., b:, :b]
        xp = x.reshape(lead + (n, 2, b, b))
        x1, x2 = xp[..., 0, :, :], xp[..., 1, :, :]
        x21 = -(x2 @ l21 @ x1)
        top = mx.concatenate([x1, mx.zeros_like(x1)], axis=-1)
        bottom = mx.concatenate([x21, x2], axis=-1)
        x = mx.concatenate([top, bottom], axis=-2)
        b = s
    return x[..., 0, :, :]


@mx.custom_function
def _chunk_scan(u, wk, qg, qk, kd, g_end, h0):
    """The sequential part: carry the state across chunks. Leading axis N (chunks).

    u: [N, B, H, C, Dv]; wk, qg, kd: [N, B, H, C, Dk]; qk: [N, B, H, C, C]; g_end: [N, B, H]; h0: [B, H, Dk, Dv].
    Per chunk: w = u - wk h;  o = qg h + qk w;  h' = g_end h + kd^T w.
    Returns o [N, B, H, C, Dv], the final state, and the state entering each chunk [N, B, H, Dk, Dv] (for the VJP).
    The VJP is written out: autodiff through per-chunk slices would cost a full-size scatter per slice.
    """
    h, outs, hs = h0, [], []
    for n in range(u.shape[0]):
        hs.append(h)
        w = u[n] - wk[n] @ h
        outs.append(qg[n] @ h + qk[n] @ w)
        h = g_end[n][..., None, None] * h + kd[n].swapaxes(-1, -2) @ w
    return mx.stack(outs), h, mx.stack(hs)


@_chunk_scan.vjp
def _chunk_scan_vjp(primals, cotangents, outputs):
    u, wk, qg, qk, kd, g_end, h0 = primals
    do, dh = cotangents[0], cotangents[1]
    hs = outputs[2]
    if do is None:
        do = mx.zeros_like(outputs[0])
    if dh is None:
        dh = mx.zeros_like(h0)
    N = u.shape[0]
    du, dwk, dqg, dqk, dkd, dg = [None] * N, [None] * N, [None] * N, [None] * N, [None] * N, [None] * N
    for n in reversed(range(N)):
        h = hs[n]
        w = u[n] - wk[n] @ h
        dw = qk[n].swapaxes(-1, -2) @ do[n] + kd[n] @ dh
        dqk[n] = do[n] @ w.swapaxes(-1, -2)
        dkd[n] = w @ dh.swapaxes(-1, -2)
        dg[n] = (dh * h).sum(axis=(-2, -1))
        dqg[n] = do[n] @ h.swapaxes(-1, -2)
        du[n] = dw
        dwk[n] = -(dw @ h.swapaxes(-1, -2))
        dh = g_end[n][..., None, None] * dh + qg[n].swapaxes(-1, -2) @ do[n] - wk[n].swapaxes(-1, -2) @ dw
    return mx.stack(du), mx.stack(dwk), mx.stack(dqg), mx.stack(dqk), mx.stack(dkd), mx.stack(dg), dh


def gated_delta_chunked(
    q: mx.array,
    k: mx.array,
    v: mx.array,
    log_g: mx.array,
    beta: mx.array,
    state: Optional[mx.array] = None,
    mask: Optional[mx.array] = None,
    chunk: int = CHUNK,
):
    """Same contract as mlx-lm's `gated_delta_ops`, with the gate given as log g.

    q, k: [B, T, Hk, Dk]; v: [B, T, Hv, Dv]; log_g, beta: [B, T, Hv]; state: [B, Hv, Dv, Dk]; mask: [B, T] (False =
    keep the state, as the reference does). Returns y [B, T, Hv, Dv] (dtype of q) and the final state (float32).
    """
    B, T, Hk, Dk = q.shape
    Hv, Dv = v.shape[-2:]
    dtype = q.dtype
    if (r := Hv // Hk) > 1:
        q = mx.repeat(q, r, -2)
        k = mx.repeat(k, r, -2)
    f32 = mx.float32
    q, k, v, log_g, beta = (t.astype(f32) for t in (q, k, v, log_g, beta))
    if mask is not None:  # a masked step leaves the state alone: g = 1, beta = 0
        m = mask[..., None].astype(f32)
        log_g, beta = log_g * m, beta * m

    pad = (-T) % chunk
    if pad:  # trailing pad steps (k = 0, beta = 0, g = 1) do not change earlier outputs or the state
        p4, p3 = [(0, 0), (0, pad), (0, 0), (0, 0)], [(0, 0), (0, pad), (0, 0)]
        q, k, v = mx.pad(q, p4), mx.pad(k, p4), mx.pad(v, p4)
        log_g, beta = mx.pad(log_g, p3), mx.pad(beta, p3)
    N, C = (T + pad) // chunk, chunk

    # [B, T, H, D] -> [B, H, N, C, D]
    def chunks4(t):
        return t.reshape(B, N, C, Hv, t.shape[-1]).transpose(0, 3, 1, 2, 4)

    def chunks3(t):
        return t.reshape(B, N, C, Hv).transpose(0, 3, 1, 2)

    q, k, v = chunks4(q), chunks4(k), chunks4(v)
    log_g, beta = chunks3(log_g), chunks3(beta)

    cum = mx.cumsum(log_g, axis=-1)  # log gamma_t, [B, H, N, C]
    gamma = mx.exp(cum)
    idx = mx.arange(C)
    incl = idx[:, None] >= idx[None, :]
    strict = idx[:, None] > idx[None, :]
    diff = cum[..., :, None] - cum[..., None, :]
    decay = mx.where(incl, mx.exp(mx.where(incl, diff, 0.0)), 0.0)  # gamma_t / gamma_s for s <= t

    kt = k.swapaxes(-1, -2)
    a = mx.where(strict, beta[..., :, None] * decay * (k @ kt), 0.0)
    tinv = _inv_unit_lower(a)
    u = tinv @ (beta[..., None] * v)  # [B, H, N, C, Dv]
    wk = tinv @ ((beta * gamma)[..., None] * k)  # [B, H, N, C, Dk]
    qk = decay * (q @ kt)  # [B, H, N, C, C]
    qg = q * gamma[..., None]
    g_end = gamma[..., -1]  # [B, H, N]
    kd = k * mx.exp(cum[..., -1:] - cum)[..., None]  # k_s * gamma_C / gamma_s

    h0 = mx.zeros((B, Hv, Dk, Dv), dtype=f32) if state is None else state.astype(f32).swapaxes(-1, -2)
    lead = lambda t: mx.moveaxis(t, 2, 0)  # noqa: E731  [B, H, N, ...] -> [N, B, H, ...]
    o, h, _ = _chunk_scan(lead(u), lead(wk), lead(qg), lead(qk), lead(kd), lead(g_end), h0)
    y = o.transpose(1, 0, 3, 2, 4).reshape(B, N * C, Hv, Dv)[:, :T]  # [N, B, H, C, Dv] -> [B, T, H, Dv]
    return y.astype(dtype), h.swapaxes(-1, -2)


def log_gate(A_log: mx.array, a: mx.array, dt_bias: mx.array) -> mx.array:
    """log of mlx-lm's `compute_g`, computed directly (no log(exp(.)) underflow)."""
    return -mx.exp(A_log.astype(mx.float32)) * nn.softplus((a + dt_bias).astype(mx.float32))


def gated_delta_update_train(q, k, v, a, b, A_log, dt_bias, state=None, mask=None, *, use_kernel=True,
                             lower_bound=None, allow_neg_eigval=False, _orig=None):
    """Drop-in for `gated_delta_update`: the chunked path when mlx-lm would fall back to the token loop."""
    if use_kernel or lower_bound is not None:
        return _orig(q, k, v, a, b, A_log, dt_bias, state, mask, use_kernel=use_kernel, lower_bound=lower_bound,
                     allow_neg_eigval=allow_neg_eigval)
    beta = mx.sigmoid(b)
    if allow_neg_eigval:
        beta = beta * 2.0
    return gated_delta_chunked(q, k, v, log_gate(A_log, a, dt_bias), beta, state, mask)


def patch() -> None:
    """Route the training path of the Gated DeltaNet models in mlx-lm through `gated_delta_chunked`."""
    import importlib
    from functools import partial

    from mlx_lm.models import gated_delta

    impl = partial(gated_delta_update_train, _orig=gated_delta.gated_delta_update)
    for name in ("qwen3_5", "qwen3_next"):
        mod = importlib.import_module(f"mlx_lm.models.{name}")
        mod.gated_delta_update = impl
