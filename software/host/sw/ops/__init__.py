"""V5 integer operators, fast NumPy implementation (int64 containers, no floats).

Tensors are CHW (one image).  Semantics (docs/V5_op_spec.md):
  conv_acc   : sum of INT8 x INT8 products, padding with a configurable value
  conv_i32   : wrap32(conv_acc + bias)
  requant_i8 : sat8(halfup(wrap32(acc) * mult[c], shift[c]))
  lut_i8     : lut[q + 128], or per-channel lut[c][q + 128]
  maxpool_i8 : max over k x k, stride 1, padding -128
  upsample2x : nearest
  concat_i8  : channel concat in the given order
  add_i8     : sat8(a + b)
"""
from __future__ import annotations

import numpy as np
from numpy.lib.stride_tricks import sliding_window_view

I64 = np.int64


def check_int(*arrays) -> None:
    for a in arrays:
        a = np.asarray(a)
        if not np.issubdtype(a.dtype, np.integer):
            raise TypeError(f"integer input required, got {a.dtype}")


def as_i64(a) -> np.ndarray:
    check_int(a)
    return np.asarray(a).astype(I64, copy=False)


def wrap32(z: np.ndarray) -> np.ndarray:
    z = as_i64(z)
    return ((z + (1 << 31)) & 0xFFFFFFFF) - (1 << 31)


def sat8(z: np.ndarray) -> np.ndarray:
    return np.clip(as_i64(z), -128, 127)


def check_i8(*arrays) -> None:
    for a in arrays:
        check_int(a)
        a = np.asarray(a)
        if a.size and (a.min() < -128 or a.max() > 127):
            raise ValueError("INT8 range violated")


def pad_chw(x: np.ndarray, pad: int, value: int) -> np.ndarray:
    if pad == 0:
        return x
    return np.pad(x, ((0, 0), (pad, pad), (pad, pad)), constant_values=value)


def conv_acc(x, w, stride: int = 1, pad: int = 0, pad_value: int = 0, groups: int = 1) -> np.ndarray:
    """x [C,H,W] INT8, w [Co, C/groups, k, k] INT8 -> raw INT64 sums [Co,Ho,Wo]."""
    check_i8(x, w)
    check_int(np.int64(pad_value))
    x, w = as_i64(x), as_i64(w)
    c, h, wd = x.shape
    co, cig, k, _ = w.shape
    if c != cig * groups or co % groups:
        raise ValueError("channel/group mismatch")
    xp = pad_chw(x, pad, int(pad_value))
    ho, wo = (h + 2 * pad - k) // stride + 1, (wd + 2 * pad - k) // stride + 1
    if groups == 1:
        if k == 1:
            cols = xp[:, : stride * (ho - 1) + 1: stride, : stride * (wo - 1) + 1: stride].reshape(c, -1)
            return (w.reshape(co, c) @ cols).reshape(co, ho, wo)
        win = sliding_window_view(xp, (k, k), axis=(1, 2))[:, ::stride, ::stride][:, :ho, :wo]
        cols = win.transpose(1, 2, 0, 3, 4).reshape(ho * wo, c * k * k)
        return (cols @ w.reshape(co, c * k * k).T).T.reshape(co, ho, wo)
    if groups == c == co and cig == 1:
        acc = np.zeros((co, ho, wo), I64)
        for ky in range(k):
            for kx in range(k):
                acc += xp[:, ky: ky + stride * (ho - 1) + 1: stride, kx: kx + stride * (wo - 1) + 1: stride] * w[:, 0, ky, kx][:, None, None]
        return acc
    raise ValueError("only groups=1 or depthwise supported")


def conv_i32(x, w, bias, stride=1, pad=0, pad_value=0, groups=1) -> np.ndarray:
    bias = as_i64(bias)
    return wrap32(conv_acc(x, w, stride, pad, pad_value, groups) + bias[:, None, None])


def requant_i8(acc, mult, shift) -> np.ndarray:
    """Per-channel (axis 0) or scalar mult/shift; 0<=shift<=31, |mult|<2^19."""
    acc, mult, shift = as_i64(acc), as_i64(mult), as_i64(shift)
    if np.any(shift < 0) or np.any(shift > 31) or np.any(np.abs(mult) >= (1 << 19)):
        raise ValueError("mult/shift out of range")
    if mult.ndim:
        mult = mult.reshape((-1,) + (1,) * (acc.ndim - 1))
        shift = shift.reshape((-1,) + (1,) * (acc.ndim - 1))
    z = wrap32(acc) * mult
    rnd = np.where(shift > 0, np.left_shift(I64(1), np.maximum(shift - 1, 0)), 0)
    return sat8((z + rnd) >> shift)


def lut_i8(q, lut) -> np.ndarray:
    check_i8(q, lut)
    lut, q = as_i64(lut), as_i64(q)
    if lut.shape == (256,):
        return lut[q + 128]
    if lut.ndim == 2 and lut.shape[1] == 256 and lut.shape[0] == q.shape[0]:   # per-channel tables (axis 0)
        ch = np.arange(q.shape[0]).reshape((-1,) + (1,) * (q.ndim - 1))
        return lut[ch, q + 128]
    raise ValueError("LUT must be [256] or [C][256]")


def maxpool_i8(x, k: int, pad_value: int = -128) -> np.ndarray:
    check_i8(x)
    xp = pad_chw(as_i64(x), k // 2, pad_value)
    return sliding_window_view(xp, (k, k), axis=(1, 2)).max(axis=(3, 4))


def upsample2x(x) -> np.ndarray:
    check_i8(x)
    return np.repeat(np.repeat(as_i64(x), 2, axis=1), 2, axis=2)


def concat_i8(xs) -> np.ndarray:
    check_i8(*xs)
    return np.concatenate([as_i64(x) for x in xs], axis=0)


def add_i8(a, b) -> np.ndarray:
    check_i8(a, b)
    return sat8(as_i64(a) + as_i64(b))
