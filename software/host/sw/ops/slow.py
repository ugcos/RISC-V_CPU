"""Independent element-by-element Python reference for the V5 integer operators.

Uses only Python ints and nested lists (CHW).  Written separately from ops/__init__.py:
explicit loops, explicit bounds checks for padding, explicit two's-complement wrap.
"""
from __future__ import annotations


def _reject_float(v):
    if isinstance(v, float) or type(v).__name__.startswith("float"):
        raise TypeError("float input rejected")
    return int(v)


def to_list(a):
    """numpy/nested sequence -> nested Python int lists (rejects floats)."""
    if hasattr(a, "dtype") and a.dtype.kind not in "iu":
        raise TypeError("float input rejected")
    if hasattr(a, "tolist"):
        a = a.tolist()
    if isinstance(a, list):
        return [to_list(v) for v in a]
    return _reject_float(a)


def wrap32(v: int) -> int:
    v &= 0xFFFFFFFF
    return v - 0x100000000 if v >= 0x80000000 else v


def sat8(v: int) -> int:
    if v > 127:
        return 127
    if v < -128:
        return -128
    return v


def conv_acc(x, w, stride=1, pad=0, pad_value=0, groups=1):
    x, w = to_list(x), to_list(w)
    pad_value = _reject_float(pad_value)
    C, H, W = len(x), len(x[0]), len(x[0][0])
    Co, Cg, K = len(w), len(w[0]), len(w[0][0])
    Ho = (H + 2 * pad - K) // stride + 1
    Wo = (W + 2 * pad - K) // stride + 1
    out_per_group = Co // groups
    out = []
    for co in range(Co):
        g = co // out_per_group
        plane = []
        for oy in range(Ho):
            row = []
            for ox in range(Wo):
                s = 0
                for cg in range(Cg):
                    ci = g * Cg + cg
                    for ky in range(K):
                        iy = oy * stride + ky - pad
                        for kx in range(K):
                            ix = ox * stride + kx - pad
                            if 0 <= iy < H and 0 <= ix < W:
                                v = x[ci][iy][ix]
                            else:
                                v = pad_value
                            s += v * w[co][cg][ky][kx]
                row.append(s)
            plane.append(row)
        out.append(plane)
    return out


def conv_i32(x, w, bias, stride=1, pad=0, pad_value=0, groups=1):
    acc = conv_acc(x, w, stride, pad, pad_value, groups)
    bias = to_list(bias)
    return [[[wrap32(v + bias[c]) for v in row] for row in plane] for c, plane in enumerate(acc)]


def requant_one(acc: int, mult: int, shift: int) -> int:
    acc, mult, shift = _reject_float(acc), _reject_float(mult), _reject_float(shift)
    if not (0 <= shift <= 31) or abs(mult) >= (1 << 19):
        raise ValueError("mult/shift out of range")
    z = wrap32(acc) * mult
    if shift > 0:
        z = (z + (1 << (shift - 1))) >> shift
    return sat8(z)


def requant_i8(acc, mult, shift):
    acc = to_list(acc)
    if isinstance(mult, (list, tuple)) or hasattr(mult, "__len__"):
        mult, shift = to_list(mult), to_list(shift)
        return [[[requant_one(v, mult[c], shift[c]) for v in row] for row in plane] for c, plane in enumerate(acc)]
    return [[[requant_one(v, mult, shift) for v in row] for row in plane] for plane in acc]


def lut_i8(q, lut):
    q, lut = to_list(q), to_list(lut)
    if len(lut) == 256 and not isinstance(lut[0], list):
        return [[[lut[v + 128] for v in row] for row in plane] for plane in q]
    if len(lut) != len(q) or any(len(t) != 256 for t in lut):
        raise ValueError("LUT must be [256] or [C][256]")
    out = []
    for c, plane in enumerate(q):
        table = lut[c]
        out.append([[table[v + 128] for v in row] for row in plane])
    return out


def maxpool_i8(x, k, pad_value=-128):
    x = to_list(x)
    p = k // 2
    C, H, W = len(x), len(x[0]), len(x[0][0])
    out = []
    for c in range(C):
        plane = []
        for y in range(H):
            row = []
            for xx in range(W):
                m = None
                for dy in range(k):
                    for dx in range(k):
                        iy, ix = y + dy - p, xx + dx - p
                        v = x[c][iy][ix] if (0 <= iy < H and 0 <= ix < W) else pad_value
                        if m is None or v > m:
                            m = v
                row.append(m)
            plane.append(row)
        out.append(plane)
    return out


def upsample2x(x):
    x = to_list(x)
    return [[[plane[y // 2][xx // 2] for xx in range(2 * len(plane[0]))] for y in range(2 * len(plane))] for plane in x]


def concat_i8(xs):
    out = []
    for t in xs:
        out.extend(to_list(t))
    return out


def add_i8(a, b):
    a, b = to_list(a), to_list(b)
    return [[[sat8(a[c][y][x] + b[c][y][x]) for x in range(len(a[c][y]))] for y in range(len(a[c]))] for c in range(len(a))]
