"""YOLOX-Nano integer golden: whole-network forward, fast (NumPy int64) and slow (element-wise Python).

forward(model, q_in, impl=ops)          -> {tensor id: INT8 array (CHW)}, plus "<pred>.acc" INT32 for head preds
forward(model, q_in, impl=ops.slow)     -> same values as nested lists (slow reference)
"""
from __future__ import annotations

import numpy as np

import ops as fast_ops
from ops import slow as slow_ops


def forward(model: dict, q_in, impl=fast_ops, keep_all: bool = True) -> dict:
    t = {"stem.focus": q_in}
    for q in model["layers"]:
        typ = q["type"]
        if typ == "focus":
            continue
        ins = [t[i] for i in q["inputs"]]
        if typ in ("standard", "pointwise", "depthwise", "pred"):
            acc = impl.conv_i32(ins[0], q["weight"], q["bias"], q["stride"], q["pad"], q["pad_value"], q["groups"])
            y = impl.requant_i8(acc, q["mult"], q["shift"])
            if q["act"] == "silu":
                y = impl.lut_i8(y, q["lut"])
            if typ == "pred":
                t[q["output"] + ".acc"] = acc
        elif typ == "maxpool":
            y = impl.maxpool_i8(ins[0], q["k"], -128)
        elif typ == "upsample":
            y = impl.upsample2x(ins[0])
        elif typ == "concat":
            if "requant" in q:
                ins = [impl.requant_i8(x, m, s) for x, (m, s) in zip(ins, q["requant"])]
            y = impl.concat_i8(ins)
        elif typ == "add":
            if "requant" in q:
                ins = [impl.requant_i8(x, m, s) for x, (m, s) in zip(ins, q["requant"])]
            y = impl.add_i8(ins[0], ins[1])
        else:
            raise ValueError(typ)
        t[q["output"]] = y
    return t


def head_levels(model: dict, t: dict, head: str = "int8"):
    """Dequantize head outputs for host decode: INT8 * s_out, or INT32 acc * s_in * s_w[c]."""
    by_out = {q["output"]: q for q in model["layers"] if q["type"] == "pred"}
    levels = []
    for k in range(3):
        trip = []
        for p in ("reg_preds", "obj_preds", "cls_preds"):
            o = f"out.{p}.{k}"
            q = by_out[o]
            if head == "int8":
                trip.append(np.asarray(t[o], np.float64) * q["s_out"])
            else:
                trip.append(np.asarray(t[o + ".acc"], np.float64) * (q["s_in"] * q["s_w"])[:, None, None])
        levels.append(tuple(trip))
    return levels
