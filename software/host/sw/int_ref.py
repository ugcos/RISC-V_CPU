"""PC integer reference for arbitrary photos (numpy only, no torch).

Rebuilds the integer network purely from the exported files
evidence/vectors[_<size>]/params/{descriptors.bin, params.bin, layers.json}
(16 x u32 descriptors, see export_vectors.py) and runs the NumPy golden (golden_yolox, ops).
Its heads are what the board must reproduce bit for bit.

    from int_ref import IntRef
    ir = IntRef(size=416)
    heads = ir.heads(pre.q)        # pre = HostModel.preprocess(img); dict name -> int8 HWC
"""
from __future__ import annotations

import json
from pathlib import Path

import numpy as np

import golden_yolox as GY
from host_api import HEAD_ORDER, vectors_dir_for

TYPES = {0: "focus", 1: "standard", 2: "pointwise", 3: "depthwise", 4: "pred", 5: "maxpool", 6: "upsample",
         7: "concat", 8: "add"}
NONE = 0xFFFFFFFF


def build_model(vec: Path) -> dict:
    p = vec / "params"
    desc = np.frombuffer((p / "descriptors.bin").read_bytes(), "<u4").reshape(-1, 16)
    blob = (p / "params.bin").read_bytes()
    meta = json.loads((p / "layers.json").read_text(encoding="utf-8"))
    names = {v: k for k, v in meta["tensor_ids"].items()}
    layers = []
    for d, rec in zip(desc, meta["layers"]):
        d = [int(x) for x in d]
        typ = TYPES[d[0] & 0xFF]
        assert typ == rec["type"], (rec["name"], typ)
        ins = [names[x] for x in (d[6] & 0xFFFF, d[6] >> 16, d[7] & 0xFFFF, d[7] >> 16) if x != 0xFFFF]
        k, stride, pad, pv = d[3] & 0xFF, (d[3] >> 8) & 0xFF, (d[3] >> 16) & 0xFF, ((d[3] >> 24) + 128) % 256 - 128
        q = {"id": rec["id"], "name": rec["name"], "type": typ, "inputs": ins, "output": names[d[8]]}
        cin, cout = d[1], d[2]
        if typ in ("standard", "pointwise", "depthwise", "pred"):
            off = dict(zip(("weight", "bias", "mult", "shift", "lut"), d[9:14]))
            if typ == "depthwise":
                w = np.frombuffer(blob, np.int8, cout * k * k, off["weight"]).reshape(cout, 1, k, k)
                groups = cin
            else:
                w = np.frombuffer(blob, np.int8, cout * k * k * cin, off["weight"]).reshape(cout, k, k, cin).transpose(0, 3, 1, 2)
                groups = 1
            q.update(weight=w.astype(np.int64), groups=groups, stride=stride, pad=pad, pad_value=pv,
                     bias=np.frombuffer(blob, "<i4", cout, off["bias"]).astype(np.int64),
                     mult=np.frombuffer(blob, "<i4", cout, off["mult"]).astype(np.int64),
                     shift=np.frombuffer(blob, np.uint8, cout, off["shift"]).astype(np.int64),
                     act="silu" if (d[0] >> 8) & 1 else "none")
            if off["lut"] != NONE:
                n = cout if (d[0] >> 10) & 1 else 1
                lut = np.frombuffer(blob, np.int8, n * 256, off["lut"]).astype(np.int64)
                q["lut"] = lut.reshape(n, 256) if n > 1 else lut
        elif typ == "maxpool":
            q["k"] = k
        elif typ in ("concat", "add") and (d[0] >> 9) & 1:
            rq = np.frombuffer(blob, "<i4", 2 * len(ins), d[9]).reshape(-1, 2)
            q["requant"] = [[int(m), int(s)] for m, s in rq]
        layers.append(q)
    return {"layers": layers, "outputs": list(HEAD_ORDER)}


class IntRef:
    def __init__(self, size: int = 416, vectors_dir: Path | str | None = None):
        self.vec = Path(vectors_dir) if vectors_dir else vectors_dir_for(size)
        man = json.loads((self.vec / "manifest.json").read_text(encoding="utf-8"))
        self.size = int(man["size"])
        self.model = build_model(self.vec)

    def forward(self, q_hwc: np.ndarray) -> dict:
        if q_hwc.dtype != np.int8 or q_hwc.shape != (self.size // 2, self.size // 2, 12):
            raise ValueError(f"need int8 [{self.size // 2}][{self.size // 2}][12], got {q_hwc.dtype} {q_hwc.shape}")
        return GY.forward(self.model, q_hwc.transpose(2, 0, 1).astype(np.int64))

    def heads(self, q_hwc: np.ndarray) -> dict:
        t = self.forward(q_hwc)
        return {n: np.asarray(t[n]).transpose(1, 2, 0).astype(np.int8) for n in HEAD_ORDER}
